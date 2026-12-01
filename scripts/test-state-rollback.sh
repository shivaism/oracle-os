#!/usr/bin/env bash
# Checks oracle-state-rollback: dry run changes nothing, --apply restores the Ubuntu owners on
# the state directories that exist, and stops the units that write to the volume.
# Usage: scripts/test-state-rollback.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/oracle-os/oracle-state-rollback"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/state/restic-copy" "$work/state/restic-copy-deleted" \
    "$work/state/contacts-mirror" "$work/state/wireguard"
# gmail-mirror is deliberately absent.

cat > "$work/bin/chown" <<'STUB'
#!/bin/bash
echo "chown $*" >> "$CALLS"
STUB
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
STUB
chmod +x "$work/bin/"*
export CALLS="$work/calls"

run() {
    : > "$CALLS"
    PATH="$work/bin:$PATH" ORACLE_STATE_ROOT="$work/state" bash "$script" "$@" > "$work/out" 2>&1
}

# 1. Dry run: reports, changes nothing.
run || fail "dry run failed"
[ ! -s "$CALLS" ] || fail "dry run called: $(cat "$CALLS")"
grep -q "would chown -R 995:988 $work/state/restic-copy$" "$work/out" || fail "dry run did not describe restic-copy"

# 2. Apply.
run --apply || fail "apply failed"
for expect in \
    "chown -R 995:988 $work/state/restic-copy" \
    "chown -R 995:988 $work/state/restic-copy-deleted" \
    "chown -R 994:985 $work/state/contacts-mirror"; do
    grep -qxF "$expect" "$CALLS" || fail "missing: $expect"
done
grep -q '^chown .*gmail-mirror' "$CALLS" && fail "touched an absent directory"
grep -q '^chown .*wireguard' "$CALLS" && fail "touched the wireguard directory"
grep -q '^systemctl stop .*vps-wireguard.service' "$CALLS" || fail "did not stop WireGuard before changing owners"
grep -q '^systemctl stop .*gmail-mirror.timer' "$CALLS" || fail "did not stop the mirror timers"
grep -q 'skip .*gmail-mirror (absent)' "$work/out" || fail "absent directory not reported"

# 3. Bad argument.
if run --nope; then fail "an unknown argument was accepted"; fi

echo "PASS: oracle-state-rollback dry run, apply, and unit stop"
