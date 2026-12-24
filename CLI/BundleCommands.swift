import Foundation
import Virtualization

/// `create`, `configure` and `destroy`: commands that manage bundles on disk.
enum BundleCommands {

    // MARK: create

    /// `swiftvm create <source-dir> <bundle>`: clone a box directory or an existing bundle.
    static func create(_ args: [String]) throws {
        let parsed = try parseArgs(args)
        guard parsed.positionals.count == 2 else {
            throw CLIError.usage("create expects <source-dir> <bundle>")
        }
        let source = VMBundle(url: URL(fileURLWithPath: parsed.positionals[0]).standardizedFileURL)
        let bundle = VMBundle(url: URL(fileURLWithPath: parsed.positionals[1]).standardizedFileURL)

        let fm = FileManager.default
        for required in [source.diskImageURL, source.nvramURL] where !fm.fileExists(atPath: required.path) {
            throw CLIError.failure("\(source.url.path) has no \(required.lastPathComponent); "
                                   + "expected a box directory or a VM bundle")
        }
        if source.isRunLocked {
            throw CLIError.wrongState("\(source.url.path) is running; stop it before cloning its disk")
        }
        if fm.fileExists(atPath: bundle.url.path) {
            throw CLIError.failure("\(bundle.url.path) already exists")
        }
        do {
            // Copies Disk.img (copy-on-write on APFS), NVRAM and Config.json, writes a fresh
            // MachineIdentifier, and leaves out MAC and runtime files.
            try bundle.clone(from: source)
        } catch {
            throw CLIError.failure("could not create \(bundle.url.path): \(error.localizedDescription)")
        }
        BundleRegistry().record(bundle.url)
    }

    // MARK: configure

    /// `swiftvm configure <bundle> [--cpus N] [--memory-gb N] [--disk-sync MODE]
    /// [--network NAME[,mac=MAC][,subnet=CIDR][,dhcp[=on|off]]]... [--no-network NAME]... [--no-networks]`
    static func configure(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["cpus", "memory-gb", "disk-sync", "disk-gb"],
                                   listOptions: ["network", "no-network"], flagOptions: ["no-networks"])
        let bundle = try parsed.bundle()
        try bundle.requireCreated()

