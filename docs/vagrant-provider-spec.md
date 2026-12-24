# SwiftVM Vagrant provider — specification

Status: v1 implemented (phases 1–5; results in sections 9 and 11) · Branch:
`feature/vagrant-provider` · Date: 2026-12-13

## 1. Goal

Make SwiftVM usable as a Vagrant provider,
so that this works on an Apple Silicon Mac:

```sh
vagrant box add void-arm64 ./void-arm64.box
vagrant init void-arm64
vagrant up --provider swiftvm
vagrant ssh
vagrant halt
vagrant destroy
```

Two deliverables:

1. **`swiftvm`**: a command-line tool that manages VM bundles without the GUI.
2. **`vagrant-swiftvm`**: a Vagrant provider plugin (Ruby gem) that calls
   `swiftvm`.

The GUI app keeps working as it does today.
A bundle created by either side can be opened by the other.

### Non-goals for v1

- Bridged networking (needs the restricted `com.apple.vm.networking`
  entitlement).
- The PROFINET NIC.
  `ProfinetSwitch` is an in-process hub, and the CLI runs one process per VM,
  so it cannot connect CLI-started VMs.
  See section 10.
  (Since replaced by private networks,
  see [networks-spec.md](networks-spec.md).)
- virtiofs synced folders (planned as v2, section 10).
  v1 uses Vagrant's rsync.
- Suspend/resume, snapshots, `vagrant package`.
- Opening a GUI window for a Vagrant-managed VM.
- Intel Macs.
  Nothing should prevent it, but it is not tested.

## 2. Architecture

```text
Vagrantfile
   │
vagrant-swiftvm (Ruby plugin)        vagrant/vagrant-swiftvm/
   │  shells out, reads stdout + exit code
swiftvm (CLI)                        CLI/*.swift
   │  compiled together with
VMBundle.swift, VMConfigurationBuilder.swift, ProfinetSwitch.swift   (shared with the app)
   │
Virtualization.framework
```

The plugin holds no VM logic.
Everything it needs is a `swiftvm` subcommand,
so the CLI is also useful on its own and can be tested without Vagrant.

## 3. The `swiftvm` CLI

### 3.1 Build and install

- Sources in a new top-level `CLI/` directory,
  with `CLI/main.swift` as entry point.
- Built with plain `swiftc`, the same way `scripts/void-linux/run.sh` does
  today.
  No Xcode target and no Swift package, so `project.pbxproj` is not touched:

  ```make
  CLI_SOURCES := CLI/*.swift SwiftVM/VMBundle.swift \
                 SwiftVM/VMConfigurationBuilder.swift SwiftVM/ProfinetSwitch.swift
  cli:          # swiftc -O -framework Virtualization $(CLI_SOURCES) -o build/swiftvm
                # codesign --force --entitlements CLI/swiftvm.entitlements -s - build/swiftvm
  install-cli:  # copy build/swiftvm to $(PREFIX)/bin, PREFIX ?= /usr/local
  ```

- `CLI/swiftvm.entitlements` contains only `com.apple.security.virtualization`.
  Ad-hoc signing (`-s -`) is enough for this entitlement.
- No third-party dependencies: arguments are parsed by hand.
- Deployment target macOS 14, like the app.

### 3.2 Conventions

- A bundle is always given as a **path** (absolute or relative).
  The CLI never assumes `~/<name>.bundle`.
- stdout carries only the machine-readable result.
  Everything else goes to stderr.
- Exit codes:

  | Code | Meaning |
  | --- | --- |
  | 0 | Success |
  | 1 | Runtime error (message on stderr) |
  | 2 | Usage error |
  | 3 | Not ready yet, retry (`ip` before the guest has a lease) |
  | 4 | Wrong state (for example `start` on a running VM, `destroy` on a running VM) |

### 3.3 Subcommands

| Command | Behaviour | stdout |
| --- | --- | --- |
| `swiftvm create <source-dir> <bundle>` | Clone a box directory or an existing bundle into a new bundle. Uses the logic of `VMBundle.clone(from:)`: copy `Disk.img`, `NVRAM`, `Config.json`; write a fresh `MachineIdentifier`; do not copy MAC files. Fails with 1 if `<bundle>` exists. | — |
| `swiftvm configure <bundle> [--cpus N] [--memory-gb N] [--disk-sync automatic\|fsync\|none]` | Update `Config.json` through `VMBundle.loadConfig/saveConfig`. Unspecified fields keep their value. | — |
| `swiftvm run <bundle>` | Run the VM in the foreground until the guest stops. Replaces `scripts/void-linux/main.swift`. | — |
| `swiftvm start <bundle> [--timeout S]` | Start the VM in the background and return once it is running (section 3.4). Default timeout 30 s. | — |
| `swiftvm stop <bundle> [--timeout S] [--force]` | Graceful stop, then forced stop after the timeout (section 3.5). Default 60 s. Succeeds if already stopped. | — |
| `swiftvm status <bundle>` | Always exits 0. | `running`, `stopped` or `not_created` |
| `swiftvm ip <bundle> [--wait S]` | IP of the NAT interface (section 3.6). Exit 3 if there is no lease yet. With `--wait`, poll once per second until found or timed out. | `192.168.64.x` |
| `swiftvm destroy <bundle>` | Delete the bundle. Exit 4 if running. | — |
| `swiftvm version` | | version string |

