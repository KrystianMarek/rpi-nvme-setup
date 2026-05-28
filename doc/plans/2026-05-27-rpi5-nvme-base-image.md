# Plan: RPi 5 + 52Pi EP-0241 NVMe base image automation

Status: **Approved** (2026-05-27).

## Objective

Produce a reproducible, declarative build pipeline that emits a bootable
minimal Raspberry Pi OS (Debian Trixie, 64-bit arm64) image for
**Raspberry Pi 5 + 52Pi EP-0241 (P33 M.2 NVMe + PoE+ HAT)**. The image is
written to an SD card, boots once, migrates itself to the NVMe SSD with an
LVM layout suitable for a future k3s + Longhorn / Rook node, switches the
boot order, and reboots from NVMe. The same image and firstboot logic is
reusable as the rootfs delivered via iPXE / network boot later.

## Anchored decisions

- **Image builder**: `rpi-image-gen` (official, declarative YAML, layered).
- **Base layer**: `debian-trixie-arm64-multi-minbase` (Trixie minimal layer,
  matches the reference RPi 5 + EP-0241 node running Trixie 13.5 + kernel
  `6.18.29+rpt-rpi-2712`).
- **Main user**: `pi` (sudo + SSH key, password authentication disabled by
  default).
- **k3s**: out of scope. Image is a clean base.
- **Second 50 GB LV**: intentionally **not created** at firstboot. Only
  the `root` LV (50 GiB default, sized for a k8s control-plane node) is
  created; the remainder of the VG is left as free extents so the second
  firstboot phase can carve them into a containerd LV and a k8s_storage
  LV (Longhorn formatted LV / Rook raw LV / local-path mount), see
  [doc/design/storage-profile-choice.md](../design/storage-profile-choice.md).

## Scope

### In scope

- `rpi-image-gen` configuration + custom layers committed to this repo.
- A convenience build wrapper (`scripts/build.sh`) that runs
  `rpi-image-gen` in a container on non-Debian hosts, natively otherwise.
- EP-0241-specific firmware / EEPROM configuration baked into the image
  (PCIe enable, EEPROM `PCIE_PROBE` + `BOOT_ORDER` + `PSU_MAX_CURRENT`,
  `NET_INSTALL_AT_POWER_ON` for future iPXE delivery).
- A robust firstboot systemd oneshot that partitions the NVMe, builds
  LVM, migrates the rootfs, rewires boot (cmdline, fstab, initramfs),
  applies EEPROM changes, and self-disables.
- Secrets handling pattern (SSH pubkey + hashed password sourced from a
  gitignored file or env vars).
- Tests: `shellcheck` on every shell script and a `--dry-run` mode for the
  firstboot script.

### Out of scope

- k3s install, Longhorn / Rook install, cluster bootstrap.
- iPXE server setup itself. We only ensure the image / rootfs is
  structured so it can be served later.
- Secure boot / signed images (`rpi-sb-provisioner`); flagged as a
  follow-up.

## Architecture

```
+----------------------+        +-------------------------------+
| build host (linux)   |        | rpi-image-gen (container)     |
|  scripts/build.sh    +------->|  config: rpi5-nvme-base.yaml  |
|                      |        |  layers: ours + upstream      |
+----------------------+        +---------------+---------------+
                                                |
                                                v
                         +---------------------------------------+
                         | build/rpi5-nvme-base.img  (SD image)  |
                         +---------------------------------------+
                                                |
                       flash to microSD, insert into RPi 5
                                                |
                                                v
                 +-------------------------------------------------+
                 | First boot from SD:                             |
                 |  1. cloud-init / custom.toml applies hostname,  |
                 |     locale, user `pi`, SSH key                  |
                 |  2. rpi-nvme-firstboot.service runs:            |
                 |     - detect /dev/nvme0n1                       |
                 |     - partition GPT (p1=512MB EF00, p2=8E00 LVM)|
                 |     - pvcreate / vgcreate rpi_vg                |
                 |     - lvcreate -L50G  -n root rpi_vg            |
                 |     - mkfs.vfat p1, mkfs.ext4 root LV           |
                 |     - rsync / -> NVMe root, copy /boot/firmware |
                 |     - rewrite cmdline.txt, fstab, initramfs     |
                 |     - rpi-eeprom-config: BOOT_ORDER=0xf416,     |
                 |       PCIE_PROBE=1, PSU_MAX_CURRENT=5000        |
                 |     - mark itself complete, reboot              |
                 +-------------------------------------------------+
                                                |
                                                v
                          RPi 5 boots from NVMe, SD optional
```

## Repository layout

