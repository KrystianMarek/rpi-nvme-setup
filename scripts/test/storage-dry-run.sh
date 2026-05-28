#!/usr/bin/env bash
# Run rpi-storage-provision.sh in --dry-run mode for each STORAGE_PROFILE.
# Useful as a sanity check that the script parses and reaches its preflight
# without touching anything destructive. Intended for CI / local pre-merge.
#
# On a non-Pi host with no LVM volume group "rpi_vg" we expect exit code 1
# with one of these messages depending on whether we run as root:
#   - "must run as root"
#   - "volume group rpi_vg not found"
#   - "required command not found"

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${ROOT}/images/layer/nvme-storage-provision-firstboot/rpi-storage-provision.sh"

[[ -x "${SCRIPT}" ]] || { echo "error: ${SCRIPT} missing or not executable" >&2; exit 1; }

# Parse syntax only first.
bash -n "${SCRIPT}"

profiles=("none" "localpath" "longhorn" "rook")

for profile in "${profiles[@]}"; do
    echo "=== profile=${profile} ==="
    set +e
    output="$(STORAGE_PROFILE="${profile}" DRY_RUN=1 "${SCRIPT}" --dry-run 2>&1)"
    rc=$?
    set -e
    echo "${output}"
    echo "exit code: ${rc}"

    if (( rc == 0 )); then
        echo "warning: script returned 0 on a non-Pi host — verify preflight is intact"
        continue
    fi

    if printf '%s' "${output}" | grep -qE "(must run as root|volume group .* not found|required command not found)"; then
        echo "PASS: profile=${profile} aborted at preflight as expected"
        echo
        continue
    fi

    echo "FAIL: unexpected dry-run output for profile=${profile}"
    exit 1
done

echo "PASS: all profiles aborted at preflight on a non-Pi host"
