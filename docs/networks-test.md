# Private networks: manual test procedure

This procedure checks each part of [private networks](networks.md) in order,
from the automated scripts to the app and Vagrant.
Run every command from the repository root.

It needs macOS 26 or later, Vagrant, the `void-arm64` box (see
[vagrant.md](vagrant.md#building-a-box)) and no VPN in the way of NAT (see
"Troubleshooting: Guest Has No Network" in [`CLAUDE.md`](../CLAUDE.md)).

## 1. Build and install

```bash
make cli
make install-cli PREFIX="$HOME/.local"
make plugin
swiftvm network list        # expect: no output, exit 0 (not a usage error)
vagrant plugin list         # expect: vagrant-swiftvm (0.2.0, global)
```

## 2. Automated tests

```bash
scripts/test-networks.sh       # owner and client; uses its own state directory
scripts/test-networks-vm.sh    # two VMs cloned from the box
```

Both print one `ok` line per check and no `FAIL` line.
Together they take about three minutes.

## 3. Command line

Make two VMs from the box and put them on the network `bench`:

```bash
BOX=~/.vagrant.d/boxes/void-arm64/0/arm64/swiftvm
swiftvm create "$BOX" /tmp/gw.bundle
swiftvm create "$BOX" /tmp/dev.bundle
swiftvm configure /tmp/gw.bundle  --network bench,subnet=172.16.22.0/24
swiftvm configure /tmp/dev.bundle --network bench
swiftvm start /tmp/gw.bundle && swiftvm start /tmp/dev.bundle
swiftvm network list           # expect: bench  172.16.22.0/24  used  <pid>
```

Log in with Vagrant's insecure key, which the box accepts.
This helper runs a command in a guest, or opens a shell without one:

```bash
guest() {  # guest <bundle> [command]
    local bundle="$1"; shift
    ssh -i ~/.vagrant.d/insecure_private_keys/vagrant.key.ed25519 \
        -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        vagrant@"$(swiftvm ip "$bundle" --wait 60)" "$@"
}
```

Give each `eth1` an address:

```bash
guest /tmp/gw.bundle  "sudo ip addr add 172.16.22.1/24 dev eth1 && sudo ip link set eth1 up"
guest /tmp/dev.bundle "sudo ip addr add 172.16.22.71/24 dev eth1 && sudo ip link set eth1 up"
```

Check the links from `gw`:

```bash
guest /tmp/gw.bundle "ping -c3 172.16.22.71"      # expect: replies (the other guest)
guest /tmp/gw.bundle "ping -c3 172.16.22.254"     # expect: replies (the Mac)
guest /tmp/gw.bundle "ping -c3 -W2 $(swiftvm ip /tmp/dev.bundle)"   # expect: 100% packet loss
```

The last ping fails with "Destination Host Unreachable",
reported from `gw`'s own address: NAT isolates guests,
so `gw` gets no ARP answer for `dev`'s NAT address.

Leave both VMs running for step 4.

These must be refused, each with a message on stderr and exit code 1:

```bash
swiftvm configure /tmp/gw.bundle --network x,subnet=192.168.64.0/24   # the NAT subnet
swiftvm configure /tmp/gw.bundle --network Bad_Name                   # invalid name
```

## 4. App

1. Build and run the app from Xcode (⌘R),
   or run `make install` and open it from `/Applications`.
2. Open a third VM.
   In Hardware Config click **+** next to **Private networks** and name the
   network `bench`.
3. Start the VM and, in the guest,
   give `eth1` the address `172.16.22.2/24` as in step 3.
4. Ping `172.16.22.1` from the app VM,
   and `172.16.22.2` from `gw`.
   Both must work.
5. Quit the app.
   `guest /tmp/gw.bundle "ping -c3 172.16.22.254"` must still work,
   and `swiftvm network list` must still show `bench`.
6. Open the Howto (⌘?)
   and read the **Private Networks** topic and the **Networks** row under
   **Vagrant**.

Then stop the two VMs and watch the network go away:

```bash
swiftvm stop /tmp/gw.bundle && swiftvm stop /tmp/dev.bundle
sleep 15 && swiftvm network list     # expect: no output
swiftvm destroy /tmp/gw.bundle && swiftvm destroy /tmp/dev.bundle
```

## 5. Vagrant

Vagrant makes its own machines from the `void-arm64` box;
it does not use the bundles from step 3.
Make an empty directory with a `Vagrantfile` for two machines:

```bash
mkdir ~/swiftvm-nettest && cd ~/swiftvm-nettest
cat > Vagrantfile <<'EOF'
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
EOF
```

Then, in that directory:

```bash
vagrant validate
vagrant up --provider swiftvm
vagrant ssh gw -c "ping -c3 172.16.22.71"
vagrant ssh dev -c "ping -c3 172.16.22.1; ping -c3 172.16.22.254"
vagrant ssh gw -c "ip -4 addr show eth1"      # expect: only 172.16.22.1/24
vagrant reload gw
vagrant ssh gw -c "ip -4 addr show eth1"      # expect: the same address
```

Errors and cleanup:

- Change `gw`'s address to `172.16.22.254` and run `vagrant validate`.
  It must fail and say that the address belongs to the Mac.
  Change it back.
- Run `vagrant destroy -f` and wait 15 seconds.
  `swiftvm network list` must print nothing.
  Then remove the directory.

## 6. Cases not covered above

These have not been tested yet:

- **macOS 14 or 15.**
  Two app windows on one network should link through the in-process fallback.
- **Release builds.**
  After `make dmg` and `make notarize` the app must still start a network.
  This checks the signature of the embedded `swiftvm` under the hardened
  runtime.
- **Two Vagrant projects on one network.**
  Set `swiftvm__network: "shared"` in both and ping across.
- **`dhcp` with an explicit subnet.**
  Use `--network x,subnet=10.9.8.0/24,dhcp` and check which addresses the
  guests get.
- **Guests other than Void Linux.**
  Use `private_network` with `auto_config: false`.
