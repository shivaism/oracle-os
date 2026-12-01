#!/usr/bin/env bash
# Boots an oracle-os qcow2 under QEMU (KVM when the runner has it, otherwise TCG) and checks
# that it comes up: sshd answers on a forwarded port with an SSH banner, greenboot went
# green, and no systemd unit had failed when it did. It catches images that build and pass
# the container-level smoke test but do not boot, which that test cannot see.
#
# The disk must be built with these kernel arguments (see build-qcow2.sh):
#   oracle.boot_test=1                       the greenboot network check skips the OCI metadata
#                                            service that QEMU user networking does not provide
#   systemd.mask=systemd-hwdb-update.service on a first boot under TCG the hwdb rebuild outlasts
#                                            systemd's 90s device timeout and drops the VM into
#                                            emergency mode (it is fast on real hardware)
# A small empty ext4 volume labelled "state" is attached, as on the real VM, so var-srv-state.mount
# succeeds and the "no failed units" check is meaningful.
#
# Usage: scripts/boot-test.sh <disk.qcow2> [timeout-seconds]
# BOOT_TEST_LOG, if set, receives a copy of the serial console log (for CI artifacts).
set -euo pipefail

disk="${1:?usage: boot-test.sh <disk.qcow2> [timeout-seconds]}"
timeout_s="${2:-1500}"
port="${BOOT_TEST_PORT:-22222}"
firmware="${BOOT_TEST_FIRMWARE:-/usr/share/qemu-efi-aarch64/QEMU_EFI.fd}"
# -cpu max emulates pointer authentication, which is very slow under TCG; a plain Cortex-A72
# (what a Raspberry Pi 4 has) boots the Fedora kernel and is much faster. KVM ignores the model
# difference for our purposes.
cpu="${BOOT_TEST_CPU:-cortex-a72}"

work="$(mktemp -d)"
log="$work/console.log"
pid=""
cleanup() {
    [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
    [ -z "${BOOT_TEST_LOG:-}" ] || cp "$log" "$BOOT_TEST_LOG" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    echo "--- last console lines ---" >&2
    tail -n 40 "$log" >&2 || true
    exit 1
}

: > "$log"
truncate -s 128M "$work/state.img"
mkfs.ext4 -q -L state "$work/state.img"
qemu-system-aarch64 \
    -machine virt,gic-version=max -accel kvm -accel tcg -cpu "$cpu" -m 4096 -smp 4 \
    -bios "$firmware" \
    -display none -monitor none -serial "file:$log" \
    -snapshot \
    -drive "if=none,file=$disk,id=hd0,format=qcow2" -device virtio-blk-pci,drive=hd0 \
    -drive "if=none,file=$work/state.img,id=hd1,format=raw" -device virtio-blk-pci,drive=hd1 \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 &
pid=$!

start="$(date +%s)"
marker=""
while [ -z "$marker" ]; do
    kill -0 "$pid" 2>/dev/null || fail "QEMU exited before the image reported a healthy boot"
    [ $(( $(date +%s) - start )) -lt "$timeout_s" ] || fail "no healthy boot within ${timeout_s}s"
    marker="$(grep -a -o 'ORACLE-OS-BOOT-OK failed_units=[0-9]*.*' "$log" | tail -n 1 | tr -d '\r' || true)"
    if [ -z "$marker" ]; then
        sleep 10
        elapsed=$(( $(date +%s) - start ))
        if [ $(( elapsed % 120 )) -lt 10 ]; then
            echo "waiting for the boot-OK marker: ${elapsed}s, $(wc -l < "$log" | tr -d ' ') console lines"
        fi
    fi
done
echo "Console marker: $marker"

case "$marker" in
    *"failed_units=0"*) ;;
    *) fail "the image booted green but with failed units: $marker" ;;
esac

# shellcheck disable=SC2016  # $1 is expanded by the inner bash, on purpose
banner="$(timeout 20 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"; IFS= read -r -t 15 line <&3; printf "%s" "$line"' _ "$port" 2>/dev/null || true)"
case "$banner" in
    SSH-*) echo "sshd answered: $banner" ;;
    *) fail "sshd did not answer on the forwarded port (got: '${banner}')" ;;
esac

echo "PASS: image booted under QEMU, greenboot went green, no failed units, sshd answered"
