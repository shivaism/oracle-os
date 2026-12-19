#!/usr/bin/env bash
# Checks vm-health reporting via healthchecks-ping (UP, /fail POST body, marker retention on
# failure), security summary, beszel-agent / wg-home checks, and healthchecks-ping edge cases.
# Usage: scripts/test-vm-health.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/oracle-os"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/conf" "$work/state" "$work/sec"
echo "pk_test_1234" > "$work/conf/healthchecks-ping-key"

cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
    --failed) exit 0 ;;
    is-active) exit 0 ;;
    is-enabled) echo "not-found" ;;
esac
EOF
cat > "$work/bin/mountpoint" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$work/bin/df" <<'EOF'
#!/bin/bash
printf 'Use%%\n 12%%\n'
EOF
cat > "$work/bin/logger" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
is_post=0
kfile=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -X) [ "${2:-}" = "POST" ] && is_post=1; shift 2 ;;
        -K) kfile="${2:-}"; shift 2 ;;
        *) shift ;;
    esac
done
[ -n "$kfile" ] && [ -r "$kfile" ] && cat "$kfile" >> "$CURL_URL_LOG"
echo "curl_args_post=$is_post" >> "$CURL_URL_LOG"
if [ "$is_post" = 1 ]; then
    cat >> "$CURL_BODY_LOG"
fi
exit "${STUB_CURL_RC:-0}"
EOF
cat > "$work/bin/journalctl" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "sshd.service" ]; then
    printf 'Nov 30 10:00:00 oracle sshd-session[1]: Accepted publickey for shiva from 198.51.100.2 port 55555 ssh2\n'
elif [ "${1:-}" = "-k" ]; then
    printf 'Nov 30 10:00:00 oracle kernel: [VPS BLOCK] IN=wg-clients OUT=eth0 PROTO=UDP SPT=1234 DPT=443\n'
    printf 'Nov 30 10:01:00 oracle kernel: [VPS BLOCK] IN=wg-clients OUT=eth0 PROTO=TCP SPT=1234 DPT=8080\n'
fi
EOF
cat > "$work/bin/wg" <<'EOF'
#!/bin/bash
exit 1
EOF
cat > "$work/bin/bootc" <<'EOF'
#!/bin/bash
printf '{"status":{"booted":{"image":{"imageDigest":"sha256:abcdef1234567890","timestamp":"%s"}}}}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
EOF
chmod +x "$work/bin/"*

export CURL_URL_LOG="$work/curl-url.log" CURL_BODY_LOG="$work/curl-body.log"
export ORACLE_HEALTHCHECKS_BASE="https://hc-ping.test"

run_health() {
    : > "$CURL_URL_LOG"
    : > "$CURL_BODY_LOG"
    PATH="$work/bin:$PATH" \
        VM_HEALTH_CONF="$work/conf" \
        VM_HEALTH_STATE="$work/state" \
        VM_HEALTH_SEC_DIR="$work/sec" \
        VM_HEALTH_LIB="$libexec/lib.sh" \
        VM_HEALTH_PING="$libexec/healthchecks-ping" \
        VM_HEALTH_FORCE_BOOTC=1 \
        "$@" \
        bash "$libexec/vm-health"
}

# 1. Delivery failure keeps one-shot markers for retry.
printf 'A boot failed its greenboot checks at 2026-11-30T19:00:00Z.\n' > "$work/state/greenboot-failed"
printf 'sha256:0000000000000000\n' > "$work/state/upgrade-expect"
printf 'bootc switch failed\n' > "$work/state/sigpolicy-unenforced"
STUB_CURL_RC=1 run_health env VM_HEALTH_BESZEL_ENV="$work/no-beszel" VM_HEALTH_WG_HOME_CONF="$work/no-wg-home"
[ -e "$work/state/greenboot-failed" ] || fail "greenboot-failed cleared despite failed /fail delivery"
[ -e "$work/state/upgrade-expect" ] || fail "upgrade-expect cleared despite failed /fail delivery"

# 2. Successful /fail POST carries all 3 problems and clears greenboot-failed + upgrade-expect.
STUB_CURL_RC=0 run_health env VM_HEALTH_BESZEL_ENV="$work/no-beszel" VM_HEALTH_WG_HOME_CONF="$work/no-wg-home"
[ ! -e "$work/state/greenboot-failed" ] || fail "greenboot-failed was not cleared after /fail delivery"
[ ! -e "$work/state/upgrade-expect" ] || fail "upgrade-expect was not cleared after /fail delivery"
grep -qF 'url = "https://hc-ping.test/pk_test_1234/vm-health/fail?create=1"' "$CURL_URL_LOG" \
    || fail "wrong /fail URL: $(cat "$CURL_URL_LOG")"
