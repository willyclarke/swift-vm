# Installing Void Linux

The Void Linux live ISO does not include `void-installer`,
so the install is done by hand from the live environment.
This guide installs a minimal, bootable system on the VM's disk.
Use an ISO for your Mac's architecture: `aarch64` on Apple silicon,
`x86_64` on Intel.

## 1. Boot the live ISO

In the app, create a new VM, click **Install VM…** and choose the Void live ISO.
Log in as `anon` (password `voidlinux`) and become root:

```bash
sudo -i
```

To paste the commands below over SSH instead of typing them at the console,
start sshd in the live system and connect from the Mac (the VM's address is
shown by `ip a`):

```bash
sudo ln -s /etc/sv/sshd /var/service/   # in the live system
ssh anon@<ip>                           # on the Mac
```

## 2. Partition, format and install the base system

```bash
# 512 MB EFI System partition, the rest as a Linux filesystem (or use cfdisk)
printf 'label: gpt\n,512M,U\n,,L\n' | sfdisk /dev/vda
mkfs.fat -F32 /dev/vda1
mkfs.ext4 /dev/vda2

mkdir -p /mnt/void
mount /dev/vda2 /mnt/void
mkdir -p /mnt/void/boot/efi && mount /dev/vda1 /mnt/void/boot/efi

# aarch64 repository; on Intel use https://repo-default.voidlinux.org/current
xbps-install -Sy -r /mnt/void -R https://repo-default.voidlinux.org/current/aarch64 base-system

mount --rbind /sys /mnt/void/sys
mount --rbind /dev /mnt/void/dev
mount --rbind /proc /mnt/void/proc
cp /etc/resolv.conf /mnt/void/etc/
chroot /mnt/void /bin/bash
```

## 3. Configure the new system (inside the chroot)

The prompt changes when you are inside the chroot.
`base-system` does **not** include the kernel, so install it explicitly.

```bash
xbps-install -Sy linux grub-arm64-efi   # grub-x86_64-efi on Intel

# --removable also installs to EFI/BOOT/BOOTAA64.EFI, which the VM firmware always finds
grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=void --removable
update-grub

passwd root
echo void > /etc/hostname
ln -s /etc/sv/dhcpcd /etc/runit/runsvdir/default/   # network on first boot

echo "UUID=$(blkid -s UUID -o value /dev/vda2)  /          ext4  defaults  0 1" >> /etc/fstab
echo "UUID=$(blkid -s UUID -o value /dev/vda1)  /boot/efi  vfat  defaults  0 2" >> /etc/fstab

xbps-reconfigure -fa
exit
```

## 4. Finish

Back in the live system:

```bash
umount -R /mnt/void && poweroff
```

Remove the ISO from the VM and start it again.
GRUB boots the installed system; log in as root.
`ip a` should show a 192.168.64.x address.
If it does not, see "Troubleshooting: Guest Has No Network" in
[`CLAUDE.md`](../CLAUDE.md): a VPN on the Mac is the usual cause.

## Next steps

- **Desktop VM.**
  Run the post-install script as your regular user.
  It installs XFCE, LightDM, PipeWire audio and clipboard sharing (SPICE),
  and enables the services they need:

  ```bash
  bash /path/to/postinstall/void-linux/postinstall.sh
  ```

- **Vagrant box.**
  Stop here and prepare the guest with `vagrant.sh` instead,
  as described in [Building a box](vagrant.md#building-a-box).
