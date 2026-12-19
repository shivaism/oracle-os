#!/usr/bin/env bash
# Checks vps-wireguard nftables rule generation, EGRESS_IFACE fallback, and input validation.
# Usage: scripts/test-wireguard.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/rootfs/usr/libexec/oracle-os/vps-wireguard"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/state" "$work/etc"

cat > "$work/bin/wg" <<'EOF'
#!/bin/bash
echo "dummy-key"
EOF
cat > "$work/bin/ip" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "link" ] && [ "${2:-}" = "show" ] && [ "${3:-}" = "dev" ]; then
    [ "$4" = "${LIVE_NIC:-enp0s6}" ] && exit 0
    exit 1
fi
if [ "${1:-}" = "-4" ] && [ "${2:-}" = "route" ]; then
    printf 'default via 10.0.0.1 dev %s proto dhcp\n' "${DEFAULT_NIC:-eth0}"
fi
EOF
cat > "$work/bin/nft" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-c" ] && [ "${2:-}" = "-f" ]; then
    exit 0
fi
if [ "${1:-}" = "-f" ]; then
    cp "$2" "$NFT_OUT"
    exit 0
fi
exit 1
EOF
cat > "$work/bin/logger" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$LOGGER_OUT"
EOF
chmod +x "$work/bin/"*

export NFT_OUT="$work/rules.nft" LOGGER_OUT="$work/logger.out"

# 1. Standard config with routes (with and without source) and live EGRESS_IFACE.
cat > "$work/state/network.env" <<'EOF'
CLIENT_ADDRESS=192.0.2.1/24
CLIENT_SUBNET=192.0.2.0/24
CLIENT_PORT=47123
TUNNEL_ADDRESS=198.51.100.1/30
TUNNEL_PORT=47124
EGRESS_IFACE=enp0s6
EOF
cat > "$work/state/routes" <<'EOF'
# allowed services
203.0.113.10 443 tcp
203.0.113.1 53 udp 192.0.2.10
EOF

PATH="$work/bin:$PATH" LIVE_NIC=enp0s6 ORACLE_STATE_DIR="$work/state" ORACLE_WG_ETC="$work/etc" ORACLE_WG_OK_FILE="$work/ok" \
    ORACLE_WG_SKIP_MOUNTPOINT=1 ORACLE_WG_NO_SYSCTL=1 ORACLE_WG_NO_SYSTEMCTL=1 \
    bash "$script"
grep -q 'udp dport 47123 accept' "$NFT_OUT" || fail "missing CLIENT_PORT accept rule"
grep -q 'udp dport 47124 accept' "$NFT_OUT" || fail "missing TUNNEL_PORT accept rule"
grep -q 'iifname "wg-home" tcp dport 45876 accept' "$NFT_OUT" || fail "missing beszel-agent wg-home input rule"
grep -q 'iifname "wg-clients" oifname "wg-home" ip daddr 203.0.113.10 tcp dport 443 accept' "$NFT_OUT" \
    || fail "missing route without source"
grep -q 'iifname "wg-clients" oifname "wg-home" ip saddr 192.0.2.10 ip daddr 203.0.113.1 udp dport 53 accept' "$NFT_OUT" \
    || fail "missing route with source"
grep -q 'iifname "wg-clients" oifname "enp0s6" accept' "$NFT_OUT" || fail "missing egress forward rule"
# Metadata service and private ranges are dropped on the egress path, before the accept.
drop_line="$(grep -n 'iifname "wg-clients" oifname "enp0s6" ip daddr {.*169.254.0.0/16.*} drop' "$NFT_OUT" | cut -d: -f1)"
accept_line="$(grep -n 'iifname "wg-clients" oifname "enp0s6" accept' "$NFT_OUT" | cut -d: -f1)"
if [ -z "$drop_line" ] || [ "$drop_line" -ge "$accept_line" ]; then
    fail "metadata/private egress drop missing or after the accept"
fi
grep -q 'ip saddr 192.0.2.0/24 oifname "enp0s6" masquerade' "$NFT_OUT" || fail "missing masquerade rule"
grep -q 'iifname "wg-clients" udp dport 443 drop' "$NFT_OUT" || fail "missing quiet UDP 443 drop"
grep -q 'log prefix "\[VPS BLOCK\] "' "$NFT_OUT" || fail "missing [VPS BLOCK] logging"
[ -L "$work/etc/wg-clients.conf" ] || fail "missing wg-clients.conf symlink"
[ -L "$work/etc/wg-home.conf" ] || fail "missing wg-home.conf symlink"

grep -q '^        iifname { "wg-home", "wg-clients" } tcp dport 22 accept$' "$NFT_OUT" || fail "missing tunnel SSH rule"
grep -q '^        tcp dport 22 accept$' "$NFT_OUT" || fail "SSH is not open by default"

