# Reference Pi snapshot

Captured 2026-05-27. This is a manually configured Raspberry Pi 5 +
52Pi EP-0241 system used as the source of truth for what a working
"after firstboot" state looks like. Our automation reproduces this
shape, with LVM added on the root partition.

## Hardware / OS

- Model: `Raspberry Pi 5 Model B Rev 1.1`
- OS: Debian GNU/Linux 13 (trixie) — `13.5`
- Kernel: `Linux 6.18.29+rpt-rpi-2712 #1 SMP PREEMPT Debian 1:6.18.29-1+rpt1 (2026-05-12) aarch64`
- NVMe: `Lexar NM610 PRO NVMe SSD` (DRAM-less), 953.9 GiB
- PCIe topology: BCM2712 PCIe Bridge → NVMe controller (PCIe Gen3 lane).

## Storage layout (today, no LVM)

```
nvme0n1     953.9G disk
├─nvme0n1p1   512M vfat   bootfs  PARTUUID=c0f52dba-01  /boot/firmware
└─nvme0n1p2 953.4G ext4   rootfs  PARTUUID=c0f52dba-02  /
```

Our automation diverges from this by introducing LVM on `nvme0n1p2`:
PV → VG `rpi_vg` → LV `root` (50 GiB default, sized for a k8s
control-plane node) with the rest of the VG left unallocated for the
second firstboot phase (containerd + k8s_storage LVs, see the
[storage profile guide](../design/storage-profile-choice.md)).

## `/etc/fstab`

```
proc            /proc           proc    defaults          0       0
PARTUUID=c0f52dba-01  /boot/firmware  vfat    defaults          0       2
PARTUUID=c0f52dba-02  /               ext4    defaults,noatime  0       1
```

## `/boot/firmware/cmdline.txt`

```
console=serial0,115200 console=tty1 root=PARTUUID=c0f52dba-02 rootfstype=ext4 fsck.repair=yes rootwait quiet splash plymouth.ignore-serial-consoles cfg80211.ieee80211_regdom=PL
```

## `/boot/firmware/config.txt` (highlights)

- `dtparam=pciex1_gen=3` — explicit Gen3 lane to the NVMe; works
  reliably with this Lexar SSD.
- `auto_initramfs=1` — Trixie default; bootloader picks up
  `initramfs_2712` automatically.
- `dtoverlay=vc4-kms-v3d`, `max_framebuffers=2`, `arm_64bit=1`,
  `arm_boost=1`, `display_auto_detect=1`, `camera_auto_detect=1`.
- `[cm5] dtoverlay=dwc2,dr_mode=host` block — preserved by stock
  Trixie image and harmless on Pi 5.

The reference does **not** set an explicit `dtparam=pciex1` line; PCIe
is enabled implicitly via `PCIE_PROBE=1` / `PCI_PROBE=1` in EEPROM. We
will set both `dtparam=pciex1` and `dtparam=pciex1_gen=3` for clarity.

## Bootloader EEPROM

```
[all]
BOOT_UART=1
PCI_PROBE=1
BOOT_ORDER=0xf416
NET_INSTALL_AT_POWER_ON=1
```

Notes:

- The variable on this device is spelled `PCI_PROBE` (older rpi-eeprom
  release). Current Raspberry Pi documentation uses `PCIE_PROBE`. Newer
  firmware accepts both. Our firstboot writes `PCIE_PROBE=1`.
- `BOOT_ORDER=0xf416` — try NVMe (6) → SD (1) → USB (4) → restart (f),
  reading right-to-left per RPi bootloader spec.
- `NET_INSTALL_AT_POWER_ON=1` — leaves the door open for iPXE / network
  install when no local boot media is present.
- `PSU_MAX_CURRENT=5000` is **not** currently set on the reference Pi.
  The EP-0241 wiki recommends it when on PoE+ to silence the low-PSU
  warning; we set it via firstboot since it is harmless and documented.

## Locale / identity

- Locale: `en_US.UTF-8`
- Timezone: `Europe/Warsaw`
- Keyboard: `XKBLAYOUT=us`, `XKBMODEL=pc105`
- WiFi regdom (cmdline): `PL`
- Hostname: stock default.
- Single non-root user with UID 1000 and standard groups (`sudo`, `gpio`,
  `i2c`, `spi`); no `pi` user on the reference device.

## Installed packages relevant to our automation

- `initramfs-tools` — installed (we need this for LVM-root initramfs).
- `parted` — installed.
- `rsync` — installed.
- `rpi-eeprom` — installed (provides `rpi-eeprom-config`).
- `rpi-imager` — installed.
- `lvm2` — **not** installed (the reference Pi has no LVM). Our
  firstboot installs it.
- `zram-tools` — **not** installed. Swap is provided by `zram0`
  (2 GiB) — likely via the kernel's built-in zram default or another
  mechanism; we do not need to replicate this for the base image.

## Implications for the automation

1. We do not need to mirror the reference Pi's storage layout
   verbatim; we deliberately introduce LVM. Our cmdline / fstab differ
   on the root device path.
2. Initramfs is already first-class on Trixie + RPi kernel — we just
   ensure `lvm2` and `dm_mod` end up in the regenerated initramfs.
3. We adopt the reference Pi's locale (`en_US.UTF-8`), keymap (`us`),
   timezone (`Europe/Warsaw`), wifi country (`PL`), and EEPROM
   defaults, with the additional `PSU_MAX_CURRENT=5000` and
   `PCIE_PROBE=1` writes.
4. We do not enable any plymouth / splash because the base image is
   headless (`quiet splash` is fine to keep for parity but irrelevant
   to a headless server).
