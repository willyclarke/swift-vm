import Foundation
import vmnet
import XPC

// Private networks: named layer-2 segments shared by VMs in different processes.
// See docs/networks-spec.md. Shared by the app and the CLI: keep free of AppKit/SwiftUI.

// MARK: - Errors

struct PrivateNetworkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Settings

/// An IPv4 subnet in CIDR notation, e.g. `172.16.22.0/24`.
struct IPv4Subnet: Equatable, CustomStringConvertible {
    /// Network address, host byte order.
    let address: UInt32
    let prefixLength: Int

    var mask: UInt32 { prefixLength == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefixLength) }
    var description: String { "\(IPv4Subnet.dotted(address))/\(prefixLength)" }
    /// The first address after the network address: where vmnet puts the Mac on a
    /// subnet that it chose itself.
    var firstHost: UInt32 { address + 1 }
    /// The last address before the broadcast address: where the Mac goes on a subnet
    /// given with `--subnet`, so the low addresses (`.1` for a gateway or controller)
    /// stay free for guests.
    var lastHost: UInt32 { (address | ~mask) - 1 }

    init(address: UInt32, mask: UInt32) {
        self.address = address & mask
        self.prefixLength = mask.nonzeroBitCount
    }

    /// Parses `a.b.c.d/len`. The address must be the network address (no host bits set),
    /// and the prefix must leave room for the Mac and at least one guest (/8 to /29).
    init(cidr: String) throws {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        let octets = parts.first?.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) } ?? []
        guard parts.count == 2, octets.count == 4, !octets.contains(nil),
              let length = Int(parts[1]), (8...29).contains(length) else {
            throw PrivateNetworkError("invalid subnet \"\(cidr)\": expected a.b.c.d/len with len from 8 to 29")
        }
        let value = octets.reduce(UInt32(0)) { $0 << 8 | UInt32($1!) }
        let mask = ~UInt32(0) << UInt32(32 - length)
        guard value & ~mask == 0 else {
            throw PrivateNetworkError("invalid subnet \"\(cidr)\": host bits are set; "
                                      + "did you mean \(IPv4Subnet.dotted(value & mask))/\(length)?")
        }
        address = value
        prefixLength = length
    }

    /// The subnet of Apple's NAT network (`bridge100`) unless the Mac is configured otherwise.
    static let defaultNAT = IPv4Subnet(address: 192 << 24 | 168 << 16 | 64 << 8, mask: 0xffff_ff00)

    func overlaps(_ other: IPv4Subnet) -> Bool {
        let common = mask & other.mask
        return address & common == other.address & common
    }

    /// Throws if a private network must not use this subnet: it overlaps the NAT network
    /// that every VM has on its first NIC, or a network the Mac is on right now (which
    /// includes a NAT network on a non-default subnet while a NAT VM runs, the LAN and
    /// other private networks in use). A guest or the Mac would then have one subnet on
    /// two interfaces.
    ///
    /// Call it before a network is created, not when joining one that is up:
    /// by then the Mac is on the subnet through the network's own bridge.
    ///
    /// With a `store`, a clash with another private network that is up is reported
    /// by that network's name instead of its bridge interface.
    func checkFreeForPrivateNetwork(store: NetworkStore? = nil) throws {
        try checkNotNAT()
        for name in store?.names() ?? [] where store?.isUp(name) == true {
            guard let text = store?.info(name)?.subnet, let used = try? IPv4Subnet(cidr: text),
                  overlaps(used) else { continue }
            let users = store?.members(name).map { "\($0.user) (pid \($0.pid))" } ?? []
            throw PrivateNetworkError("subnet \(self) overlaps \(used), the subnet of private network "
                                      + "\"\(name)\", which is up; join that network by its name, "
                                      + "choose another subnet, or stop the VMs on \"\(name)\" first"
                                      + (users.isEmpty ? "" : ": " + users.joined(separator: ", ")))
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return }
        defer { freeifaddrs(list) }
        var entry = list
        while let current = entry {
            entry = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = current.pointee.ifa_netmask else { continue }
            let ipv4 = { (p: UnsafeMutablePointer<sockaddr>) in
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let used = IPv4Subnet(address: ipv4(addr), mask: ipv4(netmask))
            if overlaps(used) {
                let interface = String(cString: current.pointee.ifa_name)
                throw PrivateNetworkError("subnet \(self) overlaps \(used), which the Mac is on through "
                                          + "interface \(interface); choose another subnet")
            }
        }
    }

    /// The part of `checkFreeForPrivateNetwork` that never depends on what is running,
    /// so it can also be checked when a VM is configured.
    func checkNotNAT() throws {
        if overlaps(IPv4Subnet.defaultNAT) {
            throw PrivateNetworkError("subnet \(self) overlaps \(IPv4Subnet.defaultNAT), the NAT network "
                                      + "that every VM has on its first NIC; choose another subnet, "
                                      + "for example 172.16.22.0/24")
        }
    }

    static func dotted(_ value: UInt32) -> String {
        "\(value >> 24).\(value >> 16 & 0xff).\(value >> 8 & 0xff).\(value & 0xff)"
    }
}

