import Foundation
import Virtualization

struct SharedFolder: Codable, Identifiable {
    var id: UUID
    var path: String
    var readOnly: Bool
    var mountTag: String

    init(url: URL, readOnly: Bool = false, existingTags: [String] = []) {
        self.id = UUID()
        self.path = url.path
        self.readOnly = readOnly
        self.mountTag = Self.makeTag(for: url, avoiding: existingTags)
    }

    static func makeTag(for url: URL, avoiding existing: [String]) -> String {
        var sanitized = ""
        for ch in url.lastPathComponent.lowercased() {
            if ch.isLetter || ch.isNumber {
                sanitized.append(ch)
            } else if !sanitized.isEmpty && sanitized.last != "-" {
                sanitized.append("-")
            }
        }
        sanitized = String(
            sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(36))
        let base = sanitized.isEmpty ? "share" : sanitized
        var tag = base
        var i = 1
        while existing.contains(tag) {
            tag = "\(base)-\(i)"
            i += 1
        }
        return tag
    }
}

enum DiskSyncMode: String, Codable, CaseIterable {
    case automatic
    case fsync
    case none

    var attachmentMode: VZDiskImageSynchronizationMode {
        switch self {
        case .automatic: return .full
        case .fsync: return .fsync
        case .none: return .none
        }
    }

    var label: String {
        switch self {
        case .automatic: return "Automatic (safest)"
        case .fsync: return "Fsync (faster)"
        case .none: return "None (fastest, risk of corruption)"
        }
    }

    var help: String {
        switch self {
        case .automatic: return "Flushes the host disk cache on every write — safest, but slowest for disk-heavy workloads."
        case .fsync: return "Uses a lighter-weight sync — noticeably faster for builds and package installs, small risk of data loss on host crash/power loss."
        case .none: return "No disk synchronization — fastest, but a host crash or force-quit can corrupt the VM's disk image."
        }
    }
}

struct VMConfig: Codable {
    var cpuCount: Int
    var memoryGB: Int
    var sharedFolders: [SharedFolder]

    var diskSizeGB: Int
    var rosettaEnabled: Bool
    /// BSD interface name to bridge (e.g. "en10"), or "" for NAT only.
    var bridgedInterfaceID: String
    var diskSyncMode: DiskSyncMode

    /// Opt-in second NIC (eth1) on a shared isolated layer-2 segment, backed by
    /// `VZFileHandleNetworkDeviceAttachment` + the in-process `ProfinetSwitch` hub.
    /// Used for raw-Ethernet guest↔guest traffic (e.g. PROFINET RT) that Apple NAT blocks.
    var profinetEnabled: Bool
    /// Fixed, locally-administered unicast MAC for eth1 (e.g. "02:50:00:00:22:01").
    /// Must be distinct per VM and stable across boots so guests can pin static IPs.
    var profinetMAC: String

    init(cpuCount: Int, memoryGB: Int, diskSizeGB: Int = 64,
         rosettaEnabled: Bool = false, sharedFolders: [SharedFolder] = [],
         bridgedInterfaceID: String = "", diskSyncMode: DiskSyncMode = .automatic,
         profinetEnabled: Bool = false, profinetMAC: String = "") {
        self.cpuCount = cpuCount
        self.memoryGB = memoryGB
        self.diskSizeGB = diskSizeGB
        self.rosettaEnabled = rosettaEnabled
        self.sharedFolders = sharedFolders
        self.bridgedInterfaceID = bridgedInterfaceID
        self.diskSyncMode = diskSyncMode
        self.profinetEnabled = profinetEnabled
        self.profinetMAC = profinetMAC
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cpuCount = try c.decode(Int.self, forKey: .cpuCount)
        memoryGB = try c.decode(Int.self, forKey: .memoryGB)
        diskSizeGB = (try? c.decode(Int.self, forKey: .diskSizeGB)) ?? 64
        rosettaEnabled = (try? c.decode(Bool.self, forKey: .rosettaEnabled)) ?? false
        sharedFolders = (try? c.decode([SharedFolder].self, forKey: .sharedFolders)) ?? []
        bridgedInterfaceID = (try? c.decode(String.self, forKey: .bridgedInterfaceID)) ?? ""
        diskSyncMode = (try? c.decode(DiskSyncMode.self, forKey: .diskSyncMode)) ?? .automatic
        profinetEnabled = (try? c.decode(Bool.self, forKey: .profinetEnabled)) ?? false
        profinetMAC = (try? c.decode(String.self, forKey: .profinetMAC)) ?? ""
    }

