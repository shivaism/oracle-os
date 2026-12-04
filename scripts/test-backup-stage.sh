#!/bin/bash
# Checks vm-backup-stage: allow-list staging, per-owner dumps, fail-closed assertions,
# the manifest, and the atomic symlink swap. Run: bash scripts/test-backup-stage.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/oracle-os/vm-backup-stage"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Shims for cross-platform test runs: runuser (tests never run as root), flock and
# sha256sum/sort (macOS), and mv -T (BSD mv).
mkdir -p "$work/bin"
cat > "$work/bin/runuser" <<'EOF'
#!/bin/bash
[ "${1:-}" = -u ] && shift 2
[ "${1:-}" = -- ] && shift
exec "$@"
EOF
cat > "$work/bin/flock" <<'EOF'
#!/bin/bash
exit 0
EOF
real_mv="$(command -v mv)"
cat > "$work/bin/mv" <<EOF
#!/bin/bash
if [ "\${1:-}" = -T ]; then
  shift
  # BSD mv follows a symlink destination instead of replacing it; rename() is atomic.
  exec python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "\$@"
fi
exec $real_mv "\$@"
EOF
cat > "$work/bin/sha256sum" <<'EOF'
#!/bin/bash
exec shasum -a 256 "$@" 2>/dev/null || exec sha256sum "$@"
EOF
cat > "$work/bin/sort" <<'EOF'
#!/bin/bash
if command -v gsort >/dev/null 2>&1; then exec gsort "$@"; fi
exec /usr/bin/sort "$@"
EOF
chmod +x "$work/bin/"*
# runuser's python3 dump needs the real python3; everything else is shimmed.
ln -sf "$(command -v python3)" "$work/bin/python3"

me="$(id -un)"
state="$work/state"
list="$work/vm-backup.d"
mkdir -p "$state" "$list" "$work/etc/apps"

export BACKUP_LOCK_FILE="$work/lock" BACKUP_STAGE_USER="$me" \
    BACKUP_SECRET_FILE="$work/secret" BACKUP_ETC_DIR="$work/etc" \
    BACKUP_STAGE_MAX_MB=8 BACKUP_LIST_DIR="$list" ORACLE_STATE_ROOT="$state"

# Fixtures: two allow-listed apps, a credential, a fake host secret.
python3 - "$state/gmail-mirror" <<'PY'
import os, sqlite3, sys
os.makedirs(sys.argv[1], exist_ok=True)
db = sqlite3.connect(os.path.join(sys.argv[1], "state.sqlite3"))
db.execute("CREATE TABLE t (x TEXT)")
db.execute("INSERT INTO t VALUES ('hello')")
db.commit()
PY
python3 - "$state/contacts-mirror" <<'PY'
import os, sqlite3, sys
os.makedirs(sys.argv[1], exist_ok=True)
db = sqlite3.connect(os.path.join(sys.argv[1], "state.sqlite3"))
db.execute("CREATE TABLE t (x TEXT)")
db.commit()
PY
mkdir -p "$state/wireguard" "$work/etc/apps"
printf 'key material\n' > "$state/wireguard/clients.key"
printf 'setting\n' > "$work/etc/apps/alert-email"
printf 'ciphertext\n' > "$work/etc/apps/gmail_app_password.cred"
printf 'host-secret\n' > "$work/secret"
printf 'db=%s/gmail-mirror/state.sqlite3\nowner=%s\n' "$state" "$me" > "$list/gmail-mirror.conf"
printf 'dir=%s/wireguard\n' "$state" > "$list/wireguard.conf"
printf 'db=%s/contacts-mirror/state.sqlite3\nowner=%s\n' "$state" "$me" > "$list/contacts-mirror.conf"
printf 'dir=%s/etc/apps\n' "$work" > "$list/vm-health.conf"

run_stage() {
    PATH="$work/bin:$PATH" bash "$script" > "$work/out" 2>&1
}

# 1. A full staging run: symlink flip, manifest, dumps, copied trees and creds.
run_stage || fail "first staging run failed"
[ -L "$state/backup-stage" ] || fail "live stage is not a symlink"
target="$(readlink "$state/backup-stage")"
[ -f "$target/dumps/gmail-mirror/state.sqlite3" ] || fail "gmail dump missing"
[ -f "$target/dumps/contacts-mirror/state.sqlite3" ] || fail "contacts dump missing"
[ -f "$target/files/wireguard/clients.key" ] || fail "wireguard copy missing"
[ -f "$target/etc/apps/gmail_app_password.cred" ] || fail "cred copy missing"
grep -q '^stage 20' "$target/STAGE_MANIFEST" || fail "manifest missing its timestamp"
grep -q '^credential-fingerprint ' "$target/STAGE_MANIFEST" || fail "manifest missing the secret fingerprint"
if ! python3 - "$target/dumps/gmail-mirror/state.sqlite3" <<'PY'
import sqlite3, sys
row = sqlite3.connect(sys.argv[1]).execute("SELECT x FROM t").fetchone()
raise SystemExit(0 if row == ("hello",) else 1)
PY
then
    fail "the dumped database does not read back"
fi

# 2. The dump verified itself and the stage rejects a forbidden file: a -wal sidecar.
python3 -c "import sqlite3; sqlite3.connect('$target/dumps/gmail-mirror/state.sqlite3').close()"
printf 'wal\n' > "$state/wireguard/clients.key-wal"
if run_stage; then fail "a -wal file was staged without complaint"; fi
rm "$state/wireguard/clients.key-wal"

# 3. A symlink staged into the tree fails the run.
ln -s /etc/passwd "$state/wireguard/link"
if run_stage; then fail "a symlink was staged without complaint"; fi
rm "$state/wireguard/link"

# 4. Oversize stages fail.
dd if=/dev/zero of="$state/wireguard/big" bs=1m count=10 2>/dev/null || dd if=/dev/zero of="$state/wireguard/big" bs=1048576 count=10 2>/dev/null
if run_stage; then fail "an oversize stage was swapped in"; fi
rm "$state/wireguard/big"

# 5. A second run flips to a fresh generation and cleans the previous one.
run_stage || fail "second staging run failed"
gens="$(find "$state" -maxdepth 1 -name 'backup-stage.gen.*' | wc -l | tr -d ' ')"
[ "$gens" = 1 ] || fail "old generations were not cleaned up ($gens remain)"
[ -f "$state/backup-stage/STAGE_MANIFEST" ] || fail "manifest missing after the second run"

# 6. Failures keep the live stage untouched: break the allow-list and re-run.
printf 'db=%s/state/gmail-mirror/missing.sqlite3\nowner=%s\n' "$state" "$me" > "$list/gmail-mirror.conf"
before="$(readlink "$state/backup-stage")"
if run_stage; then fail "a missing database was staged without complaint"; fi
[ "$(readlink "$state/backup-stage")" = "$before" ] || fail "the live stage changed on a failed run"

echo "PASS: vm-backup-stage staging, assertions, manifest, and atomic swap"
