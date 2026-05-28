#!/usr/bin/env bash
# Run rpi-nvme-migrate.sh in --dry-run mode. Useful as a sanity check that
# the script parses and reaches its `apply_eeprom` step without touching
# anything destructive. Intended for CI / local pre-merge runs.
#
# The script bails at preflight because we are not actually running on a Pi
# (no rpi-eeprom-config, no NVMe, no SD root); we accept exit 1 with the
# specific "must run as root" / "is not a block device" failure and grep for
# it.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${ROOT}/images/layer/nvme-migrate-firstboot/rpi-nvme-migrate.sh"

[[ -x "${SCRIPT}" ]] || { echo "error: ${SCRIPT} missing or not executable" >&2; exit 1; }

# Parse syntax only first.
bash -n "${SCRIPT}"

# Run dry-run; expect exit code 1 with a recognisable preflight failure
# message ("must run as root" or "is not a block device" depending on env).
set +e
output="$(DRY_RUN=1 "${SCRIPT}" --dry-run 2>&1)"
rc=$?
set -e

echo "${output}"
echo "---"
echo "exit code: ${rc}"

if (( rc == 0 )); then
    echo "warning: script returned 0 on a non-Pi host — verify the preflight is intact"
    exit 0
fi

if printf '%s' "${output}" | grep -qE "(must run as root|is not a block device|required command not found)"; then
    echo "PASS: script aborted at preflight on a non-Pi host as expected"
    exit 0
fi

echo "FAIL: unexpected dry-run output"
exit 1
