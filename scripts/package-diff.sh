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

run_ids="$(gh run list --repo "$repo" --workflow build.yml --branch main --status success \
    -L 5 --json databaseId --jq '.[].databaseId' 2>/dev/null)"
if [ -z "$run_ids" ]; then
    echo "No earlier successful main build to compare with."
    exit 0
fi

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

# Walk back over the last five successful main builds: the newest one's 14-day artifact may
# be missing (upload hiccup, retention edge), and the comparison is worth one run further back.
sha=""
for run_id in $run_ids; do
    sha="$(gh run view "$run_id" --repo "$repo" --json headSha --jq .headSha 2>/dev/null)"
    if gh run download "$run_id" --repo "$repo" -n "fingerprint-files-${sha:0:7}" -D "$dir" >/dev/null 2>&1; then
        break
    fi
    sha=""
done

if [ -z "$sha" ]; then
    echo "None of the last 5 main builds has a file list (they may have expired); nothing to compare."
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