### 3.4 Process model: `start` and `run`

`Virtualization.framework` needs a live process with a main run loop,
and `fork()` without `exec` is not safe in a process that has loaded Apple
frameworks.
So:

- `run` does the real work in the foreground.
- `start` launches a new instance of itself as `swiftvm run <bundle>` with
  `posix_spawn`, in its own session (`POSIX_SPAWN_SETSID`),
  stdin from `/dev/null`, stdout and stderr appended to `<bundle>/swiftvm.log`.
  It then waits until the child reports that the VM started, or exits,
  or the timeout passes.

Runtime files, all inside the bundle and never copied by `create`:

| File | Purpose |
| --- | --- |
| `swiftvm.lock` | `flock(LOCK_EX)` held by the `run` process for its whole life. This is the source of truth for "running": `status` tries a non-blocking lock. It cannot go stale and is immune to pid reuse. |
| `swiftvm.pid` | pid of the `run` process, written after it takes the lock. Used only to send signals. |
| `swiftvm.state` | Written by `run`: `starting`, then `running` after `vm.start` succeeds. `start` polls this file. Removed on exit. |
| `swiftvm.log` | Output of the background process. |
| `console.log` | Guest serial console (section 4). |

`run` in detail:

1. Take the lock.
   If it is already held, exit 4.
2. Write pid and `starting`.
3. Build the configuration with
   `VMConfigurationBuilder.build(..., headless: true)`.
4. Start the VM, write `running`.
5. On `guestDidStop`: clean up, exit 0.
   On `didStopWithError`: log, clean up, exit 1.

### 3.5 Stopping

`run` handles `SIGTERM` and `SIGINT` the same way:

1. First signal: `try vm.requestStop()`.
   This is the ACPI power button, so the guest shuts down cleanly.
   If `canRequestStop` is false, go straight to step 2.
2. `SIGUSR1`, or a second `SIGTERM`/`SIGINT`: `vm.stop()` (hard power-off).

`swiftvm stop` sends `SIGTERM`, waits for the lock to be released,
and after the timeout sends `SIGUSR1`.
With `--force` it sends `SIGUSR1` at once.
If the process is still alive 10 s after that, it sends `SIGKILL`.

This also fixes a bug in the current `main.swift`,
where Ctrl+C calls `vm.stop` although the README promises a graceful stop.

### 3.6 IP lookup

1. Read the MAC from `<bundle>/MACAddress`.
2. Parse `/var/db/dhcpd_leases` (readable without root).
   Entries look like:

   ```text
   {
       name=void
       ip_address=192.168.64.7
       hw_address=1,2:50:0:a:1b:c
       identifier=1,2:50:0:a:1b:c
       lease=0x6a3f1c2e
   }
   ```

3. Match on `hw_address`, after dropping the `1,` prefix.
   `bootpd` writes each octet **without leading zeros**,
   so compare octets as integers, not strings.
4. If several entries match, take the one with the highest `lease` value.
   The same MAC can appear on several subnets (192.168.64/65/128),
   so this matters.
5. Fallback when no Ethernet entry matches:
   guests whose DHCP client sends a DUID appear as
   `hw_address=ff,<IAID>:<DUID>`.
   dhcpcd derives the default IAID from the last four octets of the MAC,
   so match `ff,` entries on that.
   This finds existing guests that still use `duid`.
   The newest lease wins across both kinds:
   in phase 3 a guest's live ISO took a `1,` lease and its installed system
   later a `ff,` one, and preferring exact matches returned the stale address.

No match means exit 3.
The troubleshooting note in `CLAUDE.md` (VPN blocking `bridge100`) applies here
and should be mentioned in the error text when `--wait` times out.

## 4. Changes to shared code

