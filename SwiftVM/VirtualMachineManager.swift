import Virtualization
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VirtualMachineManager: NSObject, ObservableObject, VZVirtualMachineDelegate {
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var hasError = false
    @Published var errorMessage: String?
    @Published var bundle: VMBundle {
        didSet {
            Self.saveBookmark(for: bundle.url)
            vmConfig = bundle.loadConfig()
        }
    }
    @Published var vmConfig: VMConfig {
        didSet {
            guard bundle.exists else { return }
            try? bundle.saveConfig(vmConfig)
        }
    }

    private var virtualMachine: VZVirtualMachine?
    private var windowController: VMWindowController?
    /// The bundle's run lock, held while this window runs the VM. Shared with the `swiftvm`
    /// CLI and other windows, so two processes never open the same Disk.img.
    private var runLock: BundleRunLock?
    /// The `PrivateNetworkClient` of the running VM's private networks (macOS 26 and
    /// later). It counts as a user of each network until it is released.
    private var networkClient: AnyObject?
    /// Catches stops that skip the delegate, e.g. `vm.stop()` when the window is closed.
    private var stateObservation: NSKeyValueObservation?

    // "bundleURL" key kept for migration from older builds only.
    private static let bundleBookmarkKey = "bundleBookmark"
    private static let bundleURLKey = "bundleURL"

    override init() {
        let b: VMBundle
        if let data = UserDefaults.standard.data(forKey: Self.bundleBookmarkKey),
           let url = Self.resolveBookmark(data) {
            b = VMBundle(url: url)
        } else if let path = UserDefaults.standard.string(forKey: Self.bundleURLKey) {
            b = VMBundle(url: URL(fileURLWithPath: path))
        } else {
            b = VMBundle()
        }
        bundle = b
        vmConfig = b.loadConfig()
        super.init()
        // Migrate path → bookmark, or refresh on first launch.
        if b.exists {
            Self.saveBookmark(for: b.url)
            UserDefaults.standard.removeObject(forKey: Self.bundleURLKey)
        }
    }

    // MARK: - Bookmark helpers

    private static func saveBookmark(for url: URL) {
        // Every bundle the app uses becomes known to `swiftvm list`.
        if FileManager.default.fileExists(atPath: VMBundle(url: url).diskImageURL.path) {
            BundleRegistry().record(url)
        }
        guard let data = try? url.bookmarkData(
            options: [], includingResourceValuesForKeys: nil, relativeTo: nil
        ) else { return }
        UserDefaults.standard.set(data, forKey: bundleBookmarkKey)
    }

    private static func resolveBookmark(_ data: Data) -> URL? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return nil }
        if isStale { saveBookmark(for: url) }
        return url
    }

    var bundleExists: Bool { bundle.exists }

    // MARK: - Public

    func start() {
        if bundle.exists {
            boot()
        } else {
            promptForISO()
        }
    }

    func deleteBundle() {
        guard !bundle.isRunLocked else {
            showError(BundleInUseError(bundle: bundle))
            return
        }
        try? bundle.delete()
    }

    func selectBundle() {
        let panel = NSOpenPanel()
        panel.title = "Select VM Bundle"
        panel.message = "Choose an existing .bundle directory."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = bundle.url.deletingLastPathComponent()
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.bundle = VMBundle(url: url)
        }
    }

    func moveBundle() {
        guard !bundle.isRunLocked else {
            showError(BundleInUseError(bundle: bundle))
            return
        }
        let panel = NSSavePanel()
        panel.title = "Move VM Bundle"
        panel.message = "Choose a new name and location for \"\(bundle.displayName)\"."
        panel.nameFieldStringValue = bundle.url.lastPathComponent
        panel.directoryURL = bundle.url.deletingLastPathComponent()
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard let self, response == .OK, var url = panel.url else { return }
            if url.pathExtension.lowercased() != "bundle" {
                url = url.appendingPathExtension("bundle")
            }
            do {
                try FileManager.default.moveItem(at: self.bundle.url, to: url)
                self.bundle = VMBundle(url: url)
            } catch {
                self.showError(error)
            }
        }
    }

    func cloneBundle() {
        guard bundle.exists else { return }
        let source = bundle
        let panel = NSSavePanel()
        panel.title = "Clone Virtual Machine"
        panel.message = "Create a copy of \"\(source.displayName)\" with a fresh identity (new machine ID and MAC address)."
        panel.nameFieldStringValue = "\(source.displayName) Clone.bundle"
        panel.directoryURL = source.url.deletingLastPathComponent()
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard let self, response == .OK, var url = panel.url else { return }
            if url.pathExtension.lowercased() != "bundle" {
                url = url.appendingPathExtension("bundle")
            }
            do {
                let dest = VMBundle(url: url)
                try dest.clone(from: source)
                self.bundle = dest
            } catch {
                self.showError(error)
            }
        }
    }

    func addSharedFolder() {
        openFolderPicker(title: "Select Shared Folder") { [weak self] url in
            guard let self else { return }
            let existing = self.vmConfig.sharedFolders.map(\.mountTag)
            self.vmConfig.sharedFolders.append(SharedFolder(url: url, existingTags: existing))
        }
    }

    func changeSharedFolder(id: UUID) {
        let current = vmConfig.sharedFolders.first(where: { $0.id == id })
        openFolderPicker(
            title: "Change Shared Folder",
            startingAt: current.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() }
        ) { [weak self] url in
            guard let self, let i = self.vmConfig.sharedFolders.firstIndex(where: { $0.id == id })
            else { return }
            self.vmConfig.sharedFolders[i].path = url.path
        }
    }

    func removeSharedFolder(id: UUID) {
        vmConfig.sharedFolders.removeAll { $0.id == id }
    }

    func toggleSharedFolderReadOnly(id: UUID) {
        guard let i = vmConfig.sharedFolders.firstIndex(where: { $0.id == id }) else { return }
        vmConfig.sharedFolders[i].readOnly.toggle()
    }

    /// Add a NIC on a private network, with a random MAC and the first unused name
    /// of `net1`, `net2`, ...
    func addPrivateNetwork() {
        let used = Set(vmConfig.networks.map(\.name))
        let name = (1...).lazy.map { "net\($0)" }.first { !used.contains($0) }!
        vmConfig.networks.append(PrivateNetworkAttachment(name: name))
    }

    func removePrivateNetwork(at index: Int) {
        guard vmConfig.networks.indices.contains(index) else { return }
        vmConfig.networks.remove(at: index)
    }

    private func openFolderPicker(title: String, startingAt dir: URL? = nil,
                                  completion: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = dir
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
    }

    func newVM() {
        let panel = NSSavePanel()
        panel.title = "New Virtual Machine"
        panel.message = "Choose a name and location. You can adjust CPU, RAM and disk size before installing."
        panel.nameFieldStringValue = "Linux VM.bundle"
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard let self, response == .OK, var url = panel.url else { return }
            if url.pathExtension.lowercased() != "bundle" {
                url = url.appendingPathExtension("bundle")
            }
            self.bundle = VMBundle(url: url)
        }
    }

    // MARK: - Private

    private func promptForISO() {
        let panel = NSOpenPanel()
        panel.title = "Select Linux ISO Image"
        panel.message = "Choose a Linux ISO for your Mac's architecture (\(hostArch))."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.install(isoURL: url)
        }
    }

    private func install(isoURL: URL) {
        isStarting = true
        do {
            try bundle.create(config: vmConfig)
            Self.saveBookmark(for: bundle.url)
            try takeRunLock()
            try bundle.saveConfig(vmConfig)
            let config = try VMConfigurationBuilder.build(bundle: bundle, installISO: isoURL, vmConfig: vmConfig,
                                                          privateNetwork: try privateNetworkProvider())
            launch(configuration: config)
        } catch {
            isStarting = false
            runLock = nil
            networkClient = nil
            try? bundle.delete()
            showError(error)
        }
    }

    private func boot() {
        isStarting = true
        do {
            try takeRunLock()
            let config = try VMConfigurationBuilder.build(bundle: bundle, installISO: nil, vmConfig: vmConfig,
                                                          privateNetwork: try privateNetworkProvider())
            launch(configuration: config)
        } catch {
            isStarting = false
            runLock = nil
            networkClient = nil
            showError(error)
        }
    }

    /// How the configuration builder reaches the VM's private networks. On macOS 26 and
    /// later they are vmnet networks shared with `swiftvm` VMs, kept alive by owner
    /// processes that the embedded `swiftvm` helper runs. Returns `nil` on older systems
    /// (the builder then uses the in-process hub) or when the VM has no private network.
    private func privateNetworkProvider() throws -> ((PrivateNetworkAttachment) throws -> VZNetworkDeviceAttachment)? {
        guard #available(macOS 26.0, *), !vmConfig.networks.isEmpty else { return nil }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/swiftvm")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw MissingHelperError(path: helper.path)
        }
        let client = PrivateNetworkClient(helper: helper, user: bundle.url.path) { print("Private network: \($0)") }
        networkClient = client
        return { attachment in
            VZVmnetNetworkDeviceAttachment(network: try client.network(named: attachment.name,
                                                                       settings: attachment.settings))
        }
    }

    /// Take the bundle's run lock, or throw if the CLI or another window is running it.
    private func takeRunLock() throws {
        guard let lock = try bundle.acquireRunLock() else {
            throw BundleInUseError(bundle: bundle)
        }
        runLock = lock
    }

    private func launch(configuration: VZVirtualMachineConfiguration) {
        let vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        virtualMachine = vm
        stateObservation = vm.observe(\.state) { [weak self] vm, _ in
            guard vm.state == .stopped || vm.state == .error else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.virtualMachineDidEnd(vm) }
            }
        }

        let wc = VMWindowController(virtualMachine: vm, displayName: bundle.displayName)
        windowController = wc
        wc.show()

        vm.start { [weak self] result in
            guard let self else { return }
            self.isStarting = false
            if case .failure(let error) = result {
                self.virtualMachineDidEnd(vm)
                self.showError(error)
            } else {
                self.isRunning = true
            }
        }
    }

    /// Reset after the VM stops, by whatever path, and release the bundle's run lock.
    /// Ignores calls for a VM this manager has already moved on from.
    private func virtualMachineDidEnd(_ vm: VZVirtualMachine) {
        guard virtualMachine === vm else { return }
        windowController?.window?.close()
        stateObservation = nil
        virtualMachine = nil
        windowController = nil
        runLock = nil
        networkClient = nil
        isRunning = false
    }

    private func showError(_ error: Error) {
        errorMessage = error.localizedDescription
        hasError = true
    }

    private var hostArch: String {
        #if arch(arm64)
        return "ARM64 — download aarch64 ISO"
        #else
        return "x86_64 — download amd64 ISO"
        #endif
    }

    // MARK: - VZVirtualMachineDelegate
    // Apple guarantees these callbacks arrive on the main queue.

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated {
            self.virtualMachineDidEnd(virtualMachine)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated {
            self.virtualMachineDidEnd(virtualMachine)
            self.showError(error)
        }
    }

    nonisolated func virtualMachine(
        _ virtualMachine: VZVirtualMachine,
        networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: Error
    ) {
        print("Network attachment disconnected: \(error.localizedDescription)")
    }
}

/// The app bundle lacks the `swiftvm` helper that starts private networks.
struct MissingHelperError: LocalizedError {
    let path: String

    var errorDescription: String? {
        "This VM has private networks, but this copy of SwiftVM has no swiftvm helper at \(path). "
            + "Rebuild the app, or remove the private networks in Hardware Config."
    }
}

/// Another process (the `swiftvm` CLI or another SwiftVM window) holds the bundle's run lock.
struct BundleInUseError: LocalizedError {
    let bundle: VMBundle

    var errorDescription: String? {
        "\u{201C}\(bundle.displayName)\u{201D} is already running, in another SwiftVM window "
            + "or under the swiftvm command-line tool. Stop it there first "
            + "(for example: swiftvm stop \"\(bundle.url.path)\")."
    }
}
