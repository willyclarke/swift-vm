# SwiftVM private networks — specification

Status: implemented (phases 1–5) · Date: 2026-12-23

## 1. Goal

Let VMs talk to each other directly, on named private networks,
whichever process runs them: app windows,
`swiftvm` CLI processes and Vagrant machines.
Today every VM has only Apple's NAT network,
which isolates guests from each other (each VM is a `PRIVATE` member of
`bridge100`).
The only guest-to-guest link is the PROFINET hub,
which works only between windows of one app process.

With this feature:

```sh
swiftvm configure gw.bundle  --network bench
swiftvm configure dev.bundle --network bench
swiftvm start gw.bundle && swiftvm start dev.bundle
# in the guests, eth1 is on the "bench" network: raw Ethernet, ARP, IP all work
```

and in a Vagrantfile:

```ruby
config.vm.define("gw")  { |m| m.vm.network "private_network", ip: "172.16.22.1" }
config.vm.define("dev") { |m| m.vm.network "private_network", ip: "172.16.22.71" }
```

### Non-goals

- Connecting VMs to the physical LAN (that is bridged networking,
  which needs Apple's restricted `com.apple.vm.networking` entitlement).
- DHCP, DNS or routing services on private networks beyond what vmnet offers.
- Networks between Macs.

## 2. Spike results (macOS 26.0, Apple silicon)

A spike in the scratchpad tested macOS 26's new vmnet network API
(`vmnet_network_create`, `VZVmnetNetworkDeviceAttachment`) with a binary signed
like `swiftvm` (ad hoc, only `com.apple.security.virtualization`):

| Question | Result |
| --- | --- |
| Extra entitlement or root needed? | No. Host-only and shared networks are created without either. |
| Shareable between processes? | Yes. `vmnet_network_copy_serialization` returns an XPC dictionary with one 120-byte `networkSerialization` data value; another process rebuilds the network from those bytes with `vmnet_network_create_with_serialization`. No XPC connection is needed: the bytes can go through a file. |
| Guests reach each other? | Yes. Two VMs in separate processes got a second NIC on a new bridge (`bridge101`) whose members are not `PRIVATE`. ARP resolved and ping worked both ways (under 1 ms). |
| Raw Ethernet? | Yes. Broadcast frames with EtherType 0x8892 (PROFINET) sent with an `AF_PACKET` socket arrived intact. |
| Is the Mac on the network? | In host mode, yes: the bridge gets the subnet's `.1` address (192.168.128.1 in the spike). |
| Lifetime | The network lives as long as the creating process's `vmnet_network_ref`. When the creator exited, the bridge disappeared and the attached VMs lost the link, although their processes and their deserialized references were still alive. Deserializing still "succeeds" after the creator is gone, so it is not a liveness check. |
| Availability | macOS 26 and later (`API_AVAILABLE(macos(26.0))`). |

Consequences for the design:

- No custom Ethernet switch is needed: vmnet does the switching.
- Each network needs a long-lived **owner process** that created it and keeps it
  alive while any VM uses it.
- On macOS 14 and 15 the feature is not available;
  the app keeps today's in-process hub there (section 8).

## 3. Concepts

- A **network** has a name (`bench`, `vagrant-3f2a9c`):
  lowercase letters, digits and `-`, at most 40 characters.
  Names are global for the user on this Mac:
  two VMs that name the same network are on the same segment.
- A VM attaches to zero or more networks.
  Each attachment is one extra virtio NIC with a fixed MAC,
  added after the NAT NIC, so the first private network is `eth1` in the guest,
  the second `eth2`, and so on.
- A network is created on demand when the first VM attaches,
  and removed when the last one detaches.
  There is no separate "create network" step for users.

## 4. The owner process

### 4.1 Command

```text
swiftvm network serve <name> [--subnet CIDR] [--dhcp]
```

Runs in the foreground: creates the vmnet network in **host mode** (no NAT to
the internet), writes its serialization, keeps it alive while it is used,
then exits.
Normally it is started automatically (4.3), not by hand.

Defaults: DHCP off (guests use static addresses; PROFINET devices do),
router advertisement off (no surprise IPv6 addresses on `eth1`),
subnet chosen by vmnet (a free /24 under 192.168/16).
`--subnet` picks the subnet, for example `172.16.22.0/24`;
the Mac takes the **last** usable address (`172.16.22.254`),
so low addresses such as `.1` stay free for a gateway or controller VM.
(vmnet gives the Mac exactly the address passed to
`vmnet_network_configuration_set_ipv4_subnet`, so the owner passes that one,
not the network address.)
On a subnet that vmnet chose, the Mac is at the first address (`.1`):
that is vmnet's own choice.
`network.json` records the Mac's address as `host`.
`--dhcp` turns on vmnet's DHCP server.

Host mode keeps the Mac on the network,
which is useful for debugging (`ping`, `tcpdump -i bridge101` on the Mac).
Isolation from the Mac (vmnet's isolation key) is a possible later option.

### 4.2 State directory

`~/Library/Application Support/SwiftVM/networks/<name>/`:

| File | Purpose |
| --- | --- |
| `owner.lock` | `flock(LOCK_EX)` held by the owner process for its whole life. Source of truth for "network is up". |
| `users.lock` | Every process with a VM on the network holds `flock(LOCK_SH)` on it while the VM runs. The owner uses it to see whether anyone is left. |
| `network.bin` | The 120-byte serialization, written by the owner after `vmnet_network_create` succeeds. |
| `network.json` | Name, subnet, the Mac's address (`host`), DHCP, owner pid, creation time. Written with `network.bin`; read by `swiftvm network list` and the app. |
| `owner.log` | Output of an automatically started owner. |
| `members/<pid>-<id>.json` | One per attached client: its pid and what it attaches (the bundle path). The client holds `flock(LOCK_EX)` on it and deletes it when it detaches; a file without a lock whose pid is gone is a leftover and is removed by the next reader. |

Locks are used exactly as for bundles (`swiftvm.lock`):
they cannot go stale, and the kernel releases them when a process dies.

### 4.3 Attaching (client side)

A process that starts a VM on network `N`:

1. Takes `LOCK_SH` on `users.lock` and keeps it for the VM's lifetime.
   Taken **first**, so an owner that is about to exit sees the user and stays
   (4.4).
2. If `owner.lock` is free, starts `swiftvm network serve N` detached
   (`posix_spawn`, own session, output to `owner.log`),
   like `swiftvm start` does for VMs.
   Two clients racing both spawn; the loser's owner finds `owner.lock` taken and
   exits at once.
3. Waits (up to 10 s) until `owner.lock` is held and `network.json` names the
   current owner pid, then reads `network.bin` and calls
   `vmnet_network_create_with_serialization`.
   Checking the owner pid matters: a `network.bin` left by a previous owner
   deserializes "successfully" into a dead network (section 2).
4. Adds a `VZVirtioNetworkDeviceConfiguration` with
   `VZVmnetNetworkDeviceAttachment(network:)` and the attachment's MAC.

The client releases `users.lock` when the VM stops or its process exits.

### 4.4 Owner lifetime

The owner:

1. Takes `owner.lock` (exit 4 if held: another owner serves the network).
2. Deletes any old `network.bin` / `network.json`, creates the network,
   writes both files.
3. Every 2 s tries `LOCK_EX | LOCK_NB` on `users.lock`.
   If it succeeds, nobody uses the network: it releases the lock,
   and if that stays true for a grace period (10 s,
   so a `vagrant reload` does not tear the network down),
   it removes `network.bin`/`network.json` and exits,
   which tears the network down.
4. On `SIGTERM`, exits at once (`swiftvm network stop N`);
   VMs on the network lose the link.

### 4.5 Commands

| Command | Behaviour |
| --- | --- |
| `swiftvm network serve <name> [--subnet CIDR] [--dhcp]` | Owner process (above). |
| `swiftvm network list` | Networks with an owner, one per line, tab-separated: name, subnet, `used` or `idle`, owner pid. (`flock` cannot count holders, so there is no user count.) |
| `swiftvm network status <name>` | `up` or `down`. |
| `swiftvm network members <name>` | Attached processes, one per line, tab-separated: pid, then the bundle path (`swiftvm network attach` for a diagnostic client). |
| `swiftvm network stop <name>` | Stop the owner (VMs on it lose the link). |
| `swiftvm network attach <name> [--subnet CIDR] [--dhcp] [--hold S]` | Diagnostic: join as a client without a VM, print the subnet, and count as a user for `S` seconds (default: until a signal). |

`SWIFTVM_NETWORKS_DIR` overrides the state directory (4.2), for tests.

Settings from `--subnet`/`--dhcp` belong to the network, not to a VM.
A VM's attachment can carry them (5.1);
the first attachment that starts the owner decides,
and a later one with different settings gets a warning on stderr.

## 5. VM configuration

### 5.1 Config.json

New field, replacing `profinetEnabled` / `profinetMAC`:

```json
"networks": [
  { "name": "bench", "mac": "02:50:00:00:22:01", "subnet": "172.16.22.0/24" }
]
```

- `mac` is generated (locally administered,
  random) when the attachment is added and not given, then kept,
  so guests can pin configuration to it.
- `subnet` and `dhcp` are optional network settings,
  used if this VM starts the owner.
- `VMBundle.clone(from:)` gives every attachment of the clone a new random MAC,
  so a clone and its source do not clash on a shared network.
- Migration: a config with `profinetEnabled: true` loads as one attachment
  `{ "name": "profinet", "mac": <profinetMAC> }`.
  The old keys are no longer written.

### 5.2 VMConfigurationBuilder

For each attachment, in order:

- **macOS 26+:** attach through 4.3 (app and CLI alike).
  The builder gets the networks from a `PrivateNetworkClient` that also holds
  the `users.lock` handles; the caller (VM runner or `VirtualMachineManager`)
  keeps the client alive for the VM's lifetime.
- **macOS 14–15, app:** the existing in-process hub,
  generalised to one hub per network name.
  Only VMs in the same app process share it, as today.
- **macOS 14–15, CLI:** skipped with a warning on stderr.

The headless rule "PROFINET NIC skipped" from the Vagrant spec goes away on
macOS 26.

### 5.3 CLI

```text
swiftvm configure <bundle> --network NAME[,mac=MAC][,subnet=CIDR][,dhcp[=on|off]]   (repeatable)
swiftvm configure <bundle> --no-network NAME
swiftvm configure <bundle> --no-networks
```

`--network` adds or updates one attachment; `--no-network` removes one.
Settings that an update does not mention are kept, the MAC included.
Removals are applied before additions.
A `subnet` that overlaps the NAT subnet is refused here already.

## 6. App

- The hardware card's "PROFINET L2 link (eth1)" section becomes "Private
  networks": a list of attachments (name, MAC) with add/remove, and a note that
  guests see them as `eth1`, `eth2`, ...
- On macOS 14–15 the section explains that networks only link VMs in this app
  process.
- The app embeds the `swiftvm` binary as `SwiftVM.app/Contents/Helpers/swiftvm`
  and uses it to start owners.
  The build phase "Embed swiftvm Helper" (`scripts/embed-cli.sh`) runs
  `make cli`, copies the binary and signs it with the app's identity,
  with the hardened runtime when the app has it (needed for notarization,
  `make dmg` / `make notarize`).
  The helper is built for the Mac's own architecture only.
- A VM whose app and owner are signed differently still works:
  tested with an ad hoc signed app and helper with different identifiers.
- If the helper is missing, a VM with private networks does not start,
  and the error says why.
- The section has no fields for subnet and DHCP;
  values set with `swiftvm configure` are kept.
- The Howto topic "PROFINET L2 Link (eth1)" becomes "Private Networks",
  keeping the PROFINET examples.

## 7. Vagrant

`config.vm.network "private_network"` maps to an attachment:

```ruby
m.vm.network "private_network", ip: "172.16.22.1"                       # netmask 24 by default
m.vm.network "private_network", ip: "172.16.22.1", netmask: 24, swiftvm__network: "bench"
m.vm.network "private_network", type: "dhcp"
```

- Network name: `swiftvm__network` if given,
  else `vagrant-<first 8 hex of SHA-256 of the project root and the subnet>`,
  so machines of one Vagrantfile on the same subnet share a network,
  and other subnets and other projects get their own.
  (DHCP networks without a name share one per project.)
- Subnet: derived from the static `ip`/`netmask`,
  so the Mac's address (the last usable one, 4.1) is on the same subnet.
  An `ip` that is the network, broadcast or Mac's address is a configuration
  error, reported before the machine is touched.
- MAC: derived from the machine id, the network name and the NIC's position,
  so it stays the same across `reload` without stored state.
- New action `PrepareNetworks` (before `Configure`):
  computes the attachments and replaces the bundle's with
  `swiftvm configure --no-networks --network ...`.
  A machine that never had a private network does not call these options,
  so it still works with an older `swiftvm`.
- New action `ConfigureGuestNetworks` (after `WaitForCommunicator`):
  calls the guest's `configure_networks` capability,
  or fails with an error naming the guest if it has none.
  `auto_config: false` on a network skips it.
- The plugin adds Void Linux as a guest (a child of Vagrant's Linux guest) with
  that capability: it finds each NIC by MAC,
  writes a block to `/etc/dhcpcd.conf` (`interface eth1` /
  `static ip_address=172.16.22.1/24` / `nogateway`), has dhcpcd apply it,
  and removes other IPv4 addresses from the NIC.
  This also settles open question 7: no link-local address remains.
- `forwarded_port` and `public_network` stay unsupported (warning).

## 8. ProfinetSwitch

Kept for macOS 14–15 in the app (section 5.2),
generalised from one global hub to one hub per network name.
On macOS 26 it is not used.
Its file-handle attachment code stays as is.

## 9. Implementation phases

1. **Owner and client.**
   `NetworkStore` (state directory, locks),
   `swiftvm network serve|list|status|stop`, `PrivateNetworkClient`.
   *Done when:* a test program attaches twice from two processes,
   the owner starts on demand, and exits 10 s after the last user is gone.
2. **VMs on networks (CLI).**
   `networks` in `VMConfig` with migration,
   builder support, `swiftvm configure --network`.
   Until phase 3 the app always uses the in-process hub (one per network name).
   *Done when:* two `swiftvm` VMs on network `bench` ping each other over `eth1`
   and exchange EtherType 0x8892 frames,
   and the network disappears after both stop.
3. **App.**
   UI section, embedded helper, macOS 14–15 fallback.
   *Done when:* an app VM and a CLI VM on the same network ping each other,
   and quitting the app leaves the CLI VM's link up.
4. **Vagrant.**
   `private_network`.
   *Done when:* the two-machine Vagrantfile in section 1 comes up and `gw` pings
   `dev` at 172.16.22.71; `vagrant reload` keeps the addresses.
5. **Docs.**
   `docs/networks.md`, CLI and Vagrant docs, Howto, `CLAUDE.md`;
   remove the "machines cannot reach each other" limitation where it no longer
   applies.

## 10. Test plan

- Owner: start on first attach; second client reuses it;
  concurrent first attaches start one owner;
  owner exits after the grace period;
  `SIGKILL` of the owner is detected by the next attach (stale `network.bin` not
  used).
- Data path: ping both ways; ARP entries show the configured MACs;
  EtherType 0x8892 broadcast and unicast frames arrive (`tcpdump -e`);
  Mac reaches the guests, and they reach it at `host` from `network.json`.
- Isolation: VMs on different networks cannot reach each other;
  NAT still isolates guests from each other.
- App + CLI on one network; app quit does not affect CLI VMs.
- Migration: an existing bundle with `profinetEnabled: true` boots with `eth1`
  on network `profinet`.
- Vagrant: two-machine project; two projects get different networks;
  `swiftvm__network` joins them.
- macOS 14–15 (if a machine is available): app fallback hub works;
  CLI warns and skips.

## 11. Open questions

1. **Owner entitlement.**
   *Answered in phase 1.*
   `swiftvm network serve` needs `com.apple.security.virtualization`:
   without it `vmnet_network_create` fails with status 1002.
   A client without the entitlement can still deserialize a network.
2. **Subnet collisions.**
   *Partly answered in phase 1.*
   A subnet that another private network has is refused (status 1001),
   and `serve` reports it.
   vmnet itself accepts the NAT subnet (192.168.64.0/24) while no NAT VM runs,
   so `serve` and the client refuse it themselves (exit 1):
   any `--subnet` that overlaps 192.168.64.0/24 or a subnet the Mac has an
   address on (a non-default NAT subnet while a NAT VM runs, the LAN,
   other private networks in use).
   A non-default NAT subnet is not detected while no NAT VM runs:
   its setting is readable only by root.
3. **Sleep and wake.**
   Whether networks and attached NICs survive the Mac sleeping.
4. **Limits.**
   How many networks and attachments vmnet allows.
5. **Isolated mode.**
   Whether to offer networks without the Mac (vmnet's isolation key) for test
   benches that must not see host traffic.
6. **The Mac's address and `.1`.**
   *Found in phase 2; decided.*
   With `--subnet` the Mac is at the last usable address (4.1),
   so guests can use `.1` as in the examples of sections 1 and 7.
   Still open: a subnet that vmnet chose has the Mac at `.1`,
   and with `--dhcp` it is not tested which addresses vmnet hands out.
7. **Link-local addresses.**
   *Found in phase 2.*
   With DHCP off, `dhcpcd` in a Void guest gives `eth1` a 169.254.x.x address
   next to the static one.
   Phase 4's guest configuration should turn that off for the interface.