```
.
├── AGENTS.md
├── README.md
├── doc/
│   ├── plans/2026-05-27-rpi5-nvme-base-image.md  (this plan)
│   ├── development/reference-pi-config.md        (snapshot of a working reference Pi)
│   └── runbooks/flash-and-firstboot.md
├── build/                                        (build artifacts, gitignored)
├── images/
│   ├── config/
│   │   └── rpi5-nvme-base.yaml                   (rpi-image-gen entrypoint)
│   ├── device/
│   │   └── rpi5-nvme-base.yaml                   (device overrides)
│   └── layer/
│       ├── ep0241-firmware/
│       ├── headless-provision/
│       └── nvme-migrate-firstboot/
├── scripts/
│   ├── build.sh
│   ├── flash.sh
│   ├── firstboot/
│   │   ├── rpi-nvme-firstboot.service
│   │   └── rpi-nvme-migrate.sh
│   └── test/
│       ├── shellcheck.sh
│       └── firstboot-dry-run.sh
├── ipxe/README.md                                (placeholder)
├── secrets/                                      (gitignored except *.example)
├── .env.example
└── .gitignore
```

## Custom rpi-image-gen layers

### 1. `ep0241-firmware`

Drops `/boot/firmware/config.txt` additions enabling PCIe Gen3 and PoE+
considerations. EEPROM values are written by the firstboot script (not at
image build time) because `rpi-eeprom-config` must run on the device.

`overlay/boot/firmware/config.txt.d/ep0241.conf` (or appended to
`config.txt` via a layer hook):

```ini
# 52Pi EP-0241 (P33 M.2 NVMe + PoE+ HAT) for Raspberry Pi 5
dtparam=pciex1
dtparam=pciex1_gen=3
```

The reference Pi runs reliably with only `dtparam=pciex1_gen=3` because
recent firmware auto-enables the connector when `PCIE_PROBE=1`; we include
both for explicit clarity.

### 2. `headless-provision`

Generates a Bookworm/Trixie `custom.toml` (the format consumed by the
Raspberry Pi firstrun mechanism) baked into `/boot/firmware/custom.toml`,
plus a small SSH hardening drop-in. Values come from build-time env vars:

```bash
IGconf_hostname=...           # default: rpi-node
IGconf_username=pi
IGconf_pubkey_path=...        # secrets/ssh_authorized_keys
IGconf_password_hash_path=... # secrets/password_hash (openssl passwd -6)
IGconf_timezone=Europe/Warsaw
IGconf_keymap=us
IGconf_wifi_country=PL
```

### 3. `nvme-migrate-firstboot`

Installs `/usr/local/sbin/rpi-nvme-migrate.sh` and a oneshot systemd unit
that runs on first boot **only when booted from the SD card and an NVMe
device is present**.

`rpi-nvme-firstboot.service`:

```ini
[Unit]
Description=Migrate root filesystem from SD to NVMe (EP-0241) on first boot
ConditionPathExists=!/var/lib/rpi-nvme-firstboot.done
ConditionPathExists=/dev/nvme0n1
After=network-online.target systemd-udev-settle.service
Wants=systemd-udev-settle.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rpi-nvme-migrate.sh
StandardOutput=journal+console
StandardError=journal+console
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
```

`rpi-nvme-migrate.sh` responsibilities (idempotent, `set -euo pipefail`,
supports `--dry-run`):

1. Sanity checks: confirm running from `mmcblk*`, NVMe present, no
   existing `rpi_vg` (refuse to clobber).
2. Install required packages if missing: `lvm2`, `parted`, `rsync`,
   `dosfstools`, `e2fsprogs`, `initramfs-tools`.
3. Partition `/dev/nvme0n1` with `parted`:
   - `mklabel gpt`
   - `mkpart BOOTFW fat32 1MiB 513MiB`, `set 1 esp on`
   - `mkpart RPI_PV 513MiB 100%`, `set 2 lvm on`
4. `pvcreate /dev/nvme0n1p2 && vgcreate rpi_vg /dev/nvme0n1p2`
5. `lvcreate -L 50G -n root rpi_vg`
6. `mkfs.vfat -F32 -n BOOTFW /dev/nvme0n1p1`
7. `mkfs.ext4 -L ROOTFS /dev/rpi_vg/root`
8. Mount targets, rsync system root, copy `/boot/firmware/*` to the new
   FAT partition.
9. Generate `/mnt/newroot/etc/fstab` using PARTUUIDs for `/boot/firmware`
   and the LVM device path (`/dev/mapper/rpi_vg-root`) for `/`.
10. Rewrite `cmdline.txt` on the new FAT partition: replace `root=...`
    with `root=/dev/mapper/rpi_vg-root rootfstype=ext4`, keep `rootwait`,
    append `nvme.shutdown_timeout=10`.
11. Ensure initramfs includes LVM / device-mapper:
    - `chroot /mnt/newroot apt-get install -y lvm2 initramfs-tools`
    - `chroot /mnt/newroot update-initramfs -c -k all`
    - Confirm `auto_initramfs=1` is set in `config.txt` (Trixie default).
