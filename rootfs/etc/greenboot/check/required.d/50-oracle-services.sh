#!/bin/bash
# Greenboot required checks. Keep them strictly to boot-critical services whose failures
# point at image regressions: WireGuard configs live on the state volume and mirror jobs
# fail for their own reasons, so neither may roll back a good OS image — vm-health alerts
# on failed units instead.
set -u

failed=0

wait_active() {
    local unit="$1"
    for _ in $(seq 1 30); do
        systemctl is-active --quiet "$unit" && return 0
        sleep 2
    done
    echo "required unit not active: $unit"
    failed=1
}

wait_active sshd.service
wait_active chronyd.service

exit "$failed"
