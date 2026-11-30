#!/usr/bin/env bash
# Checks oracle-upgrade with system tools stubbed (multi-arch index + single manifest fallback).
# Usage: scripts/test-upgrade.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/oracle-os"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/state"

old_digest="sha256:1111111111111111111111111111111111111111111111111111111111111111"
new_digest="sha256:2222222222222222222222222222222222222222222222222222222222222222"

cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
hdr=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-D" ]; then
        hdr="$arg"
        break
    fi
    prev="$arg"
done
case "$*" in
    *ghcr.io/token*) printf '{"token":"t"}\n' ;;
    *manifests/stable*)
        cat > /dev/null
        if [ "${MANIFEST_MODE:-index}" = "single" ]; then
            printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\n\r\n' "$WANT_DIGEST" > "$hdr"
            printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json"}\n'
        else
            printf 'HTTP/2 200\r\n\r\n' > "$hdr"
            printf '{"manifests":[{"platform":{"architecture":"arm64"},"digest":"%s"}]}\n' "$WANT_DIGEST"
        fi
        ;;
esac
EOF
cat > "$work/bin/bootc" <<'EOF'
#!/bin/bash
case "$*" in
    "status --json")
        printf '{"status":{"booted":{"image":{"imageDigest":"%s"}},"staged":{"image":{"imageDigest":"%s"}}}}\n' \
            "$BOOTED_DIGEST" "${STAGED_DIGEST:-}"
        ;;
    upgrade) echo "Staging upgrade..." ;;
esac
EOF
cat > "$work/bin/ostree" <<'EOF'
#!/bin/bash
echo "ostree $*" >> "$CALLS"
case "$*" in
    "admin finalize-staged") rm -f "$STAGED_MARKER" ;;
    "admin set-default 1") echo 0 > "$PENDING_IDX" ;;
    "admin status")
        if [ "$(cat "$PENDING_IDX")" = 0 ]; then
            printf '  fedora aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.0 (pending)\n    Version: 45.20261102.0\n* fedora bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.0\n    Version: 45.20261025.0\n'
        else
            printf '* fedora bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.0\n    Version: 45.20261025.0\n  fedora aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.0 (pending)\n    Version: 45.20261102.0\n'
        fi
        ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$work/bin/mount"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/sleep"
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
EOF
chmod +x "$work/bin/"*

export CALLS="$work/calls" STAGED_MARKER="$work/staged-deployment" PENDING_IDX="$work/pending-idx"

# 1. Already current (single-arch manifest header mode).
ln -sf "$libexec/oracle-upgrade" "$work/bin/oracle-upgrade"
: > "$CALLS"
PATH="$work/bin:$PATH" MANIFEST_MODE=single BOOTED_DIGEST="$new_digest" WANT_DIGEST="$new_digest" \
    ORACLE_HEALTH_STATE="$work/state" ORACLE_OSTREE_STAGED="$STAGED_MARKER" \
    "$work/bin/oracle-upgrade" --unattended > "$work/up.out"
[ ! -s "$CALLS" ] || fail "already-current upgrade ran ostree/reboot"

# 2. Digest mismatch aborts cleanly.
if PATH="$work/bin:$PATH" BOOTED_DIGEST="$old_digest" WANT_DIGEST="$new_digest" STAGED_DIGEST="$old_digest" \
    ORACLE_HEALTH_STATE="$work/state" ORACLE_OSTREE_STAGED="$STAGED_MARKER" \
    bash "$libexec/oracle-upgrade" --unattended > "$work/up.out" 2>&1; then
    fail "mismatched staged digest did not fail oracle-upgrade"
fi
[ ! -e "$work/state/upgrade-expect" ] || fail "mismatch wrote upgrade-expect"
grep -q "reboot" "$CALLS" && fail "mismatch triggered reboot"

# 3. Valid single-manifest upgrade promotes pending index 1 -> 0 and writes upgrade-expect.
touch "$STAGED_MARKER"
echo 1 > "$PENDING_IDX"
: > "$CALLS"
PATH="$work/bin:$PATH" MANIFEST_MODE=single BOOTED_DIGEST="$old_digest" WANT_DIGEST="$new_digest" STAGED_DIGEST="$new_digest" \
    ORACLE_HEALTH_STATE="$work/state" ORACLE_OSTREE_STAGED="$STAGED_MARKER" \
    bash "$libexec/oracle-upgrade" --unattended > "$work/up.out"
grep -q '^ostree admin finalize-staged$' "$CALLS" || fail "did not finalise staged deployment"
grep -q '^ostree admin set-default 1$' "$CALLS" || fail "did not promote pending index 1"
grep -q '^systemctl reboot$' "$CALLS" || fail "did not reboot after valid upgrade"
[ "$(cat "$work/state/upgrade-expect")" = "$new_digest" ] || fail "upgrade-expect was not written"

echo "PASS: oracle-upgrade index, single-manifest fallback, and finalize checks"
