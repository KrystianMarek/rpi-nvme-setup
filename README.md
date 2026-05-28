# rpi-nvme-setup

Reproducible build pipeline that produces a minimal **Raspberry Pi OS
(Debian Trixie, 64-bit arm64)** image for **Raspberry Pi 5 + 52Pi EP-0241
(P33 M.2 NVMe + PoE+ HAT)** nodes intended as the base for a k3s cluster
with Longhorn or Rook-Ceph storage.

The output is a single SD card image. When the image is flashed to a
microSD and inserted into a Pi 5 with the EP-0241 board:

1. The first SD boot applies identity (hostname, locale, user, SSH key).
2. A oneshot `rpi-nvme-firstboot.service` partitions the NVMe SSD with an
   LVM-based layout, migrates the rootfs from the SD card, rewires
   `cmdline.txt` / `/etc/fstab`, sets the bootloader EEPROM (`PCIE_PROBE`,
   `BOOT_ORDER=0xf416`, `PSU_MAX_CURRENT`), and reboots.
3. The Pi comes up from `/dev/mapper/rpi_vg-root`. The SD card is no
   longer needed.

The same payload is structured so the rootfs can later be served via iPXE
/ network boot without changes.

## Quick start

```bash
# One-time setup
cp .env.example .env                          # edit HOSTNAME, USERNAME, ...
mkdir -p secrets && chmod 700 secrets
cat ~/.ssh/id_ed25519.pub > secrets/ssh_authorized_keys
openssl passwd -6 > secrets/password_hash
chmod 600 secrets/ssh_authorized_keys secrets/password_hash

# Build the image (uses container if rpi-image-gen is not installed locally)
./scripts/build.sh

# Flash it
./scripts/flash.sh /dev/sda                   # adjust to your SD card device
```

The image lands at `build/rpi5-nvme-base.img`.

## Layout

```
images/                # rpi-image-gen config + custom layers
scripts/               # build + flash + test helpers
scripts/firstboot/     # systemd unit + migrate.sh installed onto the image
secrets/               # gitignored — ssh key + password hash
doc/                   # plans, runbooks, architecture, reference snapshot
ipxe/                  # placeholder for future iPXE serving config
```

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
