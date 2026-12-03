#!/usr/bin/env bash
# Builds an arm64 qcow2 from a published oracle-os image with bootc-image-builder. Used by the
# one-time seed workflow and by the pre-promotion boot test. Needs rootful podman and sudo.
#
# Usage: scripts/build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]
# The installed system follows <image> for upgrades; bootc-image-builder has no option to
# change that, so oracle-enforce-sigpolicy switches it to the signature-enforced :stable
# reference on first boot. The disk lands in <output-dir>/qcow2/disk.qcow2.
set -euo pipefail

image="${1:?usage: build-qcow2.sh <image> <absolute-output-dir> [extra-kernel-args]}"
out="${2:?output dir required}"
extra_kargs="${3:-}"

case "$out" in
    /*) ;;
    *) echo "output dir must be absolute: $out" >&2; exit 2 ;;
esac

config="$(mktemp)"
trap 'rm -f "$config"' EXIT
# console=ttyAMA0 is OCI Ampere A1's serial console (also what QEMU's virt machine uses).
printf '[customizations.kernel]\nappend = "console=ttyAMA0,115200%s"\n' "${extra_kargs:+ $extra_kargs}" > "$config"

mkdir -p "$out"
# The builder is not digest-pinned: quay.io is not reachable from the maintainer's
# machines, so the pin can only be read out of a CI log. Every run therefore records the
# exact digest it ran (bootc-image-builder has already changed behaviour under us once);
# override with BUILDER_IMAGE=<ref@sha256:...> to pin once the digest is captured.
builder_image="${BUILDER_IMAGE:-quay.io/centos-bootc/bootc-image-builder:latest}"
sudo podman pull "$builder_image"
sudo podman image inspect --format 'builder image digest: {{.RepoDigests}}' "$builder_image"
sudo podman pull --arch=arm64 "$image"
sudo podman run --rm --privileged \
    --security-opt label=type:unconfined_t \
    -v "$out:/output" \
    -v "$config:/config.toml:ro" \
    -v /var/lib/containers/storage:/var/lib/containers/storage \
    "$builder_image" \
    --type qcow2 \
    --rootfs ext4 \
    --target-arch arm64 \
    --config /config.toml \
    "$image"
sudo chown -R "$(id -u):$(id -g)" "$out"
test -s "$out/qcow2/disk.qcow2"
