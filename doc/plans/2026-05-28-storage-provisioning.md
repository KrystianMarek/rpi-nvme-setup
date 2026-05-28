# Storage Provisioning (containerd + k8s LVs) - 2026-05-28

## Goal

After `rpi-nvme-firstboot.service` finishes and the Pi reboots from NVMe,
carve the remaining `rpi_vg` free space into two purpose-built logical
volumes (sized for a 1 TB NVMe with a 50 GiB root LV: ~950 GiB
remaining):

| LV name        | Default size | Mount point                       | FS
| -------------- | ------------ | --------------------------------- | --------------
| `containerd`   | 100 GiB      | `/var/lib/containerd`             | ext4
| `k8s_storage`  | 100% FREE    | depends on `STORAGE_PROFILE`      | depends on profile

The work is gated by `STORAGE_PROFILE`. Setting it to `none` leaves
free VG space untouched (current behavior).

## Out of scope

- Installing or configuring k3s / kubeadm.
- Installing Longhorn, Rook, or local-path-provisioner Kubernetes manifests.
- Touching the existing `root` LV (50 GiB default).
- Changing the EEPROM / NVMe migration behavior.

## STORAGE_PROFILE matrix

| Profile      | Containerd LV | k8s_storage LV               | Extra packages installed at firstboot                  | Extra service / kmod work
| ------------ | ------------- | ---------------------------- | ------------------------------------------------------ | --------------------------
| `none`       | _skipped_     | _skipped_                    | none                                                   | none
| `localpath`  | ext4 mounted  | ext4 mounted at `/opt/local-path-provisioner` | none                                            | none
| `longhorn`   | ext4 mounted  | ext4 mounted at `/var/lib/longhorn` | `open-iscsi nfs-common cryptsetup`                | enable+start `iscsid`, persist `iscsi_tcp` + `dm_crypt` in `/etc/modules-load.d/`, kernel NFSv4 capability check
| `rook`       | ext4 mounted  | _left raw_ (no mkfs, no mount; Rook discovers `/dev/mapper/rpi_vg-k8s_storage`) | (none beyond build-time `lvm2`) | persist `rbd` (and `nbd`) modules in `/etc/modules-load.d/`

## Filesystem and mount details

- Containerd LV: `mkfs.ext4 -L CONTAINERD`; fstab `defaults,noatime,nofail 0 2`.
- k8s_storage LV when formatted: `mkfs.ext4 -L K8SDATA`; fstab `defaults,noatime,nofail 0 2`.
- Mount points are created with `install -d -m 0755`.
- ext4 selected over XFS because Trixie ships e2fsprogs already and the
  16 KiB block size used by the root LV is reused (compatible with the
  Pi 5 page size). XFS would also work; choose ext4 for parity with
  existing rootfs.

## Service ordering

A new oneshot `rpi-storage-provision.service`:

```
[Unit]
Description=Provision containerd / k8s LVs on first NVMe boot
After=local-fs.target rpi-nvme-firstboot.service
Before=containerd.service docker.service
ConditionPathExists=/var/lib/rpi-nvme-firstboot.done
ConditionPathExists=!/var/lib/rpi-storage-provision.done

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rpi-storage-provision.sh

[Install]
WantedBy=multi-user.target
```

The script:
1. Sources `/etc/rpi-storage-provision/config.env`.
2. Refuses to run if `STORAGE_PROFILE=none`, writing the done marker so
   re-runs are no-ops.
3. Validates `rpi_vg` exists and has enough free extents for the
   requested LV sizes; refuses otherwise.
4. Creates the containerd LV (`lvcreate -L $CONTAINERD_LV_SIZE -n containerd rpi_vg`).
5. `mkfs.ext4 -L CONTAINERD /dev/mapper/rpi_vg-containerd`.
6. Mounts at `/var/lib/containerd` and appends an fstab entry.
   - If `/var/lib/containerd` already has content (unlikely on firstboot),
     rsync it into the new LV before mounting, idempotent.
7. Creates the k8s_storage LV.
   - For `rook`: stop here (LV stays raw).
   - For `localpath` / `longhorn`: `mkfs.ext4`, mount at the
     profile-appropriate path, add fstab entry.
