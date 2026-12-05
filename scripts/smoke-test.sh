#!/usr/bin/env bash
# Checks a built oracle-os image without booting it. Prints one PASS or FAIL line per check,
# and exits non-zero if any check fails or the image can't be run.
#
# Usage: scripts/smoke-test.sh <image>
set -uo pipefail

image="${1:?usage: smoke-test.sh <image>}"
results="$(mktemp)"
trap 'rm -f "$results"' EXIT

if ! docker run --rm -i --cap-add=NET_ADMIN \
    -e ORACLE_SCOPE="${ORACLE_SCOPE:-ghcr.io/shivaism/oracle-os}" \
    -e PYTHONDONTWRITEBYTECODE=1 \
    --entrypoint /bin/bash "$image" -s > "$results" 2>&1 <<'CHECKS'
set -eu
check() {
    name="$1"; shift
    set +e
    out="$( (set -e; "$@") 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "PASS $name"
    else
        echo "FAIL $name: $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
    fi
}

# Every tool the VM and its jobs rely on.
for tool in sshd sudo wg wg-quick nft msmtp chronyd fish tic curl jq ip ping tar gzip \
            restorecon python3 rclone bootc cscli beszel-agent; do
    check "tool $tool" command -v "$tool"
done

# Beszel agent binary runs cleanly.
check "beszel-agent cli" /usr/bin/beszel-agent --help

# Mirror scripts must import googleapiclient and google.oauth2 cleanly across Python bumps.
check "gmail-mirror import" /usr/libexec/oracle-os/gmail-mirror --help
check "contacts-mirror import" /usr/libexec/oracle-os/contacts-mirror --help

# sshd accepts the config, including 10-oracle.conf.
check_sshd() {
    mkdir -p /run/sshd
    ssh-keygen -q -t ed25519 -N '' -f /tmp/smoke_hostkey
    sshd -t -o HostKey=/tmp/smoke_hostkey
}
check "sshd config" check_sshd

# Baseline nftables config parses cleanly.
check "nftables baseline" nft -c -f /etc/sysconfig/nftables.conf

# Interactive Fish shell, vendored Tide v6, and Ghostty terminfo from client-setup.
check_shell() {
    test -f /etc/fish/config.fish
    test -f /etc/fish/conf.d/_tide_init.fish
    test -f /etc/fish/functions/fish_prompt.fish
    fish --no-execute /etc/fish/config.fish
    infocmp xterm-ghostty >/dev/null
}
check "fish shell and terminfo" check_shell

# Units we ship parse and their dependencies resolve.
check_units() {
    find /etc/systemd/system -maxdepth 1 -type f \
        \( -name '*.service' -o -name '*.timer' -o -name '*.mount' \) -print0 \
        | xargs -0 systemd-analyze verify
    systemd-analyze verify \
        /usr/lib/systemd/system/bootc-fetch-apply-updates.service \
        /usr/lib/systemd/system/greenboot-healthcheck.service \
        /etc/systemd/system/multi-user.target.wants/wg-quick@wg-home.service
}
check "unit files" check_units

# Service users resolve with pinned collision-free UIDs.
check_sysusers() {
    rm -rf /tmp/smoke_root && mkdir -p /tmp/smoke_root/etc
    cp /etc/passwd /etc/group /tmp/smoke_root/etc/
    systemd-sysusers --root=/tmp/smoke_root /usr/lib/sysusers.d/oracle-os.conf
    grep -q '^shiva:[^:]*:1000:.*:/var/home/shiva:/usr/bin/fish$' /tmp/smoke_root/etc/passwd
    grep -q '^repo-copy:[^:]*:911:' /tmp/smoke_root/etc/passwd
    grep -q '^contacts-mirror:[^:]*:912:' /tmp/smoke_root/etc/passwd
    grep -q '^gmail-mirror:[^:]*:913:' /tmp/smoke_root/etc/passwd
    grep -q '^homelab-status:[^:]*:914:.*:/bin/sh$' /tmp/smoke_root/etc/passwd
}
check "service users" check_sysusers

