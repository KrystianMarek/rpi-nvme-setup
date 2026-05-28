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

# IGconf_* env vars consumed by rpi-image-gen built-in layers
# (see https://raspberrypi.github.io/rpi-image-gen/ for the full list).
IGconf_device_user1pass="$(<"${PASSWORD_HASH_FILE}")"
IGconf_ssh_pubkey_user1="$(<"${SSH_PUBKEY_FILE}")"
export IGconf_device_hostname="${HOSTNAME:-rpi-node}"
export IGconf_device_user1="${USERNAME:-pi}"
export IGconf_device_user1pass
export IGconf_device_user1pass_encrypted="y"
export IGconf_ssh_pubkey_user1
export IGconf_ssh_pubkey_only="y"
export IGconf_ieee80211_regdom="${WIFI_COUNTRY:-PL}"
export IGconf_locale="${LOCALE:-en_US.UTF-8}"
export IGconf_keymap="${KEYMAP:-us}"
export IGconf_timezone="${TIMEZONE:-Europe/Warsaw}"

run_native() {
    if (( SHELL_ONLY )); then
        echo "Native rpi-image-gen detected — dropping you into a shell"
        exec "${SHELL:-/bin/bash}"
    fi
    cd "${ROOT}"
    rpi-image-gen build -S "${ROOT}/images" \
        -c "${ROOT}/images/config/rpi5-nvme-base.yaml"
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
        -e IGconf_device_hostname
        -e IGconf_device_user1
        -e IGconf_device_user1pass
        -e IGconf_device_user1pass_encrypted
        -e IGconf_ssh_pubkey_user1
        -e IGconf_ssh_pubkey_only
        -e IGconf_ieee80211_regdom
        -e IGconf_locale
        -e IGconf_keymap
        -e IGconf_timezone
        "${image}"
    )
    if (( SHELL_ONLY )); then
        exec "${cmd_args[@]}" bash
    else
        exec "${cmd_args[@]}" \
            rpi-image-gen build -S /work/images -c /work/images/config/rpi5-nvme-base.yaml
    fi
}

MODE="${BUILD_MODE:-auto}"
case "${MODE}" in
    native) run_native ;;
    container) run_container ;;
    auto)
        if command -v rpi-image-gen >/dev/null 2>&1; then
            run_native
        else
            run_container
        fi
        ;;
    *) echo "unknown BUILD_MODE: ${MODE}" >&2; exit 2 ;;
esac