/// Settings that belong to a network, not to a VM. The process that starts the
/// network's owner decides them; `nil` means "no preference".
struct PrivateNetworkSettings: Equatable {
    /// `nil`: vmnet picks a free subnet.
    var subnet: IPv4Subnet?
    /// `nil`: off. Guests then use static addresses.
    var dhcp: Bool?
}

/// Contents of `network.json`, written by the owner once the network is up.
struct PrivateNetworkInfo: Codable, Equatable {
    var name: String
    var subnet: String
    /// The Mac's address on the network: the last usable one of a subnet given with
    /// `--subnet` (172.16.22.254 in 172.16.22.0/24), the first of one that vmnet chose.
    var host: String
    var dhcp: Bool
    /// pid of the owner process (`swiftvm network serve`).
    var pid: Int32
    var created: Date
}

/// One process with a VM (or a diagnostic client) on a network.
struct PrivateNetworkMember: Codable, Equatable {
    var pid: pid_t
    /// What is attached: the path of a bundle, or a description.
    var user: String
}

// MARK: - File locks

/// A `flock` on a file, released on `unlock()`, deinit or process exit.
/// Because the kernel drops it when the holder dies, it cannot go stale.
final class FileLock {
    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { unlock() }

    func unlock() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    /// Take an exclusive lock without blocking; `nil` if another process holds a lock.
    /// More than one attempt covers the brief locks taken by `isHeld` probes.
    static func tryExclusive(_ url: URL, attempts: Int = 5) throws -> FileLock? {
        var fd = try openLockFile(url)
        for attempt in 0..<attempts {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                if isCurrent(fd, at: url) { return FileLock(fd: fd) }
                // The state directory was removed and made again meanwhile.
                close(fd)
                fd = try openLockFile(url)
                continue
            }
            let err = errno
            guard err == EWOULDBLOCK || err == EINTR else {
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            if attempt < attempts - 1 { usleep(50_000) }
        }
        close(fd)
        return nil
    }

    /// Take a shared lock, waiting while another process holds an exclusive one.
    static func shared(_ url: URL) throws -> FileLock {
        while true {
            let fd = try openLockFile(url)
            while flock(fd, LOCK_SH) != 0 {
                let err = errno
                guard err == EINTR else {
                    close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
                }
            }
            if isCurrent(fd, at: url) { return FileLock(fd: fd) }
            // The state directory was removed and made again while this waited.
            close(fd)
        }
    }

