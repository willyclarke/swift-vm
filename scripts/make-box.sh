#!/bin/bash
# Package a stopped SwiftVM bundle as a Vagrant box for the swiftvm provider.
#
# Usage: scripts/make-box.sh <bundle> <output.box> [--cpus N] [--memory-gb N]
#
# The box holds metadata.json, Disk.img, NVRAM, a Config.json with only the
# machine defaults (CPU, memory, disk sync) and a Vagrantfile with box defaults. Shared folders, bridged and PROFINET
# settings, MachineIdentifier, MAC files and runtime files are left out:
# `swiftvm create` gives each machine its own identity.
#
# Prepare the guest with postinstall/void-linux/vagrant.sh first (it seals the
# guest), and do not boot it again before packaging.

set -euo pipefail

usage() {
    echo "usage: $0 <bundle> <output.box> [--cpus N] [--memory-gb N]" >&2
    exit 2
}

[ $# -ge 2 ] || usage
BUNDLE="${1%/}"
OUT="$2"
shift 2
CPUS=""
MEMORY_GB=""
while [ $# -gt 0 ]; do
    case "$1" in
        --cpus) [ $# -ge 2 ] || usage; CPUS="$2"; shift 2 ;;
        --memory-gb) [ $# -ge 2 ] || usage; MEMORY_GB="$2"; shift 2 ;;
        *) usage ;;
    esac
done

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFTVM="$REPO/build/swiftvm"
make -s -C "$REPO" cli

for f in Disk.img NVRAM; do
    [ -f "$BUNDLE/$f" ] || { echo "error: $BUNDLE/$f not found" >&2; exit 1; }
done
if [ "$("$SWIFTVM" status "$BUNDLE")" != "stopped" ]; then
    echo "error: $BUNDLE is running; power the guest off first" >&2
    exit 4
fi
if [ -e "$OUT" ]; then
    echo "error: $OUT already exists" >&2
    exit 1
fi

# Read a field from the bundle's Config.json, or print the default.
config_value() {
    local value=""
    if [ -f "$BUNDLE/Config.json" ]; then
        value="$(plutil -extract "$1" raw -o - "$BUNDLE/Config.json" 2>/dev/null || true)"
    fi
    echo "${value:-$2}"
}
CPUS="${CPUS:-$(config_value cpuCount 2)}"
MEMORY_GB="${MEMORY_GB:-$(config_value memoryGB 2)}"
DISK_GB="$(( $(stat -f %z "$BUNDLE/Disk.img") / 1073741824 ))"   # actual size, not the config's
DISK_SYNC="$(config_value diskSyncMode automatic)"
[[ "$CPUS" =~ ^[0-9]+$ && "$MEMORY_GB" =~ ^[0-9]+$ && "$DISK_GB" =~ ^[0-9]+$ ]] \
    || { echo "error: --cpus, --memory-gb and diskSizeGB must be whole numbers" >&2; exit 2; }

ARCH="$(uname -m)"   # arm64 on Apple silicon, x86_64 on Intel

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/swiftvm-box.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

printf '{"provider": "swiftvm", "architecture": "%s"}\n' "$ARCH" > "$STAGE/metadata.json"
printf '{"cpuCount": %s, "memoryGB": %s, "diskSizeGB": %s, "diskSyncMode": "%s", "sharedFolders": []}\n' \
    "$CPUS" "$MEMORY_GB" "$DISK_GB" "$DISK_SYNC" > "$STAGE/Config.json"

# Box defaults merged into every Vagrantfile that uses the box. On macOS Vagrant
# otherwise picks SMB for synced folders (higher priority than rsync, and
# /usr/sbin/sharing makes it look usable), which needs credentials and cifs-utils.
cat > "$STAGE/Vagrantfile" <<'EOF'
# Defaults for boxes of the SwiftVM provider; a project's Vagrantfile overrides them.
Vagrant.configure("2") do |config|
  # SwiftVM has no synced folder driver of its own yet (virtiofs is planned); use rsync.
  config.vm.allowed_synced_folder_types = [:rsync]
end
EOF

echo "Packaging $BUNDLE ($CPUS CPUs, $MEMORY_GB GB, $ARCH) ..."
# bsdtar reads the sparse Disk.img hole-aware, and gzip shrinks what remains.
tar -czf "$OUT" -C "$STAGE" metadata.json Config.json Vagrantfile -C "$BUNDLE" Disk.img NVRAM

echo "Created $OUT ($(du -h "$OUT" | cut -f1))"
echo "Add it with: vagrant box add --name void-arm64 \"$OUT\""
