#!/bin/bash
# Greenboot required checks. Keep them strictly to boot-critical services so a failed
# mirror job or unattached nofail state volume never rolls back a good OS image.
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

# /var/srv/state is optional (nofail). Only require wg-home when the volume and config exist.
if mountpoint -q /var/srv/state && [ -f /var/srv/state/wireguard/wg-home.conf ]; then
    wait_active wg-quick@wg-home.service
fi

exit "$failed"
