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
| `swiftvm ip <bundle> [--wait S]` | Print the VM's NAT address; with `--wait`, poll until it has one. |
| `swiftvm create <source> <bundle>` | Clone a bundle or an unpacked box into a new bundle. |
| `swiftvm configure <bundle> [options]` | Change `--cpus N`, `--memory-gb N` or `--disk-sync automatic\|fsync\|none`. |
| `swiftvm destroy <bundle>` | Delete a stopped bundle. |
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

`destroy` refuses a running bundle and any path without a `Disk.img`,
so a mistyped path cannot delete an unrelated directory.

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
The PROFINET NIC is left out, because its hub only links VMs inside one process,
and so is a bridged NIC, which needs an entitlement the CLI does not have.

## Running in one place at a time

The app and the CLI share a lock file, `swiftvm.lock` in the bundle.
Whichever runs the VM holds it, and the other refuses to start the bundle.
This prevents two processes from opening the same `Disk.img`,
which would corrupt it.
The lock is released when the VM stops or its process exits,
even if it is killed.

See [vm-bundles.md](vm-bundles.md) for all files in a bundle.
