# SwiftVM

A macOS app that creates and runs GUI Linux virtual machines using Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization). Full Swift source — no third-party dependencies.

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

Use the script in `scripts/void-linux/` to start the VM without a window — interact via SSH instead:

```bash
./scripts/void-linux/run.sh                  # uses ~/Linux VM.bundle
./scripts/void-linux/run.sh "My Other VM"    # uses ~/My Other VM.bundle
```

The script is a wrapper around `swiftvm run`: it builds the `swiftvm` command-line tool with `make cli` (to `build/swiftvm`) when its sources have changed, then runs the bundle in the foreground with the settings from its `Config.json`. Press **Ctrl+C** to ask the guest to shut down; press it again to power off. The guest's serial console is written to `console.log` in the bundle. Run `build/swiftvm help` for the other commands (background start/stop, status, IP lookup, clone, configure, destroy).

Find the VM's IP address:

```bash
# From macOS — check DHCP leases (the VM MAC address is in ~/Linux VM.bundle/MACAddress)
cat ~/Linux\ VM.bundle/MACAddress

# Or from inside the VM
ip addr show eth0
```

The MAC address is persisted across reboots so the VM receives the same DHCP lease each time.

## Building a Vagrant box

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

   The box contains `metadata.json`, `Disk.img`, `NVRAM` and a `Config.json` with CPU, memory and disk-sync defaults. The sparse `Disk.img` stays sparse through `tar` and `vagrant box add`.

4. **Check it without Vagrant:** unpack it and make a machine with the CLI:

   ```bash
   mkdir /tmp/box && tar -xzf build/void-arm64.box -C /tmp/box
   build/swiftvm create /tmp/box "/tmp/test.bundle"
   build/swiftvm start "/tmp/test.bundle" && ssh vagrant@"$(build/swiftvm ip "/tmp/test.bundle" --wait 90)"
   ```

Once the provider plugin is installed, add the box with `vagrant box add --name void-arm64 build/void-arm64.box`.

## VM bundle layout

```
~/Linux VM.bundle/
├── Disk.img          # 64 GB sparse disk image
├── NVRAM             # EFI variable store
├── MachineIdentifier # VZGenericMachineIdentifier data
├── MACAddress        # Persistent MAC (plain text, e.g. "aa:bb:cc:dd:ee:ff")
└── Config.json       # Per-VM CPU and memory settings
```

VM bundles are excluded from git via `.gitignore`.

## Devices configured

| Device    | Type                              |
|---        |---                                |
| CPU       | All cores minus one, min 1        |
| RAM       | 4 GB                              |
| Disk      | VirtIO block (`Disk.img`)         |
| Network   | VirtIO NAT                        |
| Graphics  | VirtIO GPU (GUI app only)         |
| Audio     | VirtIO sound (GUI app only)       |
| Keyboard  | USB (GUI app only)                |
| Pointer   | USB (GUI app only)                |
| Clipboard | SPICE console port (GUI app only) |

## License

MIT — see [LICENSE](LICENSE).
