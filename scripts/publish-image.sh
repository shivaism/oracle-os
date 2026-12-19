#!/usr/bin/env bash
# Pushes a local container image under a version tag and (unless --no-sign is passed) signs the
# pushed digest with scripts/sign-image.sh. With a channel tag (e.g. stable or latest) it also
# promotes that tag and verifies it resolves to the exact signed digest. Without one it stops
# after pushing/signing, so the candidate can be boot tested before scripts/promote-image.sh
# moves the channel. In GitHub Actions, writes `digest=<sha256:...>` to $GITHUB_OUTPUT.
#
# Usage: scripts/publish-image.sh [--no-sign] <local-ref> <image> <version-tag> [<channel-tag>]
# Requires COSIGN_PRIVATE_KEY and COSIGN_PASSWORD unless --no-sign is given.
set -euo pipefail

no_sign=0
if [ "${1:-}" = "--no-sign" ]; then
    no_sign=1
    shift
fi

local_ref="${1:?usage: publish-image.sh [--no-sign] <local-ref> <image> <version-tag> [<channel-tag>]}"
image="${2:?image required}"
version_tag="${3:?version tag required}"
channel_tag="${4:-}"
script_dir="$(cd "$(dirname "$0")" && pwd)"

if [ "$no_sign" = 1 ] && [ -n "$channel_tag" ]; then
    echo "publish-image: --no-sign cannot promote a channel tag" >&2
    exit 1
fi

docker tag "$local_ref" "$image:$version_tag"
# Capture the output without letting set -e hide it: a failed push must print the registry error.
if ! push_output="$(docker push "$image:$version_tag" 2>&1)"; then
    echo "$push_output" >&2
    echo "docker push $image:$version_tag failed" >&2
    exit 1
fi
echo "$push_output"

# The registry is the source of truth for the digest. Parsing the push output is the fallback.
digest="$(docker buildx imagetools inspect "$image:$version_tag" \
    --format '{{.Manifest.Digest}}' 2>/dev/null || true)"
case "$digest" in
    sha256:*) ;;
    *) digest="$(printf '%s\n' "$push_output" | grep -oE 'digest: sha256:[0-9a-f]{64}' | head -n 1 | cut -d' ' -f2 || true)" ;;
esac
if [ -z "$digest" ]; then
    echo "could not read the pushed digest; aborting" >&2
    exit 1
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "digest=$digest" >> "$GITHUB_OUTPUT"
fi

if [ "$no_sign" = 1 ]; then
    echo "Pushed $image@$digest (--no-sign); not signing or promoting."
    exit 0
fi

pub_key="${COSIGN_PUBLIC_KEY:-$(cd "$script_dir/.." && pwd)/rootfs/etc/containers/oracle-image-signing.pub}"
"$script_dir/sign-image.sh" "$image" "$digest" "$pub_key"

if [ -z "$channel_tag" ]; then
    echo "No channel tag given; $image:$version_tag is signed but not promoted."
    exit 0
fi

docker tag "$image:$version_tag" "$image:$channel_tag"
docker push "$image:$channel_tag"

channel_digest="$(docker buildx imagetools inspect "$image:$channel_tag" \
    --format '{{.Manifest.Digest}}' 2>/dev/null || true)"
if [ "$channel_digest" != "$digest" ]; then
    echo ":$channel_tag is $channel_digest, not the signed $digest" >&2
    exit 1
fi
