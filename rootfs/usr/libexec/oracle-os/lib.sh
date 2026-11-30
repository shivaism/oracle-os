#!/bin/bash
# Shared bootc helpers sourced by scripts under /usr/libexec/oracle-os.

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
