#!/usr/bin/env bash
# Checks oracle-enforce-sigpolicy with bootc stubbed: it switches an unverified origin to a
# signature-enforced one, leaves an alert marker when that fails, and reboots only when the
# switch left a staged deployment with the booted digest.
# Usage: scripts/test-sigpolicy.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/oracle-os"
script="$libexec/oracle-enforce-sigpolicy"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin"
cat > "$work/bin/bootc" <<'STUB'
#!/bin/bash
case "$1" in
    status)
        sig="$(cat "$SIG_FILE" 2>/dev/null || true)"
        if [ -n "$sig" ]; then spec="\"signature\":\"$sig\","; else spec=""; fi
        staged=""
        [ -z "${STAGED_DIGEST:-}" ] || staged=",\"staged\":{\"image\":{\"imageDigest\":\"$STAGED_DIGEST\"}}"
        printf '{"spec":{"image":{%s"image":"ghcr.io/example/oracle-os:stable"}},"status":{"booted":{"image":{"imageDigest":"%s"}}%s}}\n' \
            "$spec" "$BOOTED_DIGEST" "$staged" ;;
    switch)
        echo "bootc $*" >> "$CALLS"
        [ -z "${SWITCH_FAILS:-}" ] || exit 1
        [ -n "${SWITCH_NOOP:-}" ] || printf 'containerPolicy' > "$SIG_FILE" ;;
esac
STUB
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
STUB
chmod +x "$work/bin/"*

export CALLS="$work/calls" SIG_FILE="$work/sig" BOOTED_DIGEST="sha256:aaaa"

run() {
    : > "$CALLS"
    rm -rf "$work/os" "$work/health"
    PATH="$work/bin:$PATH" ORACLE_OS_STATE="$work/os" ORACLE_HEALTH_STATE="$work/health" \
        ORACLE_IMAGE_REF="ghcr.io/example/oracle-os:stable" bash "$script" > "$work/out" 2>&1
}

# 1. Already enforced: marker, no switch.
printf 'containerPolicy' > "$SIG_FILE"
run || fail "already-enforced origin failed"
[ -e "$work/os/sigpolicy-enforced" ] || fail "no marker for an already-enforced origin"
grep -q 'bootc switch' "$CALLS" && fail "switched an already-enforced origin"

# 2. Unverified origin: switches with enforcement, writes the marker, no alert, no reboot without a staged deployment.
: > "$SIG_FILE"
run || fail "switch of an unverified origin failed"
grep -qx 'bootc switch --enforce-container-sigpolicy ghcr.io/example/oracle-os:stable' "$CALLS" || fail "wrong switch command: $(cat "$CALLS")"
[ -e "$work/os/sigpolicy-enforced" ] || fail "no marker after a successful switch"
[ ! -e "$work/health/sigpolicy-unenforced" ] || fail "alert marker left after a successful switch"
grep -q 'reboot' "$CALLS" && fail "rebooted without a staged deployment"

# 3. The switch left a staged deployment with the booted digest: reboot once.
: > "$SIG_FILE"
STAGED_DIGEST="$BOOTED_DIGEST" run || fail "switch with a same-digest staged deployment failed"
grep -qx 'systemctl reboot' "$CALLS" || fail "did not reboot to apply the enforced origin"

# 4. The switch pulled a newer image: leave it staged for oracle-upgrade, no reboot.
: > "$SIG_FILE"
STAGED_DIGEST="sha256:bbbb" run || fail "switch with a newer staged image failed"
grep -q 'reboot' "$CALLS" && fail "rebooted onto a newer image outside the upgrade window"

# 5. bootc switch fails: alert marker, no done-marker, non-zero exit.
: > "$SIG_FILE"
if SWITCH_FAILS=1 run; then fail "a failing switch exited zero"; fi
[ -s "$work/health/sigpolicy-unenforced" ] || fail "no alert marker after a failing switch"
[ ! -e "$work/os/sigpolicy-enforced" ] || fail "done-marker written after a failing switch"

# 6. The switch succeeds but the origin is still not enforced.
: > "$SIG_FILE"
if SWITCH_NOOP=1 run; then fail "an ineffective switch exited zero"; fi
[ -s "$work/health/sigpolicy-unenforced" ] || fail "no alert marker when enforcement did not take"

echo "PASS: oracle-enforce-sigpolicy switch, verification, alert, and reboot logic"
