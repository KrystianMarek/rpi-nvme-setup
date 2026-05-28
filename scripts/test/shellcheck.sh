#!/usr/bin/env bash
# Run shellcheck against every shell script in the repo.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${ROOT}"

if ! command -v shellcheck >/dev/null 2>&1; then
    echo "error: shellcheck not installed" >&2
    exit 1
fi

mapfile -t files < <(
    find . \
        \( -path ./.git -o -path ./build -o -path ./work -o -path ./.beads \
           -o -path ./external -o -path ./vendor \) -prune -o \
        \( -name '*.sh' -o -name '*.bash' \) -type f -print
)

# Also include scripts with shebang but no extension.
while IFS= read -r f; do
    files+=("${f}")
done < <(
    grep -rIl --binary-files=without-match -E '^#!.*\b(bash|sh)\b' \
        --exclude-dir=.git --exclude-dir=build --exclude-dir=work \
        --exclude-dir=.beads --exclude-dir=external --exclude-dir=vendor \
        . 2>/dev/null | grep -vE '\.(sh|bash)$' || true
)

# Deduplicate.
mapfile -t files < <(printf '%s\n' "${files[@]}" | sort -u)

if (( ${#files[@]} == 0 )); then
    echo "no shell files found"
    exit 0
fi

echo "checking ${#files[@]} file(s):"
printf '  %s\n' "${files[@]}"
shellcheck -x -e SC1090,SC1091 "${files[@]}"
echo "shellcheck clean"
