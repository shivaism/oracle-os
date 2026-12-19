#!/usr/bin/env bash
# Checks vm-health alerting, greenboot-failed reporting, security summary, and sender extraction.
# Usage: scripts/test-vm-health.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
libexec="$repo/rootfs/usr/libexec/oracle-os"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/conf" "$work/state" "$work/sec"

cat > "$work/conf/msmtprc" <<'EOF'
account gmail
from alerts@example.test
user alerts@example.test
EOF
echo "admin@example.test" > "$work/conf/alert-email"
echo "https://hc-ping.test/1234" > "$work/conf/heartbeat-url"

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
cat > "$work/bin/msmtp" <<'EOF'
#!/bin/bash
cat >> "$MAIL_LOG"
printf '\n---\n' >> "$MAIL_LOG"
EOF
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$CURL_LOG"
exit 0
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

export MAIL_LOG="$work/mail.log" CURL_LOG="$work/curl.log"
printf 'A boot failed its greenboot checks at 2026-11-30T19:00:00Z.\n' > "$work/state/greenboot-failed"
printf 'sha256:0000000000000000\n' > "$work/state/upgrade-expect"
printf 'bootc switch failed\n' > "$work/state/sigpolicy-unenforced"

PATH="$work/bin:$PATH" \
    VM_HEALTH_CONF="$work/conf" \
    VM_HEALTH_STATE="$work/state" \
    VM_HEALTH_SEC_DIR="$work/sec" \
    VM_HEALTH_LIB="$libexec/lib.sh" \
    VM_HEALTH_BESZEL_ENV="$work/no-beszel" \
    VM_HEALTH_WG_HOME_CONF="$work/no-wg-home" \
    VM_HEALTH_FORCE_BOOTC=1 \
    bash "$libexec/vm-health"

[ ! -e "$work/state/greenboot-failed" ] || fail "greenboot-failed was not cleared after mail delivery"
[ ! -e "$work/state/upgrade-expect" ] || fail "upgrade-expect was not cleared after mismatch mail delivery"
grep -q 'From: Oracle VM <alerts@example.test>' "$MAIL_LOG" || fail "sender not extracted from msmtprc"
grep -q 'Subject: VM: boot failed greenboot checks' "$MAIL_LOG" || fail "missing greenboot failure email"
grep -q 'Subject: VM: upgrade did not apply' "$MAIL_LOG" || fail "missing upgrade mismatch email"
grep -q 'Subject: VM: bootc origin is not signature-enforced' "$MAIL_LOG" || fail "missing signature-enforcement email"

sec="$work/sec/security.txt"
grep -q '✅ oracle SSH logins: 1 (shiva@198.51.100.2)' "$sec" || fail "sshd.service login summary wrong"
grep -q '⚠️ oracle VPN firewall blocks: 1' "$sec" || fail "VPS BLOCK counting wrong (expected 1 non-443 block)"
! grep -qi 'crowdsec' "$sec" || fail "unexpected crowdsec line in security.txt"
! grep -q 'oracle OS image' "$sec" || fail "unexpected booted image line in security.txt"
[ "$(wc -l < "$sec")" -le 8 ] || fail "security.txt exceeds homelab-digest head -n 8 budget"
grep -q 'curl -fsS -m 20 --retry 3 -K ' "$CURL_LOG" || fail "heartbeat URL passed on cmdline instead of -K"

# Enabled timer that has never fired alerts once uptime exceeds 26h.
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
    --failed) exit 0 ;;
    is-active) exit 0 ;;
    is-enabled) [ "${2:-}" = "restic-copy.timer" ] && echo "enabled" || echo "not-found" ;;
    show) echo "n/a" ;;
esac
EOF
chmod +x "$work/bin/systemctl"
echo "100000.0 0.0" > "$work/uptime"
: > "$MAIL_LOG"
PATH="$work/bin:$PATH" \
    VM_HEALTH_CONF="$work/conf" \
    VM_HEALTH_STATE="$work/state" \
    VM_HEALTH_SEC_DIR="$work/sec" \
    VM_HEALTH_LIB="$libexec/lib.sh" \
    VM_HEALTH_UPTIME="$work/uptime" \
    VM_HEALTH_BESZEL_ENV="$work/no-beszel" \
    VM_HEALTH_WG_HOME_CONF="$work/no-wg-home" \
    VM_HEALTH_FORCE_BOOTC=1 \
    bash "$libexec/vm-health"
grep -q 'Subject: VM: restic-copy.timer has not run in over 26 hours' "$MAIL_LOG" || fail "missing never-triggered timer alert"

# Provisioned beszel-agent inactive alerts, wg-home skips boot grace (<300s), and stale wg-home (>600s) alerts.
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
: > "$MAIL_LOG"
PATH="$work/bin:$PATH" \
    VM_HEALTH_CONF="$work/conf" \
    VM_HEALTH_STATE="$work/state" \
    VM_HEALTH_SEC_DIR="$work/sec" \
    VM_HEALTH_LIB="$libexec/lib.sh" \
    VM_HEALTH_UPTIME="$work/uptime" \
    VM_HEALTH_BESZEL_ENV="$work/beszel.env" \
    VM_HEALTH_WG_HOME_CONF="$work/wg-home.conf" \
    VM_HEALTH_FORCE_BOOTC=1 \
    bash "$libexec/vm-health"
grep -q 'Subject: VM: beszel-agent not running' "$MAIL_LOG" || fail "missing beszel-agent alert"
! grep -q 'Subject: VM: wg-home' "$MAIL_LOG" || fail "wg-home alerted during boot grace (<300s)"

: > "$MAIL_LOG"
WG_HOME_HS="$(( $(date +%s) - 900 ))" \
    PATH="$work/bin:$PATH" \
    VM_HEALTH_CONF="$work/conf" \
    VM_HEALTH_STATE="$work/state" \
    VM_HEALTH_SEC_DIR="$work/sec" \
    VM_HEALTH_LIB="$libexec/lib.sh" \
    VM_HEALTH_UPTIME="$work/uptime" \
    VM_HEALTH_BESZEL_ENV="$work/beszel.env" \
    VM_HEALTH_WG_HOME_CONF="$work/wg-home.conf" \
    VM_HEALTH_FORCE_BOOTC=1 \
    bash "$libexec/vm-health"
grep -q 'Subject: VM: wg-home handshake stale' "$MAIL_LOG" || fail "missing stale wg-home handshake alert"

echo "PASS: vm-health alerts, greenboot, security summary, and heartbeat checks"
