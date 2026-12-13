# SwiftVM

A macOS app that creates and runs GUI Linux virtual machines using Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization). Full Swift source — no third-party dependencies. It also comes with `swiftvm`, a command-line tool for running VMs headlessly, and a [Vagrant provider](#using-swiftvm-with-vagrant) built on it.

## Requirements

- macOS 14 (Sonoma) or later
- Apple Silicon or Intel Mac
- Xcode 15+
- Apple Developer account (required for the `com.apple.security.virtualization` entitlement)

## Setting up Xcode

`xcodebuild` and the Virtualization framework require the **full Xcode IDE**, not just the Command Line Tools. If you see:

```
xcode-select: error: tool 'xcodebuild' requires Xcode, but active developer directory
'/Library/Developer/CommandLineTools' is a command line tools instance
```

follow these steps:

1. **Install Xcode** from the [Mac App Store](https://apps.apple.com/app/xcode/id497799835) or [developer.apple.com/xcode](https://developer.apple.com/xcode/). The App Store version is the easiest.

2. **Point the developer tools at Xcode** (run once after install):

   ```bash
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   ```

3. **Accept the Xcode license** (required before `xcodebuild` will run):

   ```bash
   sudo xcodebuild -license accept
   ```

4. **Verify**:

   ```bash
   xcode-select -p
   # should print: /Applications/Xcode.app/Contents/Developer

   xcodebuild -version
   # should print: Xcode 16.x …
   ```

> **Note:** `xcode-select --install` installs only the lightweight Command Line Tools (no `xcodebuild`, no Virtualization framework headers). You need the full Xcode app.

## Building and running the GUI app

1. Open `SwiftVM.xcodeproj` in Xcode.
2. In the project settings → **Signing & Capabilities**, set your **Team**.
3. Change the **Bundle Identifier** from `com.example.SwiftVM` to something unique to you (e.g. `com.yourname.SwiftVM`). This must match your Apple Developer account.
4. Press **⌘R** to build and run.

On first launch, click **Start** to install the OS. The app will prompt for an ISO and create a VM bundle at `~/Linux VM.bundle/`.

## Installing and distributing

A `Makefile` is provided for building outside Xcode:

```bash
make build     # compile Release .app
make install   # build and copy to /Applications
make dmg       # build and package as SwiftVM-<version>.dmg
make notarize  # submit DMG to Apple notarization and staple ticket
make clean     # remove build artefacts
```

**Notarization** (`make notarize`) requires:
- A **Developer ID Application** certificate in your keychain (set in Xcode's Signing & Capabilities instead of the default Development certificate)
- **Hardened Runtime** enabled in Signing & Capabilities
- A stored `notarytool` credential profile — run once:

```bash
xcrun notarytool store-credentials "swiftvm-notarytool" \
  --apple-id "you@example.com" \
  --team-id "XXXXXXXXXX" \
  --password "<app-specific-password>"
```

An app-specific password can be generated at [appleid.apple.com](https://appleid.apple.com).

## Installing Void Linux

The Void Linux live ISO does not include `void-installer`. Install manually, as root in the live environment (`sudo -i`; the live user is `anon`, password `voidlinux`). To paste the commands over SSH instead of typing them at the console, run `sudo ln -s /etc/sv/sshd /var/service/` in the live system and `ssh anon@<ip>` from the Mac.

```bash
# Inside the live environment
printf 'label: gpt\n,512M,U\n,,L\n' | sfdisk /dev/vda   # 512M EFI System + rest Linux (or use cfdisk)
mkfs.fat -F32 /dev/vda1
mkfs.ext4 /dev/vda2
mkdir -p /mnt/void
mount /dev/vda2 /mnt/void
mkdir -p /mnt/void/boot/efi && mount /dev/vda1 /mnt/void/boot/efi
xbps-install -Sy -r /mnt/void -R https://repo-default.voidlinux.org/current/aarch64 base-system
mount --rbind /sys /mnt/void/sys && mount --rbind /dev /mnt/void/dev && mount --rbind /proc /mnt/void/proc
cp /etc/resolv.conf /mnt/void/etc/
chroot /mnt/void /bin/bash

# Inside chroot — note: kernel must be installed explicitly, base-system does not include it
xbps-install linux
xbps-install grub-arm64-efi   # or grub-x86_64-efi on Intel
# --removable also installs to EFI/BOOT/BOOTAA64.EFI, which the VM firmware always finds
grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=void --removable
update-grub
passwd root
echo void > /etc/hostname
ln -s /etc/sv/dhcpcd /etc/runit/runsvdir/default/    # network on first boot
# fstab: use the UUIDs that `blkid /dev/vda1 /dev/vda2` prints
echo "UUID=$(blkid -s UUID -o value /dev/vda2)  /          ext4  defaults  0 1" >> /etc/fstab
echo "UUID=$(blkid -s UUID -o value /dev/vda1)  /boot/efi  vfat  defaults  0 2" >> /etc/fstab
xbps-reconfigure -fa
exit
umount -R /mnt/void && shutdown -h now
```

After first boot, run the post-install script from within the VM:

```bash
bash /path/to/postinstall/void-linux/postinstall.sh
```

This installs XFCE, LightDM, PipeWire audio, clipboard sharing (SPICE), and configures all required services.

## Running headlessly from the command line

`swiftvm` is a command-line tool that runs VM bundles without the app: no window, interact over SSH. It shares the VM code with the app, so a bundle made by either works in the other. Build and install it:

```bash
make cli                          # builds build/swiftvm
make install-cli PREFIX="$HOME/.local"  # or: sudo make install-cli  (installs to /usr/local/bin)
```

| Command | What it does |
|---|---|
| `swiftvm run <bundle>` | Run in the foreground until the guest stops. **Ctrl+C** asks the guest to shut down; press it again to power off. |
| `swiftvm start <bundle>` | Start in the background; returns once the VM is running. Output goes to `swiftvm.log` in the bundle. |
| `swiftvm stop <bundle> [--force]` | Shut the guest down (ACPI power button), powering off after `--timeout` (60 s). `--force` powers off at once. |
| `swiftvm status <bundle>` | Prints `running`, `stopped` or `not_created`. |
| `swiftvm ip <bundle> [--wait S]` | Prints the VM's NAT address, read from the Mac's DHCP leases. |
| `swiftvm create <source> <bundle>` | Clone a bundle or an unpacked box into a new bundle with a fresh machine identity. |
| `swiftvm configure <bundle> [--cpus N] [--memory-gb N] [--disk-sync MODE]` | Change settings in `Config.json`. |
| `swiftvm destroy <bundle>` | Delete a stopped bundle. |

Bundles are always given as paths, for example:

```bash
swiftvm start ~/Swift-VMs/Void.bundle
ssh me@"$(swiftvm ip ~/Swift-VMs/Void.bundle --wait 60)"
swiftvm stop ~/Swift-VMs/Void.bundle
```

Exit codes: 0 success, 1 error, 2 usage error, 3 not ready yet (`ip` before the guest has a lease), 4 wrong state (e.g. `start` on a running VM). Diagnostics go to stderr; stdout carries only results.

Headless VMs have no display, audio, keyboard or clipboard sharing; the guest's serial console (`hvc0`) is written to `console.log` in the bundle (the guest kernel needs `console=hvc0`). The PROFINET NIC is not available headless, since its hub only links VMs inside one process.

A bundle can only run once at a time: the CLI and the app share a lock (`swiftvm.lock`), and the app refuses to start a bundle the CLI is running, and vice versa.

`./scripts/void-linux/run.sh [name]` is a shortcut for `swiftvm run "$HOME/<name>.bundle"` (default `Linux VM`) that builds the CLI first if needed.

**IP addresses.** The MAC address is stored in the bundle (`MACAddress`), so the VM keeps its DHCP lease across reboots. `swiftvm ip` matches it in `/var/db/dhcpd_leases`, including guests whose DHCP client sends a DUID (such as Void's default dhcpcd setup). If a guest gets no address, see "Troubleshooting: Guest Has No Network" in `CLAUDE.md`: a connected VPN is the usual cause.

## Building a Vagrant box

[Vagrant](https://developer.hashicorp.com/vagrant) is a command-line tool from HashiCorp for creating and managing development VMs from a text file. A `Vagrantfile` in your project describes the machine (base image, CPUs and memory, provisioning scripts, shared folders), and `vagrant up` builds it the same way on every run, `vagrant ssh` logs into it, and `vagrant destroy` throws it away. The base image is a **box**: a packaged, pre-installed disk that each machine starts from. Vagrant drives the actual virtualization through a **provider** plugin; SwiftVM's provider is described in [Using SwiftVM with Vagrant](#using-swiftvm-with-vagrant).

A box for the `swiftvm` Vagrant provider is a minimal guest prepared for Vagrant, packaged with its disk. Build it from a **fresh minimal install**, not from a desktop VM you use: everything on the disk ends up in the box.

1. **Install a minimal guest.** In the app, create a new VM with a small disk (16 GB is plenty, and keeps the box small) and install Void as in [Installing Void Linux](#installing-void-linux). Skip `postinstall.sh`.

2. **Copy the prep script into the guest.** With the guest running, serve the script from the Mac on the VM network:

   ```bash
   python3 -m http.server 8000 --bind 192.168.64.1 --directory postinstall/void-linux
   ```

   Then, as root in the guest (`xbps-fetch` is part of the base system):

   ```bash
   xbps-fetch http://192.168.64.1:8000/vagrant.sh
   sh vagrant.sh
   poweroff
   ```

   `vagrant.sh` installs `openssh`, `sudo`, `rsync` and `acpid`; creates user `vagrant` (password `vagrant`, passwordless sudo, Vagrant's insecure SSH keys); makes DHCP identify by MAC; sends the console to `hvc0`; marks virtiofs mounts `nofail`; and **seals** the guest so its machine-id, SSH host keys and DHCP state are reset on the next boot. Do not boot it again before packaging. To test the guest first, run `sh vagrant.sh --no-seal`, then `sh vagrant.sh --seal` before powering off.

3. **Package it** on the Mac:

   ```bash
   make box BUNDLE="$HOME/Void Box.bundle"              # writes build/void-arm64.box
   scripts/make-box.sh "$HOME/Void Box.bundle" void-arm64.box --cpus 2 --memory-gb 2
   ```

   The box contains `metadata.json`, `Disk.img`, `NVRAM`, a `Config.json` with CPU, memory and disk-sync defaults, and a `Vagrantfile` that limits synced folders to rsync (see below). The sparse `Disk.img` stays sparse through `tar` and `vagrant box add`.

4. **Check it without Vagrant:** unpack it and make a machine with the CLI:

   ```bash
   mkdir /tmp/box && tar -xzf build/void-arm64.box -C /tmp/box
   build/swiftvm create /tmp/box "/tmp/test.bundle"
   build/swiftvm start "/tmp/test.bundle" && ssh vagrant@"$(build/swiftvm ip "/tmp/test.bundle" --wait 90)"
   ```

## Using SwiftVM with Vagrant

The `vagrant-swiftvm` plugin (in `vagrant/vagrant-swiftvm/`) makes SwiftVM a [Vagrant](https://www.vagrantup.com) provider. It holds no VM logic: every step calls the `swiftvm` CLI.

**Set up once:**

```bash
brew install vagrant
make install-cli PREFIX="$HOME/.local"           # swiftvm on your PATH (or set v.cli, below)
make plugin                                # builds the gem and runs `vagrant plugin install`
vagrant box add --name void-arm64 build/void-arm64.box   # a box built as above
```

**Use it.** A `Vagrantfile` for Void Linux, using the `void-arm64` box built above:

```ruby
# Vagrantfile for Void Linux (box: void-arm64, provider: swiftvm)
Vagrant.configure("2") do |config|
  config.vm.box = "void-arm64"
  config.vm.hostname = "dev"

  # Shell provisioners run as root on the first `vagrant up` (again with `vagrant provision`).
  # Void's package manager is xbps: -S syncs the repository index, -y answers yes.
  config.vm.provision "shell", inline: "xbps-install -Sy git vim nano"

  config.vm.provider "swiftvm" do |v|
    v.cpus      = 4        # default: the box's Config.json
    v.memory_gb = 8        # whole GB; default: the box's Config.json
    v.disk_sync = "fsync"  # automatic | fsync | none
    # v.cli     = "/path/to/swiftvm"   # if swiftvm is not on PATH
    # v.ip_timeout = 120               # seconds to wait for a DHCP lease
  end
end
```

```bash
vagrant up --provider swiftvm
vagrant ssh
vagrant halt            # shuts down over SSH; `halt -f` powers off
vagrant reload          # applies changed cpus/memory_gb/disk_sync
vagrant destroy -f
```

**More than one machine.** For independent environments, give each its own project directory with its own `Vagrantfile`. For machines that belong together, define them in one `Vagrantfile`. Settings outside the `define` blocks apply to every machine:

```ruby
# Vagrantfile for Void Linux: two machines
Vagrant.configure("2") do |config|
  config.vm.box = "void-arm64"
  config.vm.provision "shell", inline: "xbps-install -Sy git vim nano"

  config.vm.define "web" do |m|
    m.vm.hostname = "web"
    m.vm.provider("swiftvm") { |v| v.cpus = 2; v.memory_gb = 2 }
  end

  config.vm.define "db" do |m|
    m.vm.hostname = "db"
    m.vm.provider("swiftvm") { |v| v.cpus = 4; v.memory_gb = 8 }
  end
end
```

```bash
vagrant up --provider swiftvm   # brings up web, then db
vagrant ssh web                 # commands take the machine name
vagrant halt db
vagrant destroy -f              # all machines; or `vagrant destroy -f db`
```

Each machine gets its own IP address and takes its CPUs and memory from the Mac, so size them so the total fits. They cannot reach each other over the network (see the limitations below).

Each machine is a bundle at `.vagrant/machines/<name>/swiftvm/vm.bundle`, cloned copy-on-write from the box, so `vagrant up` takes seconds and a machine only uses disk space for what it changes. Supported commands: `up`, `halt`, `reload`, `destroy`, `provision`, `ssh`, `ssh-config`, `status`.

**Limitations (v1):**

- **Synced folders use rsync** (one-way, at `up`/`reload`/`vagrant rsync`). On macOS Vagrant would otherwise pick SMB, which fails in the guest; the box's `Vagrantfile` sets `config.vm.allowed_synced_folder_types = [:rsync]`. virtiofs is planned.
- **Machines cannot reach each other.** Apple's NAT network isolates every VM on its own bridge port: each guest reaches the Mac and the internet, but not other guests (this also applies to VMs started in the app). Multi-machine Vagrantfiles work, but their machines cannot talk to each other yet.
- No `suspend`/`resume`, snapshots, `vagrant package`, bridged networking or PROFINET NIC, and no GUI window for Vagrant machines.
- If `vagrant up` stops at "Waiting for the VM to get an IP address", check for a VPN on the Mac (see `CLAUDE.md`). The guest's console log is in the machine's bundle as `console.log`.

Design and test results: [`docs/vagrant-provider-spec.md`](docs/vagrant-provider-spec.md).

## VM bundle layout

```
~/Linux VM.bundle/
├── Disk.img          # 64 GB sparse disk image
├── NVRAM             # EFI variable store
├── MachineIdentifier # VZGenericMachineIdentifier data
├── MACAddress        # Persistent MAC (plain text, e.g. "aa:bb:cc:dd:ee:ff")
├── Config.json       # Per-VM settings (CPU, memory, disk sync, shared folders, ...)
│                     # Runtime files, written while the VM runs; never cloned:
├── swiftvm.lock      # Run lock shared by the app and the CLI
├── swiftvm.pid       # CLI only: pid of the `swiftvm run` process
├── swiftvm.state     # CLI only: starting / running
├── swiftvm.log       # CLI only: output of a VM started with `swiftvm start`
└── console.log       # CLI only: guest serial console
```

VM bundles are excluded from git via `.gitignore`.

## Devices configured

| Device    | Type                              |
|---        |---                                |
| CPU       | All cores minus one, min 1        |
| RAM       | 4 GB                              |
| Disk      | VirtIO block (`Disk.img`)         |
| Network   | VirtIO NAT                        |
| Console   | VirtIO serial to `console.log` (CLI only) |
| Graphics  | VirtIO GPU (GUI app only)         |
| Audio     | VirtIO sound (GUI app only)       |
| Keyboard  | USB (GUI app only)                |
| Pointer   | USB (GUI app only)                |
| Clipboard | SPICE console port (GUI app only) |

## License

MIT — see [LICENSE](LICENSE).
