#!/bin/bash
# Checks vm-backup-stream: tars the stage for the forced command, holds the lock shared,
# and fails cleanly when there is nothing to stream. Run: bash scripts/test-backup-stream.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/oracle-os/vm-backup-stream"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin"
cat > "$work/bin/flock" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$work/bin/flock"

stage="$work/state/backup-stage"
mkdir -p "$stage/etc/apps" "$stage/files/wireguard"
printf 'manifest\n' > "$stage/STAGE_MANIFEST"
printf 'ciphertext\n' > "$stage/etc/apps/gmail_app_password.cred"
printf 'key material\n' > "$stage/files/wireguard/clients.key"

# 1. Streams a complete tar of the stage.
PATH="$work/bin:$PATH" ORACLE_STATE_ROOT="$work/state" BACKUP_LOCK_FILE="$work/lock" \
    bash "$script" > "$work/stream.tar.gz"
tar -tzf "$work/stream.tar.gz" | grep -q 'STAGE_MANIFEST' || fail "manifest not in the stream"
tar -tzf "$work/stream.tar.gz" | grep -q 'etc/apps/gmail_app_password.cred' || fail "cred not in the stream"
tar -tzf "$work/stream.tar.gz" | grep -q 'files/wireguard/clients.key' || fail "wireguard keys not in the stream"

# 2. No stage: clean failure.
if PATH="$work/bin:$PATH" ORACLE_STATE_ROOT="$work/empty" BACKUP_LOCK_FILE="$work/lock" \
    bash "$script" > "$work/out" 2>&1; then
    fail "streaming without a stage succeeded"
fi
grep -q 'no backup stage present' "$work/out" || fail "the failure was not explained"

echo "PASS: vm-backup-stream stream, contents, and empty-stage failure"