        var config = try loadConfigStrictly(bundle)
        if let raw = parsed.values["cpus"] {
            let range = VMConfigurationBuilder.availableCPUCounts
            guard let cpus = Int(raw), range.contains(cpus) else {
                throw CLIError.usage("--cpus must be a whole number from \(range.first!) to \(range.last!) on this Mac, got \"\(raw)\"")
            }
            config.cpuCount = cpus
        }
        if let raw = parsed.values["memory-gb"] {
            let gib: UInt64 = 1_024 * 1_024 * 1_024
            let minGB = Int((VZVirtualMachineConfiguration.minimumAllowedMemorySize + gib - 1) / gib)
            let maxGB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / gib)
            guard let gb = Int(raw), (max(1, minGB)...maxGB).contains(gb) else {
                throw CLIError.usage("--memory-gb must be a whole number from \(max(1, minGB)) to \(maxGB) on this Mac, got \"\(raw)\"")
            }
            config.memoryGB = gb
        }
        if let raw = parsed.values["disk-sync"] {
            guard let mode = DiskSyncMode(rawValue: raw) else {
                let modes = DiskSyncMode.allCases.map(\.rawValue).joined(separator: ", ")
                throw CLIError.usage("--disk-sync must be one of \(modes), got \"\(raw)\"")
            }
            config.diskSyncMode = mode
        }
        var newDiskGB: Int?
        if let raw = parsed.values["disk-gb"] {
            guard let gb = Int(raw), (1...maxDiskGB).contains(gb) else {
                throw CLIError.usage("--disk-gb must be a whole number from 1 to \(maxDiskGB), got \"\(raw)\"")
            }
            newDiskGB = gb
        }
        // Removals first, so one command can replace the attachments.
        if parsed.flags.contains("no-networks") {
            config.networks.removeAll()
        }
        for name in parsed.lists["no-network"] ?? [] {
            try requireNetworkName(name, option: "--no-network")
            config.networks.removeAll { $0.name == name }
        }
        for spec in parsed.lists["network"] ?? [] {
            try applyNetwork(spec, to: &config)
        }

        // Last of the checks, first of the changes: a refused resize changes nothing.
        if let newDiskGB {
            try growDisk(of: bundle, toGB: newDiskGB)
            config.diskSizeGB = newDiskGB
        }
        do {
            try bundle.saveConfig(config)
        } catch {
            throw CLIError.failure("could not write \(bundle.configURL.path): \(error.localizedDescription)")
        }
        if bundle.isRunLocked {
            logError("\(bundle.url.path) is running; the new settings take effect at the next start")
        }
    }

    private static let maxDiskGB = 4_096

    /// Grow `Disk.img` to `gb` GiB. The image is sparse, so this takes no space until
    /// the guest uses it; the guest still has to grow its partition and file system.
    /// Never shrinks: that would cut off whatever the guest keeps at the end of the disk.
    private static func growDisk(of bundle: VMBundle, toGB gb: Int) throws {
        // The VM must not run meanwhile: it has the image open at its old size.
        let lock: BundleRunLock?
        do {
            lock = try bundle.acquireRunLock()
        } catch {
            throw CLIError.failure("cannot lock \(bundle.url.path): \(error.localizedDescription)")
        }
        guard let lock else {
            throw CLIError.wrongState("\(bundle.url.path) is running; stop it before changing the disk size")
        }
        try withExtendedLifetime(lock) {
            let path = bundle.diskImageURL.path
            let gib: UInt64 = 1_024 * 1_024 * 1_024
            let wanted = UInt64(gb) * gib
            guard let current = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64 else {
                throw CLIError.failure("cannot read the size of \(path)")
            }
            if wanted == current { return }
            guard wanted > current else {
                let now = current % gib == 0 ? "\(current / gib) GB" : "\(current) bytes"
                throw CLIError.failure("the disk is \(now); --disk-gb can only grow it, not shrink it to \(gb) GB")
            }
            do {
                let handle = try FileHandle(forWritingTo: bundle.diskImageURL)
                defer { try? handle.close() }
                try handle.truncate(atOffset: wanted)
            } catch {
                throw CLIError.failure("could not resize \(path): \(error.localizedDescription)")
            }
        }
    }

    /// Add the attachment that `--network NAME[,mac=MAC][,subnet=CIDR][,dhcp[=on|off]]`
    /// describes, or update the one with that name; settings it does not mention are kept.
    private static func applyNetwork(_ spec: String, to config: inout VMConfig) throws {
        var parts = spec.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let name = parts.removeFirst()
        try requireNetworkName(name, option: "--network")

        let index = config.networks.firstIndex { $0.name == name }
        // A new attachment gets a random MAC unless one is given.
        var attachment = index.map { config.networks[$0] } ?? PrivateNetworkAttachment(name: name)
        for part in parts {
            let key = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let value = key.count == 2 ? key[1] : nil
            switch (key[0], value) {
            case ("mac", let raw?):
                // Locally administered or not is the user's call; multicast cannot be a NIC's address.
                guard let mac = VZMACAddress(string: raw), let first = UInt8(mac.string.prefix(2), radix: 16),
                      first & 1 == 0 else {
                    throw CLIError.usage("--network \(name): \"\(raw)\" is not a unicast MAC address "
                                         + "(expected e.g. 02:50:00:00:22:01)")
                }
                attachment.mac = mac.string
            case ("subnet", let raw?):
                do {
                    let subnet = try IPv4Subnet(cidr: raw)
                    try subnet.checkNotNAT()
                    attachment.subnet = subnet.description
                } catch {
                    throw CLIError.usage("--network \(name): \(error.localizedDescription)")
                }
            case ("dhcp", nil), ("dhcp", "on"):
                attachment.dhcp = true
            case ("dhcp", "off"):
                attachment.dhcp = false
            default:
                throw CLIError.usage("--network \(name): cannot use \"\(part)\"; "
                                     + "expected mac=MAC, subnet=CIDR, dhcp, dhcp=on or dhcp=off")
            }
        }
        if let other = config.networks.first(where: { $0.name != name && $0.mac.lowercased() == attachment.mac.lowercased() }) {
            throw CLIError.usage("--network \(name): MAC \(attachment.mac) is already used by this VM's NIC "
                                 + "on network \"\(other.name)\"")
        }
        if let index {
            config.networks[index] = attachment
        } else {
            config.networks.append(attachment)
        }
    }

    private static func requireNetworkName(_ name: String, option: String) throws {
        guard NetworkStore.isValidName(name) else {
            throw CLIError.usage("\(option): invalid network name \"\(name)\": use lowercase letters, digits "
                                 + "and \"-\", at most \(NetworkStore.maxNameLength) characters")
        }
    }

    /// Like `VMBundle.loadConfig()`, but a `Config.json` that exists and cannot be parsed is an
    /// error instead of silently becoming defaults (which `saveConfig` would then write back).
    private static func loadConfigStrictly(_ bundle: VMBundle) throws -> VMConfig {
        guard FileManager.default.fileExists(atPath: bundle.configURL.path) else {
            return bundle.loadConfig()
        }
        do {
            return try JSONDecoder().decode(VMConfig.self, from: Data(contentsOf: bundle.configURL))
        } catch {
            throw CLIError.failure("cannot parse \(bundle.configURL.path): \(error.localizedDescription)")
        }
    }

    // MARK: destroy

    /// `swiftvm destroy <bundle>`: delete the bundle. Exit 4 if it is running.
    static func destroy(_ args: [String]) throws {
        let bundle = try parseArgs(args).bundle()
        let fm = FileManager.default

        guard fm.fileExists(atPath: bundle.url.path) else {
            logError("\(bundle.url.path) does not exist; nothing to destroy")
            return
        }
        // Guard against a mistyped path deleting something that is not a VM.
        guard bundle.isCreated else {
            throw CLIError.failure("\(bundle.url.path) has no Disk.img and does not look like a VM bundle; not deleting it")
        }
        // Hold the run lock while deleting so nothing can start the VM halfway through.
        let lock: BundleRunLock?
        do {
            lock = try bundle.acquireRunLock()
        } catch {
            throw CLIError.failure("cannot lock \(bundle.url.path): \(error.localizedDescription)")
        }
        guard let lock else {
            throw CLIError.wrongState("\(bundle.url.path) is running; stop it first")
        }
        do {
            try withExtendedLifetime(lock) { try bundle.delete() }
        } catch {
            throw CLIError.failure("could not delete \(bundle.url.path): \(error.localizedDescription)")
        }
        BundleRegistry().forget(bundle.url)
    }
}
