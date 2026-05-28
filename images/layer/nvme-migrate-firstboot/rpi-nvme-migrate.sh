#!/usr/bin/env bash
# rpi-nvme-migrate.sh
#
# First-boot migrator for Raspberry Pi 5 + 52Pi EP-0241 nodes:
#   1. Partition /dev/nvme0n1 (GPT, 512 MiB FAT32 + LVM PV).
#   2. Create VG ${VG_NAME} and a single ${ROOT_LV_SIZE} root LV. The rest of
#      the VG is left as free extents for Longhorn / Rook-Ceph later.
#   3. mkfs, mount, rsync rootfs + copy /boot/firmware to the NVMe.
#   4. Rewrite cmdline.txt, /etc/fstab, regenerate initramfs with LVM.
#   5. Apply EEPROM updates (BOOT_ORDER, PCIE_PROBE, PSU_MAX_CURRENT, ...).
#   6. Mark done, sync, reboot.
#
# Idempotent: refuses to run if the marker /var/lib/rpi-nvme-firstboot.done
# is already present or if ${VG_NAME} already exists.
#
# Run via systemd unit rpi-nvme-firstboot.service. Supports --dry-run.

set -euo pipefail

# --- Defaults (overridden by /etc/rpi-nvme-firstboot/config.env) ------------
NVME_DEVICE="${NVME_DEVICE:-/dev/nvme0n1}"
VG_NAME="${VG_NAME:-rpi_vg}"
ROOT_LV_NAME="${ROOT_LV_NAME:-root}"
ROOT_LV_SIZE="${ROOT_LV_SIZE:-100G}"
BOOT_LABEL="${BOOT_LABEL:-BOOTFW}"
ROOT_LABEL="${ROOT_LABEL:-ROOTFS}"
EEPROM_BOOT_ORDER="${EEPROM_BOOT_ORDER:-0xf416}"
EEPROM_PCIE_PROBE="${EEPROM_PCIE_PROBE:-1}"
EEPROM_PSU_MAX_CURRENT="${EEPROM_PSU_MAX_CURRENT:-5000}"
EEPROM_NET_INSTALL_AT_POWER_ON="${EEPROM_NET_INSTALL_AT_POWER_ON:-1}"
EEPROM_BOOT_UART="${EEPROM_BOOT_UART:-1}"
DRY_RUN="${DRY_RUN:-0}"

# --- Constants --------------------------------------------------------------
DONE_MARKER="/var/lib/rpi-nvme-firstboot.done"
FAIL_MARKER="/var/lib/rpi-nvme-firstboot.failed"
LOG_FILE="${LOG_FILE:-/var/log/rpi-nvme-firstboot.log}"
MNT_NEWROOT="/mnt/nvme-newroot"
MNT_NEWBOOT="${MNT_NEWROOT}/boot/firmware"

# In dry-run mode without root, /var/log is unwritable; redirect.
if [[ "${DRY_RUN}" == "1" && "${EUID}" -ne 0 ]]; then
    LOG_FILE="${TMPDIR:-/tmp}/rpi-nvme-firstboot.dry.log"
fi

# --- CLI --------------------------------------------------------------------
for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY_RUN=1 ;;
        --help|-h)
            sed -n '1,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -euo/d'
            exit 0
            ;;
        *) echo "unknown flag: ${arg}" >&2; exit 2 ;;
    esac
done

# --- Helpers ----------------------------------------------------------------
log() {
    printf '[rpi-nvme-migrate] %s\n' "$*" | tee -a "${LOG_FILE}" >&2
}

run() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        printf '[DRY] %s\n' "$*" | tee -a "${LOG_FILE}" >&2
    else
        log "+ $*"
        "$@"
    fi
}