- **`VMConfigurationBuilder.build`** gets a parameter `headless: Bool = false`.
  When true it leaves out graphics, audio, keyboard,
  pointing device and the SPICE console,
  and adds a serial port (`VZVirtioConsoleDeviceSerialPortConfiguration`)
  attached to `<bundle>/console.log`.
  Leaving out audio matters: the host audio input source would otherwise trigger
  a microphone permission prompt for a CLI tool.
  The app's call sites are unchanged.
- **PROFINET NIC in headless mode:** skipped, with one line on stderr,
  even if `profinetEnabled` is set.
  A lone hub endpoint would be useless.
- **`VMBundle`**: add URLs for the runtime files in 3.4,
  and a small lock helper.
  `clone(from:)` already copies only named files,
  so the runtime files are never cloned.
  It must tolerate a source without `MachineIdentifier` (a box).
- **GUI app takes the same lock** in `VirtualMachineManager.boot()` and
  `install()`, and shows an error if the bundle is already running under the
  CLI.
  Without this, the app and the CLI could open the same `Disk.img` at once and
  corrupt it.
- **`scripts/void-linux/`**: delete `main.swift` and `SwiftVMCLI.entitlements`.
  `run.sh` becomes a wrapper that builds the CLI if needed and calls
  `swiftvm run "$HOME/${1:-Linux VM}.bundle"`, so the README usage still works.
  The old `main.swift` had also drifted: it ignored `Config.json`.

## 5. Box format

A Vagrant box is a tar archive, optionally gzipped.
For SwiftVM it contains:

```text
metadata.json     {"provider": "swiftvm", "architecture": "arm64"}
Disk.img
NVRAM
Config.json       optional; defaults for CPU and memory
```

`MachineIdentifier`, the MAC files and the runtime files are **not** in a box.
Each machine gets its own from `create`.

`vagrant box add` unpacks this to
`~/.vagrant.d/boxes/<name>/<version>/arm64/swiftvm/`.
`swiftvm create` clones from there.
When the box and the project are on the same APFS volume the disk is copied
copy-on-write, so `vagrant up` is fast and a machine only uses space for what it
changes.

Building a box is a documented manual step in v1 (a `make box` target is
optional):

```sh
cd "My Void VM.bundle"
echo '{"provider":"swiftvm","architecture":"arm64"}' > metadata.json
tar -czf ../void-arm64.box metadata.json Disk.img NVRAM Config.json
```

`Disk.img` is a sparse file.
Whether macOS `bsdtar` keeps it sparse through create and extract must be
checked (open question 1).
Until then, build boxes from a small disk (8 or 16 GB).

## 6. Guest requirements

A new script `postinstall/void-linux/vagrant.sh` prepares a guest to be a box.
It is separate from `postinstall.sh` (the desktop setup) and does not need it.

1. Install `openssh`, `sudo`, `rsync`; enable `sshd` and `dhcpcd`.
2. Create user `vagrant` with password `vagrant`.
3. `/etc/sudoers.d/vagrant`: `vagrant ALL=(ALL) NOPASSWD: ALL`.
4. Put Vagrant's public insecure keys in `~vagrant/.ssh/authorized_keys` (mode
   600, directory 700).
   Vagrant replaces them with a per-machine key on first `up`.
5. `sshd_config`: `UseDNS no`.
6. **`/etc/dhcpcd.conf`: use `clientid`, not `duid`.**
   Clones of one box share the same DUID.
   With `duid`, `bootpd` can hand two clones the same address.
   With `clientid` the lease follows the MAC, which is unique per clone.
7. Make the power button shut the guest down:
   enable `acpid` (or `elogind`, which the desktop setup already enables).
   Needed for `requestStop`.
8. Recommended: regenerate SSH host keys and `/etc/machine-id` on first boot.
   *Done in phase 3* through a one-shot block in `/etc/rc.local`,
   armed by sealing.
   Before sealing, delete `/var/cache/xbps/*`, `sync`, then `fstrim`:
   the virtio disk supports discard,
   so freed blocks become holes in `Disk.img` again (2.5 GB → 815 MB for a
   minimal guest).
   Without `sync`, blocks freed by recent deletes are skipped.
9. **Remove virtiofs entries from `/etc/fstab`, or mark them `nofail`.**
   A machine made from the box has no shared folders,
   and a missing virtiofs tag stops boot before networking starts:
   no DHCP lease, nothing on the console.
   Found in phase 1 with a clone of a desktop Void guest whose fstab mounted
   three shares.

## 7. The Vagrant plugin

### 7.1 Layout

