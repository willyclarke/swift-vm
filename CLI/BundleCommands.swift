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
    }

    // MARK: configure

    /// `swiftvm configure <bundle> [--cpus N] [--memory-gb N] [--disk-sync MODE]`
    static func configure(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["cpus", "memory-gb", "disk-sync"])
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

        do {
            try bundle.saveConfig(config)
        } catch {
            throw CLIError.failure("could not write \(bundle.configURL.path): \(error.localizedDescription)")
        }
        if bundle.isRunLocked {
            logError("\(bundle.url.path) is running; the new settings take effect at the next start")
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
    }
}
