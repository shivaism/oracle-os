#!/usr/bin/env bash
# Tests scripts/resolve-release-version.sh against a fixed releases feed and clock.
set -euo pipefail

cd "$(dirname "$0")/.."
script="scripts/resolve-release-version.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Fixed clock: 2026-12-01T00:00:00Z. With a 7-day cooldown, the cutoff is 2026-11-24T00:00:00Z.
now=1796083200

cat > "$work/releases.json" <<'JSON'
[
  {"tag_name": "v3.2.0", "draft": false, "prerelease": false, "published_at": "2026-11-30T12:00:00Z"},
  {"tag_name": "v3.1.5", "draft": false, "prerelease": true,  "published_at": "2026-11-10T12:00:00Z"},
  {"tag_name": "v3.1.4", "draft": true,  "prerelease": false, "published_at": "2026-11-09T12:00:00Z"},
  {"tag_name": "v3.1.3", "draft": false, "prerelease": false, "published_at": "2026-11-20T12:00:00Z"},
  {"tag_name": "v3.1.2", "draft": false, "prerelease": false, "published_at": "2026-10-01T12:00:00Z"},
  {"tag_name": "nightly", "draft": false, "prerelease": false, "published_at": "2026-10-02T12:00:00Z"}
]
JSON

export RELEASE_REPO=example/tool RELEASE_RELEASES_URL="file://$work/releases.json" RELEASE_NOW_EPOCH="$now"

# 1. Newest stable release older than 7 days wins (v3.2.0 is too new, v3.1.5 and v3.1.4 are excluded).
got="$(GITHUB_OUTPUT='' "$script")" || fail "resolver failed on a feed with a mature release"
[ "$got" = "v3.1.3" ] || fail "expected v3.1.3, got '$got'"

# 2. GITHUB_OUTPUT gets a version= line.
out="$work/github-output"
GITHUB_OUTPUT="$out" "$script" >/dev/null || fail "resolver failed when writing GITHUB_OUTPUT"
grep -qx 'version=v3.1.3' "$out" || fail "GITHUB_OUTPUT missing version=v3.1.3: $(cat "$out")"

# 3. A longer cooldown pushes the choice further back.
got="$(RELEASE_MIN_AGE_DAYS=30 GITHUB_OUTPUT='' "$script")" || fail "resolver failed with a 30-day cooldown"
[ "$got" = "v3.1.2" ] || fail "expected v3.1.2 with 30-day cooldown, got '$got'"

# 4. No release old enough: fail rather than guess.
if RELEASE_MIN_AGE_DAYS=365 GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with no mature release"
fi

# 5. Unreachable feed: fail.
if RELEASE_RELEASES_URL="file://$work/missing.json" GITHUB_OUTPUT='' "$script" >/dev/null 2>&1; then
    fail "resolver succeeded with a missing feed"
fi

# 6. Missing repo: fail.
if env -u RELEASE_REPO "$script" >/dev/null 2>&1; then
    fail "resolver succeeded without RELEASE_REPO"
fi

# 7. Out-of-order backport + malformed published_at do not cause downgrade or jq crash.
cat > "$work/backport.json" <<'JSON'
[
  {"tag_name": "v2.6.9", "draft": false, "prerelease": false, "published_at": "2026-11-21T12:00:00Z"},
  {"tag_name": "v3.9.9", "draft": false, "prerelease": false, "published_at": "not-a-date"},
  {"tag_name": "v3.1.3", "draft": false, "prerelease": false, "published_at": "2026-11-20T12:00:00Z"}
]
JSON
got="$(RELEASE_RELEASES_URL="file://$work/backport.json" GITHUB_OUTPUT='' "$script")" \
    || fail "resolver failed on out-of-order backport feed"
[ "$got" = "v3.1.3" ] || fail "expected highest semver v3.1.3 over backport v2.6.9, got '$got'"

echo "PASS: resolve-release-version picks the newest mature stable release"
