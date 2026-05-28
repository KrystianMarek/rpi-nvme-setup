# `ipxe/` — placeholder

Reserved for future iPXE / network-boot delivery of the same rootfs built
by this project. The current scope (see
`doc/plans/2026-05-27-rpi5-nvme-base-image.md`) is SD-card provisioning
only.

## What lands here later

- iPXE menu and chain scripts pointing at our kernel / initramfs /
  rootfs artefacts.
- A small TFTP layout for the RPi 5 bootloader's network-boot mode
  (`BOOT_ORDER` nibble `2`).
- An HTTP rootfs tarball + manifest (signed, optional, paired with
  `rpi-sb-provisioner`).

## How the existing automation already prepares for this

- The EEPROM gets `NET_INSTALL_AT_POWER_ON=1` so a wiped device can be
  re-provisioned over the network without touching it physically.
- `rpi-nvme-migrate.sh` reads its source rootfs from the running system,
  so swapping the source (SD root → iPXE-served root) is a one-line
  change.
- The `headless-provision` layer is build-time, not boot-time; an
  iPXE-served rootfs carries the same identity payload.

## Out of scope until a follow-up plan lands

- The iPXE server itself, its DHCP / TFTP / HTTP config.
- Signed payloads via `rpi-sb-provisioner`.
- Multi-node enrolment workflows.
