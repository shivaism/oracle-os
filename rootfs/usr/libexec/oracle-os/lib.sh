#!/bin/bash
# Shared bootc helpers sourced by scripts under /usr/libexec/oracle-os and the greenboot hooks.

# booted_digest / staged_digest / booted_timestamp: read bootc status fields from JSON.
booted_digest() {
    bootc status --json 2>/dev/null | jq -r '.status.booted.image.imageDigest // empty'
}

staged_digest() {
    bootc status --json 2>/dev/null | jq -r '.status.staged.image.imageDigest // empty'
}

booted_timestamp() {
    bootc status --json 2>/dev/null | jq -r '.status.booted.image.timestamp // empty'
}

# spec_signature: how bootc verifies the image it follows. Empty (or "insecure") means the
# origin is unverified and /etc/containers/policy.json is never consulted on upgrade.
spec_signature() {
    bootc status --json 2>/dev/null |
        jq -r '(.spec.image.signature // empty) | if type == "string" then . else tojson end'
}

# Image digests that failed greenboot on this host. oracle-upgrade refuses to stage them
# again until :stable points at something else, so a bad image is not retried every week.
failed_digests_file() {
    printf '%s/failed-digests\n' "${ORACLE_HEALTH_STATE:-/var/lib/vm-health}"
}

digest_is_failed() {
    local f
    f="$(failed_digests_file)"
    [ -n "${1:-}" ] && [ -r "$f" ] && grep -qxF -- "$1" "$f"
}

record_failed_digest() {
    local f
    [ -n "${1:-}" ] || return 0
    f="$(failed_digests_file)"
    mkdir -p "$(dirname "$f")"
    digest_is_failed "$1" || printf '%s\n' "$1" >> "$f"
    # Keep the list short: only the newest entries matter.
    tail -n 20 "$f" > "$f.tmp" && cat "$f.tmp" > "$f"
    rm -f "$f.tmp"
}

forget_failed_digest() {
    local f
    [ -n "${1:-}" ] || return 0
    f="$(failed_digests_file)"
    [ -r "$f" ] || return 0
    grep -vxF -- "$1" "$f" > "$f.tmp" || true
    cat "$f.tmp" > "$f"
    rm -f "$f.tmp"
    # A green boot ends the retry history of that digest too.
    if [ "$(retry_attempts "$1")" != 0 ]; then
        rm -f "$(retry_attempts_file)"
    fi
}

# Automatic retries of a failed digest, as "<digest> <count>". The count only applies to the
# digest it names: a different digest starts again at zero.
retry_attempts_file() {
    printf '%s/retry-attempts\n' "${ORACLE_HEALTH_STATE:-/var/lib/vm-health}"
}

retry_attempts() {
    local f digest count
    f="$(retry_attempts_file)"
    if [ -r "$f" ]; then
        read -r digest count < "$f" || true
        if [ "${digest:-}" = "${1:-}" ] && [ -n "${count:-}" ]; then
            echo "$count"
            return 0
        fi
    fi
    echo 0
}

record_retry_attempt() {
    local f
    f="$(retry_attempts_file)"
    mkdir -p "$(dirname "$f")"
    printf '%s %s\n' "$1" "$2" > "$f.tmp" && mv "$f.tmp" "$f"
}
