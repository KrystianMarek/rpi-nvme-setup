# rpi-nvme-setup

Reproducible build pipeline that produces a minimal **Raspberry Pi OS
(Debian Trixie, 64-bit arm64)** image for **Raspberry Pi 5 + 52Pi EP-0241
(P33 M.2 NVMe + PoE+ HAT)** nodes intended as Kubernetes control-plane
("master") nodes in a mixed amd64 + arm64 cluster, with first-class
support for Longhorn / Rook-Ceph / local-path storage layouts.

The output is a single SD card image. When the image is flashed to a
microSD and inserted into a Pi 5 with the EP-0241 board:

1. The first SD boot applies identity (hostname, locale, user, SSH key).
2. A oneshot `rpi-nvme-firstboot.service` partitions the NVMe SSD with
   an LVM-based layout, migrates the rootfs from the SD card, rewires
   `cmdline.txt` / `/etc/fstab`, sets the bootloader EEPROM
   (`PCIE_PROBE`, `BOOT_ORDER=0xf416`, `PSU_MAX_CURRENT`), and reboots.
3. The Pi comes up from `/dev/mapper/rpi_vg-root`. The SD card is no
   longer needed.
4. A second oneshot `rpi-storage-provision.service` runs before
   `containerd.service` and carves the remaining VG free space into a
   dedicated `containerd` LV and a `k8s_storage` LV. What it does with
   the `k8s_storage` LV is gated by `STORAGE_PROFILE`
   (`none` / `localpath` / `longhorn` / `rook`); see the
   [storage profile guide](doc/design/storage-profile-choice.md).

The same payload is structured so the rootfs can later be served via
iPXE / network boot without changes.

## Default LV layout

On a 1 TB NVMe with default settings:

```
nvme0n1p1       512 MiB   /boot/firmware
nvme0n1p2       953 GiB   LVM PV / VG rpi_vg
  root           50 GiB   /                              (k8s control plane fits in <10 GiB)
  containerd    100 GiB   /var/lib/containerd            (created if STORAGE_PROFILE != none)
  k8s_storage  ~803 GiB   profile-specific               (created if STORAGE_PROFILE != none)
```

Override sizes per node via `/etc/rpi-nvme-firstboot/config.env` and
`/etc/rpi-storage-provision/config.env`, or globally pre-build via
`.env` (`ROOT_LV_SIZE`, `STORAGE_PROFILE`).

## Quick start

```bash
# One-time setup
cp .env.example .env                          # edit HOSTNAME, USERNAME,
                                              # STORAGE_PROFILE, ...
mkdir -p secrets && chmod 700 secrets
cat ~/.ssh/id_ed25519.pub > secrets/ssh_authorized_keys
openssl passwd -6 > secrets/password_hash
chmod 600 secrets/ssh_authorized_keys secrets/password_hash

# Build the image (uses container if rpi-image-gen is not installed locally)
./scripts/build.sh

# Flash it
./scripts/flash.sh /dev/sda                   # adjust to your SD card device
```

The image lands at `build/rpi5-nvme-base.img`. See the
[flash & first-boot runbook](doc/runbooks/flash-and-firstboot.md) for
what to expect on the device after power-on.

The shipping `STORAGE_PROFILE` default is `none` so the second
firstboot phase is an explicit opt-in; for the documented mixed-arch
k8s topology the recommended value is `longhorn` (see the
[storage profile guide](doc/design/storage-profile-choice.md)).

## Layout

```
images/
  config/                                     # rpi-image-gen entry point
  device/                                     # device-level overrides
  layer/
    ep0241-firmware{,.yaml}                   # PCIe Gen3, PSU, EEPROM hints
    nvme-migrate-firstboot{,.yaml}            # phase 1: SD -> NVMe migrator
    nvme-storage-provision-firstboot{,.yaml}  # phase 2: containerd / k8s LVs
    rpi5-nvme-base.yaml                       # suite layer (Requires the above)
scripts/
  build.sh / flash.sh                         # wrappers around rpi-image-gen
  test/                                       # shellcheck, dry-run smoke tests
secrets/                                      # gitignored: ssh key + password hash
doc/
  plans/                                      # implementation plans
  runbooks/flash-and-firstboot.md             # operator runbook
  design/storage-profile-choice.md            # rook vs longhorn vs local-path
  development/reference-pi-config.md          # source-of-truth snapshot
external/                                     # soft deps cloned (not submodules)
  rpi-image-gen/                              # the underlying image builder
ipxe/                                         # placeholder for future iPXE serving
```

The build wrapper looks for `rpi-image-gen` at
`external/rpi-image-gen/rpi-image-gen` first; clone it there with:

```bash
git clone https://github.com/raspberrypi/rpi-image-gen.git external/rpi-image-gen
```

See [external/readme.md](external/readme.md) for the soft-dependency
convention. `external/` is gitignored except for `.gitignore` and
`readme.md` so the soft deps stay out of this repo's history.

## Documentation

- [Implementation plan](doc/plans/2026-05-27-rpi5-nvme-base-image.md)
- [Reference Pi snapshot](doc/development/reference-pi-config.md)
- [Storage profile choice (Longhorn vs Rook vs local-path)](doc/design/storage-profile-choice.md)
- [Flash & first-boot runbook](doc/runbooks/flash-and-firstboot.md)
- [Agent conventions](AGENTS.md)

## Hardware

- **Compute**: Raspberry Pi 5 Model B (4 GB or 8 GB).
- **Carrier**: 52Pi EP-0241 — M.2 NVMe M-key + PoE+ HAT.
  Wiki: <https://wiki.52pi.com/index.php?title=EP-0241>
- **Storage**: any M.2 2230 / 2242 / 2260 / 2280 NVMe SSD (PCIe Gen3).
  DRAM-less SSDs are fine for control-plane workloads.
- **Power**: PoE+ 802.3at switch *or* USB-C PSU — **not both** (see the
  EP-0241 safety note).