die() {
    log "FATAL: $*"
    if [[ "${DRY_RUN}" != "1" ]]; then
        touch "${FAIL_MARKER}" 2>/dev/null || true
    fi
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

current_root_device() {
    # Returns the resolved kernel device backing /, e.g. /dev/mmcblk0p2.
    # Handles by-slot/by-uuid/by-partuuid/by-label symlinks.
    local src
    src="$(findmnt -no SOURCE /)"
    readlink -f "${src}" 2>/dev/null || printf '%s\n' "${src}"
}

current_root_parent_disk() {
    # Returns the parent disk of /, e.g. mmcblk0 or sda or nvme0n1.
    lsblk -no PKNAME "$(current_root_device)" 2>/dev/null | head -n1
}

partuuid_of() {
    blkid -o value -s PARTUUID "$1"
}

# --- Preconditions ----------------------------------------------------------
preflight() {
    log "preflight: dry_run=${DRY_RUN} nvme=${NVME_DEVICE} vg=${VG_NAME} root_lv=${ROOT_LV_NAME} (${ROOT_LV_SIZE})"

    [[ "${EUID}" -eq 0 ]] || die "must run as root"
    [[ ! -e "${DONE_MARKER}" ]] || die "${DONE_MARKER} already exists — refusing to run"

    require_cmd findmnt
    require_cmd lsblk
    require_cmd blkid
    require_cmd parted
    require_cmd pvcreate
    require_cmd vgcreate
    require_cmd lvcreate
    require_cmd mkfs.vfat
    require_cmd mkfs.ext4
    require_cmd rsync
    require_cmd rpi-eeprom-config

    [[ -b "${NVME_DEVICE}" ]] || die "${NVME_DEVICE} is not a block device — is the EP-0241 carrier seated and PCIe enabled?"

    local current_root resolved parent_disk nvme_disk
    current_root="$(findmnt -no SOURCE /)"
    resolved="$(current_root_device)"
    parent_disk="$(current_root_parent_disk)"
    nvme_disk="$(basename "${NVME_DEVICE}")"
    log "current root: ${current_root} -> ${resolved} (parent: ${parent_disk:-unknown})"

    if [[ -z "${parent_disk}" ]]; then
        die "could not determine parent disk of ${resolved}"
    fi
    if [[ "${parent_disk}" == "${nvme_disk}" ]]; then
        die "already booted from ${NVME_DEVICE}; nothing to migrate"
    fi
    case "${parent_disk}" in
        mmcblk*|sd*) log "currently booted from removable media (${parent_disk}) — proceeding" ;;
        *) die "current root parent is ${parent_disk}, expected mmcblk* or sd* — refusing to migrate" ;;
    esac

    if vgs --noheadings -o vg_name 2>/dev/null | grep -qw "${VG_NAME}"; then
        die "volume group ${VG_NAME} already exists — refusing to clobber"
    fi

    # Sanity check NVMe size: must be > root LV + 2 GB for overhead.
    local nvme_bytes
    nvme_bytes="$(blockdev --getsize64 "${NVME_DEVICE}")"
    local min_bytes=$((110 * 1024 * 1024 * 1024))
    if (( nvme_bytes < min_bytes )); then
        die "${NVME_DEVICE} too small ($((nvme_bytes / 1024 / 1024)) MiB); need >= 110 GiB"
    fi
}

# --- Partitioning -----------------------------------------------------------
partition_nvme() {
    log "partitioning ${NVME_DEVICE} (any existing data will be destroyed)"
    # Belt-and-braces: zap GPT/MBR/LVM/ext4 signatures from any prior install
    # so lvcreate later never trips on stale FS signatures on reused extents.
    run wipefs -af "${NVME_DEVICE}"
    if command -v sgdisk >/dev/null 2>&1; then
        run sgdisk --zap-all "${NVME_DEVICE}"
    fi
    run dd if=/dev/zero of="${NVME_DEVICE}" bs=1M count=16 conv=fsync
    run parted --script "${NVME_DEVICE}" \
        mklabel gpt \
        mkpart "${BOOT_LABEL}" fat32 1MiB 513MiB \
        set 1 esp on \
        mkpart "${VG_NAME}_PV" 513MiB 100% \
        set 2 lvm on
    run partprobe "${NVME_DEVICE}"
    run udevadm settle
    run wipefs -af "${NVME_DEVICE}p1" || true
    run wipefs -af "${NVME_DEVICE}p2" || true
    run dd if=/dev/zero of="${NVME_DEVICE}p2" bs=1M count=16 conv=fsync
}

build_lvm() {
    log "creating PV / VG / LV"
    run pvcreate -ff -y "${NVME_DEVICE}p2"
    run vgcreate "${VG_NAME}" "${NVME_DEVICE}p2"
    # -Wy + -Zy + --yes makes lvcreate non-interactive and destructive on
    # any leftover FS signatures inherited from previously-allocated extents.
    run lvcreate --yes -Wy -Zy -L "${ROOT_LV_SIZE}" -n "${ROOT_LV_NAME}" "${VG_NAME}"
    run udevadm settle
}

