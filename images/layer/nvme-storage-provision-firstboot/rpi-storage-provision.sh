#!/usr/bin/env bash
# rpi-storage-provision.sh
#
# Second-phase first-boot automation for Raspberry Pi 5 + EP-0241 nodes.
# Runs once after rpi-nvme-firstboot.service has migrated / to the NVMe
# and the Pi has rebooted into /dev/mapper/${VG_NAME}-root.
#
# Carves the remaining rpi_vg free extents into:
#   - a dedicated containerd LV (ext4, mounted at /var/lib/containerd)
#   - a dedicated k8s_storage LV (treatment depends on STORAGE_PROFILE)
#
# Supports --dry-run (no destructive actions, prints intended commands).

set -euo pipefail

# --- Defaults (overridden by /etc/rpi-storage-provision/config.env) --------
STORAGE_PROFILE="${STORAGE_PROFILE:-none}"

CONTAINERD_LV_NAME="${CONTAINERD_LV_NAME:-containerd}"
CONTAINERD_LV_SIZE="${CONTAINERD_LV_SIZE:-100G}"
CONTAINERD_LV_FS="${CONTAINERD_LV_FS:-ext4}"
CONTAINERD_MOUNT="${CONTAINERD_MOUNT:-/var/lib/containerd}"

K8S_LV_NAME="${K8S_LV_NAME:-k8s_storage}"
K8S_LV_SIZE="${K8S_LV_SIZE:-100%FREE}"
K8S_LV_FS="${K8S_LV_FS:-ext4}"
K8S_MOUNT="${K8S_MOUNT:-}"

VG_NAME="${VG_NAME:-rpi_vg}"

DRY_RUN="${DRY_RUN:-0}"

# --- Constants -------------------------------------------------------------
DONE_MARKER="/var/lib/rpi-storage-provision.done"
FAIL_MARKER="/var/lib/rpi-storage-provision.failed"
LOG_FILE="${LOG_FILE:-/var/log/rpi-storage-provision.log}"
CONFIG_FILE="/etc/rpi-storage-provision/config.env"
FSTAB="/etc/fstab"
FSTAB_TAG="# rpi-storage-provision"

# In dry-run mode without root, /var/log is unwritable; redirect.
if [[ "${DRY_RUN}" == "1" && "${EUID}" -ne 0 ]]; then
    LOG_FILE="${TMPDIR:-/tmp}/rpi-storage-provision.dry.log"
fi

# --- CLI -------------------------------------------------------------------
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

# --- Helpers ---------------------------------------------------------------
log() {
    printf '[rpi-storage-provision] %s\n' "$*" | tee -a "${LOG_FILE}" >&2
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

derive_k8s_mount() {
    if [[ -n "${K8S_MOUNT}" ]]; then
        return
    fi
    case "${STORAGE_PROFILE}" in
        longhorn)  K8S_MOUNT="/var/lib/longhorn" ;;
        localpath) K8S_MOUNT="/opt/local-path-provisioner" ;;
        rook)      K8S_MOUNT="" ;;   # raw LV, no mount
        none|*)    K8S_MOUNT="" ;;
    esac
}

lv_exists() {
    local lv="$1"
    lvs --noheadings -o lv_name "${VG_NAME}" 2>/dev/null \
        | awk '{$1=$1};1' | grep -qx "${lv}"
}

mapper_path() {
    printf '/dev/mapper/%s-%s\n' "${VG_NAME}" "$1"
}

ensure_fstab_entry() {
    # ensure_fstab_entry <device> <mount> <fstype> <options>
    local dev="$1" mnt="$2" fst="$3" opts="$4"
    if grep -Fq " ${mnt} " "${FSTAB}" 2>/dev/null; then
        log "fstab already has an entry for ${mnt}; leaving alone"
        return
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would append to ${FSTAB}: ${dev} ${mnt} ${fst} ${opts} 0 2"
        return
    fi
    printf '%s  %s  %s  %s  0  2  %s\n' \
        "${dev}" "${mnt}" "${fst}" "${opts}" "${FSTAB_TAG}" >> "${FSTAB}"
}

