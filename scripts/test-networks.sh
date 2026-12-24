#!/bin/bash
# Test private networks, phase 1 (docs/networks-spec.md): owner and client.
# Needs macOS 26 and a built CLI (`make cli`). Uses its own state directory,
# so networks of real VMs are not touched. Takes about a minute.
#
#   scripts/test-networks.sh [path/to/swiftvm]
set -u

SWIFTVM="$(cd "$(dirname "${1:-build/swiftvm}")" && pwd)/$(basename "${1:-build/swiftvm}")"
[ -x "$SWIFTVM" ] || { echo "no swiftvm at $SWIFTVM; run 'make cli' first" >&2; exit 2; }

export SWIFTVM_NETWORKS_DIR="$(mktemp -d)"
NET="test-$$"
DIR="$SWIFTVM_NETWORKS_DIR/$NET"
failures=0

cleanup() {
    "$SWIFTVM" network stop "$NET" 2>/dev/null
    pkill -f "swiftvm network attach $NET" 2>/dev/null
    rm -rf "$SWIFTVM_NETWORKS_DIR"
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

status() { "$SWIFTVM" network status "$NET"; }
owner_pid() { "$SWIFTVM" network list | awk -F'\t' -v n="$NET" '$1 == n { print $4 }'; }
use() { "$SWIFTVM" network list | awk -F'\t' -v n="$NET" '$1 == n { print $3 }'; }
wait_down() {  # wait_down <seconds>: wait until the network is down
    local end=$((SECONDS + $1))
    while [ "$(status)" = up ] && [ $SECONDS -lt $end ]; do sleep 0.5; done
}

check "down before first use" down "$(status)"

# Two clients at once: both start an owner, one owner wins.
"$SWIFTVM" network attach "$NET" --hold 5 > "$SWIFTVM_NETWORKS_DIR/a.out" &
a=$!
"$SWIFTVM" network attach "$NET" --hold 8 > "$SWIFTVM_NETWORKS_DIR/b.out" &
b=$!
sleep 3
check "owner started on demand" up "$(status)"
check "one owner process" 1 "$(pgrep -f "swiftvm network serve $NET" | wc -l | tr -d ' ')"
check "network is used" used "$(use)"
first_owner="$(owner_pid)"
wait $a; check "first client exit status" 0 $?
wait $b; check "second client exit status" 0 $?
grep -q '^[0-9.]*/[0-9]*$' "$SWIFTVM_NETWORKS_DIR/a.out"
check "first client printed a subnet ($(cat "$SWIFTVM_NETWORKS_DIR/a.out"))" 0 $?
check "second client is on the same network" "$(cat "$SWIFTVM_NETWORKS_DIR/a.out")" "$(cat "$SWIFTVM_NETWORKS_DIR/b.out")"
check "network is idle after the clients left" idle "$(use)"

# A client that comes back within the grace period keeps the owner.
# It stays longer than the owner's 2 s poll, so the owner is sure to see it.
sleep 6
"$SWIFTVM" network attach "$NET" --hold 4 > /dev/null
check "same owner after reattach within grace" "$first_owner" "$(owner_pid)"

# The owner leaves about 10 s after the last user (grace 10 s + poll 2 s).
start=$SECONDS
wait_down 20
elapsed=$((SECONDS - start))
check "owner exits when unused" down "$(status)"
[ $elapsed -ge 8 ] && [ $elapsed -le 16 ]
check "owner exited after the grace period (took $elapsed s)" 0 $?
check "network files removed" "" "$(ls "$DIR" | grep '^network\.' | tr '\n' ' ')"

# A killed owner leaves stale files; the next client must not use them.
"$SWIFTVM" network attach "$NET" --hold 3 > /dev/null &
a=$!
sleep 2
killed="$(owner_pid)"
kill -9 "$killed"
wait $a
check "down after the owner was killed" down "$(status)"
check "stale network.bin left behind" network.bin "$(ls "$DIR" | grep '^network\.bin$')"
"$SWIFTVM" network attach "$NET" --hold 3 > /dev/null &
a=$!
sleep 2
new_owner="$(owner_pid)"
[ -n "$new_owner" ] && [ "$new_owner" != "$killed" ]
check "new owner after the old one was killed" 0 $?

# stop ends the owner at once, also with users.
"$SWIFTVM" network stop "$NET" 2>/dev/null
check "stop exit status" 0 $?
check "down after stop" down "$(status)"
wait $a

# Network settings: the owner's win, and a client that wants others is told.
"$SWIFTVM" network attach "$NET" --subnet 172.31.251.0/24 --hold 6 > "$SWIFTVM_NETWORKS_DIR/a.out" &
a=$!
sleep 2
check "owner uses the first client's subnet" 172.31.251.0/24 "$(cat "$SWIFTVM_NETWORKS_DIR/a.out")"
"$SWIFTVM" network attach "$NET" --subnet 172.31.252.0/24 --hold 0 2>&1 >/dev/null | grep -q 'ignoring subnet 172.31.252.0/24'
check "different subnet gives a warning" 0 $?

# Members, and a clash with a network that is up.
check "members lists the client" "$a	swiftvm network attach" "$("$SWIFTVM" network members "$NET")"
"$SWIFTVM" network attach "$NET-b" --subnet 172.31.251.0/25 --hold 0 2> "$SWIFTVM_NETWORKS_DIR/err"
check "subnet of a network that is up is refused" 1 $?
grep -q "private network \"$NET\".*swiftvm network attach (pid $a)" "$SWIFTVM_NETWORKS_DIR/err"
check "the message names the network and its member" 0 $?
[ ! -e "$DIR-b" ]
check "a failed attach leaves no state directory" 0 $?
"$SWIFTVM" network serve "$NET-c" --subnet 172.31.251.0/25 2>/dev/null
[ ! -e "$DIR-c" ]
check "a failed serve leaves no state directory" 0 $?
"$SWIFTVM" network attach "$NET" --hold 30 > /dev/null &
k=$!
sleep 1
kill -9 $k; wait $k 2>/dev/null
check "a killed client is no member" "$a	swiftvm network attach" "$("$SWIFTVM" network members "$NET")"
wait $a
check "no members after the clients left" "" "$("$SWIFTVM" network members "$NET")"
"$SWIFTVM" network stop "$NET" 2>/dev/null

"$SWIFTVM" network serve "Bad_Name" 2>/dev/null
check "invalid name is a usage error" 2 $?
"$SWIFTVM" network serve "$NET" --subnet 10.1.2.3/24 2>/dev/null
check "subnet with host bits is a usage error" 2 $?

"$SWIFTVM" network serve "$NET" --subnet 192.168.64.0/24 2> "$SWIFTVM_NETWORKS_DIR/err"
check "NAT subnet is refused by serve" 1 $?
grep -q 'overlaps 192.168.64.0/24, the NAT network' "$SWIFTVM_NETWORKS_DIR/err"
check "serve says why" 0 $?
"$SWIFTVM" network attach "$NET" --subnet 192.168.0.0/16 --hold 0 2> "$SWIFTVM_NETWORKS_DIR/err"
check "subnet containing the NAT subnet is refused by a client" 1 $?
grep -q 'overlaps 192.168.64.0/24, the NAT network' "$SWIFTVM_NETWORKS_DIR/err"
check "client says why" 0 $?
check "no owner was started for it" down "$(status)"

echo
if [ $failures -eq 0 ]; then echo "all passed"; else echo "$failures failed"; fi
exit $((failures > 0))
