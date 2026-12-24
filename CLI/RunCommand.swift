import Foundation
import Virtualization
import vmnet

/// `swiftvm run <bundle>`: run the VM in the foreground until the guest stops.
/// `swiftvm start` launches this command in the background.
enum RunCommand {
    static func main(_ args: [String]) throws -> Never {
        let bundle = try parseArgs(args).bundle()
        try bundle.requireCreated()

        guard let lock = try bundle.acquireRunLock() else {
            throw CLIError.wrongState("\(bundle.url.path) is already running")
        }
        let runner = VMRunner(bundle: bundle, lock: lock)
        do {
            try runner.start()
        } catch {
            runner.removeRuntimeFiles()
            throw CLIError.failure("could not start VM: \(error.localizedDescription)")
        }
        dispatchMain()
    }
}

/// Owns one running VM. Everything happens on the main queue, as Virtualization requires.
final class VMRunner: NSObject, VZVirtualMachineDelegate {
    private let bundle: VMBundle
    /// Held for the life of the process; the kernel releases it on exit.
    private let lock: BundleRunLock
    private var vm: VZVirtualMachine?
    private var signalSources: [DispatchSourceSignal] = []
    private var shutdownRequested = false
    private var forceStopping = false
    /// The `PrivateNetworkClient` of the VM's private networks. Held for the life of the
    /// process: it keeps the networks' owners running.
    private var networkClient: AnyObject?

    init(bundle: VMBundle, lock: BundleRunLock) {
        self.bundle = bundle
        self.lock = lock
    }

    func start() throws {
        try "\(getpid())\n".write(to: bundle.pidURL, atomically: true, encoding: .utf8)
        try writeState("starting")

        let vmConfig = bundle.loadConfig()
        let config = try VMConfigurationBuilder.build(
            bundle: bundle, installISO: nil, vmConfig: vmConfig, headless: true,
            privateNetwork: try privateNetworkProvider(for: vmConfig))
        let vm = VZVirtualMachine(configuration: config)
        vm.delegate = self
        self.vm = vm
        installSignalHandlers()

        logEvent("starting \(bundle.url.path) (pid \(getpid()))")
        vm.start { [self] result in
            switch result {
            case .success:
                do {
                    try writeState("running")
                } catch {
                    logEvent("warning: could not write \(bundle.stateURL.lastPathComponent): \(error.localizedDescription)")
                }
                logEvent("VM running; serial console in \(bundle.consoleLogURL.path)")
            case .failure(let error):
                logEvent("failed to start: \(error.localizedDescription)")
                finish(.failure)
            }
        }
    }

    // MARK: Private networks

    /// How the configuration builder gets the VM's private networks, or `nil` if it has
    /// none or macOS is older than 26 (the builder then skips the NICs with a warning).
    private func privateNetworkProvider(
        for vmConfig: VMConfig
    ) throws -> ((PrivateNetworkAttachment) throws -> VZNetworkDeviceAttachment)? {
        guard #available(macOS 26.0, *), !vmConfig.networks.isEmpty else { return nil }
        guard let executable = Bundle.main.executablePath else {
            throw CLIError.failure("cannot determine the path of the swiftvm executable")
        }
        let client = PrivateNetworkClient(helper: URL(fileURLWithPath: executable),
                                          user: bundle.url.path) { logEvent("warning: \($0)") }
        networkClient = client
        return { attachment in
            let network = try client.network(named: attachment.name, settings: attachment.settings)
            logEvent("NIC \(attachment.mac) on private network \"\(attachment.name)\" "
                     + "(\(client.info(for: attachment.name)?.subnet ?? "unknown subnet"))")
            return VZVmnetNetworkDeviceAttachment(network: network)
        }
    }

    // MARK: Delegate

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        logEvent("guest stopped")
        finish(.success)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        logEvent("VM stopped with error: \(error.localizedDescription)")
        finish(.failure)
    }

    // MARK: Signals

    /// SIGTERM/SIGINT: first one asks the guest to shut down (ACPI power button),
    /// a second one powers off. SIGUSR1 powers off at once.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGUSR1] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.handle(signal: sig) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func handle(signal sig: Int32) {
        guard let vm else { finish(.failure) }
        if sig == SIGUSR1 || shutdownRequested {
            forceStop()
            return
        }
        shutdownRequested = true
        guard vm.canRequestStop else {
            forceStop()
            return
        }
        do {
            try vm.requestStop()
            logEvent("asked guest to shut down (send again, or SIGUSR1, to power off)")
        } catch {
            logEvent("shutdown request failed: \(error.localizedDescription); powering off")
            forceStop()
        }
    }

    private func forceStop() {
        guard let vm, !forceStopping else { return }
        forceStopping = true
        guard vm.canStop else {
            // Typically still starting; exiting the process tears the VM down.
            logEvent("VM cannot be stopped in its current state; exiting")
            finish(.failure)
        }
        logEvent("powering off")
        vm.stop { [self] error in
            if let error {
                logEvent("power off failed: \(error.localizedDescription)")
                finish(.failure)
            }
            logEvent("powered off")
            finish(.success)
        }
    }

    // MARK: Runtime files

    private func writeState(_ state: String) throws {
        try "\(state)\n".write(to: bundle.stateURL, atomically: true, encoding: .utf8)
    }

    func removeRuntimeFiles() {
        // The lock file stays: deleting it would race with a new `run` taking it.
        try? FileManager.default.removeItem(at: bundle.stateURL)
        try? FileManager.default.removeItem(at: bundle.pidURL)
    }

    private func finish(_ code: ExitCode) -> Never {
        removeRuntimeFiles()
        exit(code.rawValue)
    }
}
