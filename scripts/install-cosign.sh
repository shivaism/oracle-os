#!/usr/bin/env bash
# Downloads a cosign Linux binary from GitHub Releases, verifies its SHA-256 checksum against
# cosign_checksums.txt, and installs it into COSIGN_INSTALL_DIR (default /usr/local/bin).
#
# Usage: scripts/install-cosign.sh <vX.Y.Z>
set -euo pipefail

tag="${1:?usage: install-cosign.sh <vX.Y.Z>}"
case "$tag" in
    v[0-9]*.[0-9]*.[0-9]*)
        if ! printf '%s' "$tag" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
            echo "install-cosign: invalid tag '$tag' (expected vX.Y.Z)" >&2
            exit 1
        fi
        ;;
    *)
        echo "install-cosign: invalid tag '$tag' (expected vX.Y.Z)" >&2
        exit 1
        ;;
esac

case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "install-cosign: unsupported architecture '$(uname -m)'" >&2; exit 1 ;;
esac

bin="cosign-linux-${arch}"
base="${COSIGN_DOWNLOAD_BASE:-https://github.com/sigstore/cosign/releases/download/${tag}}"
install_dir="${COSIGN_INSTALL_DIR:-/usr/local/bin}"

case "$base" in
    file://*) proto="=https,file" ;;
    *) proto="=https" ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl --proto "$proto" --proto-redir "$proto" --retry 5 --retry-delay 10 -fsSL \
    -o "$work/cosign_checksums.txt" "${base}/cosign_checksums.txt"
curl --proto "$proto" --proto-redir "$proto" --retry 5 --retry-delay 10 -fsSL \
    -o "$work/$bin" "${base}/${bin}"

expected="$(awk -v f="$bin" '$2 == f || $2 == "*" f { print $1; exit }' "$work/cosign_checksums.txt")"
if [ -z "$expected" ]; then
    echo "install-cosign: checksum entry for $bin not found" >&2
    exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$work" && printf '%s  %s\n' "$expected" "$bin" | sha256sum -c - >/dev/null)
else
    (cd "$work" && printf '%s  %s\n' "$expected" "$bin" | shasum -a 256 -c - >/dev/null)
fi

if [ -w "$install_dir" ]; then
    install -m 0755 "$work/$bin" "$install_dir/cosign"
else
    sudo install -m 0755 "$work/$bin" "$install_dir/cosign"
fi
"$install_dir/cosign" version