12. Apply EEPROM changes on the running system (they persist across the
    reboot) via `rpi-eeprom-config --apply`:
    - `PSU_MAX_CURRENT=5000`
    - `PCIE_PROBE=1`
    - `BOOT_ORDER=0xf416` (try NVMe → SD → USB → restart)
    - `NET_INSTALL_AT_POWER_ON=1` (preserves iPXE-ready fallback).
13. `touch /var/lib/rpi-nvme-firstboot.done` on the **new** rootfs so the
    service does not re-run after switchover.
14. `systemctl disable rpi-nvme-firstboot.service` inside the new rootfs,
    `sync`, `reboot`.

Failure handling: on any error, log to
`/var/log/rpi-nvme-firstboot.log`, leave a marker
`/var/lib/rpi-nvme-firstboot.failed`, and do **not** touch EEPROM / boot
order so the operator can retry from SD.

## Tasks (filed in bd as `infra-image-*` once kicked off)

- [ ] **infra-image-bootstrap** — project skeleton, `.gitignore`,
  `.env.example`, `secrets/.gitignore`, README rewrite.
- [ ] **infra-image-buildenv** — `scripts/build.sh` + container fallback;
  verify rpi-image-gen runs on the amd64 host via container.
- [ ] **infra-image-baselayer** — top-level `rpi5-nvme-base.yaml`
  selecting Trixie minbase + RPi firmware + kernel.
- [ ] **infra-image-ep0241** — `ep0241-firmware` layer with PCIe snippet.
- [ ] **infra-image-headless** — `headless-provision` layer rendering
  `custom.toml` from env vars.
- [ ] **infra-image-firstboot-unit** — systemd oneshot unit + service
  installation layer.
- [ ] **infra-image-firstboot-script** — `rpi-nvme-migrate.sh` with
  `--dry-run`, full LVM + rsync + cmdline/fstab rewrite + EEPROM update.
- [ ] **infra-image-tests** — `shellcheck` over all shell, dry-run test
  of migrate script.
- [ ] **infra-image-ipxe-readme** — placeholder `ipxe/README.md`
  describing how the same rootfs will be served via TFTP / HTTP later.
- [ ] **infra-image-docs** — runbook `doc/runbooks/flash-and-firstboot.md`
  for human operators.

## Milestones

1. **M1** — Bootable SD image with our identity: image builds, boots,
   applies hostname / user / SSH, no NVMe touched yet.
2. **M2** — NVMe partitioning + LVM: firstboot reaches step 7 cleanly on a
   real device, leaves the rest unmodified for inspection.
3. **M3** — Full migration + NVMe boot: device reboots from NVMe end to
   end, SD removable, second LV slot remains free as designed.
4. **M4** — Reusable for iPXE: extract the migrate script + payload into a
   form a TFTP-served kernel can pull and execute (documented, not
   implemented).

## Dependencies / prerequisites

- Build host with `podman` or `docker` (for the rpi-image-gen container
  fallback) OR a Debian / RPi OS arm64 host natively.
- `qemu-user-static` and `binfmt` registered (auto-handled inside the
  container).
- Physical hardware for M2 / M3: Raspberry Pi 5 + EP-0241 + an NVMe SSD +
  PoE+ switch (or USB-C PSU during dev — but **never both** per EP-0241
  safety note).

## Success criteria

- A clean `scripts/build.sh` from a fresh checkout produces
  `build/rpi5-nvme-base.img` reproducibly.
- Flashing that image to an SD card, inserting into a Pi 5 + EP-0241,
  applying power via PoE+, and waiting yields:
  - SSH reachable as `pi` with the configured key at the configured
    hostname within ~3 minutes (no manual steps).
  - After ~5 more minutes, the device reboots and comes up from
    `/dev/mapper/rpi_vg-root` with `/boot/firmware` mounted from the NVMe
    FAT partition; SD card can be removed.
  - `vgdisplay rpi_vg` shows the `root` LV (50 GiB) and substantial free
    extents.
  - `rpi-eeprom-config` shows `BOOT_ORDER=0xf416`, `PCIE_PROBE=1`,
    `PSU_MAX_CURRENT=5000`.
- `shellcheck` clean; `rpi-nvme-migrate.sh --dry-run` exits 0 against a
  loop-mounted scratch image.

## Open risks / follow-ups

- `PCIE_PROBE` vs `PCI_PROBE` — recent rpi-eeprom firmware documents the
  former; the reference Pi was provisioned with the older `PCI_PROBE`. We
  set both via `rpi-eeprom-config --apply` to be safe and document the
  nuance in the runbook.
- Initramfs auto-load on RPi OS Trixie is on by default
  (`auto_initramfs=1`); confirmed against the reference Pi.
- `dtparam=pciex1_gen=3` is SSD-dependent; left enabled by default to
  match the reference Pi, documented as a runbook toggle.
- Secure boot via `rpi-sb-provisioner` deferred.
- iPXE delivery details (server, TFTP / HTTPS, signed payloads) deferred;
  tracked in `ipxe/README.md`.
