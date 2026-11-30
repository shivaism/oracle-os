#!/usr/bin/env bash
# Fails when README.md falls behind shipped timers, or when private keys appear in the repo.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
readme="$repo/README.md"
missing=0

while IFS= read -r -d '' unit; do
    name="$(basename "$unit")"
    if ! grep -qF -- "$name" "$readme"; then
        echo "README.md does not mention $name" >&2
        missing=1
    fi
done < <(find "$repo/rootfs/etc/systemd/system" -maxdepth 1 -type f -name '*.timer' -print0 | sort -z)

if grep -rnE 'BEGIN [A-Z ]*PRIVATE KEY' "$repo" --exclude-dir=.git >/dev/null 2>&1; then
    echo "Private key material detected in repository!" >&2
    missing=1
fi

exit "$missing"
