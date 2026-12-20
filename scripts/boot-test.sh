#!/usr/bin/env bash
# Boots an oracle-os qcow2 under QEMU (KVM when the runner has it, otherwise TCG) and checks
# that it comes up: greenboot went green, no systemd unit had failed when it did, and sshd
# answers on a forwarded port with an SSH banner. It catches images that build and pass the
# container-level smoke test but do not boot, which that test cannot see.
#
# The disk must be built with these kernel arguments (see build-qcow2.sh):
#   oracle.boot_test=1                       the greenboot network check skips the OCI metadata
#                                            service that QEMU user networking does not provide
#   systemd.mask=systemd-hwdb-update.service on a first boot under TCG the hwdb rebuild outlasts
#                                            systemd's 90s device timeout (it is fast on real
#                                            hardware)
# A small empty ext4 volume labelled "state" is attached, as on the real VM, so var-srv-state.mount
# succeeds and the "no failed units" check is meaningful.
#
# Emulated boot speed varies a lot between runs. When it is slow enough, systemd's 90s device
# timeout sends the VM to emergency mode before greenboot ever runs. That is detected quickly
# and retried on a fresh boot (BOOT_TEST_ATTEMPTS, default 3). Every other failure, such as a
# greenboot rollback, failed units or an sshd that does not answer, fails the test at once.
#
# Usage: scripts/boot-test.sh <disk.qcow2> [timeout-seconds-per-attempt] [total-budget-seconds]
# BOOT_TEST_LOG, if set, receives a copy of the serial console log of the last attempt.
set -euo pipefail

disk="${1:?usage: boot-test.sh <disk.qcow2> [timeout-seconds-per-attempt] [total-budget-seconds]}"
timeout_s="${2:-900}"
budget="${3:-0}"
attempts="${BOOT_TEST_ATTEMPTS:-3}"
port="${BOOT_TEST_PORT:-22222}"
firmware="${BOOT_TEST_FIRMWARE:-/usr/share/qemu-efi-aarch64/QEMU_EFI.fd}"
# -cpu max emulates pointer authentication, which is very slow under TCG; a plain Cortex-A72
# (what a Raspberry Pi 4 has) boots the Fedora kernel and is much faster.
cpu="${BOOT_TEST_CPU:-cortex-a72}"

work="$(mktemp -d)"
log="$work/console.log"
pid=""
stop_qemu() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        pid=""
    fi
}
# shellcheck disable=SC2317,SC2329  # runs via the EXIT trap below
cleanup() {
    stop_qemu
    [ -z "${BOOT_TEST_LOG:-}" ] || cp "$log" "$BOOT_TEST_LOG" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

show_console() {
    echo "--- last console lines ---" >&2
    tail -n 40 "$log" >&2 || true
}

# attempt: boot once. Returns 0 on success, 1 on a definite failure, 2 if the boot should be
# retried (emergency mode, or QEMU died).
attempt() {
    : > "$log"
    rm -f "$work/state.img"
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

    local start elapsed marker="" banner
    start="$(date +%s)"
    while [ -z "$marker" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "QEMU exited before the image reported a healthy boot" >&2
            return 2
        fi
        if grep -a -q -e 'unit=emergency' -e 'Dependency failed for local-fs.target' "$log"; then
            echo "The VM dropped into emergency mode (usually systemd's 90s device timeout under slow emulation)" >&2
            return 2
        fi
        elapsed=$(( $(date +%s) - start ))
        if [ "$elapsed" -ge "$timeout_s" ]; then
            echo "no healthy boot within ${timeout_s}s" >&2
            return 1
        fi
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
        *"failed_units=0 "* | *"failed_units=0") ;;
        *) echo "the image booted green but with failed units: $marker" >&2; return 1 ;;
    esac

    case "$marker" in
        *"greenboot_errors=0") ;;
        *)
            echo "the image booted green but greenboot logged errors: $marker" >&2
            return 1 ;;
    esac

    banner=""
    for _ in 1 2 3; do
        # shellcheck disable=SC2016  # $1 is expanded by the inner bash, on purpose
        banner="$(timeout 20 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"; IFS= read -r -t 15 line <&3; printf "%s" "$line"' _ "$port" 2>/dev/null || true)"
        case "$banner" in SSH-*) break ;; esac
        sleep 5
    done
    case "$banner" in
        SSH-*) echo "sshd answered: $banner" ;;
        *) echo "sshd did not answer on the forwarded port (got: '${banner}')" >&2; return 1 ;;
    esac
    return 0
}

n=1
start="$(date +%s)"
while [ "$n" -le "$attempts" ]; do
    # Stay inside the caller's job budget: shrink (then refuse) rather than let the runner
    # kill the job mid-test, which only shows up as a red step with no console artifact.
    if [ "$budget" -gt 0 ]; then
        remaining=$(( budget - ($(date +%s) - start) ))
        if [ "$remaining" -lt 120 ]; then
            echo "FAIL: boot-test budget exhausted before attempt $n" >&2
            show_console
            exit 1
        fi
        if [ "$remaining" -lt "$timeout_s" ]; then
            echo "shrinking attempt $n timeout to the remaining budget: ${remaining}s"
            timeout_s=$remaining
        fi
    fi
    echo "== Boot attempt $n of $attempts =="
    rc=0
    attempt || rc=$?
    stop_qemu
    case "$rc" in
        0)
            [ "$n" -eq 1 ] || echo "NOTE: passed on attempt $n; earlier attempts hit emergency mode under slow emulation."
            echo "PASS: image booted under QEMU, greenboot went green, no failed units, sshd answered"
            exit 0 ;;
        1)
            echo "FAIL: boot attempt $n failed" >&2
            show_console
            exit 1 ;;
        *)
            echo "Attempt $n did not complete; the console tail follows." >&2
            tail -n 5 "$log" | cut -c1-200 >&2 || true ;;
    esac
    n=$((n + 1))
done
echo "FAIL: no boot attempt completed in $attempts tries" >&2
show_console
exit 1
