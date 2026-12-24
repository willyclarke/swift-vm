# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with
code in this repository.

## Project Goal

A macOS app that creates and runs GUI Linux (and macOS) virtual machines using
Apple's [Virtualization
framework](https://developer.apple.com/documentation/virtualization).
The user owns all source code.
Apple's sample project lives in `apple-examples/` as a reference.

Besides the app, the repo has:

- **`swiftvm`** (`CLI/`): a headless command-line tool that runs bundles without
  a window.
- **`vagrant-swiftvm`** (`vagrant/vagrant-swiftvm/`):
  a Vagrant provider plugin (Ruby) that drives `swiftvm`.
- **Box tooling**: `postinstall/void-linux/vagrant.sh` (prepares and seals a
  guest) and `scripts/make-box.sh` (packages a bundle as a box).

The design, contracts (exit codes, runtime files) and test results are in
`docs/vagrant-provider-spec.md`.
Private networks (named layer-2 networks shared by the app,
the CLI and Vagrant) are designed in `docs/networks-spec.md` and described for
users in `docs/networks.md`.

## Build & Run

This is an Xcode project — build and run via Xcode or `xcodebuild`:

```bash
# Build
xcodebuild -project SwiftVM.xcodeproj -scheme SwiftVM -configuration Debug build

# Run (after build)
open build/Debug/SwiftVM.app

# Run tests
xcodebuild test -project SwiftVM.xcodeproj -scheme SwiftVM
```

Command-line tool, Vagrant plugin and box (details in `docs/cli.md` and
`docs/vagrant.md`):

```bash
make cli                                  # build/swiftvm (swiftc + ad-hoc codesign; no Xcode target)
make install-cli PREFIX="$HOME/.local"    # /usr/local/bin needs sudo
make plugin                               # gem build + vagrant plugin install
make box BUNDLE="<stopped, sealed bundle>"  # build/void-arm64.box
```

The project signs the app to run locally (ad hoc, no team),
which satisfies the `com.apple.security.virtualization` entitlement:
no Apple Developer account is needed to build and run.
A Developer ID certificate is only needed for `make notarize`.

## Required Entitlement

Every target that creates a `VZVirtualMachine` must have this entitlement in its
`.entitlements` file:

```xml
<key>com.apple.security.virtualization</key>
<true/>
```

## Bridged Networking (Optional)

The Network picker in the UI supports bridging the VM's NIC directly to a Mac
interface using `VZBridgedNetworkDeviceAttachment`.
This requires an additional restricted entitlement (`com.apple.vm.networking`)
that must be explicitly approved by Apple —
it is **not** included in `SwiftVM.entitlements` by default,
so the app launches and runs normally for all developers using NAT.

To enable bridged networking after receiving Apple's approval:

1. In Xcode, go to the target's **Signing & Capabilities** settings
2. Change **Code Signing Entitlements** from `SwiftVM/SwiftVM.entitlements` to
   `SwiftVM/SwiftVM-Bridged.entitlements`

`SwiftVM-Bridged.entitlements` is checked into the repo and already contains
both entitlements.
Do not commit this change — keep it as a local override.

To request `com.apple.vm.networking` from Apple,
visit `developer.apple.com` and use the entitlement request contact form.
Mention that the app uses `VZBridgedNetworkDeviceAttachment` from the
Virtualization framework and that `com.apple.security.virtualization` is already
approved.

## Troubleshooting: Guest Has No Network

If a guest on NAT gets no address, check for a VPN on the Mac first.
A connected ProtonVPN (WireGuard `utun` default route) blocks traffic on the NAT
bridge (`bridge100`, 192.168.64.0/24):
the guest's DHCP request never reaches the Mac's `bootpd`,
so the guest has no IP.
Disconnect the VPN, or enable its "Allow LAN connections" (kill switch off) or
split tunneling for 192.168.64.0/24,
then restart the guest's DHCP client (Void Linux: `sudo sv restart dhcpcd`).

Host-side checks: `ifconfig bridge100` should list a `vmenet` member;
`/var/db/dhcpd_leases` shows the guest's lease,
matched by the MAC in the bundle's `MACAddress` file.

## Virtualization Framework Architecture

The core pipeline for any VM:

1. **Configure** — build a `VZVirtualMachineConfiguration` with CPU count,
   memory, platform, bootloader, storage, network, graphics, audio,
   input devices.
2. **Validate** — call `configuration.validate()` before instantiating (throws
   on misconfiguration).
3. **Instantiate** — `VZVirtualMachine(configuration:)` —
   must be done on the main queue.
4. **Display** — assign to a `VZVirtualMachineView` and set
   `automaticallyReconfiguresDisplay = true` (macOS 14+).
5. **Start** — `virtualMachine.start(completionHandler:)` — runs the guest OS.
6. **Delegate** — implement `VZVirtualMachineDelegate` to handle `guestDidStop`
   and `didStopWithError`.

`VZVirtualMachine` operations must run on the **main queue**.

## VM Bundle Layout

Each Linux VM is persisted as a bundle directory (e.g.
`~/GUI Linux VM.bundle/`):

| File | Contents |
| --- | --- |
| `Disk.img` | Raw disk image (pre-allocated, e.g. 64 GB via `truncate(atOffset:)`) |
| `NVRAM` | EFI variable store (`VZEFIVariableStore`) |
| `MachineIdentifier` | Serialised `VZGenericMachineIdentifier` data |
| `MACAddress` | NAT NIC MAC, generated on first boot; used to find the DHCP lease |
| `Config.json` | `VMConfig`: CPU, memory, disk size and sync, shared folders, bridged setting, private network attachments (`networks`) |
| `swiftvm.lock` | Run lock (`flock`), held by whichever process runs the VM: the app or `swiftvm run` |
| `swiftvm.pid`, `swiftvm.state`, `swiftvm.log`, `console.log` | CLI runtime files (pid, `starting`/`running`, background output, serial console) |

`VMBundle.clone(from:)` copies only `Disk.img`,
`NVRAM` and `Config.json` and writes a new `MachineIdentifier`;
MAC and runtime files are never copied, and private network NICs get new MACs.

**First boot (install):** create a new `MachineIdentifier` +
`VZEFIVariableStore`, attach the ISO as a `VZUSBMassStorageDeviceConfiguration`.

**Subsequent boots:** load existing `MachineIdentifier` + `VZEFIVariableStore`
from disk; no ISO needed.

## Key Device Configurations (Linux)

| Capability | Type |
| --- | --- |
| Boot | `VZEFIBootLoader` with `VZEFIVariableStore` |
| Platform | `VZGenericPlatformConfiguration` + `VZGenericMachineIdentifier` |
| Main disk | `VZVirtioBlockDeviceConfiguration` |
| Network | `VZVirtioNetworkDeviceConfiguration` with `VZNATNetworkDeviceAttachment` |
| Graphics | `VZVirtioGraphicsDeviceConfiguration` with `VZVirtioGraphicsScanoutConfiguration` |
| Audio in/out | `VZVirtioSoundDeviceConfiguration` |
| Keyboard | `VZUSBKeyboardConfiguration` |
| Pointer | `VZUSBScreenCoordinatePointingDeviceConfiguration` |
| Clipboard sharing | `VZVirtioConsoleDeviceConfiguration` + `VZSpiceAgentPortAttachment` (requires `spice-vdagent` installed in guest) |

## Architecture Notes for This Project

- The Apple sample puts everything in `AppDelegate` —
  for a production app, extract VM lifecycle into a dedicated
  `VirtualMachineManager` (or `@Observable` model) so the UI layer stays thin.
- To support multiple VMs simultaneously,
  each `VZVirtualMachine` needs its own bundle path, configuration, and view.
- `VZVirtualMachineView` is an `NSView` subclass —
  embed it in SwiftUI via `NSViewRepresentable` if building a SwiftUI app.
- CPU count defaults to `processorCount - 1`; memory defaults to 4 GiB —
  both must stay within `VZVirtualMachineConfiguration.minimumAllowed*` /
  `maximumAllowed*` bounds.
- ISO architecture must match host: `aarch64`/`arm64` on Apple silicon,
  `x86_64`/`amd64` on Intel.
- **Code shared with the CLI.**
  `make cli` compiles `CLI/*.swift` together with `SwiftVM/VMBundle.swift`,
  `VMConfigurationBuilder.swift`, `ProfinetSwitch.swift`,
  `DetachedProcess.swift`, `PrivateNetwork.swift` and `BundleRegistry.swift`,
  plus its own `build/cli/BuildInfo.swift`,
  regenerated with the current commit on every `make cli` (the app's tracked
  `SwiftVM/BuildInfo.swift` is left alone).
  Keep those files free of AppKit/SwiftUI,
  and add any new file the CLI needs to `CLI_SOURCES` in the `Makefile`.
  Check both builds after changing them.
- **Headless mode.**
  `VMConfigurationBuilder.build(..., headless: true)` (CLI) leaves out graphics,
  audio, input and SPICE, adds a serial console to `console.log`,
  and skips the bridged NIC without the entitlement.
  Private network NICs are attached through the `privateNetwork` provider the
  caller passes in; without one (macOS 14–15) a headless VM skips them,
  since the fallback hub is in-process.
- **Run lock.**
  `VirtualMachineManager` takes `bundle.acquireRunLock()` before boot/install
  and releases it on every stop path (it watches `vm.state`,
  since `vm.stop()` does not call the delegate).
  Never run a bundle without the lock:
  two processes on one `Disk.img` corrupt it.
- **CLI contract.**
  stdout carries only results; exit codes 0 ok, 1 error, 2 usage, 3 not ready,
  4 wrong state.
  The Vagrant plugin depends on these and on `status` printing
  `running`/`stopped`/`not_created`.
- **Known bundles.**
  `BundleRegistry` records the path of every bundle the app or the CLI creates
  or uses, one file per bundle in
  `~/Library/Application Support/SwiftVM/bundles/` (`SWIFTVM_BUNDLES_DIR`
  overrides it in tests).
  `swiftvm list` reads it and drops entries whose bundle is gone.
  It is best effort and must never stop a VM from running.
- **NAT isolates guests.**
  VZ NAT adds each VM to `bridge100` as a `PRIVATE` member,
  so guests reach the Mac and the internet but not each other.
  Guest-to-guest traffic needs a private network.
- **Private networks.**
  On macOS 26 a network is a vmnet host-mode network that lives only as long as
  its creating process, so each has an owner process
  (`swiftvm network serve <name>`), started on demand by `PrivateNetworkClient`
  and exiting about 10 s after the last user leaves.
  State and `flock` locks are in
  `~/Library/Application Support/SwiftVM/networks/<name>/`
  (`SWIFTVM_NETWORKS_DIR` overrides the directory in tests).
  The app starts the owner from `Contents/Helpers/swiftvm`,
  built and signed by the "Embed swiftvm Helper" build phase
  (`scripts/embed-cli.sh`).
  On macOS 14–15 the app falls back to `ProfinetSwitch`,
  an in-process hub per network name.
  Tests: `scripts/test-networks.sh` (owner and client) and
  `scripts/test-networks-vm.sh` (two VMs; needs the Void box).

## Reference

- Apple sample code:
  `apple-examples/GUILinuxVirtualMachineSampleApp/AppDelegate.swift`
- Apple documentation:
  <https://developer.apple.com/documentation/virtualization>