    /// Create a new file with `contents` and hold an exclusive lock on it. Readers
    /// tell from the lock whether the process that wrote it is still there.
    static func createExclusive(_ url: URL, contents: Data) throws -> FileLock {
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = contents.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, written == contents.count else {
            let err = errno
            close(fd)
            unlink(url.path)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return FileLock(fd: fd)
    }

    /// False if the file at `url` is no longer the one `fd` has open: a lock on a
    /// deleted file excludes nobody.
    private static func isCurrent(_ fd: Int32, at url: URL) -> Bool {
        var opened = stat(), onDisk = stat()
        return fstat(fd, &opened) == 0 && stat(url.path, &onDisk) == 0
            && opened.st_ino == onDisk.st_ino && opened.st_dev == onDisk.st_dev
    }

    enum Kind {
        /// Someone holds an exclusive lock.
        case exclusive
        /// Someone holds a lock of either kind.
        case any
    }

    /// True while some process holds a lock of `kind` on the file. Never creates the file.
    static func isHeld(_ url: URL, kind: Kind) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, (kind == .exclusive ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private static func openLockFile(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return fd
    }
}

// MARK: - State directory

/// The per-user state of private networks: one directory per network name under
/// `~/Library/Application Support/SwiftVM/networks/`.
struct NetworkStore {
    static let maxNameLength = 40

    let root: URL

    /// `SWIFTVM_NETWORKS_DIR` overrides the location, for tests. Owners started by a
    /// client inherit the environment, so both sides agree.
    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let override = ProcessInfo.processInfo.environment["SWIFTVM_NETWORKS_DIR"], !override.isEmpty {
            self.root = URL(fileURLWithPath: override).standardizedFileURL
        } else {
            self.root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SwiftVM/networks")
        }
    }

    /// Lowercase letters, digits and `-`, at most 40 characters.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxNameLength && name.utf8.allSatisfy {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: "-")
        }
    }

    static func validate(name: String) throws {
        guard isValidName(name) else {
            throw PrivateNetworkError("invalid network name \"\(name)\": use lowercase letters, digits "
                                      + "and \"-\", at most \(maxNameLength) characters")
        }
    }

    func directory(_ name: String) -> URL { root.appendingPathComponent(name) }
    /// `flock(LOCK_EX)` held by the owner for its whole life; the source of truth for "up".
    func ownerLockURL(_ name: String) -> URL { directory(name).appendingPathComponent("owner.lock") }
    /// `flock(LOCK_SH)` held by every process with a VM on the network.
    func usersLockURL(_ name: String) -> URL { directory(name).appendingPathComponent("users.lock") }
    /// The vmnet serialization of the network, written by the owner.
    func serializationURL(_ name: String) -> URL { directory(name).appendingPathComponent("network.bin") }
    func infoURL(_ name: String) -> URL { directory(name).appendingPathComponent("network.json") }
    /// Output of an automatically started owner.
    func ownerLogURL(_ name: String) -> URL { directory(name).appendingPathComponent("owner.log") }

    /// One file per attached client, locked by that client for as long as it is attached.
    func membersDirectory(_ name: String) -> URL { directory(name).appendingPathComponent("members") }

    func createDirectory(_ name: String) throws {
        try FileManager.default.createDirectory(at: directory(name), withIntermediateDirectories: true)
    }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory(name).path) }

    /// Remove the state directory of a network that is down and has no users.
    /// Both locks are held while it goes, and lock takers check that their file is
    /// still in place, so a process arriving at the same moment is not left with a
    /// lock on a deleted file. `ownerLock` is the caller's own, if it holds it.
    func removeDirectoryIfUnused(_ name: String, ownerLock held: FileLock? = nil) {
        guard let ownerLock = held ?? (try? FileLock.tryExclusive(ownerLockURL(name), attempts: 2)) else { return }
        if let usersLock = try? FileLock.tryExclusive(usersLockURL(name), attempts: 2) {
            try? FileManager.default.removeItem(at: directory(name))
            usersLock.unlock()
        }
        if held == nil { ownerLock.unlock() }
    }

    /// Record this process as a member; the returned lock marks the record as live.
    func addMember(_ name: String, user: String) throws -> (lock: FileLock, url: URL) {
        try FileManager.default.createDirectory(at: membersDirectory(name), withIntermediateDirectories: true)
        let url = membersDirectory(name)
            .appendingPathComponent("\(getpid())-\(UUID().uuidString.prefix(8).lowercased()).json")
        let data = try JSONEncoder().encode(PrivateNetworkMember(pid: getpid(), user: user))
        return (try FileLock.createExclusive(url, contents: data), url)
    }

    /// The clients attached to the network now, by pid. Records left behind by
    /// processes that died are removed on the way.
    func members(_ name: String) -> [PrivateNetworkMember] {
        let directory = membersDirectory(name)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var members: [PrivateNetworkMember] = []
        for file in files.sorted() where file.hasSuffix(".json") {
            let url = directory.appendingPathComponent(file)
            let member = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PrivateNetworkMember.self, from: $0) }
            if FileLock.isHeld(url, kind: .exclusive) {
                if let member { members.append(member) }
            } else if let member, kill(member.pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return members.sorted { ($0.pid, $0.user) < ($1.pid, $1.user) }
    }

    /// True while an owner process serves the network.
    func isUp(_ name: String) -> Bool { FileLock.isHeld(ownerLockURL(name), kind: .exclusive) }

    /// True while some process has a VM on the network (or is about to).
    func isUsed(_ name: String) -> Bool { FileLock.isHeld(usersLockURL(name), kind: .any) }

    func info(_ name: String) -> PrivateNetworkInfo? {
        guard let data = try? Data(contentsOf: infoURL(name)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PrivateNetworkInfo.self, from: data)
    }

    /// Written with the serialization already in place: a client that sees the info
    /// can read `network.bin` right away.
    func write(info: PrivateNetworkInfo, serialization: Data) throws {
        try serialization.write(to: serializationURL(info.name), options: .atomic)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: infoURL(info.name), options: .atomic)
    }

    /// Remove what an owner wrote. The lock files stay: deleting them would race
    /// with another process taking them.
    func removeNetworkFiles(_ name: String) {
        try? FileManager.default.removeItem(at: infoURL(name))
        try? FileManager.default.removeItem(at: serializationURL(name))
    }

    /// Names of all networks that have a state directory, up or not.
    func names() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return entries.filter(NetworkStore.isValidName).sorted()
    }
}

