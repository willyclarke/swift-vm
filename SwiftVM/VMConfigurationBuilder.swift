import Security
import Virtualization

enum VMConfigurationBuilder {

    /// Build a complete `VZVirtualMachineConfiguration`.
    /// Pass a non-nil `installISO` for a first-time install; pass `nil` to boot an existing image.
    ///
    /// `headless` is for the `swiftvm` CLI: it leaves out graphics, audio, keyboard, pointer and
    /// the SPICE console (no window to show them in, and host audio input would trigger a
    /// microphone prompt), and attaches a serial console to `<bundle>/console.log` instead.
    /// The bridged NIC is skipped when the process lacks `com.apple.vm.networking`.
    ///
    /// `privateNetwork` gives the attachment for a private network NIC, normally from a
    /// `PrivateNetworkClient` (macOS 26) that the caller keeps alive while the VM runs;
    /// an error it throws fails the build. Without it the NICs use the in-process
    /// `ProfinetSwitch` hub of their network, or are skipped when `headless`: a hub only
    /// links VMs in one process, and the CLI runs one process per VM.
    static func build(bundle: VMBundle, installISO: URL?, vmConfig: VMConfig,
                      headless: Bool = false,
                      privateNetwork: ((PrivateNetworkAttachment) throws -> VZNetworkDeviceAttachment)? = nil
    ) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = clampedCPUCount(vmConfig.cpuCount)
        config.memorySize = clampedMemorySize(UInt64(vmConfig.memoryGB) * 1_024 * 1_024 * 1_024)

        let platform = VZGenericPlatformConfiguration()
        let bootloader = VZEFIBootLoader()

