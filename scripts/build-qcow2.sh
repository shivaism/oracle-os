#!/usr/bin/env bash
# Builds an arm64 qcow2 from a published oracle-os image with bootc-image-builder. Used by the
# one-time seed workflow and by the pre-promotion boot test. Needs rootful podman and sudo.
#
# Usage: scripts/build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]
# TARGET_IMGREF sets the image reference the installed system follows for upgrades
# (default: <image>); the seed passes the :stable reference even when built from a :sha tag.
# The disk lands in <output-dir>/qcow2/disk.qcow2.
set -euo pipefail

image="${1:?usage: build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]}"
out="${2:?output dir required}"
extra_kargs="${3:-}"
target="${TARGET_IMGREF:-$image}"

case "$out" in
    /*) ;;
    *) echo "output dir must be absolute: $out" >&2; exit 2 ;;
esac

config="$(mktemp)"
trap 'rm -f "$config"' EXIT
# console=ttyAMA0 is OCI Ampere A1's serial console (also what QEMU's virt machine uses).
printf '[customizations.kernel]\nappend = "console=ttyAMA0,115200%s"\n' "${extra_kargs:+ $extra_kargs}" > "$config"

mkdir -p "$out"
sudo podman pull "$image"
sudo podman run --rm --privileged \
    --security-opt label=type:unconfined_t \
    -v "$out:/output" \
    -v "$config:/config.toml:ro" \
    -v /var/lib/containers/storage:/var/lib/containers/storage \
    quay.io/centos-bootc/bootc-image-builder:latest \
    --type qcow2 \
    --rootfs ext4 \
    --target-arch arm64 \
    --target-imgref "$target" \
    --config /config.toml \
    "$image"
sudo chown -R "$(id -u):$(id -g)" "$out"
test -s "$out/qcow2/disk.qcow2"