8. Profile-specific post-steps:
   - `longhorn`: `apt-get install -y --no-install-recommends open-iscsi nfs-common cryptsetup`,
     `systemctl enable --now iscsid`, write `/etc/modules-load.d/longhorn.conf`
     with `iscsi_tcp` + `dm_crypt`, log a warning if `/boot/config-$(uname -r)`
     is missing `CONFIG_NFS_V4_2=`.
   - `rook`: write `/etc/modules-load.d/rook.conf` with `rbd`, `modprobe rbd`,
     emit a notice file at `/etc/rook-disk-hint` describing the raw LV path.
   - `localpath`: ensure the mount point has `chmod 0755`, write
     `/etc/local-path-hint` with the configured path.
9. Touches `/var/lib/rpi-storage-provision.done`, disables the service.

The script supports `--dry-run` (mirrors `rpi-nvme-migrate.sh` semantics)
and uses the same logging style.

## Build-time deps (image layer)

- `lvm2`, `dmsetup`, `cryptsetup`, `e2fsprogs`, `parted`, `rsync` baked in
  via the existing `nvme-migrate-firstboot` layer packages list (lvm2,
  cryptsetup, dmsetup, e2fsprogs are already there; add the rest if
  missing).
- `nfs-common`, `open-iscsi` are NOT baked in by default to keep the
  base image lean; the script installs them at firstboot when
  `STORAGE_PROFILE=longhorn`.

## Config tunables

`images/layer/nvme-storage-provision-firstboot/config.env.default`:

```sh
STORAGE_PROFILE=none

# Containerd LV

CONTAINERD_LV_NAME=containerd
CONTAINERD_LV_SIZE=100G
CONTAINERD_LV_FS=ext4
CONTAINERD_MOUNT=/var/lib/containerd

# k8s_storage LV

K8S_LV_NAME=k8s_storage
K8S_LV_SIZE=100%FREE
K8S_LV_FS=ext4
# K8S_MOUNT is derived from STORAGE_PROFILE if unset.

K8S_MOUNT=

# Volume group to consume free extents from.

VG_NAME=rpi_vg
```

`STORAGE_PROFILE` can also be set on the kernel command line by an
operator overlay or be edited in `/etc/rpi-storage-provision/config.env`
before the first NVMe-rooted boot.

## Idempotency

- Both markers (`/var/lib/rpi-nvme-firstboot.done` and
  `/var/lib/rpi-storage-provision.done`) are checked via `ConditionPathExists`.
- The script bails (success) if either LV already exists, treating that
  as "already provisioned".
- Profile lock-in: after the first successful run, changing
  `STORAGE_PROFILE` does not retroactively reformat existing LVs. To
  switch, the operator must remove the LVs manually and clear the done
  marker (documented in the runbook).

## Tests

Add to `scripts/test/`:
- `shellcheck.sh` already runs on every shell file; the new script is
  picked up automatically.
- `storage-dry-run.sh` — invokes `rpi-storage-provision.sh --dry-run`
  with each profile via env override; asserts non-zero only when
  preflight fails on a non-Pi host (mirrors the existing firstboot dry
  run smoke test).

## Implementation steps

1. New layer dir + YAML
   `images/layer/nvme-storage-provision-firstboot.yaml`
   and the asset subdirectory with the unit, script and config.env.
2. Update suite layer
   `images/layer/rpi5-nvme-base.yaml` Requires list to include the new
   layer.
3. Wire the customize-hook to install the unit, script, config.env, and
   to ensure the unit is enabled in `multi-user.target.wants/`.
4. Add the dry-run test under `scripts/test/storage-dry-run.sh`.
5. Update `doc/runbooks/flash-and-firstboot.md` with the new variable
   and the "second firstboot phase" expectation.
6. Bump version in layer headers (`X-Env-Layer-Version`).

## Operator workflow

1. Pre-flash: edit `images/layer/nvme-storage-provision-firstboot/config.env.default`
   (or `.env` plumbing) to set `STORAGE_PROFILE`.
2. `scripts/build.sh` → `scripts/flash.sh /dev/sdX`.
3. Insert SD, boot Pi. First boot runs NVMe migration, reboots.
4. Second boot runs storage provisioning before containerd ever starts.
5. Verify: `lsblk`, `lvs`, `systemctl status rpi-storage-provision.service`,
   `cat /var/lib/rpi-storage-provision.done`.
6. Install Kubernetes / chosen storage backend on top.