// MARK: - vmnet

/// Thin wrappers around the vmnet network API of macOS 26.
@available(macOS 26.0, *)
enum VmnetNetwork {
    /// Key of the one data value in the XPC dictionary vmnet serializes a network to.
    private static let serializationKey = "networkSerialization"

    /// Create a host-mode network: guests and the Mac, no route to the internet.
    /// It lives until the returned reference is released or the process exits.
    /// `host` is the Mac's address on it.
    static func create(settings: PrivateNetworkSettings) throws -> (network: vmnet_network_ref, host: String) {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let config = vmnet_network_configuration_create(.VMNET_HOST_MODE, &status) else {
            throw PrivateNetworkError("could not create a vmnet network configuration: \(describe(status))")
        }
        defer { release(config) }

        if settings.dhcp != true {
            vmnet_network_configuration_disable_dhcp(config)
        }
        // No surprise IPv6 addresses on the guests' private NICs.
        vmnet_network_configuration_disable_router_advertisement(config)
        if let subnet = settings.subnet {
            // vmnet gives the Mac exactly the address passed here (tested on macOS 26.7:
            // the network address itself makes the bridge 172.16.22.0), so pass the one
            // the Mac should have.
            var address = in_addr(s_addr: subnet.lastHost.bigEndian)
            var mask = in_addr(s_addr: subnet.mask.bigEndian)
            status = vmnet_network_configuration_set_ipv4_subnet(config, &address, &mask)
            guard status == .VMNET_SUCCESS else {
                throw PrivateNetworkError("vmnet rejected subnet \(subnet): \(describe(status))")
            }
        }

        guard let network = vmnet_network_create(config, &status) else {
            // Observed on macOS 26: 1001 for a subnet that another network has, and 1002
            // ("out of memory") from a binary without the virtualization entitlement.
            var hint = ""
            if status == .VMNET_MEM_FAILURE {
                hint = "; is this binary signed with the com.apple.security.virtualization entitlement?"
            } else if let subnet = settings.subnet {
                hint = "; is subnet \(subnet) in use by another network?"
            }
            throw PrivateNetworkError("could not create the vmnet network: \(describe(status))\(hint)")
        }
        // Without a subnet vmnet picks one and puts the Mac at its first address.
        let host = settings.subnet?.lastHost ?? subnet(of: network).firstHost
        return (network, IPv4Subnet.dotted(host))
    }

    static func subnet(of network: vmnet_network_ref) -> IPv4Subnet {
        var address = in_addr()
        var mask = in_addr()
        vmnet_network_get_ipv4_subnet(network, &address, &mask)
        return IPv4Subnet(address: UInt32(bigEndian: address.s_addr), mask: UInt32(bigEndian: mask.s_addr))
    }

    /// The bytes another process needs to attach to `network`.
    /// vmnet gives an XPC dictionary with a single data value; only that value is kept,
    /// so it can go through a file.
    static func serialize(_ network: vmnet_network_ref) throws -> Data {
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let object = vmnet_network_copy_serialization(network, &status) else {
            throw PrivateNetworkError("could not serialize the vmnet network: \(describe(status))")
        }
        var length = 0
        guard xpc_get_type(object) == XPC_TYPE_DICTIONARY, xpc_dictionary_get_count(object) == 1,
              let bytes = xpc_dictionary_get_data(object, serializationKey, &length), length > 0 else {
            throw PrivateNetworkError("unexpected vmnet serialization format: "
                                      + String(cString: xpc_copy_description(object)))
        }
        return Data(bytes: bytes, count: length)
    }

