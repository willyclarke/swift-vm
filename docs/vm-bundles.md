# VM bundles and devices

## Bundle layout

Each VM is a directory, by convention named `<name>.bundle`:

```text
Linux VM.bundle/
├── Disk.img          # Sparse raw disk image (e.g. 64 GB apparent, only used blocks on disk)
├── NVRAM             # EFI variable store
├── MachineIdentifier # VZGenericMachineIdentifier data
├── MACAddress        # NAT NIC MAC, plain text (e.g. "aa:bb:cc:dd:ee:ff")
├── Config.json       # Settings: CPU, memory, disk size and sync, shared folders, networks, ...
│
│                     # Runtime files, written while the VM runs; never cloned:
├── swiftvm.lock      # Run lock shared by the app and the CLI
├── swiftvm.pid       # CLI only: pid of the `swiftvm run` process
├── swiftvm.state     # CLI only: starting / running
├── swiftvm.log       # CLI only: output of a VM started with `swiftvm start`
└── console.log       # CLI only: guest serial console
```

The first boot creates `MachineIdentifier` and `NVRAM` (and,
with an install ISO, attaches the ISO as a USB disk).
Later boots load them; no ISO is needed.
Cloning (in the app or with `swiftvm create`) copies `Disk.img`,
`NVRAM` and `Config.json` and writes a new `MachineIdentifier`.
The clone gets new MAC addresses, for NAT and for its private network NICs.

VM bundles are excluded from git via `.gitignore`.

## Devices configured

| Device | Type |
| --- | --- |
| CPU | All cores minus one by default, minimum 1 |
| RAM | 4 GB by default |
| Disk | VirtIO block (`Disk.img`) |
| Network | VirtIO, NAT |
| Entropy | VirtIO entropy device |
| Shared folders | VirtIO file system (virtiofs), if configured |
| Console | VirtIO serial to `console.log` (CLI only) |
| Graphics | VirtIO GPU (app only) |
| Audio | VirtIO sound (app only) |
| Keyboard | USB (app only) |
| Pointer | USB (app only) |
| Clipboard | SPICE agent console port (app only) |

Optional devices, set in the app: a bridged NIC (needs the
`com.apple.vm.networking` entitlement, see [`CLAUDE.md`](../CLAUDE.md)),
NICs on [private networks](networks.md) (`eth1`, `eth2`, …;
also `swiftvm configure --network`) and Rosetta for x86_64 binaries.