        if let isoURL = installISO {
            platform.machineIdentifier = try createMachineIdentifier(savingTo: bundle.machineIdentifierURL)
            bootloader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: bundle.nvramURL)
            config.storageDevices = [
                try usbMassStorage(isoURL: isoURL),
                try mainDisk(url: bundle.diskImageURL, syncMode: vmConfig.diskSyncMode),
            ]
        } else {
            platform.machineIdentifier = try loadMachineIdentifier(from: bundle.machineIdentifierURL)
            bootloader.variableStore = VZEFIVariableStore(url: bundle.nvramURL)
            config.storageDevices = [
                try mainDisk(url: bundle.diskImageURL, syncMode: vmConfig.diskSyncMode),
            ]
        }

        config.platform = platform
        config.bootLoader = bootloader
        var networkDevices: [VZVirtioNetworkDeviceConfiguration] = [try natNetwork(bundle: bundle)]
        if !vmConfig.bridgedInterfaceID.isEmpty, headless, !hasBridgedNetworkingEntitlement {
            fputs("Bridged NIC skipped: this process lacks the com.apple.vm.networking entitlement\n", stderr)
        } else if !vmConfig.bridgedInterfaceID.isEmpty,
           let iface = VZBridgedNetworkInterface.networkInterfaces
               .first(where: { $0.identifier == vmConfig.bridgedInterfaceID }) {
            networkDevices.append(try bridgedNetwork(bundle: bundle, interface: iface))
        }
        // Private network NICs, in config order. Appended last so they enumerate after
        // the NAT NIC in the guest (eth1, eth2, ...). The NAT NIC is untouched.
        for attachment in vmConfig.networks {
            if let device = try privateNetworkDevice(attachment, headless: headless, provider: privateNetwork) {
                networkDevices.append(device)
            }
        }
        config.networkDevices = networkDevices
        if headless {
            config.serialPorts = [try serialConsole(logURL: bundle.consoleLogURL)]
        } else {
            config.graphicsDevices = [virtioGraphics()]
            config.audioDevices = [audioInput(), audioOutput()]
            config.keyboards = [VZUSBKeyboardConfiguration()]
            config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
            config.consoleDevices = [spiceAgentConsole()]
        }
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        var sharingDevices: [VZVirtioFileSystemDeviceConfiguration] =
            vmConfig.sharedFolders.map { folder in
                let dir = VZSharedDirectory(url: URL(fileURLWithPath: folder.path),
                                            readOnly: folder.readOnly)
                let device = VZVirtioFileSystemDeviceConfiguration(tag: folder.mountTag)
                device.share = VZSingleDirectoryShare(directory: dir)
                return device
            }

        #if arch(arm64)
        if vmConfig.rosettaEnabled,
           case .installed = VZLinuxRosettaDirectoryShare.availability,
           let rosettaShare = try? VZLinuxRosettaDirectoryShare() {
            let device = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
            device.share = rosettaShare
            sharingDevices.append(device)
        }
        #endif

        if !sharingDevices.isEmpty {
            config.directorySharingDevices = sharingDevices
        }

        try config.validate()
        return config
    }

    // MARK: - Platform

    private static func createMachineIdentifier(savingTo url: URL) throws -> VZGenericMachineIdentifier {
        let id = VZGenericMachineIdentifier()
        try id.dataRepresentation.write(to: url)
        return id
    }

    private static func loadMachineIdentifier(from url: URL) throws -> VZGenericMachineIdentifier {
        let data = try Data(contentsOf: url)
        guard let id = VZGenericMachineIdentifier(dataRepresentation: data) else {
            throw VMError.invalidMachineIdentifier
        }
        return id
    }

    // MARK: - Storage

    private static func mainDisk(url: URL, syncMode: DiskSyncMode) throws -> VZVirtioBlockDeviceConfiguration {
        let attachment = try VZDiskImageStorageDeviceAttachment(
            url: url, readOnly: false, cachingMode: .automatic, synchronizationMode: syncMode.attachmentMode)
        return VZVirtioBlockDeviceConfiguration(attachment: attachment)
    }

    private static func usbMassStorage(isoURL: URL) throws -> VZUSBMassStorageDeviceConfiguration {
        let attachment = try VZDiskImageStorageDeviceAttachment(url: isoURL, readOnly: true)
        return VZUSBMassStorageDeviceConfiguration(attachment: attachment)
    }

    // MARK: - Network

    private static func natNetwork(bundle: VMBundle) throws -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        device.attachment = VZNATNetworkDeviceAttachment()
        device.macAddress = try loadOrCreateMACAddress(bundle: bundle)
        return device
    }

    private static func bridgedNetwork(bundle: VMBundle, interface iface: VZBridgedNetworkInterface) throws -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        device.attachment = VZBridgedNetworkDeviceAttachment(interface: iface)
        device.macAddress = try loadOrCreateMACAddress(url: bundle.bridgedMACAddressURL)
        return device
    }

    /// Build the NIC of one private network attachment: through `provider` if there is
    /// one, else on the in-process `ProfinetSwitch` hub of the network via
    /// `VZFileHandleNetworkDeviceAttachment`. Returns `nil`, with a line on stderr, when
    /// the NIC has to be left out: the MAC is missing or invalid, or there is no way to
    /// reach the network from this process.
    private static func privateNetworkDevice(
        _ attachment: PrivateNetworkAttachment, headless: Bool,
        provider: ((PrivateNetworkAttachment) throws -> VZNetworkDeviceAttachment)?
    ) throws -> VZVirtioNetworkDeviceConfiguration? {
        let skipped = "NIC on private network \"\(attachment.name)\" skipped"
        guard let mac = VZMACAddress(string: attachment.mac.trimmingCharacters(in: .whitespaces)) else {
            fputs("\(skipped): invalid MAC \"\(attachment.mac)\"\n", stderr)
            return nil
        }
        let device = VZVirtioNetworkDeviceConfiguration()
        device.macAddress = mac
        if let provider {
            device.attachment = try provider(attachment)
        } else if headless {
            fputs("\(skipped): private networks need macOS 26 or later for headless VMs\n", stderr)
            return nil
        } else if let fileHandle = ProfinetSwitch.named(attachment.name).makeAttachmentFileHandle(macString: mac.string) {
            device.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
        } else {
            fputs("\(skipped): could not create hub socket\n", stderr)
            return nil
        }
        return device
    }

    private static func loadOrCreateMACAddress(bundle: VMBundle) throws -> VZMACAddress {
        try loadOrCreateMACAddress(url: bundle.macAddressURL)
    }

    private static func loadOrCreateMACAddress(url: URL) throws -> VZMACAddress {
        if FileManager.default.fileExists(atPath: url.path),
           let saved = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let mac = VZMACAddress(string: saved) {
            return mac
        }
        let mac = VZMACAddress.randomLocallyAdministered()
        try mac.string.write(to: url, atomically: true, encoding: .utf8)
        return mac
    }

    // MARK: - Graphics

    private static func virtioGraphics() -> VZVirtioGraphicsDeviceConfiguration {
        let device = VZVirtioGraphicsDeviceConfiguration()
        device.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1280, heightInPixels: 720)]
        return device
    }

    // MARK: - Audio

    private static func audioInput() -> VZVirtioSoundDeviceConfiguration {
        let device = VZVirtioSoundDeviceConfiguration()
        let stream = VZVirtioSoundDeviceInputStreamConfiguration()
        stream.source = VZHostAudioInputStreamSource()
        device.streams = [stream]
        return device
    }

    private static func audioOutput() -> VZVirtioSoundDeviceConfiguration {
        let device = VZVirtioSoundDeviceConfiguration()
        let stream = VZVirtioSoundDeviceOutputStreamConfiguration()
        stream.sink = VZHostAudioOutputStreamSink()
        device.streams = [stream]
        return device
    }

    // MARK: - Console / Clipboard sharing

    private static func spiceAgentConsole() -> VZVirtioConsoleDeviceConfiguration {
        let device = VZVirtioConsoleDeviceConfiguration()
        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        port.attachment = VZSpiceAgentPortAttachment()
        device.ports[0] = port
        return device
    }

    // MARK: - Serial console (headless)

    /// Guest serial console (`hvc0`) written to a file, truncated on each boot.
    private static func serialConsole(logURL: URL) throws -> VZVirtioConsoleDeviceSerialPortConfiguration {
        let port = VZVirtioConsoleDeviceSerialPortConfiguration()
        port.attachment = try VZFileSerialPortAttachment(url: logURL, append: false)
        return port
    }

    // MARK: - Rosetta

    static var isRosettaAvailable: Bool {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability == .installed
        #else
        return false
        #endif
    }

    static var isRosettaSupported: Bool {
        #if arch(arm64)
        return VZLinuxRosettaDirectoryShare.availability != .notSupported
        #else
        return false
        #endif
    }

    // MARK: - Resource options (for UI pickers)

    static var availableBridgedInterfaces: [VZBridgedNetworkInterface] {
        VZBridgedNetworkInterface.networkInterfaces
    }

    static var hasBridgedNetworkingEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.vm.networking" as CFString, nil) else {
            return false
        }
        return value as? Bool == true
    }

    static var availableCPUCounts: [Int] {
        let maxCount = min(ProcessInfo.processInfo.processorCount,
                           VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let minCount = VZVirtualMachineConfiguration.minimumAllowedCPUCount
        return Array(minCount...maxCount)
    }

    static var availableMemoryGBOptions: [Int] {
        let maxBytes = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        let maxGB = Int(maxBytes / (1_024 * 1_024 * 1_024))
        return [1, 2, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192].filter { $0 <= maxGB }
    }

    // MARK: - Resource clamping

    private static func clampedCPUCount(_ count: Int) -> Int {
        min(max(count, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
            VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    }

    private static func clampedMemorySize(_ bytes: UInt64) -> UInt64 {
        min(max(bytes, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
            VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    }
}

enum VMError: LocalizedError {
    case invalidMachineIdentifier

    var errorDescription: String? {
        "Failed to decode the VM machine identifier from disk."
    }
}
