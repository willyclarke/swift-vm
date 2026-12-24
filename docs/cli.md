# The swiftvm command-line tool

`swiftvm` runs VM bundles without the app: no window, interact over SSH.
It is compiled from the same VM code as the app,
so a bundle made by either works in the other.
The Vagrant provider is built on it (see [vagrant.md](vagrant.md)).

## Install

```bash
make cli                                  # builds build/swiftvm
make install-cli PREFIX="$HOME/.local"    # or: sudo make install-cli  (into /usr/local/bin)
```

`make cli` compiles with `swiftc` and signs the binary ad hoc with the
`com.apple.security.virtualization` entitlement;
no Xcode project or developer account is involved.

## Commands

Bundles are always given as paths, absolute or relative.

| Command | What it does |
| --- | --- |
| `swiftvm run <bundle>` | Run in the foreground until the guest stops. |
| `swiftvm start <bundle> [--timeout S]` | Start in the background and return once the VM is running (default timeout 30 s). |
| `swiftvm stop <bundle> [--timeout S] [--force]` | Shut the guest down, powering off after the timeout (default 60 s). |
| `swiftvm status <bundle>` | Print `running`, `stopped` or `not_created`. Always exits 0. |
| `swiftvm list [directory...]` | List known VM bundles: path, then `running` or `stopped` (tab-separated). |
| `swiftvm ip <bundle> [--wait S]` | Print the VM's NAT address; with `--wait`, poll until it has one. |
| `swiftvm create <source> <bundle>` | Clone a bundle or an unpacked box into a new bundle. |
| `swiftvm configure <bundle> [options]` | Change `--cpus N`, `--memory-gb N`, `--disk-gb N`, `--disk-sync automatic\|fsync\|none` or the private networks (`--network`, `--no-network`, `--no-networks`). |
| `swiftvm destroy <bundle>` | Delete a stopped bundle. |
| `swiftvm network list` | List private networks that are up: name, subnet, `used` or `idle`, owner pid (tab-separated). |
| `swiftvm network status <name>` | Print `up` or `down`. |
| `swiftvm network members <name>` | List who is on a network, one line per process: pid, then the bundle path (tab-separated). |
| `swiftvm network stop <name>` | Stop a private network; VMs on it lose the link. |
| `swiftvm version` | Print the version. |

A typical session:

```bash
swiftvm start ~/Swift-VMs/Void.bundle
ssh me@"$(swiftvm ip ~/Swift-VMs/Void.bundle --wait 60)"
swiftvm stop ~/Swift-VMs/Void.bundle
```

`./scripts/void-linux/run.sh [name]` is a shortcut for
`swiftvm run "$HOME/<name>.bundle"` (default `Linux VM`) that builds the CLI
first if needed.

## Finding bundles

A bundle can be anywhere on disk, so `swiftvm list` works from a record of the
bundles that the app or `swiftvm` has created or used,
kept in `~/Library/Application Support/SwiftVM/bundles/`.
Bundles that have been deleted or moved drop out of the list by themselves;
a moved bundle is listed again once it has been used at its new place.

```bash
$ swiftvm list
/Users/me/Swift-VMs/Ubuntu-24.04.bundle    stopped
/Users/me/Swift-VMs/Void.bundle    running
/Users/me/project/.vagrant/machines/default/swiftvm/vm.bundle    running
```

`list` also looks for bundles directly inside the directories you give,
or inside your home directory and `~/Swift-VMs` when you give none,
and remembers the ones it finds.
So `swiftvm list /path/to/vms` picks up bundles that have not been used since
this record was introduced.

Each line is the path, a tab and the state, so paths with spaces stay intact:

```bash
swiftvm list | awk -F '\t' '$2 == "running" { print $1 }'
```

## Exit codes and output

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | Error (message on stderr) |
| 2 | Usage error |
| 3 | Not ready yet: `ip` before the guest has a DHCP lease |
| 4 | Wrong state, for example `start` on a running VM or `destroy` on a running one |

stdout carries only results (a state, an address, a version);
everything else goes to stderr.
Scripts and the Vagrant plugin rely on this.

