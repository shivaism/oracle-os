#!/bin/bash
# Greenboot required checks. Keep them strictly to boot-critical conditions whose failures
# point at image regressions: WireGuard configs live on the state volume and mirror jobs
# fail for their own reasons, so neither may roll back a good OS image — vm-health alerts
# on failed units instead.
#
# The network check exists because sshd stays "active" even when DHCP failed and the VM is
# unreachable, which is the failure a remote VM can least afford to miss.
set -u

failed=0
metadata_url="${ORACLE_METADATA_URL:-http://169.254.169.254/opc/v2/instance/id}"
cmdline="${ORACLE_CMDLINE:-/proc/cmdline}"

wait_active() {
    local unit="$1"
    for _ in $(seq 1 30); do
        systemctl is-active --quiet "$unit" && return 0
        sleep 2
    done
    echo "required unit not active: $unit"
    failed=1
}

# A default route, and the OCI metadata endpoint answering. The CI boot test runs under
# QEMU user networking, where there is no metadata service, so it passes oracle.boot_test=1
# on the kernel command line and only the route is required.
wait_network() {
    local boot_test=0
    grep -qw 'oracle.boot_test=1' "$cmdline" 2>/dev/null && boot_test=1
    for _ in $(seq 1 30); do
        if ip -4 route show default 2>/dev/null | grep -q . &&
            { [ "$boot_test" = 1 ] ||
                curl -fsS -m 3 -o /dev/null -H 'Authorization: Bearer Oracle' "$metadata_url" 2>/dev/null; }; then
            return 0
        fi
        sleep 2
    done
    echo "network not ready: no default route, or the OCI metadata endpoint is unreachable"
    failed=1
}

wait_active sshd.service
wait_active chronyd.service
wait_network

exit "$failed"
