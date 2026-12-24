import Foundation

// swiftvm: manage SwiftVM bundles without the GUI. See docs/vagrant-provider-spec.md.

enum CLIVersion {
    static let number = "0.3.0"
    static var string: String { "\(number) (\(BuildInfo.gitHash))" }
}

let usage = """
    Usage: swiftvm <command> [options]

    Commands:
      create <source-dir> <bundle>          Clone a box directory or bundle into a new bundle
                                            with a fresh machine identity
      configure <bundle> [--cpus N] [--memory-gb N] [--disk-sync automatic|fsync|none]
                [--disk-gb N] [--network NAME[,mac=MAC][,subnet=CIDR][,dhcp]]... [--no-network NAME]...
                [--no-networks]             Change settings; unspecified ones are kept.
                                            --disk-gb grows the disk of a stopped VM (never
                                            shrinks it); grow the file system in the guest
                                            --network adds a NIC on a private network (eth1,
                                            eth2, ... in the guest) or updates the one on NAME
      destroy <bundle>                      Delete a stopped bundle
      run <bundle>                        Run the VM in the foreground until the guest stops
      start <bundle> [--timeout S]          Start the VM in the background (default timeout 30 s)
      stop <bundle> [--timeout S] [--force] Shut the guest down, powering off after the
                                            timeout (default 60 s); --force powers off at once
      status <bundle>                       Print running, stopped or not_created
      list [directory...]                   List known VM bundles: path, then running or
                                            stopped (tab-separated). Known are bundles that
                                            the app or swiftvm has used, and those in the
                                            directories (default: ~ and ~/Swift-VMs)
      ip <bundle> [--wait S]                Print the VM's NAT IP address
      network serve <name> [--subnet CIDR] [--dhcp]
                                            Serve a private network until it is unused
                                            (started automatically when a VM attaches)
      network list                          List networks that are up: name, subnet,
                                            used or idle, owner pid (tab-separated)
      network status <name>                 Print up or down
      network members <name>                List who is on a network: pid, then the bundle
                                            path (tab-separated)
      network stop <name>                   Stop a network; VMs on it lose the link
      network attach <name> [--subnet CIDR] [--dhcp] [--hold S]
                                            Diagnostic: join a network without a VM
      version                               Print the version

    Exit codes: 0 success, 1 error, 2 usage error, 3 not ready yet (ip), 4 wrong state.
    """

func runMain() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    guard !args.isEmpty else { throw CLIError.usage("missing command") }
    let command = args.removeFirst()

    switch command {
    case "create": try BundleCommands.create(args)
    case "configure": try BundleCommands.configure(args)
    case "destroy": try BundleCommands.destroy(args)
    case "run": try RunCommand.main(args)
    case "start": try ControlCommands.start(args)
    case "stop": try ControlCommands.stop(args)
    case "status": try ControlCommands.status(args)
    case "list": try ListCommand.main(args)
    case "ip": try IPCommand.main(args)
    case "network": try NetworkCommands.main(args)
    case "version", "--version":
        guard args.isEmpty else { throw CLIError.usage("version takes no arguments") }
        print(CLIVersion.string)
    case "help", "-h", "--help":
        print(usage)
    default:
        throw CLIError.usage("unknown command \"\(command)\"")
    }
}

do {
    try runMain()
    exit(ExitCode.success.rawValue)
} catch let error as CLIError {
    logError(error.message)
    if error.code == .usage {
        FileHandle.standardError.write(Data("\n\(usage)\n".utf8))
    }
    exit(error.code.rawValue)
} catch {
    logError(error.localizedDescription)
    exit(ExitCode.failure.rawValue)
}
