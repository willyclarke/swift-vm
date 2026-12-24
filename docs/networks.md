# Private networks

Apple's NAT network gives every VM internet access,
but isolates guests from each other.
A **private network** is a named, isolated Ethernet segment:
every VM that names it gets an extra NIC on it,
whichever process runs the VM: an app window,
a `swiftvm` process or a Vagrant machine.
IP, ARP and raw Ethernet frames (such as PROFINET,
EtherType 0x8892) all cross it.

Private networks need macOS 26 or later.
They need no extra entitlement and no root access.
On macOS 14 and 15 see [Older macOS](#older-macos).

The design and test results are in [networks-spec.md](networks-spec.md).

## Quick start

```bash
swiftvm configure gw.bundle  --network bench
swiftvm configure dev.bundle --network bench
swiftvm start gw.bundle
swiftvm start dev.bundle
```

In each guest the NAT NIC stays `eth0` and the private network is `eth1`.
Give the NICs addresses in the guests:

```bash
sudo ip addr add 172.16.22.1/24 dev eth1 && sudo ip link set eth1 up    # gw
sudo ip addr add 172.16.22.71/24 dev eth1 && sudo ip link set eth1 up   # dev
ping -c3 172.16.22.71                                                   # from gw
```

In the app, click **+** next to **Private networks** in Hardware Config and type
the same network name on each VM.
In a Vagrantfile, use `private_network` (see
[vagrant.md](vagrant.md#private-networks)), which also sets the guest's address.

## Networks

A network is identified by its name: lowercase letters, digits and `-`,
at most 40 characters.
There is nothing to create: the network comes up when the first VM that names it
starts, and goes away about 10 seconds after the last one stops.

A VM can be on several networks.
The NICs come after the NAT NIC in the order they are listed,
so they are `eth1`, `eth2`, … in a Linux guest.

Each NIC has a fixed MAC address, random unless you choose one,
so a guest can tie its configuration to it.
A clone gets new MAC addresses.

## Configuring a VM

```bash
swiftvm configure <bundle> --network NAME[,mac=MAC][,subnet=CIDR][,dhcp[=on|off]]
swiftvm configure <bundle> --no-network NAME
swiftvm configure <bundle> --no-networks
```

`--network` adds a NIC on the network,
or updates the one already on it; settings you leave out are kept.
The option can be repeated.
Removals are applied first, so `--no-networks --network a --network b` sets the
list to exactly `a` and `b`.
Changes take effect at the next start.

| Setting | Meaning |
| --- | --- |
| `mac=MAC` | The NIC's MAC address, for example `02:50:00:00:22:01`. |
| `subnet=CIDR` | The network's IPv4 subnet, for example `172.16.22.0/24` (prefix /8 to /29). |
| `dhcp` | Let the Mac hand out addresses on the network. |

`subnet` and `dhcp` describe the network, not the NIC.
They apply when the VM is the one that brings the network up;
a VM that joins a running network with other settings gets a warning and uses
the network as it is.
Without `subnet`, macOS picks a free one.

A subnet is refused if it overlaps the NAT subnet (192.168.64.0/24) or a subnet
the Mac is already on, such as the LAN.

The settings are stored in the bundle's `Config.json` under `networks`.

## Addresses

Without `dhcp`, guests configure their own addresses, as in the quick start.
`ip addr add` works in every Linux guest,
but the address is gone after a reboot.
Making it permanent is done in the guest's own network configuration,
which differs between distributions (dhcpcd on Void Linux,
netplan on Ubuntu, NetworkManager on many desktops).
On Void Linux, add the NIC to `/etc/dhcpcd.conf` and restart the service:

```bash
sudo tee -a /etc/dhcpcd.conf <<'EOF'

interface eth1
static ip_address=172.16.22.1/24
nogateway
EOF
sudo sv restart dhcpcd
```

The way that is the same in every guest is `dhcp`:
with it the Mac hands out the addresses and the guest's DHCP client configures
the NIC, with nothing to set up in the guest.
The addresses are then not fixed, so use it when you do not need to know them in
advance.

The Mac is on every private network too, so guests can reach services on it.
With a chosen subnet the Mac takes the last usable address (`172.16.22.254` in
`172.16.22.0/24`), which leaves `.1` free for a guest.
When macOS picks the subnet, the Mac is at `.1`.

Private networks have no route to the internet;
guests keep using the NAT NIC for that.
Do not set a default gateway on a private network NIC.

## Inspecting networks

| Command | What it does |
| --- | --- |
| `swiftvm network list` | List networks that are up: name, subnet, `used` or `idle`, owner pid (tab-separated). |
| `swiftvm network status <name>` | Print `up` or `down`. |
| `swiftvm network members <name>` | List who is on a network, one line per process: pid, then the bundle path (tab-separated). |
| `swiftvm network stop <name>` | Stop a network now. VMs on it lose the link. |

The state of each network is in
`~/Library/Application Support/SwiftVM/networks/<name>/`.
`network.json` there has the subnet and the Mac's address (`host`),
and `owner.log` has the owner's output.

On the Mac, a private network is a bridge interface (`bridge101` and up):
`ifconfig` shows it with the VMs' `vmenet` members.

## How it works

A private network is a vmnet host-mode network,
which lives only as long as the process that created it.
So each network has a small **owner process**, `swiftvm network serve <name>`.
The first VM that needs the network starts it,
and it exits once no VM has used the network for about 10 seconds.
The owner does not depend on what started it:
quitting the app leaves a network up as long as other VMs use it.

The app starts the owner from a copy of `swiftvm` inside the app bundle
(`Contents/Helpers/swiftvm`), so the app works without the CLI installed.

## Older macOS

On macOS 14 and 15 a private network only links VMs that run as windows of the
same app process (open the second VM with **File ▸ New Window**, ⌘N).
VMs started by `swiftvm` leave the NIC out, with a line on stderr.
The Mac is not on the network.

## Troubleshooting

- **No `eth1` in the guest.**
  Check `networks` in the bundle's `Config.json`, and restart the VM:
  changes apply at the next start.
  For a VM started with `swiftvm start`, read `swiftvm.log` in the bundle.
- **The VM does not start: the subnet is refused.**
  The subnet overlaps the NAT subnet,
  one of the Mac's own networks (the message names the interface) or another
  private network that is up.
  In the last case the message names that network and the VMs on it;
  `swiftvm network members <name>` lists them too.
  Choose another subnet, join that network by its name, or stop those VMs.
- **Guests cannot ping each other.**
  Check that both name the same network (`swiftvm network list` shows it as
  `used`), that the addresses are in the same subnet,
  and that the guests' firewalls allow the traffic.
- **A guest has a 169.254 address on the NIC.**
  Its DHCP client found no server and fell back to a link-local address.
  This is harmless, and it also shows up next to an address set by hand:

  ```text
  eth1    UP    169.254.181.172/16 172.16.22.69/24 fe80::3cf6:9711:a1a0:ba10/64
  ```

  The static address works.
  To get rid of the 169.254 address,
  make the static address permanent in the guest's network configuration (see
  [Addresses](#addresses)), or turn `dhcp` on for the network.
- **Settings did not change.**
  `subnet` and `dhcp` apply when the network comes up.
  Stop all VMs on it (or run `swiftvm network stop <name>`) and start them
  again.