grep -q 'boot failed greenboot checks' "$CURL_BODY_LOG" || fail "missing greenboot failure in body"
grep -q 'upgrade did not apply' "$CURL_BODY_LOG" || fail "missing upgrade mismatch in body"
grep -q 'bootc origin is not signature-enforced' "$CURL_BODY_LOG" || fail "missing sigpolicy error in body"

# 3. Healthy run pings vm-health UP (no /fail) and writes security.txt.
rm -f "$work/state/sigpolicy-unenforced"
run_health env VM_HEALTH_BESZEL_ENV="$work/no-beszel" VM_HEALTH_WG_HOME_CONF="$work/no-wg-home"
grep -qF 'url = "https://hc-ping.test/pk_test_1234/vm-health?create=1"' "$CURL_URL_LOG" \
    || fail "wrong UP URL: $(cat "$CURL_URL_LOG")"
! grep -q '/fail' "$CURL_URL_LOG" || fail "healthy run unexpectedly hit /fail"
! [ -s "$CURL_BODY_LOG" ] || fail "healthy run unexpectedly sent a POST body"

sec="$work/sec/security.txt"
grep -q '✅ oracle SSH logins: 1 (shiva@198.51.100.2)' "$sec" || fail "sshd.service login summary wrong"
grep -q '⚠️ oracle VPN firewall blocks: 1' "$sec" || fail "VPS BLOCK counting wrong (expected 1 non-443 block)"
! grep -qi 'crowdsec' "$sec" || fail "unexpected crowdsec line in security.txt"
! grep -q 'oracle OS image' "$sec" || fail "unexpected booted image line in security.txt"
[ "$(wc -l < "$sec")" -le 8 ] || fail "security.txt exceeds homelab-digest head -n 8 budget"

# 4. Provisioned beszel-agent inactive alerts; wg-home skips boot grace (<300s) and alerts stale (>600s).
printf 'KEY="ssh-ed25519 dummy"\n' > "$work/beszel.env"
printf '[Interface]\n' > "$work/wg-home.conf"
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
    --failed) exit 0 ;;
    is-active) case "$*" in *beszel-agent*) exit 3 ;; *) exit 0 ;; esac ;;
    is-enabled) echo "not-found" ;;
esac
EOF
cat > "$work/bin/wg" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "show" ] && [ "${2:-}" = "wg-home" ]; then
    printf 'peerpub\t%s\n' "${WG_HOME_HS:-0}"
    exit 0
fi
exit 1
EOF
chmod +x "$work/bin/systemctl" "$work/bin/wg"

echo "120.0 0.0" > "$work/uptime"
run_health env VM_HEALTH_UPTIME="$work/uptime" VM_HEALTH_BESZEL_ENV="$work/beszel.env" VM_HEALTH_WG_HOME_CONF="$work/wg-home.conf"
grep -q 'beszel-agent is not running' "$CURL_BODY_LOG" || fail "missing beszel-agent alert in /fail body"
! grep -q 'wg-home' "$CURL_BODY_LOG" || fail "wg-home alerted during boot grace (<300s)"

stale_hs="$(( $(date +%s) - 900 ))"
run_health env WG_HOME_HS="$stale_hs" VM_HEALTH_UPTIME="$work/uptime" VM_HEALTH_BESZEL_ENV="$work/beszel.env" VM_HEALTH_WG_HOME_CONF="$work/wg-home.conf"
grep -q 'wg-home handshake stale' "$CURL_BODY_LOG" || fail "missing stale wg-home handshake alert"

# 5. healthchecks-ping CLI behavior: missing key and bad slug.
PATH="$work/bin:$PATH" VM_HEALTH_CONF="$work/no-conf" "$libexec/healthchecks-ping" vm-restic-copy \
    || fail "missing key should exit 0 without --strict"
if PATH="$work/bin:$PATH" VM_HEALTH_CONF="$work/no-conf" "$libexec/healthchecks-ping" --strict vm-health fail >/dev/null 2>&1; then
    fail "missing key should exit non-zero with --strict"
fi
rc=0
PATH="$work/bin:$PATH" VM_HEALTH_CONF="$work/conf" "$libexec/healthchecks-ping" "bad/slug" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "expected exit 2 for bad slug, got $rc"

echo "PASS: vm-health healthchecks-ping reporting, security summary, and CLI checks"