## Starting and stopping

`start` launches `swiftvm run <bundle>` as a detached background process;
its output goes to `swiftvm.log` in the bundle.
`start` returns once the VM is running,
or reports the end of the log if it failed.

`stop` presses the guest's ACPI power button,
so a guest with `acpid` (or `elogind`) shuts down cleanly.
If the guest is still running after the timeout, `stop` powers it off.
`--force` powers off at once.
In the foreground (`run`), **Ctrl+C** works the same way:
the first press asks the guest to shut down, the second powers off.

## Cloning and configuring

`create` copies `Disk.img` (copy-on-write on APFS, so it is fast),
`NVRAM` and `Config.json`, and writes a new machine identifier.
MAC address and runtime files are not copied,
so the clone gets its own MAC and DHCP lease on first boot.
Identity inside the guest (machine-id, SSH host keys,
hostname) is part of the disk; regenerate it as described in the app's Howto
("Cloning a VM"), or use a sealed box (see
[vagrant.md](vagrant.md#building-a-box)).

`configure` changes only the options you give and keeps the rest of
`Config.json`.
Changes take effect at the next start.

`--disk-gb N` grows the disk to N GB.
The VM must be stopped (exit code 4 otherwise),
and the disk is never made smaller, because that would cut off data at its end.
The image is sparse, so a larger disk takes no space on the Mac until the guest
uses it.
The guest does not use the new space by itself:
grow the partition and the file system in the guest.
On Void Linux with the root file system (ext4) on the last partition, `vda2`:

```bash
echo ", +" | sudo sfdisk -N 2 --force /dev/vda   # grow partition 2 to the end of the disk
sudo partx -u /dev/vda                           # tell the kernel
sudo resize2fs /dev/vda2                         # grow the file system, online
```

`destroy` refuses a running bundle and any path without a `Disk.img`,
so a mistyped path cannot delete an unrelated directory.

## Private networks

VMs on NAT cannot reach each other.
To link them, put them on a private network (macOS 26 or later):

```bash
swiftvm configure gw.bundle  --network bench
swiftvm configure dev.bundle --network bench
```

Each VM gets an extra NIC (`eth1`) on the network `bench` at its next start.
The network is shared with VMs in the app and Vagrant machines that name it,
comes up with the first VM and goes away after the last one stops.
[networks.md](networks.md) has the options (`mac=`, `subnet=`,
`dhcp`), addressing and troubleshooting.

`swiftvm network serve <name>` is the process that keeps a network alive.
It is started automatically; there is no need to run it yourself.
`swiftvm network attach <name>` joins a network without a VM, for diagnostics.

## IP addresses

The NAT MAC address is stored in the bundle (`MACAddress`),
so the VM keeps its DHCP lease across reboots.
`swiftvm ip` looks it up in the Mac's `/var/db/dhcpd_leases`,
including guests whose DHCP client sends a DUID instead of the MAC (such as
Void's default dhcpcd setup).
When several leases match, the newest wins.

If a guest gets no address, see "Troubleshooting: Guest Has No Network" in
[`CLAUDE.md`](../CLAUDE.md): a connected VPN on the Mac is the usual cause.

## Headless mode

VMs started by `swiftvm` have no display, audio, keyboard,
pointer or clipboard sharing.
The guest's serial console (`hvc0`) is written to `console.log` in the bundle;
the guest kernel needs `console=hvc0` on its command line to use it.
A bridged NIC is left out, because it needs an entitlement the CLI does not
have.
Private network NICs are included on macOS 26 and later;
on macOS 14 and 15 they are left out,
because the fallback only links VMs inside one app process.

## Running in one place at a time

The app and the CLI share a lock file, `swiftvm.lock` in the bundle.
Whichever runs the VM holds it, and the other refuses to start the bundle.
This prevents two processes from opening the same `Disk.img`,
which would corrupt it.
The lock is released when the VM stops or its process exits,
even if it is killed.

See [vm-bundles.md](vm-bundles.md) for all files in a bundle.
