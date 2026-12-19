#!/usr/bin/env bash
# Tests scripts/install-cosign.sh against a local file:// fixture.
set -euo pipefail

cd "$(dirname "$0")/.."
script="scripts/install-cosign.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) fail "unsupported arch $(uname -m)" ;;
esac
bin="cosign-linux-${arch}"

mkdir -p "$work/dist" "$work/bin"
cat > "$work/dist/$bin" <<'SH'
#!/bin/sh
echo "cosign stub v3.0.0"
SH
chmod 0755 "$work/dist/$bin"
if command -v sha256sum >/dev/null 2>&1; then
    hash="$(sha256sum "$work/dist/$bin" | awk '{print $1}')"
else
    hash="$(shasum -a 256 "$work/dist/$bin" | awk '{print $1}')"
fi
printf '%s  %s\n' "$hash" "$bin" > "$work/dist/cosign_checksums.txt"

# 1. Valid checksum installs executable cosign.
out="$(COSIGN_DOWNLOAD_BASE="file://$work/dist" COSIGN_INSTALL_DIR="$work/bin" "$script" v3.0.0)" \
    || fail "install-cosign failed on valid fixture"
[ -x "$work/bin/cosign" ] || fail "cosign binary not installed as executable"
printf '%s\n' "$out" | grep -q 'cosign stub v3.0.0' || fail "unexpected version output: $out"

# 2. Tampered binary fails checksum and does not overwrite/install.
rm -f "$work/bin/cosign"
printf '\n# tampered\n' >> "$work/dist/$bin"
if COSIGN_DOWNLOAD_BASE="file://$work/dist" COSIGN_INSTALL_DIR="$work/bin" "$script" v3.0.0 >/dev/null 2>&1; then
    fail "install-cosign accepted a tampered binary"
fi
[ ! -e "$work/bin/cosign" ] || fail "tampered binary was installed"

# 3. Invalid tag fails before downloading.
if COSIGN_DOWNLOAD_BASE="file://$work/dist" COSIGN_INSTALL_DIR="$work/bin" "$script" latest >/dev/null 2>&1; then
    fail "install-cosign accepted non-semver tag"
fi

echo "PASS: install-cosign verifies checksums and rejects tampered binaries or bad tags"
