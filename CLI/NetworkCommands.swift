import Foundation
import vmnet

/// `swiftvm network ...`: private networks shared by VMs in different processes.
/// See docs/networks-spec.md.
enum NetworkCommands {
    /// How often the owner checks whether anyone still uses its network.
    private static let pollInterval: TimeInterval = 2
    /// How long a network stays up without users, so a restart (`vagrant reload`)
    /// does not tear it down.
    private static let idleGrace: TimeInterval = 10

    static func main(_ args: [String]) throws {
        var args = args
        guard !args.isEmpty else { throw CLIError.usage("missing network subcommand") }
        let subcommand = args.removeFirst()
        switch subcommand {
        case "serve": try serve(args)
        case "attach": try attach(args)
        case "list": try list(args)
        case "status": try status(args)
        case "members": try members(args)
        case "stop": try stop(args)
        default: throw CLIError.usage("unknown network subcommand \"\(subcommand)\"")
        }
    }

    // MARK: serve (the owner process)

    private static func serve(_ args: [String]) throws -> Never {
        let parsed = try parseArgs(args, valueOptions: ["subnet"], flagOptions: ["dhcp"])
        let name = try networkName(parsed)
        let settings = try networkSettings(parsed)
        guard #available(macOS 26.0, *) else { throw needsMacOS26 }

        let store = NetworkStore()
        let isNew = !store.exists(name)
        try store.createDirectory(name)
        guard let ownerLock = try FileLock.tryExclusive(store.ownerLockURL(name)) else {
            throw CLIError.wrongState("network \"\(name)\" is already served by another process")
        }
        // Leftovers of an owner that was killed: clients must never attach to them.
        store.removeNetworkFiles(name)

        let network: vmnet_network_ref, host: String, info: PrivateNetworkInfo, subnet: IPv4Subnet
        do {
            try settings.subnet?.checkFreeForPrivateNetwork(store: store)
            (network, host) = try VmnetNetwork.create(settings: settings)
            subnet = VmnetNetwork.subnet(of: network)
            info = PrivateNetworkInfo(name: name, subnet: subnet.description, host: host,
                                      dhcp: settings.dhcp == true, pid: getpid(), created: Date())
            try store.write(info: info, serialization: VmnetNetwork.serialize(network))
        } catch {
            // Started by hand for a network that never existed: leave nothing behind.
            // (A client that starts the owner makes the directory first, for the log.)
            if isNew { store.removeDirectoryIfUnused(name, ownerLock: ownerLock) }
            throw error
        }
        logEvent("network \"\(name)\" up: subnet \(subnet), Mac at \(host), "
                 + "DHCP \(info.dhcp ? "on" : "off") (pid \(getpid()))")

        // The network lives as long as this process (`network` is never released).
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                logEvent("network \"\(name)\" stopped by signal \(sig)")
                store.removeNetworkFiles(name)
                exit(ExitCode.success.rawValue)
            }
            source.resume()
            signalSources.append(source)
        }

        var idleSince: TimeInterval?
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler {
            // Users hold shared locks, so an exclusive lock is granted only when none is left.
            guard let usersLock = try? FileLock.tryExclusive(store.usersLockURL(name), attempts: 1) else {
                idleSince = nil
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard let since = idleSince, now - since >= idleGrace else {
                idleSince = idleSince ?? now
                usersLock.unlock()
                return
            }
            // Exit with the users lock still held: a client arriving now waits for it,
            // and by then finds no owner and starts a new one.
            logEvent("network \"\(name)\" unused for \(Int(idleGrace)) s; shutting down")
            store.removeNetworkFiles(name)
            ownerLock.unlock()
            exit(ExitCode.success.rawValue)
        }
        timer.resume()

        withExtendedLifetime((signalSources, timer, ownerLock)) {
            dispatchMain()
        }
    }

    // MARK: attach (diagnostic client)

    /// Attach as a client without a VM, to test or debug a network: starts the owner
    /// if needed, prints the subnet, and counts as a user until it exits.
    private static func attach(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["subnet", "hold"], flagOptions: ["dhcp"])
        let name = try networkName(parsed)
        let settings = try networkSettings(parsed)
        let hold = parsed.values["hold"] == nil ? nil : try parsed.seconds("hold", default: 0)
        guard #available(macOS 26.0, *) else { throw needsMacOS26 }
        guard let executable = Bundle.main.executablePath else {
            throw CLIError.failure("cannot determine the path of the swiftvm executable")
        }

        let client = PrivateNetworkClient(helper: URL(fileURLWithPath: executable),
                                          user: "swiftvm network attach") { logError("warning: \($0)") }
        let network = try client.network(named: name, settings: settings)
        print(VmnetNetwork.subnet(of: network))
        fflush(stdout)

        if let hold {
            Thread.sleep(forTimeInterval: hold)
        } else {
            // Until a signal ends the process.
            while true { pause() }
        }
        client.release(name)
    }

    // MARK: list, status, stop

    private static func list(_ args: [String]) throws {
        guard try parseArgs(args).positionals.isEmpty else { throw CLIError.usage("network list takes no arguments") }
        let store = NetworkStore()
        for name in store.names() where store.isUp(name) {
            guard let info = store.info(name) else { continue }   // still starting
            print([name, info.subnet, store.isUsed(name) ? "used" : "idle", String(info.pid)]
                .joined(separator: "\t"))
        }
    }

    private static func status(_ args: [String]) throws {
        let name = try networkName(try parseArgs(args))
        print(NetworkStore().isUp(name) ? "up" : "down")
    }

    /// Who is on the network: one line per attached process, pid and bundle path.
    private static func members(_ args: [String]) throws {
        let name = try networkName(try parseArgs(args))
        for member in NetworkStore().members(name) {
            print("\(member.pid)\t\(member.user)")
        }
    }

    private static func stop(_ args: [String]) throws {
        let name = try networkName(try parseArgs(args))
        let store = NetworkStore()
        guard store.isUp(name) else {
            logError("network \"\(name)\" is already down")
            return
        }
        // The owner writes its pid once the network is created; allow for that gap.
        var pid: pid_t?
        _ = waitUntil(timeout: 5) {
            pid = store.info(name)?.pid
            return pid != nil || !store.isUp(name)
        }
        guard store.isUp(name) else { return }
        guard let pid, pid > 0 else {
            throw CLIError.failure("network \"\(name)\" is up but has no readable \(store.infoURL(name).lastPathComponent)")
        }
        let down = { !store.isUp(name) }

        if store.isUsed(name) {
            logError("warning: network \"\(name)\" is in use; VMs on it lose the link")
        }
        kill(pid, SIGTERM)
        if waitUntil(timeout: 5, down) { return }
        logError("owner process \(pid) did not exit; killing it")
        kill(pid, SIGKILL)
        if waitUntil(timeout: 5, down) { return }
        throw CLIError.failure("owner process \(pid) of network \"\(name)\" is still running")
    }

    // MARK: helpers

    private static var needsMacOS26: CLIError {
        CLIError.failure("private networks need macOS 26 or later")
    }

    /// Exactly one positional argument: a valid network name.
    private static func networkName(_ parsed: ParsedArgs) throws -> String {
        guard parsed.positionals.count == 1 else {
            throw CLIError.usage(parsed.positionals.isEmpty ? "missing network <name>"
                                 : "expected one network <name>, got \(parsed.positionals.count) arguments")
        }
        let name = parsed.positionals[0]
        guard NetworkStore.isValidName(name) else {
            throw CLIError.usage("invalid network name \"\(name)\": use lowercase letters, digits and \"-\", "
                                 + "at most \(NetworkStore.maxNameLength) characters")
        }
        return name
    }

    private static func networkSettings(_ parsed: ParsedArgs) throws -> PrivateNetworkSettings {
        var settings = PrivateNetworkSettings()
        if let cidr = parsed.values["subnet"] {
            do {
                settings.subnet = try IPv4Subnet(cidr: cidr)
            } catch {
                throw CLIError.usage(error.localizedDescription)
            }
        }
        if parsed.flags.contains("dhcp") { settings.dhcp = true }
        return settings
    }
}