format_filesystems() {
    log "formatting filesystems"
    run mkfs.vfat -F32 -n "${BOOT_LABEL}" "${NVME_DEVICE}p1"
    run mkfs.ext4 -F -L "${ROOT_LABEL}" "/dev/${VG_NAME}/${ROOT_LV_NAME}"
}

# --- Rootfs migration -------------------------------------------------------
mount_targets() {
    log "mounting new root + boot"
    run mkdir -p "${MNT_NEWROOT}"
    run mount "/dev/${VG_NAME}/${ROOT_LV_NAME}" "${MNT_NEWROOT}"
    run mkdir -p "${MNT_NEWBOOT}"
    run mount "${NVME_DEVICE}p1" "${MNT_NEWBOOT}"
}

rsync_root() {
    log "rsyncing rootfs to NVMe (this can take several minutes)"
    # Excludes the boot firmware partition (copied separately) and runtime/
    # virtual filesystems. --numeric-ids keeps UIDs across systems.
    run rsync -aHAX --numeric-ids \
        --info=progress2 \
        --exclude=/dev/* \
        --exclude=/proc/* \
        --exclude=/sys/* \
        --exclude=/run/* \
        --exclude=/tmp/* \
        --exclude=/mnt/* \
        --exclude=/media/* \
        --exclude=/lost+found \
        --exclude=/boot/firmware/* \
        --exclude="${MNT_NEWROOT}" \
        / "${MNT_NEWROOT}/"
    # Recreate empty mountpoint dirs that the excludes erased.
    run mkdir -p \
        "${MNT_NEWROOT}/dev" \
        "${MNT_NEWROOT}/proc" \
        "${MNT_NEWROOT}/sys" \
        "${MNT_NEWROOT}/run" \
        "${MNT_NEWROOT}/tmp" \
        "${MNT_NEWROOT}/mnt" \
        "${MNT_NEWROOT}/media"
    run chmod 1777 "${MNT_NEWROOT}/tmp"
}

copy_firmware() {
    log "copying /boot/firmware to new FAT partition"
    run rsync -a --info=progress2 /boot/firmware/ "${MNT_NEWBOOT}/"
}

# --- Boot rewiring ----------------------------------------------------------
rewrite_fstab() {
    log "rewriting /etc/fstab on new root"
    local boot_partuuid
    boot_partuuid="$(partuuid_of "${NVME_DEVICE}p1")"
    [[ -n "${boot_partuuid}" ]] || die "no PARTUUID on ${NVME_DEVICE}p1"

    local fstab="${MNT_NEWROOT}/etc/fstab"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would write fstab pointing root LV + boot PARTUUID=${boot_partuuid}"
        return
    fi
    cat > "${fstab}" <<EOF
proc            /proc           proc    defaults                0       0
PARTUUID=${boot_partuuid}  /boot/firmware  vfat    defaults                  0       2
/dev/mapper/${VG_NAME}-${ROOT_LV_NAME}  /  ext4  defaults,noatime          0       1
EOF
}

rewrite_cmdline() {
    log "rewriting cmdline.txt on new FAT partition"
    local cmdline="${MNT_NEWBOOT}/cmdline.txt"
    [[ -f "${cmdline}" ]] || die "expected ${cmdline} after copy"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would point cmdline.txt to /dev/mapper/${VG_NAME}-${ROOT_LV_NAME}"
        return
    fi
    # Strip any existing root=/rootfstype= and append our LVM-based values.
    sed -i -E \
        -e 's/[[:space:]]*root=[^[:space:]]+//g' \
        -e 's/[[:space:]]*rootfstype=[^[:space:]]+//g' \
        "${cmdline}"
    local current
    current="$(tr -d '\n' < "${cmdline}")"
    printf '%s root=/dev/mapper/%s-%s rootfstype=ext4 rootwait nvme.shutdown_timeout=10\n' \
        "${current}" "${VG_NAME}" "${ROOT_LV_NAME}" > "${cmdline}"
}

regenerate_initramfs() {
    log "regenerating initramfs on new root (LVM + dm modules)"
    # Bind-mount required pseudo-fs into the chroot so update-initramfs works.
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would chroot ${MNT_NEWROOT} and run update-initramfs -c -k all"
        return
    fi
    for d in proc sys dev dev/pts run; do
        mkdir -p "${MNT_NEWROOT}/${d}"
        mount --bind "/${d}" "${MNT_NEWROOT}/${d}"
    done
    trap '_initramfs_unmount' RETURN

    # Ensure lvm2 is staged in the new root (we installed it at build time
    # via the layer's packages: list, but assert).
    chroot "${MNT_NEWROOT}" dpkg -s lvm2 >/dev/null 2>&1 \
        || chroot "${MNT_NEWROOT}" apt-get install -y --no-install-recommends lvm2 initramfs-tools

    # Force device-mapper into the initramfs.
    install -d -m 0755 "${MNT_NEWROOT}/etc/initramfs-tools/modules.d"
    cat > "${MNT_NEWROOT}/etc/initramfs-tools/modules" <<EOF
# Forced in by rpi-nvme-migrate.sh so the kernel can find /dev/mapper/${VG_NAME}-${ROOT_LV_NAME}.
dm_mod
dm_snapshot
dm_mirror
EOF
    chroot "${MNT_NEWROOT}" update-initramfs -c -k all
}

_initramfs_unmount() {
    for d in run dev/pts dev sys proc; do
        umount -lf "${MNT_NEWROOT}/${d}" 2>/dev/null || true
    done
}

ensure_auto_initramfs() {
    local cfg="${MNT_NEWBOOT}/config.txt"
    if grep -qE '^[[:space:]]*auto_initramfs=1' "${cfg}" 2>/dev/null; then
        return
    fi
    log "appending auto_initramfs=1 to config.txt"
    if [[ "${DRY_RUN}" != "1" ]]; then
        printf '\n# Auto-load initramfs files; needed for LVM-rooted boot.\nauto_initramfs=1\n' >> "${cfg}"
    fi
}

# --- EEPROM -----------------------------------------------------------------
apply_eeprom() {
    log "applying EEPROM updates"
    local tmp
    tmp="$(mktemp)"
    rpi-eeprom-config > "${tmp}" || die "could not read current EEPROM config"

    # Replace or insert each desired key=value pair under [all].
    _eeprom_set() {
        local key="$1" val="$2"
        if grep -qE "^${key}=" "${tmp}"; then
            sed -i -E "s|^${key}=.*|${key}=${val}|" "${tmp}"
        else
            printf '%s=%s\n' "${key}" "${val}" >> "${tmp}"
        fi
    }
    _eeprom_set BOOT_UART          "${EEPROM_BOOT_UART}"
    _eeprom_set PCIE_PROBE         "${EEPROM_PCIE_PROBE}"
    _eeprom_set BOOT_ORDER         "${EEPROM_BOOT_ORDER}"
    _eeprom_set PSU_MAX_CURRENT    "${EEPROM_PSU_MAX_CURRENT}"
    _eeprom_set NET_INSTALL_AT_POWER_ON "${EEPROM_NET_INSTALL_AT_POWER_ON}"

    log "new EEPROM config (will be applied at next reboot):"
    sed 's/^/    /' "${tmp}" | tee -a "${LOG_FILE}"

    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would: rpi-eeprom-config --apply ${tmp}"
    else
        rpi-eeprom-config --apply "${tmp}"
    fi
    rm -f "${tmp}"
}

# --- Finalization -----------------------------------------------------------
finalize() {
    log "writing done marker on new root + disabling firstboot unit"
    if [[ "${DRY_RUN}" != "1" ]]; then
        install -d -m 0755 "${MNT_NEWROOT}/var/lib"
        touch "${MNT_NEWROOT}${DONE_MARKER}"
        rm -f "${MNT_NEWROOT}/etc/systemd/system/multi-user.target.wants/rpi-nvme-firstboot.service"
    else
        log "[DRY] would touch ${MNT_NEWROOT}${DONE_MARKER}"
    fi
}

unmount_all() {
    log "unmounting NVMe targets"
    run sync
    run umount "${MNT_NEWBOOT}" || true
    run umount "${MNT_NEWROOT}" || true
}

reboot_now() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would reboot"
        return
    fi
    log "rebooting into NVMe-rooted system"
    sync
    systemctl reboot
}

# --- Entry point ------------------------------------------------------------
main() {
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    : > "${LOG_FILE}" 2>/dev/null || LOG_FILE=/dev/null
    log "starting at $(date -Iseconds)"

    preflight
    partition_nvme
    build_lvm
    format_filesystems
    mount_targets
    rsync_root
    copy_firmware
    rewrite_fstab
    rewrite_cmdline
    ensure_auto_initramfs
    regenerate_initramfs
    apply_eeprom
    finalize
    unmount_all
    log "migration complete; rebooting"
    reboot_now
}

main "$@"
