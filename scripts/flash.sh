#!/usr/bin/env bash
# scripts/flash.sh — write the built image to an SD card. Refuses to flash
# anything that looks like a system disk and asks for explicit confirmation.
#
# Usage:
#   ./scripts/flash.sh /dev/sda
#   ./scripts/flash.sh /dev/sda --image build/rpi5-nvme-base.img
#   ./scripts/flash.sh /dev/sda --yes              # skip confirmation prompt
#   ./scripts/flash.sh --eject /dev/sda            # only sync + eject
#
# Prefers `rpi-imager --cli` if installed (correct progress, verify, eject),
# else falls back to `dd` + `sync`.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${ROOT}/build/rpi5-nvme-base.img"
YES=0
DEVICE=""
EJECT_ONLY=0

while (( $# > 0 )); do
    case "$1" in
        --image)  IMAGE="$2"; shift 2 ;;
        --yes|-y) YES=1; shift ;;
        --eject)  EJECT_ONLY=1; shift ;;
        --help|-h)
            sed -n '2,10p' "$0" | sed -e 's/^# \{0,1\}//'
            exit 0
            ;;
        -*) echo "unknown flag: $1" >&2; exit 2 ;;
        *)
            if [[ -z "${DEVICE}" ]]; then DEVICE="$1"; shift
            else echo "extra positional argument: $1" >&2; exit 2; fi
            ;;
    esac
done

[[ -n "${DEVICE}" ]] || { echo "usage: $0 /dev/sdX" >&2; exit 2; }
[[ -b "${DEVICE}" ]] || { echo "error: ${DEVICE} is not a block device" >&2; exit 1; }

# Safety: refuse to touch the disk that holds /.
root_src="$(findmnt -no SOURCE / | sed 's:[0-9]*$::')"
if [[ "${DEVICE}" == "${root_src}" ]]; then
    echo "error: ${DEVICE} is the disk holding /, refusing to flash" >&2
    exit 1
fi

# Refuse anything > 256 GB (SD cards in the field are realistically <= 256 GB
# and the typical USB readers expose them as sd*; a large drive almost
# certainly is not the SD you want to clobber).
size_bytes="$(sudo blockdev --getsize64 "${DEVICE}")"
limit=$((256 * 1024 * 1024 * 1024))
if (( size_bytes > limit )); then
    echo "error: ${DEVICE} is $((size_bytes / 1024 / 1024 / 1024)) GiB — refusing (limit 256 GiB)." >&2
    echo "Pass --image and the correct device explicitly if you are sure." >&2
    exit 1
fi

if (( EJECT_ONLY )); then
    sync
    udisksctl power-off -b "${DEVICE}" 2>/dev/null || eject "${DEVICE}" 2>/dev/null || true
    echo "Eject attempted on ${DEVICE}"
    exit 0
fi

[[ -f "${IMAGE}" ]] || { echo "error: image ${IMAGE} not found — run scripts/build.sh first" >&2; exit 1; }

echo "About to flash:"
echo "  image  : ${IMAGE}"
echo "  device : ${DEVICE}  ($((size_bytes / 1024 / 1024 / 1024)) GiB)"
echo
if (( ! YES )); then
    read -r -p "Type the device path again to confirm: " confirm
    [[ "${confirm}" == "${DEVICE}" ]] || { echo "aborted"; exit 1; }
fi

if command -v rpi-imager >/dev/null 2>&1; then
    sudo rpi-imager --cli "${IMAGE}" "${DEVICE}"
else
    sudo dd if="${IMAGE}" of="${DEVICE}" bs=4M status=progress conv=fsync
fi
sync
echo "done"
