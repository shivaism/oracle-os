#!/usr/bin/env bash
# Prints the newest stable release of a GitHub repo that is at least RELEASE_MIN_AGE_DAYS (default 7)
# old. Newer releases must cool down first, so a bad upstream release is not adopted on the day it
# ships. In GitHub Actions the result is written to $GITHUB_OUTPUT as `version=<tag>`; otherwise it
# is printed to stdout.
#
# Usage: RELEASE_REPO=owner/name scripts/resolve-release-version.sh
#
# Draft and prerelease entries are skipped. Only tags of the form vX.Y.Z are accepted.
#
# Test overrides (see scripts/test-resolve-release-version.sh): RELEASE_RELEASES_URL replaces the
# GitHub Releases API URL (file:// is fine), and RELEASE_NOW_EPOCH fixes the clock.
set -euo pipefail

repo="${RELEASE_REPO:?RELEASE_REPO must be set to owner/name}"
releases_url="${RELEASE_RELEASES_URL:-https://api.github.com/repos/${repo}/releases?per_page=30}"
min_age_days="${RELEASE_MIN_AGE_DAYS:-7}"
now_epoch="${RELEASE_NOW_EPOCH:-$(date +%s)}"

die() {
    echo "resolve-release-version: $*" >&2
    exit 1
}

# Unauthenticated API calls share a low rate limit per runner IP, so pass a token when one is set.
auth=()
if [ -n "${GH_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $GH_TOKEN")
fi

json="$(curl --proto '=https,file' --proto-redir '=https,file' --retry 5 --retry-delay 10 -fsSL ${auth[@]+"${auth[@]}"} "$releases_url")" ||
    die "could not fetch releases from $releases_url"

cutoff=$(( now_epoch - min_age_days * 86400 ))
tag="$(printf '%s' "$json" | jq -r --argjson cutoff "$cutoff" '
    [ .[]
      | select((.draft // false) | not)
      | select((.prerelease // false) | not)
      | ((.published_at // "") | try fromdateiso8601 catch null) as $pub
      | select($pub != null and $pub <= $cutoff)
      | .tag_name
      | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) ]
    | sort_by(ltrimstr("v") | split(".") | map(tonumber))
    | last // empty')" || die "could not parse the releases feed"

[ -n "$tag" ] || die "no stable $repo release at least ${min_age_days}d old"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "version=$tag" >> "$GITHUB_OUTPUT"
else
    echo "$tag"
fi
