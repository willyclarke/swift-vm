# SwiftVM

A macOS app that creates and runs GUI Linux virtual machines using Apple's
[Virtualization
framework](https://developer.apple.com/documentation/virtualization).
Full Swift source, no third-party dependencies.
It also comes with `swiftvm`, a command-line tool that runs VMs headlessly,
and a [Vagrant](https://developer.hashicorp.com/vagrant) provider built on it.

## Requirements

- macOS 14 (Sonoma) or later; private networks between VMs need macOS 26
- Apple silicon or Intel Mac
- Xcode 26 or later (the full app, not only the Command Line Tools):
  the code uses the macOS 26 SDK
- No Apple Developer account is needed to build and run:
  the project signs the app to run locally (ad hoc),
  which is enough for the `com.apple.security.virtualization` entitlement.
  A paid Apple Developer Program membership is only needed to distribute a
  notarized app to other Macs, or to request the bridged networking entitlement.

## Setting up Xcode

`xcodebuild` and the Virtualization framework require the **full Xcode app**,
not just the Command Line Tools.
If you see:

```text
xcode-select: error: tool 'xcodebuild' requires Xcode, but active developer directory
'/Library/Developer/CommandLineTools' is a command line tools instance
```

follow these steps:

1. **Install Xcode** from the [Mac App
   Store](https://apps.apple.com/app/xcode/id497799835) or
   [developer.apple.com/xcode](https://developer.apple.com/xcode/).

2. **Point the developer tools at Xcode** (once, after installing):

   ```bash
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   ```

3. **Accept the Xcode license** (required before `xcodebuild` runs):

   ```bash
   sudo xcodebuild -license accept
   ```

4. **Verify:**

   ```bash
   xcode-select -p     # /Applications/Xcode.app/Contents/Developer
   xcodebuild -version # Xcode 26.x …
   ```

> **Note:** `xcode-select --install` installs only the Command Line Tools (no
> `xcodebuild`, no Virtualization framework headers).
> You need the full Xcode app.

## Building and running the app

1. Open `SwiftVM.xcodeproj` in Xcode.
2. Press **⌘R** to build and run.

The project is set to **Sign to Run Locally**, so no team is needed.
To sign with your own Apple Developer team instead (for distribution),
set your **Team** under **Signing & Capabilities** in the project settings and
change the **Bundle Identifier** from `no.sb21.SwiftVM` to one of your own
(for example `com.yourname.SwiftVM`).

Click **New…** to choose a name and location for a VM bundle, set CPUs,
memory and disk size, then **Install VM…** to pick an ISO and install the guest.
The app's Howto window (**Help ▸ SwiftVM Help**, ⌘?)
covers cloning, shared folders, Rosetta, private networks and more.

## Installing and distributing

A `Makefile` builds the app outside Xcode:

```bash
make build     # compile the Release .app
make install   # build and copy to /Applications
make dmg       # build and package as SwiftVM-<version>.dmg
make notarize  # submit the DMG to Apple notarization and staple the ticket
make clean     # remove build artefacts
```

**Notarization** (`make notarize`) requires:

- a **Developer ID Application** certificate in your keychain,
  selected in Xcode's Signing & Capabilities instead of the default Development
  certificate;
- **Hardened Runtime** enabled in Signing & Capabilities;
- a stored `notarytool` credential profile.
  Create it once:

  ```bash
  xcrun notarytool store-credentials "swiftvm-notarytool" \
    --apple-id "you@example.com" \
    --team-id "XXXXXXXXXX" \
    --password "<app-specific-password>"
  ```

  An app-specific password can be generated at
  [appleid.apple.com](https://appleid.apple.com).

## Command line and Vagrant

Run VMs without a window, and use them over SSH:

```bash
make install-cli PREFIX="$HOME/.local"
swiftvm start ~/Swift-VMs/Void.bundle
ssh me@"$(swiftvm ip ~/Swift-VMs/Void.bundle --wait 60)"
swiftvm stop ~/Swift-VMs/Void.bundle
```

Or describe VMs in a `Vagrantfile` and manage them with Vagrant:

```bash
make plugin
vagrant box add --name void-arm64 build/void-arm64.box
vagrant up --provider swiftvm
```

See [docs/cli.md](docs/cli.md) and [docs/vagrant.md](docs/vagrant.md).

## Private networks

VMs on Apple's NAT network cannot reach each other.
On macOS 26 and later, VMs that name the same private network get an extra NIC
on a shared Ethernet segment, whether they run in the app,
under `swiftvm` or as Vagrant machines:

```bash
swiftvm configure gw.bundle  --network bench
swiftvm configure dev.bundle --network bench
```

In the app, add the network under **Private networks** in Hardware Config;
in a Vagrantfile, use `private_network`.
See [docs/networks.md](docs/networks.md).

## Documentation

| Document | Contents |
| --- | --- |
| [docs/void-linux-install.md](docs/void-linux-install.md) | Installing Void Linux in a VM, step by step |
| [docs/cli.md](docs/cli.md) | The `swiftvm` command-line tool: commands, exit codes, behaviour |
| [docs/vagrant.md](docs/vagrant.md) | What Vagrant is, the SwiftVM provider, Vagrantfile examples, building a box |
| [docs/networks.md](docs/networks.md) | Private networks between VMs: configuring, addresses, troubleshooting |
| [docs/vm-bundles.md](docs/vm-bundles.md) | Files in a VM bundle, and the devices each VM gets |
| [docs/vagrant-provider-spec.md](docs/vagrant-provider-spec.md) | Design of the CLI and the Vagrant provider, with test results |
| [docs/networks-test.md](docs/networks-test.md) | Manual test procedure for private networks |
| [docs/networks-spec.md](docs/networks-spec.md) | Design of private networks, with test results |
| [CLAUDE.md](CLAUDE.md) | Notes for contributors: architecture, entitlements, troubleshooting |
| Howto window in the app (⌘?) | Using the app: cloning, shared folders, Rosetta, private networks, shortcuts |

Markdown files use [semantic line breaks](https://sembr.org) and lines of at
most 80 characters, so they read well in a terminal as well as rendered.
`python3 -I scripts/sembr.py FILE...` reformats a file that way,
and `.markdownlint.json` holds the matching
[markdownlint](https://github.com/DavidAnson/markdownlint) rules.

## License

MIT; see [LICENSE](LICENSE).