```text
vagrant/vagrant-swiftvm/
  vagrant-swiftvm.gemspec
  lib/vagrant-swiftvm.rb
  lib/vagrant-swiftvm/plugin.rb     registers provider and config
  lib/vagrant-swiftvm/config.rb
  lib/vagrant-swiftvm/provider.rb
  lib/vagrant-swiftvm/driver.rb     the only file that runs `swiftvm`
  lib/vagrant-swiftvm/action.rb     action chains
  lib/vagrant-swiftvm/action/*.rb   one class per step
  locales/en.yml
```

Install for development: `gem build`,
then `vagrant plugin install ./vagrant-swiftvm-0.1.0.gem`.

### 7.2 Provider configuration

```ruby
config.vm.provider "swiftvm" do |v|
  v.cpus      = 4            # default: keep the box's Config.json
  v.memory_gb = 8            # whole GB, because VMConfig.memoryGB is an Int
  v.disk_gb   = 32           # grow only; also grows the guest's root file system (added in 0.3.0)
  v.disk_sync = "fsync"      # automatic | fsync | none
  v.cli       = "swiftvm"    # path to the CLI; default looks in PATH
end
```

### 7.3 Provider

- Box format: `swiftvm`.
  The provider is only usable on macOS with the CLI found.
- Bundle path: `<machine.data_dir>/vm.bundle`.
  It is derived, never stored, so a project directory can be moved.
- `machine.id`: a UUID set after `create`, cleared after `destroy`.
- `state`: `not_created` if `machine.id` is nil, otherwise `swiftvm status`.
  If the CLI answers `not_created` while an id exists, clear the id.
- `ssh_info`: nil unless running.
  Otherwise host from `swiftvm ip`, port 22.
  Nil on exit 3, which makes Vagrant keep waiting.

### 7.4 Action chains

| Command | Chain |
| --- | --- |
| `up` | ConfigValidate → HandleBox → *Create* (if not created: `swiftvm create`, set id) → Provision → SyncedFolders → *Configure* (`swiftvm configure`) → *Start* (`swiftvm start`) → *WaitForIP* (`swiftvm ip --wait`) → WaitForCommunicator → SetHostname |
| `halt` | if running: GracefulHalt (guest shutdown over SSH) → *Stop* (`swiftvm stop`; `--force` for `halt -f`) |
| `destroy` | DestroyConfirm → *Stop* forced → *Destroy* (`swiftvm destroy`, clear id) → ProvisionerCleanup |
| `ssh`, `ssh -c` | check running → SSHExec / SSHRun |
| `provision` | check running → Provision |
| `reload` | halt chain → up chain |

Names in italics are classes in this plugin; the rest are Vagrant built-ins.

Synced folders: nothing provider-specific in v1,
but Vagrant does **not** fall back to rsync on its own.
On macOS it picks SMB first (priority 7 against rsync's 5,
and `/usr/sbin/sharing` makes it look usable),
which asks for credentials and needs `cifs-utils` in the guest.
So the box ships a `Vagrantfile` (written by `scripts/make-box.sh`) with
`config.vm.allowed_synced_folder_types = [:rsync]`.
rsync needs `rsync` in the guest (section 6).

## 8. Implementation phases

Each phase ends in a state that can be tested by itself.

1. **CLI core.**
   `CLI/`, Makefile targets, `headless` option, `run`, `start`,
   `stop`, `status`, `ip`.
   *Done when:* an existing bundle can be started in the background,
   reports `running`, gives an IP that accepts SSH,
   shuts down cleanly on `stop`, and powers off on `stop --force`.
2. **Bundle management.**
   `create`, `configure`, `destroy`; lock in the GUI app;
   retire `scripts/void-linux/main.swift`.
   *Done when:* two clones of one bundle run at the same time with different
   IPs, and the app refuses a bundle the CLI is running.
3. **Guest and box.**
   `vagrant.sh`, a first `void-arm64.box`, box instructions in the README.
4. **Plugin.**
   *Done when:* the test plan in section 9 passes.
5. **Docs.**
   README section, a Howto topic in `HelpView.swift`, update `CLAUDE.md`.

## 9. Test plan

Manual, on Apple Silicon, with one Void box.

CLI:

- `status` on a missing path, a stopped bundle and a running bundle.
- `start` twice: the second exits 4.
- `stop` on a stopped bundle exits 0.
- Kill the `run` process with `SIGKILL`:
  `status` reports `stopped` at once and `start` works again.
- `ip` with a MAC that has an octet below `0x10`.
- `destroy` on a running bundle exits 4.

Vagrant:

- `vagrant up` from a clean project; second `vagrant up` is a no-op.
- `vagrant ssh -c 'nproc; free -g'` matches `v.cpus` and `v.memory_gb`.
- Shell provisioner runs on first `up` only; `vagrant provision` runs it again.
- `/vagrant` contains the project files (rsync).
- `vagrant halt`, `vagrant up`: same IP, data kept.
- `vagrant reload` picks up a changed `v.cpus`.
- `vagrant destroy -f` removes `vm.bundle`.
- Two-machine Vagrantfile: both come up with different IPs and can ping each
  other.
