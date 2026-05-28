#!/usr/bin/env bash
# scripts/build.sh — wraps rpi-image-gen with the project's .env + secrets.
#
# Usage:
#   ./scripts/build.sh                 # build the image
#   ./scripts/build.sh --shell         # drop into an interactive container
#   ./scripts/build.sh --clean         # remove build/ first
#
# Reads .env (copy from .env.example) and secrets/{ssh_authorized_keys,
# password_hash}. Falls back to a containerised rpi-image-gen if the host
# does not have it installed.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${ROOT}/.env"
ENV_EXAMPLE="${ROOT}/.env.example"
CLEAN=0
SHELL_ONLY=0

for arg in "$@"; do
    case "${arg}" in
        --clean) CLEAN=1 ;;
        --shell) SHELL_ONLY=1 ;;
        --help|-h)
            sed -n '2,12p' "$0" | sed -e 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "unknown flag: ${arg}" >&2; exit 2 ;;
    esac
done

if [[ ! -f "${ENV_FILE}" ]]; then
    echo "error: ${ENV_FILE} is missing. Copy from ${ENV_EXAMPLE} and edit." >&2
    exit 1
fi
set -a
# shellcheck disable=SC1090,SC1091
source "${ENV_FILE}"
set +a

SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-secrets/ssh_authorized_keys}"
PASSWORD_HASH_FILE="${PASSWORD_HASH_FILE:-secrets/password_hash}"
[[ "${SSH_PUBKEY_FILE}" = /* ]] || SSH_PUBKEY_FILE="${ROOT}/${SSH_PUBKEY_FILE}"
[[ "${PASSWORD_HASH_FILE}" = /* ]] || PASSWORD_HASH_FILE="${ROOT}/${PASSWORD_HASH_FILE}"

require_secret() {
    local f="$1"
    [[ -f "${f}" ]] || { echo "error: missing ${f}" >&2; exit 1; }
    local perm
    perm="$(stat -c '%a' "${f}")"
    if [[ "${perm: -2}" != "00" ]]; then
        echo "error: ${f} permissions ${perm} are too open (chmod 600 it)" >&2
        exit 1
    fi
}
require_secret "${SSH_PUBKEY_FILE}"
require_secret "${PASSWORD_HASH_FILE}"

OUTPUT_DIR="${OUTPUT_DIR:-${ROOT}/build}"
mkdir -p "${OUTPUT_DIR}"
if (( CLEAN )); then
    rm -rf "${ROOT}/work" "${OUTPUT_DIR:?}/"*
fi

# rpi-image-gen runs its inner pipeline under `env -i`, so host env vars do
# NOT propagate. Variables must be supplied via the `-- key=value ...` CLI
# overrides which are written into config.env before pipeline runs.
PASSWORD_HASH="$(<"${PASSWORD_HASH_FILE}")"
SSH_PUBKEY="$(<"${SSH_PUBKEY_FILE}")"
IG_OVERRIDES=(
    "IGconf_device_hostname=${HOSTNAME:-rpi-node}"
    "IGconf_device_user1=${USERNAME:-pi}"
    "IGconf_device_user1passhash=${PASSWORD_HASH}"
    "IGconf_device_user1sudo=passwd"
    "IGconf_ssh_pubkey_user1=${SSH_PUBKEY}"
    "IGconf_ssh_pubkey_only=y"
    "IGconf_ieee80211_regdom=${WIFI_COUNTRY:-PL}"
    "IGconf_locale_default=${LOCALE:-en_US.UTF-8}"
    "IGconf_locale_keyboard_keymap=${KEYMAP:-us}"
    "IGconf_locale_keyboard_layout=English (US)"
    "IGconf_locale_timezone=${TIMEZONE:-Europe/Warsaw}"
    "IGconf_rpinvme_storage_profile=${STORAGE_PROFILE:-none}"
)

if [[ -n "${BUILD_DEBUG:-}" ]]; then
    echo "--- IGconf_* overrides about to be passed to rpi-image-gen ---"
    for kv in "${IG_OVERRIDES[@]}"; do
        printf '%s\n' "${kv}" | sed -E 's/(passhash|pubkey_user1)=.*$/\1=<redacted>/'
    done
    echo "----------------------------------------------------------"
fi

resolve_rpi_image_gen() {
    # Per the project convention, rpi-image-gen lives at external/rpi-image-gen
    # as a plain clone (not a submodule). See external/readme.md.
    local candidates=(
        "${RPI_IMAGE_GEN_DIR:-}"
        "${ROOT}/external/rpi-image-gen"
        "${ROOT}/vendor/rpi-image-gen"
        "${ROOT}/../rpi-image-gen"
        "${HOME}/Development/rpi-image-gen"
    )
    for c in "${candidates[@]}"; do
        if [[ -n "${c}" && -x "${c}/rpi-image-gen" ]]; then
            echo "${c}/rpi-image-gen"
            return 0
        fi
    done
    if command -v rpi-image-gen >/dev/null 2>&1; then
        command -v rpi-image-gen
        return 0
    fi
    return 1
}

run_native() {
    local bin
    if ! bin="$(resolve_rpi_image_gen)"; then
        return 1
    fi
    if (( SHELL_ONLY )); then
        echo "Native rpi-image-gen at: ${bin} — dropping into a shell"
        exec "${SHELL:-/bin/bash}"
    fi
    cd "${ROOT}"
    "${bin}" build -S "${ROOT}/images" \
        -c "${ROOT}/images/config/rpi5-nvme-base.yaml" \
        -- "${IG_OVERRIDES[@]}"
}

run_container() {
    local image="${BUILDER_IMAGE:-ghcr.io/raspberrypi/rpi-image-gen:latest}"
    local engine
    if command -v podman >/dev/null 2>&1; then
        engine=podman
    elif command -v docker >/dev/null 2>&1; then
        engine=docker
    else
        echo "error: rpi-image-gen not installed and neither podman nor docker available" >&2
        exit 1
    fi
    echo "Using ${engine} with ${image}"
    local cmd_args=(
        "${engine}" run --rm --privileged
        -v "${ROOT}:/work" -w /work
        "${image}"
    )
    if (( SHELL_ONLY )); then
        exec "${cmd_args[@]}" bash
    else
        exec "${cmd_args[@]}" \
            rpi-image-gen build -S /work/images -c /work/images/config/rpi5-nvme-base.yaml \
            -- "${IG_OVERRIDES[@]}"
    fi
}

MODE="${BUILD_MODE:-auto}"
case "${MODE}" in
    native) run_native ;;
    container) run_container ;;
    auto)
        if resolve_rpi_image_gen >/dev/null 2>&1; then
            run_native
        else
            run_container
        fi
        ;;
    *) echo "unknown BUILD_MODE: ${MODE}" >&2; exit 2 ;;
esac
