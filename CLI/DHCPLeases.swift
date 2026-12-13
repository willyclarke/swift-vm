import Foundation

/// One entry of macOS `bootpd`'s lease database, `/var/db/dhcpd_leases`.
struct DHCPLease {
    var ipAddress: String
    /// Hardware address octets, or nil when the client identified itself by something
    /// other than an Ethernet MAC (e.g. a DUID, written with an `ff,` type prefix).
    var macOctets: [UInt8]?
    /// For an RFC 4361 client identifier (`ff,<IAID>:<DUID>`), the 4-byte IAID.
    var iaid: [UInt8]?
    /// The `lease` field; larger means more recent.
    var lease: UInt64
}

enum DHCPLeases {
    static let defaultPath = "/var/db/dhcpd_leases"

    /// Parse the lease file. Entries look like:
    ///
    ///     {
    ///         name=void
    ///         ip_address=192.168.64.7
    ///         hw_address=1,2:50:0:a:1b:c
    ///         lease=0x6a3f1c2e
    ///     }
    static func parse(_ text: String) -> [DHCPLease] {
        var leases: [DHCPLease] = []
        var fields: [String: String]?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" {
                fields = [:]
            } else if line == "}" {
                if let f = fields, let ip = f["ip_address"] {
                    leases.append(DHCPLease(
                        ipAddress: ip,
                        macOctets: f["hw_address"].flatMap(ethernetOctets),
                        iaid: f["hw_address"].flatMap(clientIDIAID),
                        lease: f["lease"].flatMap(parseHex) ?? 0))
                }
                fields = nil
            } else if let eq = line.firstIndex(of: "=") {
                fields?[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        return leases
    }

    /// The IP of the most recent lease for `mac`, if any.
    ///
    /// Matches exact Ethernet entries (guest DHCP client configured with `clientid`) and
    /// DUID-style entries whose IAID equals the MAC's last four octets (how dhcpcd derives its
    /// default IAID, for guests configured with `duid`). The newest lease wins either way: one
    /// guest can hold both kinds, e.g. a live ISO using `clientid` and the installed system `duid`.
    static func ipAddress(for mac: [UInt8], in leases: [DHCPLease]) -> String? {
        let iaid = Array(mac.suffix(4))
        return leases
            .filter { $0.macOctets == mac || $0.iaid == iaid }
            .max { $0.lease < $1.lease }?
            .ipAddress
    }

    static func ipAddress(for mac: [UInt8], path: String = defaultPath) throws -> String? {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return ipAddress(for: mac, in: parse(text))
    }

    /// Parse a colon-separated MAC (`2:50:0:a:1b:c` or `02:50:00:0a:1b:0c`) into octets.
    /// Octets are compared as integers because `bootpd` drops leading zeros.
    static func macOctets(_ string: String) -> [UInt8]? {
        let parts = string.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 6 else { return nil }
        var octets: [UInt8] = []
        for part in parts {
            guard (1...2).contains(part.count), let value = UInt8(part, radix: 16) else { return nil }
            octets.append(value)
        }
        return octets
    }

    /// `hw_address` is `<type>,<address>`; type 1 is Ethernet. Other types never match a MAC.
    private static func ethernetOctets(_ hwAddress: String) -> [UInt8]? {
        guard let comma = hwAddress.firstIndex(of: ","),
              hwAddress[..<comma] == "1" else { return nil }
        return macOctets(String(hwAddress[hwAddress.index(after: comma)...]))
    }

    /// `ff,<4-byte IAID>:<DUID...>` → the IAID octets.
    private static func clientIDIAID(_ hwAddress: String) -> [UInt8]? {
        guard let comma = hwAddress.firstIndex(of: ","),
              hwAddress[..<comma] == "ff" else { return nil }
        let parts = hwAddress[hwAddress.index(after: comma)...].split(separator: ":")
        guard parts.count > 4 else { return nil }
        var octets: [UInt8] = []
        for part in parts.prefix(4) {
            guard (1...2).contains(part.count), let value = UInt8(part, radix: 16) else { return nil }
            octets.append(value)
        }
        return octets
    }

    private static func parseHex(_ s: String) -> UInt64? {
        let digits = s.hasPrefix("0x") || s.hasPrefix("0X") ? String(s.dropFirst(2)) : s
        return UInt64(digits, radix: 16)
    }
}

/// `swiftvm ip <bundle> [--wait S]`
enum IPCommand {
    static func main(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["wait"])
        let bundle = try parsed.bundle()
        let wait = try parsed.seconds("wait", default: 0)
        try bundle.requireCreated()

        var found: String?
        var lastError: Error?
        _ = waitUntil(timeout: wait, interval: 1) {
            do {
                found = try lookup(bundle)
                lastError = nil
            } catch {
                lastError = error
            }
            return found != nil
        }
        if let found {
            print(found)
            return
        }
        if let error = lastError as? CLIError { throw error }
        if let error = lastError {
            throw CLIError.failure("cannot read \(DHCPLeases.defaultPath): \(error.localizedDescription)")
        }
        if parsed.values["wait"] != nil {
            throw CLIError.notReady(
                "no DHCP lease for the VM after \(Int(wait)) s. If the guest has no network, check for a "
                + "VPN on the Mac first: a connected VPN can block the NAT bridge (bridge100, "
                + "192.168.64.0/24), so the guest's DHCP request never reaches bootpd. Disconnect it or "
                + "allow LAN traffic, then restart the guest's DHCP client.")
        }
        throw CLIError.notReady("no DHCP lease for the VM yet")
    }

    /// The VM's IP, or nil if it has no lease yet. A missing lease file means no VM has
    /// had a lease on this Mac yet, which is also "not ready".
    private static func lookup(_ bundle: VMBundle) throws -> String? {
        guard let macString = readTrimmed(bundle.macAddressURL) else {
            throw CLIError.notReady("no \(bundle.macAddressURL.lastPathComponent) yet; the VM has not booted")
        }
        guard let mac = DHCPLeases.macOctets(macString) else {
            throw CLIError.failure("invalid MAC address \"\(macString)\" in \(bundle.macAddressURL.path)")
        }
        guard FileManager.default.fileExists(atPath: DHCPLeases.defaultPath) else { return nil }
        return try DHCPLeases.ipAddress(for: mac)
    }
}
