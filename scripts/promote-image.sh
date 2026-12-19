#!/usr/bin/env bash
# Moves a channel tag (e.g. stable) to an already published version tag, after checking that
# the Cosign signature on that exact digest verifies against the repository's public key.
# The tag is repointed at the same manifest, so the digest, and therefore the signature, is unchanged.
#
# Usage: scripts/promote-image.sh <image> <version-tag> <channel-tag> <public-key-file>
set -euo pipefail

image="${1:?usage: promote-image.sh <image> <version-tag> <channel-tag> <public-key-file>}"
version_tag="${2:?version tag required}"
channel_tag="${3:?channel tag required}"
pubkey="${4:?public key file required}"

digest="$(docker buildx imagetools inspect "$image:$version_tag" --format '{{.Manifest.Digest}}')"
case "$digest" in
    sha256:*) ;;
    *) echo "could not read the digest of $image:$version_tag" >&2; exit 1 ;;
esac

cosign verify --new-bundle-format=false --key "$pubkey" "$image@$digest" >/dev/null
# skopeo copies the manifest byte for byte, so the digest and its signature are unchanged.
# (docker buildx imagetools create wraps a single image in a new, unsigned index.)
# --authfile: the CI job also runs "sudo podman login", which leaves a root-owned auth file at
# skopeo's default location that the unprivileged user cannot read.
skopeo copy --authfile "${DOCKER_CONFIG:-$HOME/.docker}/config.json" --all --preserve-digests \
    "docker://$image@$digest" "docker://$image:$channel_tag"

channel_digest="$(docker buildx imagetools inspect "$image:$channel_tag" --format '{{.Manifest.Digest}}')"
if [ "$channel_digest" != "$digest" ]; then
    echo ":$channel_tag is $channel_digest, not the verified $digest" >&2
    exit 1
fi
cosign verify --new-bundle-format=false --key "$pubkey" "$image:$channel_tag" >/dev/null
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "Promoted $image@$digest to :$channel_tag" >> "$GITHUB_STEP_SUMMARY"
fi
