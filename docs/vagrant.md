# Vagrant

[Vagrant](https://developer.hashicorp.com/vagrant) is a command-line tool from
HashiCorp for creating and managing development VMs from a text file.
A `Vagrantfile` in your project describes the machine (base image,
CPUs and memory, provisioning scripts, shared folders),
and `vagrant up` builds it the same way on every run,
`vagrant ssh` logs into it, and `vagrant destroy` throws it away.
The base image is a **box**: a packaged,
pre-installed disk that each machine starts from.
Vagrant drives the actual virtualization through a **provider** plugin.

SwiftVM's provider is the `vagrant-swiftvm` plugin in
`vagrant/vagrant-swiftvm/`.
It holds no VM logic: every step calls the [`swiftvm` CLI](cli.md).
The design and test results are in
[vagrant-provider-spec.md](vagrant-provider-spec.md).

## Set up

You need a box first; see [Building a box](#building-a-box) below.
Then, from the repository:

```bash
brew install vagrant
make install-cli PREFIX="$HOME/.local"                  # swiftvm on your PATH
make plugin                                             # builds the gem, runs `vagrant plugin install`
vagrant box add --name void-arm64 build/void-arm64.box
```

If `swiftvm` is not on your PATH, set `v.cli` in the Vagrantfile instead (see
below).

The plugin and `swiftvm` come from the same repository; update them together.
`vagrant up` stops with a message if `swiftvm` is older than the plugin needs
(run `make install-cli` again).

## A Vagrantfile for Void Linux

```ruby
# Vagrantfile for Void Linux (box: void-arm64, provider: swiftvm)
Vagrant.configure("2") do |config|
  config.vm.box = "void-arm64"
  config.vm.hostname = "dev"

  # Shell provisioners run as root on the first `vagrant up` (again with `vagrant provision`).
  # Void's package manager is xbps: -S syncs the repository index, -y answers yes.
  config.vm.provision "shell", inline: "xbps-install -Sy git vim nano"

  config.vm.provider "swiftvm" do |v|
    v.cpus      = 4        # default: the box's Config.json
    v.memory_gb = 8        # whole GB; default: the box's Config.json
    # v.disk_gb = 32       # grow the disk; default: the box's size (see "Disk size")
    v.disk_sync = "fsync"  # automatic | fsync | none
    # v.cli     = "/path/to/swiftvm"   # if swiftvm is not on PATH
    # v.ip_timeout = 120               # seconds to wait for a DHCP lease
  end
end
```

```bash
vagrant up --provider swiftvm
vagrant ssh
vagrant halt            # shuts down over SSH; `halt -f` powers off
vagrant reload          # applies changed cpus/memory_gb/disk_gb/disk_sync and networks
vagrant destroy -f
```

Each machine is a bundle at `.vagrant/machines/<name>/swiftvm/vm.bundle`,
cloned copy-on-write from the box, so `vagrant up` takes seconds and a machine
only uses disk space for what it changes.
Supported commands: `up`, `halt`, `reload`, `destroy`, `provision`,
`ssh`, `ssh-config`, `status`.

## Provider options

All options of the provider block (`config.vm.provider "swiftvm" do |v| … end`).
Every one is optional.
"The box's value" is what the box's `Config.json` says;
for a box built as described below that is 2 CPUs, 2 GB of memory,
a 16 GB disk and `automatic` disk sync.
Changes to the first four apply at `vagrant up` and `vagrant reload`.

| Option | Valid values | Default | Meaning |
| --- | --- | --- | --- |
| `v.cpus` | Whole number, 1 to the number of CPU cores of the Mac | The box's value | Number of virtual CPUs. |
| `v.memory_gb` | Whole number of GB, 1 to what the Mac allows (about its installed memory) | The box's value | Memory of the VM. |
| `v.disk_gb` | Whole number of GB, from the current disk size to 4096 | The box's value | Disk size. Only grows; see [Disk size](#disk-size). |
| `v.disk_sync` | `"automatic"`, `"fsync"`, `"none"` | The box's value | How writes reach the disk image; see below. |
| `v.cli` | A command name on `PATH`, or a path | `"swiftvm"` | The `swiftvm` tool to use. |
| `v.ip_timeout` | Number of seconds, above 0 | `120` | How long `vagrant up` waits for the VM's address on the NAT network. |

The values of `v.disk_sync`:

| Value | Meaning |
| --- | --- |
| `"automatic"` | Flushes the Mac's disk cache on every write. Safest, slowest for disk-heavy work. |
| `"fsync"` | A lighter sync. Noticeably faster for builds and package installs; small risk of data loss if the Mac crashes or loses power. |
| `"none"` | No synchronization. Fastest, but a crash of the Mac or a killed VM can corrupt the disk image. |

The options of `private_network` are in the table under [Private
networks](#private-networks).

## Disk size

A machine's disk has the size of the box's disk (16 GB for a box built as
described below) and is sparse: on the Mac it only takes the space the guest has
written, at most the disk's size.
Space the guest frees is not given back to the Mac until the guest runs
`sudo fstrim -av`.

To give a machine a larger disk, set `v.disk_gb`.
At `vagrant up` or `vagrant reload` the plugin grows the disk image and then the
root partition and file system in the guest (Linux guests with the root file
system on the disk's last partition; ext4, XFS or Btrfs).
A larger disk costs no space on the Mac until the guest uses it.

The disk only grows.
A `disk_gb` below the current size stops `vagrant up` with an error;
to get a smaller disk, destroy the machine and create it again.

On Void Linux, updates leave old packages and kernels behind.
To free the space in the guest:

```bash
sudo xbps-remove -O      # outdated packages in the cache
sudo vkpurge rm all      # kernels left by updates
```

## More than one machine

For independent environments, give each its own project directory with its own
`Vagrantfile`.
For machines that belong together, define them in one `Vagrantfile`.
Settings outside the `define` blocks apply to every machine:

```ruby
# Vagrantfile for Void Linux: two machines
Vagrant.configure("2") do |config|
  config.vm.box = "void-arm64"
  config.vm.provision "shell", inline: "xbps-install -Sy git vim nano"

  config.vm.define "web" do |m|
    m.vm.hostname = "web"
    m.vm.provider("swiftvm") { |v| v.cpus = 2; v.memory_gb = 2 }
  end

  config.vm.define "db" do |m|
    m.vm.hostname = "db"
    m.vm.provider("swiftvm") { |v| v.cpus = 4; v.memory_gb = 8 }
  end
end
```

```bash
vagrant up --provider swiftvm   # brings up web, then db
vagrant ssh web                 # commands take the machine name
vagrant halt db
vagrant destroy -f              # all machines; or `vagrant destroy -f db`
```

Each machine gets its own IP address and takes its CPUs and memory from the Mac,
so size them so the total fits.
On their NAT addresses they cannot reach each other; for that,
add a private network.

## Private networks

A `private_network` gives a machine a second NIC (`eth1`) on a [private
network](networks.md) that the machines share.
It needs macOS 26 or later and a `swiftvm` with network support
(`swiftvm network list` works).

```ruby
# Vagrantfile for Void Linux: two machines that reach each other
Vagrant.configure("2") do |config|
  config.vm.box = "void-arm64"

  config.vm.define "gw" do |m|
    m.vm.hostname = "gw"
    m.vm.network "private_network", ip: "172.16.22.1"
  end

  config.vm.define "dev" do |m|
    m.vm.hostname = "dev"
    m.vm.network "private_network", ip: "172.16.22.71"
  end
end
```

```bash
vagrant up --provider swiftvm
vagrant ssh gw -c "ping -c3 172.16.22.71"
```

The plugin adds the NIC before boot and sets the address in the guest once SSH
is up.
`vagrant reload` applies changes; MAC addresses and addresses are kept.

All options of `private_network`.
Either `ip` or `type: "dhcp"` is required:

| Option | Valid values | Default | Meaning |
| --- | --- | --- | --- |
| `ip:` | An IPv4 address, for example `"172.16.22.1"` | None | Static address of the machine. Not the subnet's last address, which is the Mac's. |
| `netmask:` | A mask (`"255.255.255.0"`) or a prefix length (`24`), from /8 to /29 | `24` | Size of the subnet. Used with `ip`. |
| `type:` | `"dhcp"` | Static (with `ip`) | Let the Mac hand out the address; use it instead of `ip`. |
| `swiftvm__network:` | A name of lowercase letters, digits and `-`, at most 40 characters | `vagrant-<hash>` | Name of the network to join. |
| `auto_config:` | `true`, `false` | `true` | With `false` the NIC is added but the guest's configuration is left alone. |

Without `swiftvm__network`, machines in one project that are on the same subnet
share a network, named `vagrant-<hash>` after the project directory and the
subnet.
Set `swiftvm__network` to share a network with another project,
with a VM in the app or with a `swiftvm` VM.

The Mac is on the network too, at the subnet's last address (`172.16.22.254`
above), so that address cannot be given to a machine.
Vagrant warns about an address ending in `.1`; here that address is free.

Configuring the guest is implemented for Void Linux (dhcpcd).
For other guests, use `auto_config: false` and set the address with a
provisioner.

## Limitations

- **Synced folders use rsync**: one-way, at `up`, `reload` and `vagrant rsync`.
  On macOS Vagrant would otherwise pick SMB, which fails in the guest,
  so the box's `Vagrantfile` sets
  `config.vm.allowed_synced_folder_types = [:rsync]`.
  virtiofs is planned.
- **Machines cannot reach each other over NAT.**
  Apple's NAT network isolates every VM on its own bridge port:
  each guest reaches the Mac and the internet, but not other guests.
  Use a [private network](#private-networks) between machines (macOS 26 or
  later).
- **`forwarded_port` and `public_network` are ignored**, with a warning.
  Reach a machine on its NAT address (`vagrant ssh-config` shows it) or on a
  private network.
- No `suspend`/`resume`, snapshots, `vagrant package` or bridged networking,
  and no GUI window for Vagrant machines.
- If `vagrant up` stops at "Waiting for the VM to get an IP address",
  check for a VPN on the Mac (see "Troubleshooting: Guest Has No Network" in
  [`CLAUDE.md`](../CLAUDE.md)).
  The guest's console log is `console.log` in the machine's bundle.

## Building a box

A box for the SwiftVM provider is a minimal guest prepared for Vagrant,
packaged with its disk.
Build it from a **fresh minimal install**,
not from a desktop VM you use: everything on the disk ends up in the box.

1. **Install a minimal guest.**
   In the app, create a new VM with a small disk (16 GB is plenty,
   and keeps the box small) and follow [Installing Void
   Linux](void-linux-install.md).
   Skip `postinstall.sh`.

2. **Copy the prep script into the guest.**
   With the guest running, serve the script from the Mac on the VM network:

   ```bash
   python3 -m http.server 8000 --bind 192.168.64.1 --directory postinstall/void-linux
   ```

   Then, as root in the guest (`xbps-fetch` is part of the base system):

   ```bash
   xbps-fetch http://192.168.64.1:8000/vagrant.sh
   sh vagrant.sh
   poweroff
   ```

   `vagrant.sh` installs `openssh`, `sudo`, `rsync` and `acpid`,
   and removes hardware firmware a VM does not use.
   It creates user `vagrant` (password `vagrant`, passwordless sudo,
   Vagrant's insecure SSH keys), makes DHCP identify by MAC,
   sends the console to `hvc0` and marks virtiofs mounts `nofail`.
   Finally it **seals** the guest: it clears the package cache,
   trims free space so the disk image shrinks,
   and arms a reset of the machine-id,
   SSH host keys and DHCP state for the next boot.

   Do not boot the guest again before packaging.
   To test it first, run `sh vagrant.sh --no-seal`,
   then `sh vagrant.sh --seal` before powering off.

3. **Package it** on the Mac:

   ```bash
   make box BUNDLE="$HOME/Void Box.bundle"   # writes build/void-arm64.box
   ```

   Or, with other machine defaults:

   ```bash
   scripts/make-box.sh "$HOME/Void Box.bundle" void-arm64.box --cpus 2 --memory-gb 2
   ```

   The box contains `metadata.json`, `Disk.img`, `NVRAM`,
   a `Config.json` with CPU, memory and disk-sync defaults,
   and a `Vagrantfile` that limits synced folders to rsync.
   The sparse `Disk.img` stays sparse through `tar` and `vagrant box add`.
   A minimal Void box is about 350 MB.

4. **Check it without Vagrant** (optional):
   unpack it and make a machine with the CLI.

   ```bash
   mkdir /tmp/box && tar -xzf build/void-arm64.box -C /tmp/box
   build/swiftvm create /tmp/box /tmp/test.bundle
   build/swiftvm start /tmp/test.bundle
   ssh vagrant@"$(build/swiftvm ip /tmp/test.bundle --wait 90)"   # password: vagrant
   ```

5. **Add it to Vagrant:**

   ```bash
   vagrant box add --name void-arm64 build/void-arm64.box
   ```
