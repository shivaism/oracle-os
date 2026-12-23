# oracle-os

Immutable Fedora `bootc` operating system for my offsite Oracle Cloud Always Free Ampere A1 VPS in Chuncheon (`ap-chuncheon-1`), built and published to GitHub Container Registry (`ghcr.io/shivaism/oracle-os:stable`).

## Contents

- [Overview](#overview) — [Free-Tier Budget](#free-tier-budget) · [Repository Layout](#repository-layout)
- [Installation](#installation) — [OCI Seed Import](#oci-seed-import) · [First-Boot Setup](#first-boot-setup)
- [Backups](#backups) — [Google Accounts](#google-accounts) · [Restic Copy](#restic-copy) · [Account Mirrors](#account-mirrors)
- [Monitoring](#monitoring) — [Alerts](#alerts) · [Scheduled Tasks](#scheduled-tasks)
- [Maintenance](#maintenance) — [Upgrades and Rollback](#upgrades-and-rollback) · [Image Builds](#image-builds) · [Recovery](#recovery)
- [Network](#network) — [WireGuard](#wireguard) · [State and Peers](#state-and-peers)

---

## Overview

`oracle-os` defines the Oracle VM declaratively in git as a signed Fedora `bootc` image (`quay.io/fedora/fedora-bootc:latest`), eliminating live package drift and `cloud-init` bootstrapping:

- **Declarative & tested:** Every OS change goes through `shellcheck`, Python/bash unit tests, container `smoke-test.sh`, a QEMU boot test, and Cosign signing (legacy `.sig` attachments) before promoting `:stable`.
- **Atomic upgrades & self-healing rollback:** Builds run daily at `17:00 UTC` so `:stable` stays current; the image applies automatically in the weekly Thursday `19:00 UTC` window via `oracle-upgrade` (run it manually for urgent CVEs between windows), and `greenboot` rolls back automatically to the previous deployment if boot-critical services fail.
- **Zero secrets in the repo:** Encrypted `systemd-creds` tokens (`/etc/*/*.cred`), alerting settings (`/etc/vm-health/`), and `/var/lib/systemd/credential.secret` live on the VM only (with the source tokens/configs backed up in Vaultwarden, since `credential.secret` is bound to `/etc/machine-id`). Persistent state lives on a 50 GB block volume labelled `state` mounted at `/var/srv/state` (`nofail`).

### Free-Tier Budget

| Resource | Always Free Limit | Allocation |
|---|---|---|
| A1 Flex compute | 2 OCPU and 12 GB across all A1 instances | One instance (`2 OCPU`, `12 GB`) |
| Block storage | 200 GB across all volumes | Boot volume (`50 GB`) + `state` volume (`50 GB`) |
| Outbound data | 10 TB per month | Mostly inbound restic sync and low-volume mirrors |

The tenancy is upgraded to **Pay As You Go**. Nothing is billed while the VM stays inside the limits above, but the upgrade matters for this workload: Oracle's policy lets it reclaim *idle* Always Free compute instances (sustained low CPU, network and, on A1, memory use), and this VM is mostly idle between hourly checks and nightly jobs. A Pay As You Go account is not subject to that reclamation, so the instance is not at risk from the idle rule; check Oracle's current Always Free documentation if the wording of that policy changes. A cost budget alert (OCI *Billing → Budgets*, set at 1 USD) is the guard against accidentally exceeding the free limits, and stay inside the table: a second A1 instance, a larger boot volume, or extra block volumes are the usual ways to start paying. Keep the payment card on file current: a lapsed card on a Pay As You Go account can suspend the tenancy.

### Repository Layout

| Path | Purpose |
|---|---|
| `Containerfile` | Base OS (`fedora-bootc:latest`), packages, Fish/terminfo copy, `bootc container lint` |
| `rootfs/usr/lib/sysusers.d/oracle-os.conf` | Pinned UIDs (`shiva:1000`, `repo-copy:911`, `contacts-mirror:912`, `gmail-mirror:913`, `homelab-status:914`, `homelab-backup:916`) |
| `rootfs/usr/lib/tmpfiles.d/oracle-os.conf` | `/var/home/shiva`, `/var/lib/oracle-os`, `/var/lib/vm-health`, `/run/vm-health`, `/run/vm-backup.lock`, `/etc/<job>` directories, and `R /var/lib/crowdsec` |
| `rootfs/etc/sysconfig/nftables.conf` | Baseline host firewall (`table inet vps`: SSH `22/tcp`, established/loopback/ICMP) |
| `rootfs/etc/ssh/`, `rootfs/usr/share/oracle-os/` | `sshd` policy and authorised public keys |
| `rootfs/etc/containers/` | Cosign signature policy, public key, and `registries.d` attachment config |
| `rootfs/etc/greenboot/` | Boot-critical health check (`50-oracle-services.sh`), boot-OK hook (`green.d/50-oracle-boot-ok`), and failure hook (`red.d/50-oracle-boot-failed`) |
| `rootfs/etc/systemd/system/` | Units, timers, `greenboot-healthcheck.service.d` drop-in, `var-srv-state.mount`, `oracle-state-dirs`, `vps-wireguard`, masked `boot.automount` |
| `rootfs/etc/vm-backup.d/` | Allow-listed backup staging definitions for `vm-backup-stage` |
| `rootfs/usr/libexec/oracle-os/` | `lib.sh`, `oracle-state-dirs`, `oracle-enforce-sigpolicy`, `vps-wireguard`, `oracle-upgrade`, `vm-health`, `healthchecks-ping`, `vm-backup-{stage,stream}`, mirror jobs |
| `tools/mirror-auth` | Mac-side Google OAuth token generator for Gmail and Contacts mirrors |
| `.github/workflows/`, `scripts/` | Lint, native `arm64` build/sign/publish, `cosign-compat`, manual `boot-test`, `keepalive`, `dependabot-automerge`, one-time `seed-qcow2` workflow, signing/cosign scripts, smoke and unit tests |

---

## Installation

### OCI Seed Import

1. Run `.github/workflows/seed-qcow2.yml` (`workflow_dispatch`) and download `oracle-os-seed-arm64-qcow2` (`disk.qcow2`).
2. Upload `disk.qcow2` to an OCI Object Storage bucket (keep it in the bucket so the custom image can be re-imported anytime).
3. Import as an OCI Custom Image:
   - **Architecture:** `aarch64` / `VM.Standard.A1.Flex`
   - **Launch Mode:** `UEFI_64`, `PARAVIRTUALIZED` networking/volumes
4. Launch an A1 Flex instance (`2 OCPU`, `12 GB`, 50 GB boot volume), assign a reserved public IP, and attach the 50 GB `state` block volume (`PARAVIRTUALIZED`). In the VCN security list, allow ingress TCP `22` plus UDP `47123` and `47124` for WireGuard.

`bootc-image-builder` installs the seed unverified and following whichever tag it was built from, so on first boot `oracle-enforce-sigpolicy.service` switches the origin to a signature-enforced `:stable` one (and reboots once if that leaves a staged deployment). Check that it took before trusting the VM with upgrades:

```bash
bootc status --json | jq '.spec.image'          # signature must be present and not "insecure"
ls /var/lib/oracle-os/sigpolicy-enforced
sudo bootc switch --enforce-container-sigpolicy ghcr.io/shivaism/oracle-os:sha-unsigned-test   # must be refused
```

If enforcement fails, `vm-health` reports "bootc origin is not signature-enforced" to healthchecks.io (`vm-health/fail`) (that failure path is covered by `scripts/test-sigpolicy.sh` unit tests; the happy path is proven live on every seed first boot).

### First-Boot Setup

- For a **brand-new** `state` volume only, format with `sudo mkfs.ext4 -L state /dev/<device>` (**never** format an existing `state` volume) and reboot or run `sudo systemctl start var-srv-state.mount oracle-state-dirs.service`.
- If the seed image has aged, run `sudo oracle-upgrade` to converge to current `:stable`.
- Verify base state:
  ```bash
  df -h /var /boot /var/srv/state
  bootc status
  findmnt /var/srv/state
  sudo nft list table inet vps
  systemctl --failed --no-legend
  sudo journalctl -b -g 'avc:.*denied'
  ```

`ausearch` is not installed on the image (the `audit` package is not shipped), so SELinux denials are read with `journalctl -b -g 'avc:.*denied'`. Two denials are known-benign and appear on every boot: bootc's own capability probe (`invalid_context="…invalid_bootcinstall_testlabel_t…"`, six lines from `unconfined_service_t` around the greenboot `/boot` remount), and a `permissive=1` `bootupctl` read of the unlabelled `/boot/bootupd-state.json` (the domain is permissive, so the access is allowed and only logged). Any other denial is a real finding.

---

## Backups

### Google Accounts

| Account | Role on VM | Token Filename |
|---|---|---|
| **Main Account** | Source personal Drive, Gmail, and Contacts (`read-only` for Gmail/Contacts) | `a.json` |
| **Mirror Account** | Destination Drive, Gmail, and Contacts mirror (`gmail.modify` / `contacts` scopes) | `b.json` |
| **Backup Account** | Holds homelab's encrypted restic repository (`Backups/`) | `rclone.conf` |

### Restic Copy

`restic-copy` (`restic-copy.timer`, daily `03:00 UTC`) pulls the raw encrypted restic repository from Backup Account's Drive into `/var/srv/state/restic-copy` (holding only ciphertext, never the restic password). Deleted files move to `/var/srv/state/restic-copy-deleted` for 30 days. On Sundays it also verifies the copy without the password: restic names every pack, index and snapshot file after the SHA-256 of its content, so a file whose hash differs from its name is damaged, and the job fails naming it (`rclone check` alone only compares against the source, so it can't see rot that was already in the source).

### Account Mirrors

Each mirror (`drive-mirror`, `contacts-mirror`, `gmail-mirror`) runs under its own unit and `systemd-creds` encrypted tokens (test safely with `--dry-run`); `contacts-mirror` and `gmail-mirror` run under pinned UIDs, `drive-mirror` is stateless and uses a `DynamicUser`, and `restic-copy` runs as `repo-copy`:

- **Drive (`drive-mirror.timer`, `04:00 UTC`):** One-way `rclone sync` from Main Account to Mirror Account (`drive.file` scope); deletions move to Mirror Account's trash for 30 days. A run that would delete more than `MAX_DELETE` files (default 1000) aborts as a guard against accidental mass deletion; for an intended mass deletion, override once with a higher limit — `sudo systemctl set-environment MAX_DELETE=<count>`, start the service, then `sudo systemctl unset-environment MAX_DELETE` — sizing the count above the pending-deletion figure in the journal, since deletions accumulate across aborted runs.
- **Contacts (`contacts-mirror.timer`, `05:00 UTC`):** Syncs Main Account contacts and groups into Mirror Account (permanent deletions; capped at `>500` contacts in both incremental and full passes with an empty-A guard in full passes, and `>50` groups per sweep).
- **Gmail (`gmail-mirror.timer`, `06:00 UTC`):** Replays Main Account Gmail history into Mirror Account (`gmail.modify` moves deletions to Trash; capped at `>1,000` messages in both incremental and full passes, and `>50` labels per sweep).

**First run and recovery.** The contacts and gmail units skip cleanly while `/var/srv/state/<job>/state.sqlite3` is absent — deliberately, because running against an empty database would replay the whole account into B and duplicate what a surviving Mirror Account already holds. The database is created by the mirror's first real run, so bootstrap a fresh install by creating it as the service user and starting the unit once:

```bash
sudo -u contacts-mirror touch /var/srv/state/contacts-mirror/state.sqlite3
sudo systemctl start contacts-mirror.service
sudo -u gmail-mirror touch /var/srv/state/gmail-mirror/state.sqlite3
sudo systemctl start gmail-mirror.service
```

The first pass runs a full sync (correct on a fresh install, where Mirror Account is empty) — check the journal for the pass summary, and the timer takes over from there. `--dry-run` opens the existing database read-only, so it only works once that file exists. After a volume loss, do **not** create an empty database: restore `state.sqlite3` from the nightly VM backup (`vm-backup.d/` stages both databases), then start the unit.

<details>
<summary>One-time setup: generating and encrypting credentials</summary>

1. On your Mac, generate OAuth tokens with `tools/mirror-auth` (`python3 tools/mirror-auth --client client.json --scope <scope> --out <file>.json`) and standalone `rclone` configs for `drive-mirror` and `repo-copy`. Set the Google Cloud OAuth consent screen to **In production** (in **Testing** mode refresh tokens expire after 7 days). Delete local plaintext files after encrypting them onto the VM.
2. On the VM, encrypt every token with `--with-key=host` (A1 shapes have no TPM):
   ```bash
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=a.json - /etc/gmail-mirror/a.json.cred && unset TOKEN
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=b.json - /etc/gmail-mirror/b.json.cred && unset TOKEN
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=a.json - /etc/contacts-mirror/a.json.cred && unset TOKEN
   read -rs TOKEN && printf %s "$TOKEN" | sudo systemd-creds encrypt --with-key=host --name=b.json - /etc/contacts-mirror/b.json.cred && unset TOKEN
   read -rs CONF && printf %s "$CONF" | sudo systemd-creds encrypt --with-key=host --name=rclone.conf - /etc/drive-mirror/rclone.conf.cred && unset CONF
   read -rs CONF && printf %s "$CONF" | sudo systemd-creds encrypt --with-key=host --name=rclone.conf - /etc/repo-copy/rclone.conf.cred && unset CONF
   ```
3. Back up `/var/lib/systemd/credential.secret` as a binary attachment in Vaultwarden along with its SHA-256 hash.

</details>

---

## Monitoring

### Alerts

- **`vm-health.timer` (hourly):** Checks failed systemd units, `/var/srv/state` mount status, disk usage >=80% (`/var`, `/boot`, `/var/srv/state`; not `/`, which is a read-only composefs view), `beszel-agent` (when provisioned), `wg-home` handshake age (>10m after a 5m boot grace), `greenboot-failed` and `sigpolicy-unenforced` markers, `upgrade-expect` mismatches, staged updates unapplied >26h, and booted image age (>45d guards against GitHub's 60-day schedule auto-disable; skipped when `oracle.boot_test=1` is on `/proc/cmdline`). Sends an UP ping to healthchecks.io (`vm-health`) when healthy, or POSTs the active problem list to `vm-health/fail` when anything fails.
- **Per-job heartbeats:** The 5 nightly units (`restic-copy`, `drive-mirror`, `contacts-mirror`, `gmail-mirror`, `vm-backup-stage`) each ping their own healthchecks.io check (`vm-restic-copy`, `vm-drive-mirror`, `vm-contacts-mirror`, `vm-gmail-mirror`, `vm-backup-stage`) on success via `ExecStartPost=+`, so missed or failed jobs alert independently.
- **`homelab-digest` security summary:** `vm-health` writes `/run/vm-health/security.txt` (WireGuard peers, SSH logins, VPN firewall blocks) for restricted SSH user `homelab-status`.
- **Beszel monitoring (`beszel-agent.service`):** Polled by the `homelab-os` Beszel hub over `wg-home` on TCP `45876` (runs as `DynamicUser=yes` with no capabilities, `PrivateDevices=yes`, and the `systemd-journal` group; binary fetched at build time as a 7-day-cooled, checksum-verified release; monitors `/var`, `/var/srv/state`, systemd units, and `journalctl` logs; skipped until `/etc/beszel-agent/beszel-agent.env` carries `KEY="ssh-ed25519 ..."` from the Beszel UI).

<details>
<summary>One-time setup: healthchecks.io ping key</summary>

```bash
read -rs KEY && printf '%s\n' "$KEY" | sudo tee /etc/vm-health/healthchecks-ping-key >/dev/null && sudo chmod 0600 /etc/vm-health/healthchecks-ping-key && unset KEY
sudo /usr/libexec/oracle-os/vm-health
```

Checks auto-create on their first ping (`?create=1`). In healthchecks.io, set `vm-health` to **1 hour period / 30 minutes grace**, and the five `vm-*` nightly job checks to **1 day period / 2 hours grace**.

</details>

### Scheduled Tasks

All timer schedules are in UTC (`KST` = `UTC+9`):

| When (UTC [KST]) | Unit | Notes |
|---|---|---|
| Hourly `:00` | `vm-health.timer` | Host, failed units, bootc/greenboot checks, security summary, `heartbeat/fail` |
| Daily `03:00` `[12:00]` | `restic-copy.timer` | Pulls encrypted restic repo from Backup Account |
| Daily `04:00` `[13:00]` | `drive-mirror.timer` | One-way Drive mirror (`Main Account` -> `Mirror Account`) |
| Daily `05:00` `[14:00]` | `contacts-mirror.timer` | One-way Contacts mirror (`Main Account` -> `Mirror Account`) |
| Daily `06:00` `[15:00]` | `gmail-mirror.timer` | One-way Gmail mirror (`Main Account` -> `Mirror Account`) |
| Daily `16:05` `[01:05]` | `vm-backup-stage.timer` | Stages the allow-listed backup (databases dumped per-owner, manifest-verified); the homelab pulls it over `wg-home` |
| Thu `19:00` `[04:00 Fri]` | `bootc-fetch-apply-updates.timer` | Runs `oracle-upgrade --unattended --retry-failed`; reboots only when `:stable` changed (manual `oracle-upgrade` for urgent CVEs) |

---

## Maintenance

### Upgrades and Rollback

```bash
sudo oracle-upgrade                                        # check :stable arm64 digest, stage, finalise /boot, reboot
bootc status                                               # booted, staged, and rollback deployments
sudo bootc rollback && sudo systemctl reboot               # roll back to previous deployment
sudo bootc switch ghcr.io/shivaism/oracle-os:sha-<commit>  # pin a specific signed build
```

`boot.automount` is masked (`/dev/null`) and `oracle-upgrade` runs `ostree admin finalize-staged` before rebooting so staged upgrades are never dropped at shutdown. Only `greenboot` is installed (not the OSTree-only `greenboot-default-health-checks`), with `greenboot-healthcheck.service.d/oracle.conf` setting `After=network-online.target` and `TimeoutStartSec=420`. `greenboot` requires `sshd.service`, `chronyd.service`, and a network check (a default route, and the OCI metadata endpoint answering). It deliberately does not require WireGuard or the mirror jobs: their configuration lives on the state volume, and `vm-health` alerts on failed units instead.

How the rollback counter works (upstream `greenboot` mechanics, worth knowing when reading `grub2-editenv list`): arming happens only when `ostree-finalize-staged` stops, which sets `boot_counter=$GREENBOOT_MAX_BOOT_ATTEMPTS` (default 3) and `boot_success=0`; every boot that starts while `boot_success=0` decrements the counter, and grub boots the fallback (previous) deployment when it *finds* the counter at `0`/`-1`, which the next boot's `bootc rollback` turns into the permanent rollback. A green boot unsets the counter entirely. Two consequences: the number of failing boots before rollback equals the counter value as the failing sequence began, so stale counter state left between test attempts makes a rollback come one or more boots sooner than `GREENBOOT_MAX_BOOT_ATTEMPTS` suggests (observed during the rehearsal: two failing boots with the default of 3), and a green boot disarms the mechanism until the next finalize.

If a new `:stable` fails greenboot and the VM rolls back, the red hook records the failed image digest in `/var/lib/vm-health/failed-digests` and `vm-health` reports the failure to healthchecks.io (`vm-health/fail`). `oracle-upgrade` then skips that digest until `:stable` moves on. The weekly timer retries it automatically, at most `ORACLE_MAX_RETRIES` times (default 3, counted in `/var/lib/vm-health/retry-attempts`); after that the run fails, which `vm-health` reports as a failed unit, and it stops retrying until you fix the boot or `:stable` moves. A green boot resets the count. To try it again by hand:

```bash
sudo oracle-upgrade --retry-failed
```

`--retry-failed` stages the digest but leaves it on the failed list: the green hook clears it only after the retried image boots green, so a staging attempt that fails partway (registry error, mismatched digest) does not lose the memory that this image failed here once.

### Image Builds

- `.github/workflows/build.yml` runs on free `ubuntu-24.04-arm` runners on push/PR and daily (`17:00 UTC`, no cache), tracks `quay.io/fedora/fedora-bootc:latest`, resolves 7-day-cooled `beszel-agent` and `Tide` releases (unpinned), pulls Fish config and `xterm-ghostty` terminfo from `shivaism/client-setup`, gates publishes with `scripts/smoke-test.sh`, and skips unchanged images via `scripts/image-fingerprint.sh`.
- **Dependabot (`dependabot.yml`, `dependabot-automerge.yml`):** weekly PRs (Mondays 06:00 KST) for pinned GitHub Actions with a 14-day cooldown. All PRs (including major updates) auto-merge once checks pass (requires `sha_pinning_required` in repo settings).
- A publish is two-stage: the unsigned candidate is pushed as `:sha-<short>`, then `scripts/build-qcow2.sh` turns it into a disk and `scripts/boot-test.sh` boots it under QEMU (KVM if the runner has it, otherwise TCG). It passes only if `greenboot` went green (`50-oracle-boot-ok` checks `greenboot-healthcheck.service`'s journal and `scripts/boot-test.sh` requires `greenboot_errors=0`) with zero failed units and `sshd` answered. Emulated boots vary a lot in speed, and a slow one can hit systemd's 90s device timeout and land in emergency mode before `greenboot` runs; that case alone is detected quickly and retried (up to 3 boots), while a greenboot failure, failed units, or a silent `sshd` fail the test immediately. Only then does the separate `sign-and-promote` job (`environment: signing`, restricted to `main`) install a checksum-verified, 7-day-cooled `cosign` binary (`scripts/install-cosign.sh`), sign the digest via `scripts/sign-image.sh` with legacy `.sig` attachments (`COSIGN_PRIVATE_KEY` / `COSIGN_PASSWORD` stored in the `signing` environment; public key at `rootfs/etc/containers/oracle-image-signing.pub`), verify it, and move `:stable` via `scripts/promote-image.sh` (with optional `NTFY_TOPIC` notifications). `cosign-compat.yml` checks signature compatibility and `boot-test.yml` provides a manual boot-test run. The `skip_boot_test` dispatch input (requires `force=true`) bypasses the boot test in an emergency; the console log is uploaded as an artifact on pass or fail.
- A weekly `keepalive.yml` job guards against GitHub's 60-day inactivity rule silently stopping the daily patch builds. GitHub does not document what counts as repository activity or whether re-enabling a workflow resets the timer, so the job does three things on Mondays: it re-enables `build.yml` through the API (unproven), prunes GHCR version tags older than 28 days (keeping `:stable` and the five newest), and, if `main` has had no commit for `idle_days` (default 40, floored at 30), it pushes an empty commit, which is the activity every source agrees on. Commits pushed with `GITHUB_TOKEN` do not start another run. `vm-health` alerts when the booted image is over 45 days old as the backstop. To exercise it by hand, dispatch `keepalive.yml` (the empty-commit path only fires once `main` has been idle at least 30 days, as `idle_days` is floored at 30).
- `.github/workflows/lint.yml` runs `shellcheck`, Python unit tests, WireGuard, `restic-copy`, upgrade, `vm-health`, backup stage/stream, greenboot, sigpolicy, release resolver, and cosign installer tests, `scripts/check-docs.sh`, and `actionlint`.

### Recovery

1. Prefer repairing or replacing the boot volume on the existing instance over terminating and recreating it: Ampere A1 capacity in `ap-chuncheon-1` is scarce, so launching a fresh instance can fail with out-of-capacity errors. If you must replace the instance, launch a fresh A1 instance from the imported `oracle-os` custom image and attach the existing `state` block volume + reserved IP (`oracle-state-dirs.service` ensures pinned `911–913` ownership and SELinux contexts automatically).
2. Re-encrypt the 6 `.cred` files from the source tokens/configs in Vaultwarden using the new VM's host key (`sudo systemd-creds setup` + the `systemd-creds encrypt --with-key=host --name=...` commands above; `credential.secret` is bound to `/etc/machine-id` so a backup from an older instance will be rejected), and restore `/etc/vm-health/healthchecks-ping-key` and `/etc/beszel-agent/beszel-agent.env`.
3. On `homelab-os`, clear the old host key (`sudo ssh-keygen -R <vm-tunnel-address>` and accept the new key via `sudo ssh -o StrictHostKeyChecking=accept-new oracle-status`), and run `sudo oracle-upgrade` if `:stable` moved ahead of the seed image.

---

## Network

### WireGuard

The VM terminates client remote access (`wg-clients`) and forwards allowed flows over `wg-home` to the home router's `vpn` interface:

| Interface | Address | Port | Role |
|---|---|---|---|
| `wg-clients` | `<vm-client-address>/24` | UDP `47123` | Client devices |
| `wg-home` | `<vm-tunnel-address>/30` | UDP `47124` | Site-to-site tunnel to home router |

### State and Peers

WireGuard configs and keys live root-only in `/var/srv/state/wireguard/` (labelled `etc_t` via `file_contexts.local` and symlinked into `/etc/wireguard/`). `vps-wireguard.service` renders `table inet vps` atomically from `network.env` and `routes` on every boot (falling back to the default-route interface if `EGRESS_IFACE` changed across hardware or OS migrations):

```env
CLIENT_ADDRESS=<vm-client-address>/24
CLIENT_SUBNET=<vpn-client-subnet>
CLIENT_PORT=47123
TUNNEL_ADDRESS=<vm-tunnel-address>/30
TUNNEL_PORT=47124
EGRESS_IFACE=<egress-interface>
```

`wg-clients` traffic may leave through the egress interface to the internet only: the OCI metadata service (`169.254.0.0/16`), the VCN's and other private ranges, and CGNAT space are dropped first.

Each line in `/var/srv/state/wireguard/routes` has the form `<destination> <port> <proto> [source]`. After editing `routes` or `network.env`, run `sudo vps-wireguard`.

Public SSH (`22/tcp`) is open by default. With a home IP that changes, an allow-list of it isn't practical: leave it open and rely on key-only auth, or (recommended — CrowdSec has been removed) set `SSH_ALLOW_FROM=none` and reach the VM through the tunnel or the OCI Serial Console. Before setting `SSH_ALLOW_FROM=none` or closing port 22 in OCI, run `sudo passwd shiva` on the VM and verify you can log in through the OCI Serial Console (otherwise console recovery will reject login if WireGuard breaks). Add `SSH_ALLOW_FROM="<address-or-cidr> ..."` to `network.env` to accept it only from those sources, or `SSH_ALLOW_FROM=none` to drop public SSH entirely. SSH over `wg-home` and `wg-clients` is always accepted, because the homelab's `homelab-status` and `homelab-backup` accounts connect over `wg-home`. Their keys carry `from="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7"`, so they are refused from any public address even while public SSH is open: the homelab must reach both accounts at `<vm-tunnel-address>`, never the public name. Both Match blocks (`homelab-status` and `homelab-backup`) use `DisableForwarding yes`. This is the host layer only: also narrow or close port 22 in the OCI security list or network security group (a console change, not made by this repo), and keep a second way in (the tunnel or the tested OCI console password) before using `none`.