    /// Rebuild a network from `serialize`'s bytes. Succeeds even when the network's
    /// creator is gone, so it is not a liveness check.
    static func deserialize(_ data: Data) throws -> vmnet_network_ref {
        let object = xpc_dictionary_create(nil, nil, 0)
        data.withUnsafeBytes { xpc_dictionary_set_data(object, serializationKey, $0.baseAddress!, $0.count) }
        var status = vmnet_return_t.VMNET_SUCCESS
        guard let network = vmnet_network_create_with_serialization(object, &status) else {
            throw PrivateNetworkError("could not attach to the vmnet network: \(describe(status))")
        }
        return network
    }

    /// vmnet's objects are Core Foundation objects imported as opaque pointers.
    static func release(_ object: OpaquePointer) {
        Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(object)).release()
    }

    static func describe(_ status: vmnet_return_t) -> String {
        let name: String
        switch status {
        case .VMNET_SUCCESS: name = "success"
        case .VMNET_FAILURE: name = "general failure"
        case .VMNET_MEM_FAILURE: name = "out of memory"
        case .VMNET_INVALID_ARGUMENT: name = "invalid argument"
        case .VMNET_SETUP_INCOMPLETE: name = "setup incomplete"
        case .VMNET_INVALID_ACCESS: name = "permission denied"
        case .VMNET_PACKET_TOO_BIG: name = "packet too big"
        case .VMNET_BUFFER_EXHAUSTED: name = "buffer exhausted"
        case .VMNET_TOO_MANY_PACKETS: name = "too many packets"
        case .VMNET_SHARING_SERVICE_BUSY: name = "sharing service busy"
        case .VMNET_NOT_AUTHORIZED: name = "not authorized"
        @unknown default: name = "unknown error"
        }
        return "\(name) (vmnet status \(status.rawValue))"
    }
}

// MARK: - Client

/// Attaches this process to private networks, starting their owner processes on demand.
///
/// Keep the client alive for as long as VMs use its networks: it holds the `users.lock`
/// of each one, which is what keeps the owner (and so the network) running.
@available(macOS 26.0, *)
final class PrivateNetworkClient {
    /// How long to wait for an owner to bring a network up.
    static let attachTimeout: TimeInterval = 10

    private struct Attachment {
        let usersLock: FileLock
        let network: vmnet_network_ref
        let info: PrivateNetworkInfo
        /// This client's record in the network's `members` directory, if it could be written.
        var member: (lock: FileLock, url: URL)?
    }

    private let store: NetworkStore
    private let helper: URL
    private let user: String
    private let warn: (String) -> Void
    private var attachments: [String: Attachment] = [:]

    /// - Parameters:
    ///   - helper: the `swiftvm` executable, used to start owners.
    ///   - user: what this client attaches, shown by `swiftvm network members`:
    ///     the path of the VM's bundle, or a description.
    ///   - warn: receives non-fatal messages (e.g. settings that differ from a running network).
    init(helper: URL, user: String, store: NetworkStore = NetworkStore(), warn: @escaping (String) -> Void) {
        self.helper = helper
        self.user = user
        self.store = store
        self.warn = warn
    }

    deinit {
        for attachment in attachments.values {
            VmnetNetwork.release(attachment.network)
            forget(attachment.member)
        }
    }

    /// What the owner reported about an attached network.
    func info(for name: String) -> PrivateNetworkInfo? { attachments[name]?.info }

    /// The network `name`, for `VZVmnetNetworkDeviceAttachment(network:)`.
    /// Starts its owner with `settings` if it is down; if it is already up, its own
    /// settings win and a difference is reported through `warn`.
    func network(named name: String, settings: PrivateNetworkSettings = PrivateNetworkSettings()) throws -> vmnet_network_ref {
        if let attachment = attachments[name] {
            warnAboutDifferences(name: name, wanted: settings, actual: attachment.info)
            return attachment.network
        }
        try NetworkStore.validate(name: name)
        let isNew = !store.exists(name)

        // Taken first, so an owner that is about to exit for lack of users either sees
        // this one and stays, or is gone by the time the lock is granted.
        let usersLock = try takeUsersLock(name)
        var spawned = false
        do {
            return try bringUp(name: name, settings: settings, usersLock: usersLock, spawned: &spawned)
        } catch {
            usersLock.unlock()
            // Leave nothing behind for a network that never existed (a mistyped
            // subnet, say). Once an owner was started, its log is worth keeping.
            if isNew && !spawned { store.removeDirectoryIfUnused(name) }
            throw error
        }
    }

