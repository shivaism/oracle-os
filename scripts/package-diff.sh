#!/usr/bin/env bash
# Compares this build's installed packages with the last successful main build.
# Prints the differences for the job summary. It's informational, so it never fails
# the build: a missing baseline just prints a note.
#
# Usage: scripts/package-diff.sh <fingerprint-files.txt>
# Requires GH_TOKEN and GITHUB_REPOSITORY, and the actions: read permission.
set -uo pipefail

current="${1:?usage: package-diff.sh <fingerprint-files.txt>}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

run_id="$(gh run list --repo "$repo" --workflow build.yml --branch main --status success \
    -L 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)"
if [ -z "$run_id" ]; then
    echo "No earlier successful main build to compare with."
    exit 0
fi

sha="$(gh run view "$run_id" --repo "$repo" --json headSha --jq .headSha 2>/dev/null)"
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

# Artefacts are named with the short commit hash, as in the build workflow.
if ! gh run download "$run_id" --repo "$repo" -n "fingerprint-files-${sha:0:7}" -D "$dir" >/dev/null 2>&1; then
    echo "The earlier main build has no file list (it may have expired); nothing to compare."
    exit 0
fi

# Package lines are the ones rpm -qa printed: name-release, then the package's
# 32-hex SIGMD5. Everything else in the list — file hashes, symlink targets, file
# modes, the hostname-file line — is image content, not a package.
packages() { grep -E '^[^ ]+ [0-9a-f]{32}$' "$1" | sort; }

changes="$(diff <(packages "$dir/fingerprint-files.txt") <(packages "$current") || true)"
if [ -z "$changes" ]; then
    echo "No package changes since main ${sha:0:7}."
    exit 0
fi

echo "Package changes since main ${sha:0:7} (< removed or old, > added or new):"
echo '```diff'
printf '%s\n' "$changes" | head -n 200
echo '```'
