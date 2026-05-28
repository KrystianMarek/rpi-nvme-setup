# Runbook: flash an SD card and provision a new RPi 5 + EP-0241 node

This runbook walks a human operator through building the image, flashing it
to an SD card, inserting it into a Raspberry Pi 5 with the 52Pi EP-0241
P33 NVMe + PoE+ HAT, and verifying that the device migrates itself to the
NVMe SSD and boots from it.

## Prerequisites

- Build host (Linux) with `podman` or `docker` installed. (rpi-image-gen
  works best on Debian/RPi OS arm64 natively, but the container fallback
  in `scripts/build.sh` lets you build from x86_64 hosts too.)
- A microSD card. The image is small (a few hundred MB) but any 8 GiB+
  card is fine.
- USB SD card reader (typically appears as `/dev/sda` on the build host).
- Target hardware: RPi 5 + EP-0241 + an NVMe SSD (>= 110 GiB) seated in
  the M.2 slot. The reference node uses a Lexar NM610 PRO.
- Power: PoE+ switch or USB-C PSU. **Do not connect both** (see the
  EP-0241 safety note). PoE+ is preferred because it exercises the same
  path as production.

## 0. One-time setup

```bash
cp .env.example .env
$EDITOR .env                   # set HOSTNAME, USERNAME, TIMEZONE, ...

mkdir -p secrets
cat ~/.ssh/id_ed25519.pub > secrets/ssh_authorized_keys
openssl passwd -6 > secrets/password_hash
chmod 600 secrets/ssh_authorized_keys secrets/password_hash
```

## 1. Build the image

```bash
./scripts/build.sh
```

Output lands at `build/rpi5-nvme-base.img`. The first container-mode build
pulls the rpi-image-gen image and primes a sysroot; subsequent builds are
much faster.

If you are iterating, `./scripts/build.sh --clean` wipes `build/` and
`work/` first.

## 2. Flash the SD card

Insert the SD card into the USB reader on the build host, then:

```bash
lsblk                                       # confirm device path
./scripts/flash.sh /dev/sda                 # adjust device as needed
```

The flash script:

- Refuses to write to the disk holding `/`.
- Refuses anything larger than 256 GiB (a SAFE-guard against picking the
  wrong drive).
- Prompts you to retype the device path before writing.
- Prefers `rpi-imager --cli` if installed (handles progress + verify +
  eject); falls back to `dd bs=4M conv=fsync`.

## 3. Insert into the Pi and apply power

1. With the Pi powered off, slot the SD card into the built-in microSD
   slot.
2. Confirm the NVMe SSD is seated on the EP-0241 carrier and the carrier
   is mounted on the Pi 5.
3. Apply power **either** via PoE+ **or** via a USB-C PSU — not both.

## 4. First boot — what to expect

Within the first 1-3 minutes:

- The Pi boots from the SD card.
- The Raspberry Pi firstrun mechanism (driven by the `custom.toml`
  produced by the `headless-provision` layer) sets the hostname, locale,
  timezone, creates the `pi` user, installs the SSH authorised key, and
  reboots once.
- After that reboot, the device returns to the SD card and SSH becomes
  available.

```bash
ssh pi@<hostname-or-ip>
```

Within the next 3-10 minutes:

- `rpi-nvme-firstboot.service` runs. Watch with:

  ```bash
  ssh pi@<host> sudo journalctl -u rpi-nvme-firstboot.service -f
  ```

- It partitions the NVMe, creates `rpi_vg` with a 100 GiB `root` LV,
  rsyncs the rootfs, rewires `cmdline.txt` and `/etc/fstab`, regenerates
  the initramfs with `lvm2` + `dm_mod`, applies EEPROM changes
  (`BOOT_ORDER=0xf416`, `PCIE_PROBE=1`, `PSU_MAX_CURRENT=5000`,
  `NET_INSTALL_AT_POWER_ON=1`), then reboots.

The reboot brings the Pi up from the NVMe SSD. The SD card is no longer
required (but keep it inserted until you have verified, in case of
recovery).

## 5. Verify

```bash
ssh pi@<host>
findmnt /                             # /dev/mapper/rpi_vg-root
findmnt /boot/firmware                # /dev/nvme0n1p1
sudo vgdisplay rpi_vg                 # ~ free extents remain after the 100 G LV
sudo rpi-eeprom-config                # BOOT_ORDER=0xf416, PCIE_PROBE=1, etc.
cat /var/lib/rpi-nvme-firstboot.done
```

If `/var/lib/rpi-nvme-firstboot.failed` exists instead, the migration
aborted before EEPROM rewrites — see
`/var/log/rpi-nvme-firstboot.log` and `journalctl -u
rpi-nvme-firstboot.service`. The Pi is still bootable from the SD card.

## 6. Recover or re-provision

- **The migration failed**: remove the SD, fix the underlying cause
  (e.g. swap the NVMe), reflash, and start again. The
  `rpi-nvme-firstboot.service` refuses to run if `rpi_vg` already
  exists; `sudo vgremove -f rpi_vg && sudo pvremove -f /dev/nvme0n1p2`
  before retrying.
- **The Pi will not boot from NVMe but boots fine from SD**: with the SD
  card inserted, the bootloader falls back to it
  (`BOOT_ORDER=0xf416` reads NVMe → SD → USB → restart, right-to-left).
- **Wipe everything**: from a recovery RPi OS image, `sudo wipefs -a
  /dev/nvme0n1` and `sudo dd if=/dev/zero of=/dev/nvme0n1 bs=1M
  count=10`.

## 7. Re-provisioning via iPXE (future)

`NET_INSTALL_AT_POWER_ON=1` in the EEPROM enables the bootloader to
fall through to network install when no local boot media is present.
The same firstboot script ships in the rootfs that the iPXE flow will
deliver, so the device-side behaviour is identical. See `ipxe/README.md`
for the in-progress design.

## EEPROM variable names

The reference Pi at 192.168.10.213 has `PCI_PROBE=1` because it was
provisioned with an older `rpi-eeprom` release. Current documentation
uses `PCIE_PROBE=1`. Both forms are accepted by recent firmware. We
write `PCIE_PROBE=1` from `rpi-nvme-migrate.sh`.

## PCIe Gen3 toggle

`/boot/firmware/config.txt` enables `dtparam=pciex1_gen=3`. Some SSDs are
unstable at Gen3 on the EP-0241; if you see NVMe link errors in `dmesg`
after the migration, SSH in, edit the line to a comment, and reboot:

```bash
sudo sed -i 's/^dtparam=pciex1_gen=3/#dtparam=pciex1_gen=3/' /boot/firmware/config.txt
sudo reboot
```
