#!/bin/sh
# Prepare a Void Linux guest to become a SwiftVM Vagrant box.
#
# Run as root inside the guest, on a fresh minimal install (base-system, linux,
# grub). Independent of postinstall.sh (the desktop setup). Safe to run again.
#
#   sh vagrant.sh          prepare, then seal (default)
#   sh vagrant.sh --no-seal
#                          prepare only; seal later with `sh vagrant.sh --seal`
#
# Sealing marks the guest for a one-time identity reset (machine-id, SSH host
# keys, DHCP state) on the next boot, so every machine made from the box gets
# its own. Power off right after sealing, then build the box on the Mac:
#
#   scripts/make-box.sh "<bundle>" void-arm64.box
#
# See docs/vagrant-provider-spec.md, section 6.

set -eu

SEAL=1
case "${1:-}" in
    "") ;;
    --no-seal) SEAL=0 ;;
    --seal) SEAL=2 ;;
    *) echo "usage: $0 [--no-seal | --seal]" >&2; exit 2 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root." >&2
    exit 1
fi

# Vagrant's public insecure keys (RSA for Vagrant < 2.3.8, ED25519 for newer).
# From https://github.com/hashicorp/vagrant/blob/main/keys/vagrant.pub.
# Vagrant replaces them with a per-machine key on first `vagrant up`.
VAGRANT_KEYS='ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA6NF8iallvQVp22WDkTkyrtvp9eWW6A8YVr+kz4TjGYe7gHzIw+niNltGEFHzD8+v1I2YJ6oXevct1YeS0o9HZyN1Q9qgCgzUFtdOKLv6IedplqoPkcmF0aYet2PkEDo3MlTBckFXPITAMzF8dJSIFo9D8HfdOV0IAdx4O7PtixWKn5y2hMNG0zQPyUecp4pzC6kivAIhyfHilFR61RGL+GPXQ2MWZWFYbAGjyiYJnAmCP3NOTd0jMZEnDkbUvxhMmBYSdETk1rRgm+R4LOzFUGaHqHDLKLX+FIPKcF96hrucXzcWyLbIbEgE98OHlnVYCzRdK8jlqm8tehUc9c9WhQ== vagrant insecure public key
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN1YdxBpNlzxDqfJyw/QKow1F+wvG9hXGoqiysfJOn5Y vagrant insecure public key'

FIRSTBOOT_MARKER=/etc/swiftvm-firstboot
RC_BEGIN='# >>> swiftvm-vagrant first boot >>>'
RC_END='# <<< swiftvm-vagrant first boot <<<'

enable_service() {
    if [ ! -e "/var/service/$1" ]; then
        ln -s "/etc/sv/$1" "/var/service/$1"
        echo "    enabled $1"
    fi
}

# Set `key value` in sshd_config, replacing an existing (possibly commented) line.
set_sshd_option() {
    if grep -Eq "^#?[[:space:]]*$1[[:space:]]" /etc/ssh/sshd_config; then
        sed -i -E "s|^#?[[:space:]]*$1[[:space:]].*|$1 $2|" /etc/ssh/sshd_config
    else
        echo "$1 $2" >> /etc/ssh/sshd_config
    fi
}

