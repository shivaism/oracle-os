# Tracks the latest Fedora release, so the daily build moves to a new release when Fedora
# publishes one. The smoke test (scripts/smoke-test.sh) gates each publish, and greenboot
# rolls the VM back if a boot or required service fails.
FROM quay.io/fedora/fedora-bootc:latest

ENV PYTHONDONTWRITEBYTECODE=1

# Install packages, remove unused services, mask firewalld (nftables handles filtering),
# and clean dnf caches in one layer.
RUN set -eux; \
    dnf install -y \
        openssh-server \
        sudo \
        wireguard-tools \
        nftables \
        chrony \
        fish \
        ncurses \
        curl \
        jq \
        iproute \
        iputils \
        tar \
        gzip \
        policycoreutils \
        python3 \
        python3-google-api-client \
        rclone \
        greenboot \
    && dnf remove -y bluez avahi iptables-services nfs-utils nfs-common-utils nfsv3-client-utils rpcbind gssproxy \
    && dnf clean all \
    && systemctl mask firewalld.service \
    && rm -rf /var/cache/libX11 /var/cache/libdnf5 /var/lib/dnf/repos \
        /var/log/dnf5.log /var/cache/ldconfig/aux-cache

# Beszel agent: host metrics collector polled by the homelab Beszel hub over wg-home.
# Uses the 7-day-cooled release passed by build.yml (defaulting to the current cooled tag
# for local builds) and verifies the archive against the release checksum file.
ARG BESZEL_VERSION=v0.21.2
RUN set -eux; \
    tag="$BESZEL_VERSION"; \
    case "$tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "unexpected beszel tag: $tag" >&2; exit 1 ;; esac; \
    ver="${tag#v}"; \
    base="https://github.com/henrygd/beszel/releases/download/${tag}"; \
    work="$(mktemp -d)"; \
    trap 'rm -rf "$work"' EXIT; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/checksums.txt" "${base}/beszel_${ver}_checksums.txt"; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/beszel-agent.tar.gz" "${base}/beszel-agent_linux_arm64.tar.gz"; \
    expected="$(awk '$2 == "beszel-agent_linux_arm64.tar.gz" || $2 == "*beszel-agent_linux_arm64.tar.gz" { print $1; exit }' "$work/checksums.txt")"; \
    [ -n "$expected" ]; \
    printf '%s  %s\n' "$expected" "$work/beszel-agent.tar.gz" | sha256sum -c -; \
    tar --no-same-owner --no-same-permissions -xzf "$work/beszel-agent.tar.gz" -C "$work" beszel-agent; \
    install -m 0755 -o root -g root "$work/beszel-agent" /usr/bin/beszel-agent; \
    echo "beszel-agent ${ver}"

# Users are defined in rootfs/usr/lib/sysusers.d/oracle-os.conf and created at boot, not here.
# Repo-managed files: SSH policy, authorised keys, units, scripts, nftables baseline, and signing policy.
COPY rootfs/ /

# Interactive shell config (Fish) and Ghostty terminfo, pulled at build time from
# shivaism/client-setup so shell config has a single source of truth. Tide is fetched
# directly below from the newest stable release at least 7 days old (no major pin).
COPY build-deps/client-setup/shared/fish/config.fish /etc/fish/config.fish
COPY build-deps/client-setup/shared/terminfo/xterm-ghostty.terminfo /tmp/xterm-ghostty.terminfo

ARG TIDE_VERSION=""
RUN set -eux; \
    tag="${TIDE_VERSION}"; \
    if [ -z "$tag" ]; then \
        tag="$(curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/IlanCosman/tide/releases/latest)"; \
        tag="${tag##*/}"; \
    fi; \
    printf '%s\n' "$tag" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+$' || { echo "unexpected tide tag: $tag" >&2; exit 1; }; \
    work="$(mktemp -d)"; \
    trap 'rm -rf "$work"' EXIT; \
    curl --proto '=https' --proto-redir '=https' --retry 5 --retry-delay 10 -fsSL -o "$work/tide.tar.gz" "https://github.com/IlanCosman/tide/archive/refs/tags/${tag}.tar.gz"; \
    mkdir -p "$work/src"; \
    tar --no-same-owner --no-same-permissions --strip-components=1 -xzf "$work/tide.tar.gz" -C "$work/src"; \
    test -f "$work/src/conf.d/_tide_init.fish"; \
    test -f "$work/src/functions/fish_prompt.fish"; \
    test -f "$work/src/functions/_tide_print_item.fish"; \
    for d in conf.d functions completions; do \
        mkdir -p "/etc/fish/$d"; \
        cp -a "$work/src/$d/." "/etc/fish/$d/"; \
    done; \
    chown -R root:root /etc/fish/conf.d /etc/fish/functions /etc/fish/completions; \
    chmod -R u=rwX,go=rX /etc/fish/conf.d /etc/fish/functions /etc/fish/completions; \
    echo "tide ${tag}"

# Finalise permissions, terminfo, convenience symlinks, enabled units, cleanup, and bootc lint.
RUN set -eux; \
    tic -x -o /usr/share/terminfo /tmp/xterm-ghostty.terminfo \
    && chmod 0440 /etc/sudoers.d/shiva \
    && visudo -cf /etc/sudoers.d/shiva \
    && chmod 0755 /usr/libexec/oracle-os/* \
        /etc/greenboot/check/required.d/50-oracle-services.sh \
        /etc/greenboot/red.d/50-oracle-boot-failed \
        /etc/greenboot/green.d/50-oracle-boot-ok \
    && chmod 0644 /usr/libexec/oracle-os/mirror_lib.py \
    && find /usr/libexec/oracle-os \( -name '__pycache__' -o -name '*.pyc' \) -exec rm -rf {} + \
    && ln -sf /usr/libexec/oracle-os/oracle-upgrade /usr/bin/oracle-upgrade \
    && ln -sf /usr/libexec/oracle-os/vps-wireguard /usr/bin/vps-wireguard \
    && ln -sf /usr/libexec/oracle-os/vm-health /usr/bin/vm-health \
    && systemctl enable \
        sshd.service \
        chronyd.service \
        nftables.service \
        bootc-fetch-apply-updates.timer \
        greenboot-healthcheck.service \
        var-srv-state.mount \
        oracle-state-dirs.service \
        oracle-enforce-sigpolicy.service \
        vps-wireguard.service \
        wg-quick@wg-clients.service \
        wg-quick@wg-home.service \
        vm-health.service \
        vm-health.timer \
        vm-backup-stage.timer \
        restic-copy.timer \
        drive-mirror.timer \
        contacts-mirror.timer \
        gmail-mirror.timer \
        beszel-agent.service \
    && (find /run /tmp -mindepth 1 -delete 2>/dev/null || true) \
    && bootc container lint