# 1b. SSH_ALLOW_FROM restricts public SSH; "none" removes it; garbage fails.
run_wg() {
    PATH="$work/bin:$PATH" LIVE_NIC=enp0s6 ORACLE_STATE_DIR="$work/state" ORACLE_WG_ETC="$work/etc" ORACLE_WG_OK_FILE="$work/ok" \
        ORACLE_WG_SKIP_MOUNTPOINT=1 ORACLE_WG_NO_SYSCTL=1 ORACLE_WG_NO_SYSTEMCTL=1 bash "$script"
}
cp "$work/state/network.env" "$work/network.env.orig"
printf 'SSH_ALLOW_FROM="203.0.113.7 198.51.100.0/24"\n' >> "$work/state/network.env"
run_wg 2>/dev/null
grep -q 'ip saddr { 203.0.113.7, 198.51.100.0/24 } tcp dport 22 accept' "$NFT_OUT" || fail "missing restricted SSH rule"
grep -q '^        tcp dport 22 accept$' "$NFT_OUT" && fail "SSH still open to everyone"
grep -q 'iifname { "wg-home", "wg-clients" } tcp dport 22 accept' "$NFT_OUT" || fail "tunnel SSH lost when restricted"
cp "$work/network.env.orig" "$work/state/network.env"; printf 'SSH_ALLOW_FROM=none\n' >> "$work/state/network.env"
run_wg 2>/dev/null
grep -q 'tcp dport 22' "$NFT_OUT" || fail "tunnel SSH missing with none"
grep -q '^        tcp dport 22 accept$' "$NFT_OUT" && fail "public SSH not removed by none"
grep -q 'ip saddr {.*tcp dport 22' "$NFT_OUT" && fail "none rendered a source rule"
cp "$work/network.env.orig" "$work/state/network.env"; printf 'SSH_ALLOW_FROM="not-an-ip"\n' >> "$work/state/network.env"
if run_wg 2>/dev/null; then fail "invalid SSH_ALLOW_FROM was accepted"; fi
cp "$work/network.env.orig" "$work/state/network.env"

# 2. Fallback to default-route NIC when configured EGRESS_IFACE is absent.
: > "$LOGGER_OUT"
PATH="$work/bin:$PATH" LIVE_NIC=none DEFAULT_NIC=enp0s3 ORACLE_STATE_DIR="$work/state" ORACLE_WG_ETC="$work/etc" ORACLE_WG_OK_FILE="$work/ok" \
    ORACLE_WG_SKIP_MOUNTPOINT=1 ORACLE_WG_NO_SYSCTL=1 ORACLE_WG_NO_SYSTEMCTL=1 \
    bash "$script"
grep -q 'oifname "enp0s3" masquerade' "$NFT_OUT" || fail "did not fall back to default route NIC"
grep -q 'using default route interface enp0s3' "$LOGGER_OUT" || fail "did not log EGRESS_IFACE fallback"

# 3. Malformed route line fails before touching rules.
printf 'not-an-ip 443 tcp\n' > "$work/state/routes"
if PATH="$work/bin:$PATH" LIVE_NIC=enp0s6 ORACLE_STATE_DIR="$work/state" ORACLE_WG_ETC="$work/etc" ORACLE_WG_OK_FILE="$work/ok" \
    ORACLE_WG_SKIP_MOUNTPOINT=1 ORACLE_WG_NO_SYSCTL=1 ORACLE_WG_NO_SYSTEMCTL=1 \
    bash "$script" 2>/dev/null; then
    fail "invalid route destination was accepted"
fi

# 4. systemctl enable + non-blocking start (avoids After=vps-wireguard deadlock).
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SYSTEMCTL_OUT"
case "$*" in is-failed*) exit 1 ;; esac   # is-failed exits 0 only when the unit IS failed
exit 0
EOF
chmod +x "$work/bin/systemctl"
export SYSTEMCTL_OUT="$work/systemctl.out"
printf '203.0.113.10 443 tcp\n' > "$work/state/routes"
PATH="$work/bin:$PATH" LIVE_NIC=enp0s6 ORACLE_STATE_DIR="$work/state" ORACLE_WG_ETC="$work/etc" ORACLE_WG_OK_FILE="$work/ok" \
    ORACLE_WG_SKIP_MOUNTPOINT=1 ORACLE_WG_NO_SYSCTL=1 \
    bash "$script"
grep -q '^enable wg-quick@wg-clients wg-quick@wg-home$' "$SYSTEMCTL_OUT" || fail "missing systemctl enable"
grep -q '^start --no-block wg-quick@wg-clients wg-quick@wg-home$' "$SYSTEMCTL_OUT" || fail "missing systemctl start --no-block"
grep -q '^is-failed -q wg-quick@wg-clients.service$' "$SYSTEMCTL_OUT" || fail "missing the post-start is-failed check"
[ -f "$work/ok" ] || fail "successful run did not write the vps-wireguard sentinel"

echo "PASS: vps-wireguard nftables generation and validation"