prepare() {
    echo "==> Installing packages"
    xbps-install -Syu xbps
    xbps-install -Syu
    xbps-install -y openssh sudo rsync acpid

    # Hardware firmware is pulled in by the kernel but useless in a VM, and is most
    # of a minimal install's size. ignorepkg keeps updates from bringing it back.
    echo "==> Removing hardware firmware (not used in a VM)"
    FIRMWARE="linux-firmware-network linux-firmware-qualcomm linux-firmware-broadcom
              linux-firmware-amd linux-firmware-intel linux-firmware-nvidia linux-firmware
              alsa-firmware ipw2100-firmware ipw2200-firmware zd1211-firmware wifi-firmware"
    mkdir -p /etc/xbps.d
    : > /etc/xbps.d/90-swiftvm-no-firmware.conf
    for pkg in $FIRMWARE; do
        echo "ignorepkg=$pkg" >> /etc/xbps.d/90-swiftvm-no-firmware.conf
    done
    for pkg in $FIRMWARE; do
        if xbps-query "$pkg" >/dev/null 2>&1; then
            xbps-remove -y "$pkg" >/dev/null && echo "    removed $pkg"
        fi
    done

    echo "==> Enabling services"
    for svc in dhcpcd sshd acpid; do
        enable_service "$svc"
    done

    echo "==> User vagrant (password vagrant)"
    if ! id vagrant >/dev/null 2>&1; then
        useradd -m -s /bin/bash vagrant
    fi
    # Not chpasswd: Void's /etc/pam.d/chpasswd has only pam_permit for passwords,
    # so chpasswd reports success and leaves the account locked.
    printf 'vagrant\nvagrant\n' | passwd vagrant >/dev/null
    case "$(passwd -S vagrant)" in
        "vagrant P "*) ;;
        *) echo "could not set the password of user vagrant" >&2; exit 1 ;;
    esac

    echo "==> Passwordless sudo for vagrant"
    grep -Eq '^[@#]includedir[[:space:]]+/etc/sudoers.d' /etc/sudoers \
        || echo '@includedir /etc/sudoers.d' >> /etc/sudoers
    mkdir -p /etc/sudoers.d
    echo 'vagrant ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/vagrant
    chmod 0440 /etc/sudoers.d/vagrant
    visudo -c >/dev/null

    echo "==> Vagrant insecure SSH keys"
    install -d -m 700 -o vagrant -g vagrant /home/vagrant/.ssh
    printf '%s\n' "$VAGRANT_KEYS" > /home/vagrant/.ssh/authorized_keys
    chown vagrant:vagrant /home/vagrant/.ssh/authorized_keys
    chmod 600 /home/vagrant/.ssh/authorized_keys

    echo "==> sshd: UseDNS no"
    set_sshd_option UseDNS no

    # Clones of one box share a DUID. With `clientid` the DHCP lease follows the
    # MAC, which SwiftVM makes unique per machine, and `swiftvm ip` matches it exactly.
    echo "==> dhcpcd: identify by MAC (clientid), not DUID"
    sed -i -E 's/^duid[[:space:]]*$/#duid/; s/^#clientid[[:space:]]*$/clientid/' /etc/dhcpcd.conf
    grep -q '^clientid' /etc/dhcpcd.conf || echo 'clientid' >> /etc/dhcpcd.conf

    # A machine made from the box has no shared folders; a missing virtiofs tag
    # would stop boot before networking comes up.
    echo "==> fstab: mark virtiofs mounts nofail"
    awk 'BEGIN { OFS = "\t" }
         $1 !~ /^#/ && $3 == "virtiofs" && $4 !~ /(^|,)nofail(,|$)/ { $4 = $4 ",nofail" }
         { print }' /etc/fstab > /etc/fstab.swiftvm
    cat /etc/fstab.swiftvm > /etc/fstab
    rm -f /etc/fstab.swiftvm

    # SwiftVM's headless mode writes the guest's hvc0 to <bundle>/console.log.
    # tty0 comes first so the GUI window still shows boot messages; hvc0 last
    # makes it /dev/console.
    echo "==> GRUB: serial console on hvc0, short timeout"
    if [ -f /etc/default/grub ]; then
        if ! grep -q 'console=hvc0' /etc/default/grub; then
            sed -i -E 's/^(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*)"/\1 console=tty0 console=hvc0"/' /etc/default/grub
        fi
        if ! grep -q 'console=hvc0' /etc/default/grub; then
            echo 'GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=hvc0"' >> /etc/default/grub
        fi
        if grep -q '^GRUB_TIMEOUT=' /etc/default/grub; then
            sed -i -E 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=1/' /etc/default/grub
        else
            echo 'GRUB_TIMEOUT=1' >> /etc/default/grub
        fi
        update-grub
    else
        echo "    /etc/default/grub not found; add console=hvc0 to the kernel command line yourself" >&2
    fi

    echo "==> First-boot identity reset in /etc/rc.local"
    if ! grep -qF "$RC_BEGIN" /etc/rc.local 2>/dev/null; then
        cat >> /etc/rc.local <<EOF

$RC_BEGIN
# Added by SwiftVM's vagrant.sh. Runs on the first boot after sealing, so each
# machine cloned from the box gets its own identity. sshd regenerates host keys.
if [ -e $FIRSTBOOT_MARKER ]; then
    tr -d - < /proc/sys/kernel/random/uuid > /etc/machine-id
    if [ -d /var/lib/dbus ]; then cp /etc/machine-id /var/lib/dbus/machine-id; fi
    rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub
    rm -f /var/db/dhcpcd/*.lease /var/db/dhcpcd/*.lease6 /var/db/dhcpcd/duid
    rm -f $FIRSTBOOT_MARKER
fi
$RC_END
EOF
    fi
}

seal() {
    echo "==> Sealing"
    touch "$FIRSTBOOT_MARKER"
    # The whole package cache (xbps-remove -O would keep current packages): ~900 MB.
    rm -rf /var/cache/xbps/*
    # A kernel update leaves the previous kernel and its modules in place (~200 MB
    # in the box). vkpurge only lists kernels that are neither running nor the
    # installed package's, so this cannot remove the one the box boots.
    if command -v vkpurge >/dev/null 2>&1; then
        old_kernels="$(vkpurge list)"
        if [ -n "$old_kernels" ]; then
            echo "==> Removing old kernels:" $old_kernels
            vkpurge rm all
        fi
    fi
    rm -f /root/.bash_history /home/vagrant/.bash_history
    # Hand freed blocks back to the host so the sparse Disk.img, and so the box,
    # only holds what the guest uses. Sync first: blocks freed by uncommitted
    # deletes are not trimmed.
    sync
    echo "==> Trimming free space"
    fstrim -av || echo "    fstrim failed; the box will be larger than needed" >&2
    sync
    echo
    echo "Sealed. Power off now (poweroff) and build the box on the Mac:"
    echo "  scripts/make-box.sh \"<bundle>\" void-arm64.box"
    echo "Booting this guest again resets its identity; seal again before packaging."
}

case "$SEAL" in
    0) prepare; echo; echo "Prepared. Seal with: sh $0 --seal" ;;
    1) prepare; seal ;;
    2) seal ;;
esac
