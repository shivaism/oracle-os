#!/usr/bin/env bash
# Signs an already pushed image digest with legacy cosign .sig attachments (required by
# containers/image / podman / bootc) and immediately verifies it against the public key.
#
# Usage: scripts/sign-image.sh <image> <digest> <public-key-file>
# Requires COSIGN_PRIVATE_KEY and COSIGN_PASSWORD in the environment.
set -euo pipefail

image="${1:?usage: sign-image.sh <image> <digest> <public-key-file>}"
digest="${2:?digest required}"
pubkey="${3:?public key file required}"

case "$digest" in
    sha256:*) ;;
    *) echo "sign-image: invalid digest '$digest' (expected sha256:...)" >&2; exit 1 ;;
esac

cosign sign --yes --new-bundle-format=false --use-signing-config=false \
    --key env://COSIGN_PRIVATE_KEY "$image@$digest"
cosign verify --new-bundle-format=false --key "$pubkey" "$image@$digest" >/dev/null

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "Signed $image@$digest" >> "$GITHUB_STEP_SUMMARY"
fi
