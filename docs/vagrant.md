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
vagrant reload          # applies changed cpus/memory_gb/disk_sync
vagrant destroy -f
```

Each machine is a bundle at `.vagrant/machines/<name>/swiftvm/vm.bundle`,
cloned copy-on-write from the box, so `vagrant up` takes seconds and a machine
only uses disk space for what it changes.
Supported commands: `up`, `halt`, `reload`, `destroy`, `provision`,
`ssh`, `ssh-config`, `status`.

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
They cannot reach each other over the network (see [Limitations](#limitations)).

## Limitations

- **Synced folders use rsync**: one-way, at `up`, `reload` and `vagrant rsync`.
  On macOS Vagrant would otherwise pick SMB, which fails in the guest,
  so the box's `Vagrantfile` sets
  `config.vm.allowed_synced_folder_types = [:rsync]`.
  virtiofs is planned.
- **Machines cannot reach each other.**
  Apple's NAT network isolates every VM on its own bridge port:
  each guest reaches the Mac and the internet, but not other guests.
  This also applies to VMs started in the app.
- No `suspend`/`resume`, snapshots, `vagrant package`,
  bridged networking or PROFINET NIC, and no GUI window for Vagrant machines.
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
