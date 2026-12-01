#!/usr/bin/env bash
# Checks the greenboot required check (services and network), and the red.d and green.d hooks
# that record failed digests and print the boot-OK marker, with system tools stubbed.
# Usage: scripts/test-greenboot.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
check="$repo/rootfs/etc/greenboot/check/required.d/50-oracle-services.sh"
red="$repo/rootfs/etc/greenboot/red.d/50-oracle-boot-failed"
green="$repo/rootfs/etc/greenboot/green.d/50-oracle-boot-ok"
lib="$repo/rootfs/usr/libexec/oracle-os/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/state"

cat > "$work/bin/systemctl" <<'STUB'
#!/bin/bash
case "$1" in
    is-active)
        [ "${3:-}" = "${INACTIVE_UNIT:-none}" ] && exit 3
        exit 0 ;;
    --failed)
        for u in ${FAILED_UNITS:-}; do printf '%s loaded failed failed test\n' "$u"; done ;;
esac
STUB
cat > "$work/bin/ip" <<'STUB'
#!/bin/bash
[ -n "${NO_ROUTE:-}" ] || echo "default via 10.0.0.1 dev eth0 proto dhcp"
STUB
cat > "$work/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CURL_LOG"
[ -z "${METADATA_DOWN:-}" ]
STUB
cat > "$work/bin/bootc" <<'STUB'
#!/bin/bash
printf '{"status":{"booted":{"image":{"imageDigest":"%s"}}}}\n' "$BOOTED_DIGEST"
STUB
printf '#!/bin/bash\nexit 0\n' > "$work/bin/sleep"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/logger"
chmod +x "$work/bin/"*

export CURL_LOG="$work/curl.log"
: > "$CURL_LOG"
printf 'BOOT_IMAGE=/vmlinuz root=/dev/vda3 console=ttyAMA0\n' > "$work/cmdline"
printf 'BOOT_IMAGE=/vmlinuz root=/dev/vda3 oracle.boot_test=1\n' > "$work/cmdline-test"

run_check() {
    PATH="$work/bin:$PATH" ORACLE_CMDLINE="${CMDLINE:-$work/cmdline}" bash "$check"
}

# 1. Everything healthy.
run_check > "$work/out" || fail "healthy boot failed the required check"
grep -q 'Authorization: Bearer Oracle' "$CURL_LOG" || fail "metadata endpoint was not queried with the IMDSv2 header"

# 2. No default route.
if NO_ROUTE=1 run_check > "$work/out"; then fail "missing default route passed"; fi
grep -q 'network not ready' "$work/out" || fail "missing default route gave no network message"

# 3. Route present but the OCI metadata endpoint is unreachable.
if METADATA_DOWN=1 run_check > "$work/out"; then fail "unreachable metadata endpoint passed"; fi
grep -q 'network not ready' "$work/out" || fail "unreachable metadata gave no network message"

# 4. The CI boot test only requires the route.
CMDLINE="$work/cmdline-test" METADATA_DOWN=1 run_check > "$work/out" || fail "boot-test mode still required the metadata endpoint"
if CMDLINE="$work/cmdline-test" NO_ROUTE=1 run_check > "$work/out"; then fail "boot-test mode passed without a default route"; fi

# 5. A required service is down.
if INACTIVE_UNIT=sshd.service run_check > "$work/out"; then fail "inactive sshd passed"; fi
grep -q 'required unit not active: sshd.service' "$work/out" || fail "inactive sshd gave no message"

# 6. red.d records the failed digest once, and keeps the alert text for vm-health.
bad="sha256:bad0000000000000000000000000000000000000000000000000000000000000"
good="sha256:600d000000000000000000000000000000000000000000000000000000000000"
for _ in 1 2; do
    PATH="$work/bin:$PATH" BOOTED_DIGEST="$bad" ORACLE_HEALTH_STATE="$work/state" ORACLE_LIB="$lib" bash "$red"
done
[ "$(grep -cxF "$bad" "$work/state/failed-digests")" = 1 ] || fail "failed digest not recorded exactly once"
grep -q "$bad" "$work/state/greenboot-failed" || fail "alert text does not name the failed digest"

# 7. green.d forgets only the digest that booted green, and prints the console marker.
printf '%s\n' "$good" >> "$work/state/failed-digests"
PATH="$work/bin:$PATH" BOOTED_DIGEST="$good" ORACLE_HEALTH_STATE="$work/state" ORACLE_LIB="$lib" \
    ORACLE_CONSOLE="$work/console" bash "$green"
grep -qxF "$bad" "$work/state/failed-digests" || fail "green boot removed another image's failed digest"
if grep -qxF "$good" "$work/state/failed-digests"; then fail "green boot did not clear its own digest"; fi
grep -q '^ORACLE-OS-BOOT-OK failed_units=0$' "$work/console" || fail "wrong console marker: $(cat "$work/console")"

PATH="$work/bin:$PATH" BOOTED_DIGEST="$good" ORACLE_HEALTH_STATE="$work/state" ORACLE_LIB="$lib" \
    ORACLE_CONSOLE="$work/console2" FAILED_UNITS="a.service b.service" bash "$green"
grep -q '^ORACLE-OS-BOOT-OK failed_units=2 (a.service,b.service)$' "$work/console2" \
    || fail "failed units not reported: $(cat "$work/console2")"

echo "PASS: greenboot network check, failed-digest recording, and boot-OK marker"
