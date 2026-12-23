#!/bin/bash
# Test private networks, phase 2 (docs/networks-spec.md): two VMs on one network.
# Clones two VMs from a box directory, puts them on a private network, and checks
# that they reach each other over eth1. Takes about two minutes.
#
#   scripts/test-networks-vm.sh [box-dir] [path/to/swiftvm]
#
# Needs macOS 26, a built CLI (`make cli`), no VPN in the way of NAT (see CLAUDE.md),
# and a box made by `make box` whose guest accepts Vagrant's insecure key, by default
# the installed void-arm64 box. Uses the real network state directory, with a network
# name of its own.
set -u

BOX="${1:-$HOME/.vagrant.d/boxes/void-arm64/0/arm64/swiftvm}"
SWIFTVM="$(cd "$(dirname "${2:-build/swiftvm}")" && pwd)/$(basename "${2:-build/swiftvm}")"
KEY="$HOME/.vagrant.d/insecure_private_keys/vagrant.key.ed25519"
[ -x "$SWIFTVM" ] || { echo "no swiftvm at $SWIFTVM; run 'make cli' first" >&2; exit 2; }
[ -f "$BOX/Disk.img" ] || { echo "no box at $BOX" >&2; exit 2; }
[ -f "$KEY" ] || { echo "no Vagrant insecure key at $KEY" >&2; exit 2; }

WORK="$(mktemp -d)"
NET="test-vm-$$"
SUBNET=172.31.250
A="$WORK/a.bundle"
B="$WORK/b.bundle"
failures=0

cleanup() {
    "$SWIFTVM" stop "$A" --force 2>/dev/null
    "$SWIFTVM" stop "$B" --force 2>/dev/null
    "$SWIFTVM" network stop "$NET" 2>/dev/null
    rm -rf "$WORK" "$HOME/Library/Application Support/SwiftVM/networks/$NET"
}
trap cleanup EXIT

check() {  # check <description> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "ok    $1"
    else
        echo "FAIL  $1: expected \"$2\", got \"$3\""
        failures=$((failures + 1))
    fi
}

guest() {  # guest <ip> <command>
    ssh -i "$KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=5 "vagrant@$1" "$2"
}
wait_ssh() {  # wait_ssh <ip>
    local end=$((SECONDS + 60))
    until guest "$1" true 2>/dev/null; do [ $SECONDS -lt $end ] || return 1; sleep 2; done
}

"$SWIFTVM" create "$BOX" "$A" && "$SWIFTVM" create "$BOX" "$B" || exit 1
"$SWIFTVM" configure "$A" --network "$NET,mac=02:50:00:00:fa:0a,subnet=$SUBNET.0/24"
check "configure first VM" 0 $?
"$SWIFTVM" configure "$B" --network "$NET,mac=02:50:00:00:fa:0b"
check "configure second VM" 0 $?

"$SWIFTVM" start "$A" 2>/dev/null; check "start first VM" 0 $?
"$SWIFTVM" start "$B" 2>/dev/null; check "start second VM" 0 $?
check "network is up" up "$("$SWIFTVM" network status "$NET")"
check "network has the first VM's subnet" "$SUBNET.0/24" \
    "$("$SWIFTVM" network list | awk -F'\t' -v n="$NET" '$1 == n { print $2 }')"

ip_a="$("$SWIFTVM" ip "$A" --wait 90)"; check "first VM has a NAT address ($ip_a)" 0 $?
ip_b="$("$SWIFTVM" ip "$B" --wait 90)"; check "second VM has a NAT address ($ip_b)" 0 $?
wait_ssh "$ip_a"; check "ssh to first VM" 0 $?
wait_ssh "$ip_b"; check "ssh to second VM" 0 $?

check "eth1 of first VM has the configured MAC" 02:50:00:00:fa:0a "$(guest "$ip_a" 'cat /sys/class/net/eth1/address')"
check "eth1 of second VM has the configured MAC" 02:50:00:00:fa:0b "$(guest "$ip_b" 'cat /sys/class/net/eth1/address')"
# .1 is free for a guest: the Mac is at .254.
guest "$ip_a" "sudo ip addr add $SUBNET.1/24 dev eth1 && sudo ip link set eth1 up"
guest "$ip_b" "sudo ip addr add $SUBNET.11/24 dev eth1 && sudo ip link set eth1 up"

guest "$ip_a" "ping -c 2 -W 2 $SUBNET.11 >/dev/null"; check "first VM pings second over eth1" 0 $?
guest "$ip_b" "ping -c 2 -W 2 $SUBNET.1 >/dev/null"; check "second VM pings first (at .1) over eth1" 0 $?
check "the Mac's address in network.json" "$SUBNET.254" \
    "$(sed -n 's/.*"host" : "\(.*\)".*/\1/p' "$HOME/Library/Application Support/SwiftVM/networks/$NET/network.json")"
check "first VM sees the second's MAC" 02:50:00:00:fa:0b \
    "$(guest "$ip_a" "ip neigh show $SUBNET.11 dev eth1" | awk '{ print $3 }')"
guest "$ip_a" "ping -c 2 -W 2 $SUBNET.254 >/dev/null"; check "first VM pings the Mac at $SUBNET.254" 0 $?
ping -c 2 -t 3 "$SUBNET.11" >/dev/null; check "the Mac pings the second VM" 0 $?
guest "$ip_a" "ping -c 2 -W 1 $ip_b >/dev/null"; check "NAT still isolates the guests" 1 $?

"$SWIFTVM" stop "$A" --force 2>/dev/null
check "network stays up with one VM left" up "$("$SWIFTVM" network status "$NET")"
guest "$ip_b" "ping -c 2 -W 2 $SUBNET.254 >/dev/null"; check "second VM still reaches the Mac" 0 $?
"$SWIFTVM" stop "$B" --force 2>/dev/null
end=$((SECONDS + 20))
while [ "$("$SWIFTVM" network status "$NET")" = up ] && [ $SECONDS -lt $end ]; do sleep 1; done
check "network is gone after both VMs stopped" down "$("$SWIFTVM" network status "$NET")"

echo
if [ $failures -eq 0 ]; then echo "all passed"; else echo "$failures failed"; fi
exit $((failures > 0))