# --- Preconditions ---------------------------------------------------------
preflight() {
    log "preflight: dry_run=${DRY_RUN} profile=${STORAGE_PROFILE} vg=${VG_NAME}"
    log "  containerd: lv=${CONTAINERD_LV_NAME} size=${CONTAINERD_LV_SIZE} fs=${CONTAINERD_LV_FS} mount=${CONTAINERD_MOUNT}"
    log "  k8s_storage: lv=${K8S_LV_NAME} size=${K8S_LV_SIZE} fs=${K8S_LV_FS} mount=${K8S_MOUNT:-<raw>}"

    [[ "${EUID}" -eq 0 ]] || die "must run as root"
    [[ ! -e "${DONE_MARKER}" ]] || die "${DONE_MARKER} already exists — refusing to run"

    case "${STORAGE_PROFILE}" in
        none|localpath|longhorn|rook) ;;
        *) die "unknown STORAGE_PROFILE=${STORAGE_PROFILE} (expected one of: none, localpath, longhorn, rook)" ;;
    esac

    require_cmd lvs
    require_cmd vgs
    require_cmd lvcreate
    require_cmd findmnt

    if ! vgs --noheadings -o vg_name 2>/dev/null \
        | awk '{$1=$1};1' | grep -qx "${VG_NAME}"; then
        die "volume group ${VG_NAME} not found — has the NVMe migration run?"
    fi
}

# --- LV creation ----------------------------------------------------------
create_lv() {
    local name="$1" size="$2"
    if lv_exists "${name}"; then
        log "LV ${VG_NAME}/${name} already exists — skipping create"
        return 0
    fi
    case "${size}" in
        *%FREE|*%VG|*%PVS) run lvcreate --yes -Wy -Zy -l "${size}" -n "${name}" "${VG_NAME}" ;;
        *)                 run lvcreate --yes -Wy -Zy -L "${size}" -n "${name}" "${VG_NAME}" ;;
    esac
    run udevadm settle
}

mkfs_lv() {
    local lv="$1" fs="$2" label="$3"
    local dev
    dev="$(mapper_path "${lv}")"
    if [[ ! -e "${dev}" && "${DRY_RUN}" != "1" ]]; then
        die "expected ${dev} after lvcreate"
    fi
    # Don't reformat an LV that already has a recognised FS.
    local existing
    existing="$(blkid -o value -s TYPE "${dev}" 2>/dev/null || true)"
    if [[ -n "${existing}" ]]; then
        log "${dev} already has filesystem ${existing} — skipping mkfs"
        return
    fi
    case "${fs}" in
        ext4) run mkfs.ext4 -F -L "${label}" "${dev}" ;;
        xfs)  require_cmd mkfs.xfs; run mkfs.xfs -L "${label}" "${dev}" ;;
        *)    die "unsupported FS: ${fs}" ;;
    esac
}

migrate_existing_dir() {
    # If <mount> already exists and has files (e.g. containerd ran once),
    # copy them into the fresh LV before mounting over the directory.
    local dev="$1" mnt="$2"
    if [[ ! -d "${mnt}" ]] || [[ -z "$(ls -A "${mnt}" 2>/dev/null)" ]]; then
        return
    fi
    log "${mnt} is non-empty; migrating contents into ${dev} before mount"
    local stage
    stage="$(mktemp -d)"
    run mount "${dev}" "${stage}"
    run rsync -aHAX --numeric-ids "${mnt}/" "${stage}/"
    run umount "${stage}"
    rmdir "${stage}" 2>/dev/null || true
}

mount_lv() {
    local lv="$1" mnt="$2" fs="$3"
    [[ -n "${mnt}" ]] || return 0
    local dev
    dev="$(mapper_path "${lv}")"
    run install -d -m 0755 "${mnt}"
    migrate_existing_dir "${dev}" "${mnt}"
    if findmnt -no SOURCE "${mnt}" >/dev/null 2>&1; then
        log "${mnt} is already mounted; skipping"
    else
        run mount "${dev}" "${mnt}"
    fi
    ensure_fstab_entry "${dev}" "${mnt}" "${fs}" "defaults,noatime,nofail"
}

