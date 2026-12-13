#!/bin/bash
# Checks restic-copy's pack-hash verification of the copy, with rclone stubbed out.
# Run: bash scripts/test-restic-copy.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/oracle-os/restic-copy"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/creds" "$work/run" "$work/dest/data/ab" "$work/dest/index" "$work/dest/snapshots" "$work/dest/keys"
printf '[x]\n' > "$work/creds/rclone.conf"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/rclone"
chmod +x "$work/bin/rclone"

# sha256sum shim for macOS.
if ! command -v sha256sum >/dev/null; then
    printf '#!/bin/bash\nshasum -a 256 "$@"\n' > "$work/bin/sha256sum"
    chmod +x "$work/bin/sha256sum"
fi

put() { # dir content: store a file named after its SHA-256
    local sum
    sum="$(printf '%s' "$2" | PATH="$work/bin:$PATH" sha256sum | cut -d' ' -f1)"
    printf '%s' "$2" > "$1/$sum"
    echo "$sum"
}
put "$work/dest/data/ab" "pack one" >/dev/null
put "$work/dest/index" "index one" >/dev/null
put "$work/dest/snapshots" "snapshot one" >/dev/null
printf 'key material' > "$work/dest/keys/not-a-hash"   # keys/ is not content-addressed
printf 'config' > "$work/dest/config"

run() {
    PATH="$work/bin:$PATH" CREDENTIALS_DIRECTORY="$work/creds" RUNTIME_DIRECTORY="$work/run" \
        RESTIC_COPY_SRC=stub: RESTIC_COPY_DEST="$work/dest" RESTIC_COPY_TRASH="$work/trash" \
        RESTIC_COPY_VERIFY="$1" bash "$script"
}
mkdir -p "$work/trash"

run 7 > "$work/out" 2>&1 || fail "healthy copy failed: $(cat "$work/out")"
grep -q 'pack hashes verified' "$work/out" || fail "no verification line on day 7"

run 3 > "$work/out" 2>&1 || fail "non-verify day failed"
grep -q 'verified' "$work/out" && fail "verified on a non-verify day"

# Damage a pack: its content no longer matches its name.
pack="$(find "$work/dest/data" -type f | head -1)"
printf 'rotten' > "$pack"
if run 7 > "$work/out" 2>&1; then fail "a damaged pack passed"; fi
grep -q "CORRUPT data/${pack##*/}" "$work/out" || fail "damaged pack not named: $(cat "$work/out")"
run 3 >/dev/null 2>&1 || fail "damage should only be looked for on the verify day"

echo "PASS: restic-copy pack verification"