    static let diskSizeOptions: [Int] = [4, 8, 16, 32, 64, 128, 256, 512]
}

struct VMBundle {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    init(name: String = "Linux VM") {
        self.init(url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("\(name).bundle"))
    }

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }

    var abbreviatedPath: String {
        url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    var diskImageURL: URL         { url.appendingPathComponent("Disk.img") }
    var nvramURL: URL             { url.appendingPathComponent("NVRAM") }
    var machineIdentifierURL: URL { url.appendingPathComponent("MachineIdentifier") }
    var macAddressURL: URL               { url.appendingPathComponent("MACAddress") }
    var bridgedMACAddressURL: URL        { url.appendingPathComponent("BridgedMACAddress") }
    var configURL: URL                   { url.appendingPathComponent("Config.json") }

    // Runtime files of the `swiftvm` CLI. `clone(from:)` copies only named files,
    // so these are never carried over to a clone.
    /// Held with `flock(LOCK_EX)` by the process running the VM; the source of truth for "running".
    var lockURL: URL       { url.appendingPathComponent("swiftvm.lock") }
    /// pid of the `swiftvm run` process. Only used to send it signals.
    var pidURL: URL        { url.appendingPathComponent("swiftvm.pid") }
    /// `starting` or `running`, written by `swiftvm run`; removed on exit.
    var stateURL: URL      { url.appendingPathComponent("swiftvm.state") }
    /// stdout/stderr of a VM started in the background with `swiftvm start`.
    var logURL: URL        { url.appendingPathComponent("swiftvm.log") }
    /// Guest serial console of a headless VM.
    var consoleLogURL: URL { url.appendingPathComponent("console.log") }

    /// Take the bundle's run lock without blocking.
    /// Returns `nil` if another process holds it (the VM is already running).
    /// The lock lasts until the returned object is released or the process exits.
    func acquireRunLock() throws -> BundleRunLock? {
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // A few retries cover the brief shared lock taken by `isRunLocked`.
        for attempt in 0..<5 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return BundleRunLock(fd: fd) }
            let err = errno
            guard err == EWOULDBLOCK else {
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            if attempt < 4 { usleep(50_000) }
        }
        close(fd)
        return nil
    }

    /// True while some process holds the run lock. Never creates files in the bundle.
    var isRunLocked: Bool {
        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    func loadConfig() -> VMConfig {
        if let data = try? Data(contentsOf: configURL),
           let config = try? JSONDecoder().decode(VMConfig.self, from: data) {
            return config
        }
        return VMConfig(
            cpuCount: max(1, ProcessInfo.processInfo.processorCount - 1),
            memoryGB: 4
        )
    }

    func saveConfig(_ config: VMConfig) throws {
        let data = try JSONEncoder().encode(config)
        try data.write(to: configURL, options: .atomic)
    }

    func create(config: VMConfig) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: diskImageURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: diskImageURL)
        // APFS creates sparse files, so this returns immediately regardless of size.
        let diskSize: UInt64 = UInt64(config.diskSizeGB) * 1_024 * 1_024 * 1_024
        try handle.truncate(atOffset: diskSize)
        try handle.close()
    }

    func delete() throws {
        try FileManager.default.removeItem(at: url)
    }

    /// Create this bundle as a clone of `source`.
    ///
    /// Copies the disk image, EFI variable store and config, but gives the clone
    /// a fresh host identity: a brand-new machine identifier is written, and the
    /// MAC address files are intentionally *not* copied so `VMConfigurationBuilder`
    /// generates new random MACs on first boot. Guest-internal identity
    /// (machine-id, SSH host keys, hostname) still lives inside `Disk.img` and
    /// must be regenerated inside the guest — see the "Cloning a VM" Howto topic.
    func clone(from source: VMBundle) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            // APFS clones Disk.img copy-on-write, so this is fast even for large images.
            try fm.copyItem(at: source.diskImageURL, to: diskImageURL)
            try fm.copyItem(at: source.nvramURL, to: nvramURL)
            if fm.fileExists(atPath: source.configURL.path) {
                try fm.copyItem(at: source.configURL, to: configURL)
            }
            let identifier = VZGenericMachineIdentifier()
            try identifier.dataRepresentation.write(to: machineIdentifierURL)
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }
}

/// An exclusive `flock` on a bundle's `swiftvm.lock`, released on deinit or process exit.
/// Because the kernel drops it when the holder dies, it cannot go stale.
final class BundleRunLock {
    private let fd: Int32

    fileprivate init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
