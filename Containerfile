# Tracks the latest Fedora release, so the daily build moves to a new release when Fedora
# publishes one. The smoke test (scripts/smoke-test.sh) gates each publish, and greenboot
# rolls the VM back if a boot or required service fails.
FROM quay.io/fedora/fedora-bootc:latest

ENV PYTHONDONTWRITEBYTECODE=1

# Configure CrowdSec's official signed RPM repository (EL9 aarch64 builds work on Fedora).
RUN set -eux; \
    cat <<'EOF' > /etc/yum.repos.d/crowdsec.repo
[crowdsec_crowdsec]
name=crowdsec_crowdsec
baseurl=https://packagecloud.io/crowdsec/crowdsec/el/9/$basearch
repo_gpgcheck=1
gpgcheck=1
enabled=1
gpgkey=https://packagecloud.io/crowdsec/crowdsec/gpgkey
       https://packagecloud.io/crowdsec/crowdsec/gpgkey/crowdsec-crowdsec-C822EDD6B39954A1.pub.gpg
       https://packagecloud.io/crowdsec/crowdsec/gpgkey/crowdsec-crowdsec-FED78314A2468CCF.pub.gpg
sslverify=1
metadata_expire=300
EOF

# Install packages, remove unused services, mask firewalld (nftables handles filtering),
# wipe build-time CrowdSec /var state and local API credentials, and clean dnf caches in one layer.
RUN set -eux; \
    dnf install -y \
        openssh-server \
        sudo \
        wireguard-tools \
        nftables \
        msmtp \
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
        greenboot-default-health-checks \
        crowdsec \
        crowdsec-firewall-bouncer-nftables \
    && dnf remove -y bluez avahi iptables-services nfs-utils nfs-common-utils nfsv3-client-utils rpcbind gssproxy \
    && dnf clean all \
    && systemctl mask firewalld.service \
    && printf 'url: http://127.0.0.1:8080\nlogin: ""\npassword: ""\n' > /etc/crowdsec/local_api_credentials.yaml \
    && rm -rf /var/lib/crowdsec /var/cache/libX11 /var/cache/libdnf5 /var/lib/dnf/repos \
        /var/log/dnf5.log /var/log/crowdsec* /var/cache/ldconfig/aux-cache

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

# Interactive shell (Fish + vendored Tide v6) and Ghostty terminfo, pulled at build time
# from shivaism/client-setup so shell config has a single source of truth.
COPY build-deps/client-setup/shared/fish/config.fish /etc/fish/config.fish
COPY build-deps/client-setup/shared/fish/conf.d/ /etc/fish/conf.d/
COPY build-deps/client-setup/shared/fish/functions/ /etc/fish/functions/
COPY build-deps/client-setup/shared/fish/completions/ /etc/fish/completions/
COPY build-deps/client-setup/shared/terminfo/xterm-ghostty.terminfo /tmp/xterm-ghostty.terminfo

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
    && ln -sf /usr/libexec/oracle-os/oracle-state-rollback /usr/bin/oracle-state-rollback \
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
        oracle-crowdsec-init.service \
        crowdsec.service \
        crowdsec-firewall-bouncer.service \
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