# Every shipped script in /usr/libexec/oracle-os is executable and parses cleanly.
check_scripts() {
    local s
    for s in /usr/libexec/oracle-os/*; do
        [ -f "$s" ] || continue
        case "$s" in
            *__pycache__|*.pyc) continue ;;
        esac
        if [[ "$s" == *.py ]]; then
            test ! -x "$s"
            python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$s"
        else
            test -x "$s"
            if head -n 1 "$s" | grep -q python; then
                python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$s"
            else
                bash -n "$s"
            fi
        fi
    done
    test "$(readlink /usr/bin/oracle-upgrade)" = /usr/libexec/oracle-os/oracle-upgrade
    test "$(readlink /usr/bin/vps-wireguard)" = /usr/libexec/oracle-os/vps-wireguard
    test "$(readlink /usr/bin/vm-health)" = /usr/libexec/oracle-os/vm-health
    test "$(readlink /usr/bin/oracle-state-rollback)" = /usr/libexec/oracle-os/oracle-state-rollback
}
check "shipped scripts" check_scripts

# Greenboot package, required check, timeout drop-in, and red.d hook.
check "greenboot package" rpm -q greenboot
check_greenboot() {
    test -x /etc/greenboot/check/required.d/50-oracle-services.sh
    bash -n /etc/greenboot/check/required.d/50-oracle-services.sh
    test -x /etc/greenboot/red.d/50-oracle-boot-failed
    bash -n /etc/greenboot/red.d/50-oracle-boot-failed
    test -f /etc/systemd/system/greenboot-healthcheck.service.d/oracle.conf
    # The network check and the boot-test escape hatch the CI boot test depends on.
    grep -q '169.254.169.254' /etc/greenboot/check/required.d/50-oracle-services.sh
    grep -q 'oracle.boot_test=1' /etc/greenboot/check/required.d/50-oracle-services.sh
    # The green.d hook prints the marker that scripts/boot-test.sh waits for.
    test -x /etc/greenboot/green.d/50-oracle-boot-ok
    bash -n /etc/greenboot/green.d/50-oracle-boot-ok
    grep -q 'ORACLE-OS-BOOT-OK' /etc/greenboot/green.d/50-oracle-boot-ok
}
check "greenboot checks" check_greenboot

# First-boot CrowdSec setup. Each assertion pins a bug found in the phase 1 rehearsal.
check_crowdsec_init() {
    local init=/usr/libexec/oracle-os/crowdsec-init creds=/etc/crowdsec/local_api_credentials.yaml
    bash -n "$init"
    # The shipped placeholder credentials must not look registered to the script's own test.
    ! grep -qE '^login: *"?[^" ]' "$creds"
    # The base parsers the sshd collection does not pull in.
    grep -q 'crowdsecurity/syslog-logs' "$init"
    grep -q 'crowdsecurity/dateparse-enrich' "$init"
    # The unit is ordered Before= the bouncer, so the restart must not block.
    grep -q 'restart --no-block crowdsec-firewall-bouncer.service' "$init"
    # The flag the script uses has to exist in the installed cscli.
    grep -q 'bouncers delete vps-firewall-bouncer --ignore-missing' "$init"
    cscli bouncers delete --help 2>&1 | grep -q -- '--ignore-missing'
}
check "crowdsec first-boot init" check_crowdsec_init

check_backup_stage() {
    test -x /usr/libexec/oracle-os/vm-backup-stage
    bash -n /usr/libexec/oracle-os/vm-backup-stage
    test -x /usr/libexec/oracle-os/vm-backup-stream
    bash -n /usr/libexec/oracle-os/vm-backup-stream
    test -f /etc/systemd/system/vm-backup-stage.service
    test -f /etc/systemd/system/vm-backup-stage.timer
    test -f /usr/share/oracle-os/ssh/authorised_keys/homelab-backup
    grep -q 'restrict,command="/usr/libexec/oracle-os/vm-backup-stream"' \
        /usr/share/oracle-os/ssh/authorised_keys/homelab-backup
    grep -q '^u homelab-backup 916 ' /usr/lib/sysusers.d/oracle-os.conf
    grep -q 'homelab-backup' /etc/ssh/sshd_config.d/10-oracle.conf
    for conf in wireguard gmail-mirror contacts-mirror vm-health beszel-agent; do
        test -f "/etc/vm-backup.d/$conf.conf"
        grep -qE '^(db|dir)=' "/etc/vm-backup.d/$conf.conf"
    done
    test -f /etc/crowdsec/parsers/s02-enrich/oracle-private.yaml
}
check "backup staging" check_backup_stage

# Failed-digest bookkeeping works against the image's own jq and coreutils.
check_failed_digests() {
    export ORACLE_HEALTH_STATE=/tmp/smoke_health
    rm -rf "$ORACLE_HEALTH_STATE" && mkdir -p "$ORACLE_HEALTH_STATE"
    . /usr/libexec/oracle-os/lib.sh
    record_failed_digest sha256:aaaa
    record_failed_digest sha256:aaaa
    record_failed_digest sha256:bbbb
    digest_is_failed sha256:aaaa
    test "$(wc -l < "$ORACLE_HEALTH_STATE/failed-digests")" = 2
    forget_failed_digest sha256:aaaa
    ! digest_is_failed sha256:aaaa
    digest_is_failed sha256:bbbb
}
check "failed-digest helpers" check_failed_digests

# The first-boot unit that makes a seed image's bootc origin signature-enforced.
check_sigpolicy_unit() {
    test -x /usr/libexec/oracle-os/oracle-enforce-sigpolicy
    test -L /etc/systemd/system/multi-user.target.wants/oracle-enforce-sigpolicy.service
    grep -q -- '--enforce-container-sigpolicy' /usr/libexec/oracle-os/oracle-enforce-sigpolicy
    grep -q '^d /var/lib/oracle-os ' /usr/lib/tmpfiles.d/oracle-os.conf
}
check "sigpolicy enforcement unit" check_sigpolicy_unit

# CrowdSec acquisition config, bouncer config, and masked firewalld / boot.automount.
check_platform() {
    test -s /etc/crowdsec/acquis.d/sshd.yaml
    test -f /etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
    test -f /etc/selinux/targeted/contexts/files/file_contexts.local
    test -f /usr/lib/tmpfiles.d/oracle-os.conf
    test -s /usr/share/oracle-os/mail/msmtprc.example
    test -s /usr/share/oracle-os/ssh/authorised_keys/shiva
    test -s /usr/share/oracle-os/ssh/authorised_keys/homelab-status
    test "$(readlink /etc/systemd/system/boot.automount)" = /dev/null
    test "$(readlink /etc/systemd/system/firewalld.service)" = /dev/null
}
check "platform files" check_platform

# Admin sudoers syntax and mode.
check_admin_sudo() {
    test -s /etc/sudoers.d/shiva
    test "$(stat -c '%a' /etc/sudoers.d/shiva)" = 440
    visudo -cf /etc/sudoers.d/shiva
    visudo -cf /etc/sudoers
}
check "admin sudoers" check_admin_sudo

# Signature policy, registries.d sigstore attachment flag, and signing public key.
check_signing() {
    python3 - "$ORACLE_SCOPE" <<'PYEOF'
import json, sys
scope = sys.argv[1]
scopes = json.load(open("/etc/containers/policy.json"))["transports"]["docker"]
if scope not in scopes:
    sys.exit(f"policy.json has no scope for {scope}")
rule = scopes[scope][0]
if rule.get("type") != "sigstoreSigned":
    sys.exit(f"{scope} is not sigstoreSigned in policy.json")
key = rule.get("keyPath", "")
data = open(key, "rb").read()
if b"BEGIN PUBLIC KEY" not in data:
    sys.exit(f"{key} is not a public key")
reg = open("/etc/containers/registries.d/oracle.yaml").read()
if "use-sigstore-attachments: true" not in reg:
    sys.exit("registries.d missing use-sigstore-attachments: true")
PYEOF
}
check "signature policy" check_signing
CHECKS
then
    echo "FAIL container: the image could not be run" >> "$results"
fi

cat "$results"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "### Smoke test"
        printf '%s\n' '```'
        cat "$results"
        printf '%s\n' '```'
    } >> "$GITHUB_STEP_SUMMARY"
fi

if [ ! -s "$results" ] || grep -q '^FAIL' "$results"; then
    exit 1
fi