    /// The state directory can be removed between creating it and locking the file
    /// in it (`removeDirectoryIfUnused` in another process); then start over.
    private func takeUsersLock(_ name: String) throws -> FileLock {
        var attempt = 0
        while true {
            try store.createDirectory(name)
            do {
                return try FileLock.shared(store.usersLockURL(name))
            } catch let error as POSIXError where error.code == .ENOENT && attempt < 5 {
                attempt += 1
            }
        }
    }

    private func bringUp(name: String, settings: PrivateNetworkSettings, usersLock: FileLock,
                         spawned: inout Bool) throws -> vmnet_network_ref {
        let deadline = Date().addingTimeInterval(PrivateNetworkClient.attachTimeout)
        var lastSpawn = Date.distantPast
        while true {
            if !store.isUp(name) {
                // Racing clients both spawn; the loser's owner finds the lock taken and exits.
                if Date().timeIntervalSince(lastSpawn) >= 1 {
                    // The owner checks this too, but its message would only reach its log.
                    try settings.subnet?.checkFreeForPrivateNetwork(store: store)
                    try spawnOwner(name: name, settings: settings)
                    spawned = true
                    lastSpawn = Date()
                }
            } else if var attachment = try attach(name: name, usersLock: usersLock) {
                warnAboutDifferences(name: name, wanted: settings, actual: attachment.info)
                // Only for `swiftvm network members`: never a reason not to attach.
                attachment.member = try? store.addMember(name, user: user)
                attachments[name] = attachment
                return attachment.network
            }
            guard Date() < deadline else {
                throw PrivateNetworkError("network \"\(name)\" did not come up within "
                                          + "\(Int(PrivateNetworkClient.attachTimeout)) s; see \(store.ownerLogURL(name).path)")
            }
            usleep(50_000)
        }
    }

    /// Detach from `name`. The owner tears the network down when no user is left.
    func release(_ name: String) {
        guard let attachment = attachments.removeValue(forKey: name) else { return }
        VmnetNetwork.release(attachment.network)
        forget(attachment.member)
        attachment.usersLock.unlock()
    }

    private func forget(_ member: (lock: FileLock, url: URL)?) {
        guard let member else { return }
        try? FileManager.default.removeItem(at: member.url)
        member.lock.unlock()
    }

    /// One attempt to read the files of a running owner; `nil` if they are not ready.
    private func attach(name: String, usersLock: FileLock) throws -> Attachment? {
        // The info must come from the owner that holds the lock now: a `network.bin`
        // left by a killed owner deserializes "successfully" into a dead network.
        // A new owner deletes old files before it creates its network; until then
        // the old info names a dead pid.
        guard let info = store.info(name), info.name == name,
              kill(info.pid, 0) == 0 || errno == EPERM,
              let data = try? Data(contentsOf: store.serializationURL(name)),
              store.isUp(name), store.info(name) == info else { return nil }
        return Attachment(usersLock: usersLock, network: try VmnetNetwork.deserialize(data), info: info, member: nil)
    }

    private func spawnOwner(name: String, settings: PrivateNetworkSettings) throws {
        var arguments = ["network", "serve", name]
        if let subnet = settings.subnet { arguments += ["--subnet", subnet.description] }
        if settings.dhcp == true { arguments.append("--dhcp") }
        do {
            let pid = try DetachedProcess.spawn(executable: helper.path, arguments: arguments,
                                                logPath: store.ownerLogURL(name).path)
            DetachedProcess.reapWhenExited(pid)
        } catch {
            throw PrivateNetworkError("could not start the owner of network \"\(name)\" "
                                      + "(\(helper.path)): \(error.localizedDescription)")
        }
    }

    private func warnAboutDifferences(name: String, wanted: PrivateNetworkSettings, actual: PrivateNetworkInfo) {
        if let subnet = wanted.subnet, subnet.description != actual.subnet {
            warn("network \"\(name)\" is already up with subnet \(actual.subnet); ignoring subnet \(subnet)")
        }
        if let dhcp = wanted.dhcp, dhcp != actual.dhcp {
            warn("network \"\(name)\" is already up with DHCP \(actual.dhcp ? "on" : "off"); "
                 + "ignoring DHCP \(dhcp ? "on" : "off")")
        }
    }
}