# --- Profile post-steps ----------------------------------------------------
post_longhorn() {
    log "longhorn post-steps: install open-iscsi/nfs-common/cryptsetup, enable iscsid"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would: apt-get install -y --no-install-recommends open-iscsi nfs-common cryptsetup"
        log "[DRY] would: systemctl enable --now iscsid"
        log "[DRY] would: write /etc/modules-load.d/longhorn.conf"
        return
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        open-iscsi nfs-common cryptsetup
    install -d -m 0755 /etc/modules-load.d
    cat > /etc/modules-load.d/longhorn.conf <<'EOF'
# Loaded for Longhorn (rpi-storage-provision)
iscsi_tcp
dm_crypt
EOF
    modprobe iscsi_tcp || true
    modprobe dm_crypt || true
    systemctl enable --now iscsid

    if [[ -r "/boot/config-$(uname -r)" ]] \
        && ! grep -qE '^CONFIG_NFS_V4_2=(y|m)' "/boot/config-$(uname -r)"; then
        log "WARNING: kernel /boot/config-$(uname -r) lacks CONFIG_NFS_V4_2; Longhorn RWX/backup may be limited"
    fi
}

post_rook() {
    log "rook post-steps: persist rbd kmod, emit raw LV hint"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would: write /etc/modules-load.d/rook.conf and modprobe rbd"
        return
    fi
    install -d -m 0755 /etc/modules-load.d
    cat > /etc/modules-load.d/rook.conf <<'EOF'
# Loaded for Rook-Ceph (rpi-storage-provision)
rbd
nbd
EOF
    modprobe rbd || log "WARNING: modprobe rbd failed; OSD setup may fail"
    modprobe nbd || true
    cat > /etc/rook-disk-hint <<EOF
# Rook OSD candidate LV (raw, unformatted) prepared by rpi-storage-provision.
device=$(mapper_path "${K8S_LV_NAME}")
EOF
}

post_localpath() {
    log "localpath post-steps: ensure ${K8S_MOUNT} exists with 0755"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would: install -d -m 0755 ${K8S_MOUNT} and write /etc/local-path-hint"
        return
    fi
    install -d -m 0755 "${K8S_MOUNT}"
    cat > /etc/local-path-hint <<EOF
# local-path-provisioner default path prepared by rpi-storage-provision.
path=${K8S_MOUNT}
EOF
}

post_steps() {
    case "${STORAGE_PROFILE}" in
        longhorn)  post_longhorn ;;
        rook)      post_rook ;;
        localpath) post_localpath ;;
    esac
}

# --- Finalization ---------------------------------------------------------
finalize() {
    log "writing done marker + disabling unit"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log "[DRY] would: touch ${DONE_MARKER} and disable rpi-storage-provision.service"
        return
    fi
    install -d -m 0755 "$(dirname "${DONE_MARKER}")"
    touch "${DONE_MARKER}"
    rm -f "/etc/systemd/system/multi-user.target.wants/rpi-storage-provision.service" 2>/dev/null || true
}

# --- Entry point ----------------------------------------------------------
main() {
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    : > "${LOG_FILE}" 2>/dev/null || LOG_FILE=/dev/null
    log "starting at $(date -Iseconds)"

    # Pull operator overrides if present.
    if [[ -r "${CONFIG_FILE}" ]]; then
        set -a
        # shellcheck source=/dev/null
        . "${CONFIG_FILE}"
        set +a
    fi

    derive_k8s_mount
    preflight

    if [[ "${STORAGE_PROFILE}" == "none" ]]; then
        log "STORAGE_PROFILE=none; writing done marker and exiting"
        finalize
        return 0
    fi

    require_cmd mkfs.ext4
    require_cmd rsync
    require_cmd blkid

    create_lv "${CONTAINERD_LV_NAME}" "${CONTAINERD_LV_SIZE}"
    mkfs_lv  "${CONTAINERD_LV_NAME}" "${CONTAINERD_LV_FS}" "CONTAINERD"
    mount_lv "${CONTAINERD_LV_NAME}" "${CONTAINERD_MOUNT}" "${CONTAINERD_LV_FS}"

    create_lv "${K8S_LV_NAME}" "${K8S_LV_SIZE}"
    if [[ "${STORAGE_PROFILE}" == "rook" ]]; then
        log "profile=rook: leaving ${K8S_LV_NAME} unformatted"
    else
        mkfs_lv  "${K8S_LV_NAME}" "${K8S_LV_FS}" "K8SDATA"
        mount_lv "${K8S_LV_NAME}" "${K8S_MOUNT}" "${K8S_LV_FS}"
    fi

    post_steps
    finalize
    log "storage provisioning complete (profile=${STORAGE_PROFILE})"
}

main "$@"