- `vagrant up` with the VPN from `CLAUDE.md` connected:
  fails with a clear message inside the timeout.

*Phase 4 results (Vagrant 2.4.9, macOS 26):* everything above passes except
guest-to-guest ping.
Two machines come up with different IPs and each reaches the Mac and the
internet, but not each other: VZ NAT adds every VM to `bridge100` as a `PRIVATE`
member, and private bridge members cannot exchange frames (ARP stays
`INCOMPLETE`).
This holds for app-started VMs too and is not something the provider can change;
guest-to-guest traffic needs a shared second network (section 10).
The VPN test was not run.

## 10. Later versions

- **virtiofs synced folders.**
  A synced-folder plugin that writes `sharedFolders` into `Config.json` before
  boot and mounts `-t virtiofs <tag> <path>` in the guest.
  Faster than rsync and two-way.
  Folder changes need a `reload`.
- **PROFINET segment across processes.**
  Replace the in-process hub with a small daemon on a UNIX datagram socket (or
  `socket_vmnet`) that both the app and CLI VMs attach to.
  This would let a Vagrantfile describe a multi-VM PROFINET test bench.
  It would also give Vagrant machines the guest-to-guest network that NAT does
  not (section 9), e.g. as a `config.vm.network "private_network"` mapped to
  that segment.
  *Done differently:* private networks on macOS 26's vmnet API,
  see [networks-spec.md](networks-spec.md) and [networks.md](networks.md).
- `vagrant suspend`/`resume` through `saveMachineStateTo` /
  `restoreMachineStateFrom`.
- `swiftvm package` and `vagrant package`.
- `v.gui = true` to open the VM in the app.

## 11. Open questions

1. **Sparse `Disk.img` in a box.**
   Does `tar -czf` then `vagrant box add` keep the file sparse on APFS?
   Check with `du -h` against `ls -lh` after adding the box.
   If not, compress `Disk.img` separately inside the box and expand it in
   `create`.
   *Phase 3 finding:* yes.
   A 16 GB `Disk.img` holding 200 MB packed to a 208 MB box
   (`scripts/make-box.sh`), and macOS `tar -x` (bsdtar,
   which `vagrant box add` uses) restored it as 16 GB apparent,
   200 MB on disk, byte-identical.
2. **`requestStop` on a generic EFI Linux guest.**
   Confirm that Void reacts to it with `acpid`.
   If not, `vagrant halt` still works through GracefulHalt over SSH,
   and `swiftvm stop` falls back to a forced stop after the timeout.
   *Phase 1 finding:* the existing Void guest (no `vagrant.sh` yet) ignores the
   power button; `swiftvm stop` fell back to power-off after the timeout as
   designed.
3. **`hw_address` with `clientid`.**
   Confirm the lease entry format on the current macOS version,
   including after the `duid` to `clientid` change.
   *Phase 1 finding:* the existing Void guest uses `duid`,
   and its lease has `hw_address=ff,11:7:b8:a2:0:1:0:1:...` for MAC
   `6a:16:11:07:b8:a2`; the IAID (`11:07:b8:a2`) is the MAC's tail.
   Clones sharing a DUID therefore still differ in IAID,
   which weakens the case for item 6 of section 6.
   Keep `clientid` anyway: it does not depend on dhcpcd's IAID default.
4. **Serial console.**
   Confirm the guest kernel prints to `hvc0` by default,
   or add `console=hvc0` to the box's GRUB config.
   *Phase 1 finding:* `console.log` stays empty for the existing Void guest,
   so the box needs `console=hvc0`.
5. **Stale lease right after `start`.**
   `swiftvm ip` can answer with the previous boot's lease before the guest has
   renewed it (seen in phase 3: the first boot after sealing moved from a `duid`
   lease to a `clientid` one with another address).
   Vagrant calls `ssh_info` again while WaitForCommunicator retries,
   so it should recover; verify in phase 4.
   Possible fix: prefer leases whose grant time (`lease` minus bootpd's lease
   time, 86400 s by default) is after the run started.
   *Phase 4:* not hit.
   With `clientid` a machine keeps its address across `halt`/`up` and `reload`,
   so the first answer is already right;
   left open for guests that change client identifier between boots.
6. **Memory unit.**
   `memory_gb` is unusual for Vagrant (other providers use MB).
   Alternative: change `VMConfig` to MB with a migration.
   Kept as GB for v1.
