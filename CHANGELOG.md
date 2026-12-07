# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- **preflight**: `((issues++))` aborted the installer under `set -e`; counters now use `((++issues))`.
- **sudo**: removed the duplicate `run_sudo` definition from `os-detect.sh` that shadowed the full implementation from `utils.sh` (`SUDO_PASS` and the Docker-group shortcut were dead code).
- **sudo**: the hardening drop-in now requires a password (30 min cache) and is loaded as `00-hardening`, so `99-restrict-sensitive-cmds` actually takes precedence.
- **SSH**: hardened values are written before `Include /etc/ssh/sshd_config.d/*.conf`; because sshd uses the first obtained value, vendor/cloud-init drop-ins can no longer re-enable password authentication.
- **SSH**: password authentication is kept enabled when no usable SSH key is installed, preventing lockout.
- **secrets**: the numeric password generator now returns exactly the requested length (it could return 6–15 chars for a 32-char request).
- **secrets**: `load_secrets` parses `KEY=VALUE` instead of sourcing the file (no arbitrary code execution).
- **kernel**: `ip_forward` and `rp_filter` are now conditional on Docker/Proxmox presence.
- **docker**: fixed masked exit codes (`local x=$(...)`) and removed the duplicate image pull.
- **orchestrator**: menu paths are anchored to `SCRIPT_DIR`, so it works from any working directory.
- **orchestrator**: config values containing `=` are parsed correctly.
- **open-webui**: added the missing `config/apps.conf` entry.
- **first-run detection**: the setup marker is now actually written (`/var/lib/fluxcore/.vps-setup-done`), so the "VPS not hardened" warning no longer appears forever.
- **secrets**: `get_secret` no longer returns non-zero for a missing key, which aborted installers under `set -e` on first run.
- **installers**: replaced the undefined `update_pkg_cache` helper in the native PostgreSQL and Grafana installers.
- **grafana-native**: dropped the unavailable `software-properties-common` dependency and refresh the package cache before installing the Grafana repository.
- **cron**: "no existing job" from `grep` is no longer fatal when rewriting log-maintenance, certbot and security-audit crontabs.
- **config backups**: a missing optional config is no longer fatal for `backup_file`.
- **nginx helpers**: create `sites-available`/`sites-enabled` before writing proxy configs.
- **docker-engine**: create `/etc/docker` before writing `daemon.json`.
- **fail2ban / security workflows**: create `/etc/fail2ban` and `/etc/audit/rules.d` before writing configs.
- **postgres-native**: `run_sudo -u USER` now works when already running as root.
- **backup-databases**: fixed `((success++))`/`((failed++))` aborting the script under `set -e`.
- **health-check**: tolerate a host with no listening ports.
- **setup-dashboard**: do not reassign the read-only `SECRETS_DIR` from `lib/secrets.sh`.
- **workflows**: a repository that cannot be moved (read-only or bind mount) no longer aborts the VPS setup.

### Changed

- **backup-credentials**: backups are encrypted by default with GPG (OpenSSL fallback), with restore support for `.gpg`, `.enc` and legacy `.tar.gz`.
- **preflight**: full package upgrades are now opt-in via `FLUXCORE_PREFLIGHT_UPGRADE=1`.
- **nodejs**: switched from Node.js 25 (Current) to Node.js 24 LTS.
- **repo**: removed the committed `.claude/worktrees` copy and the broken `.agent/skills` gitlink.

### Added

- `tests/regression.bats` covering the fixes above and config/directory consistency.
- `tests/sandbox/` — bubblewrap-based isolation harness with mocked system commands, per-target answer files, mocked/real APT modes and PASS/FAIL logs for every installer, check, tool and workflow.

## [1.0.0] — 2026-03-22

### 🚀 Initial Release — FluxCore VPS Orchestrator

Production-ready, modular VPS management system for Debian/Ubuntu environments.

#### 🏗 Core Architecture

- **Interactive Orchestrator** (`orchestrator.sh`) — terminal UI with dynamic app detection, dependency resolution, and automatic status indicators
- **Modular library system** (`lib/`) — 7 shared libraries with double-sourcing guards:
  - `init.sh` — auto-loader, sources all libs in dependency order
  - `constants.sh` — readonly constants (colors, paths, version)
  - `utils.sh` — logging, sudo wrapper, service management, nginx helpers
  - `os-detect.sh` — OS/distro detection with readonly globals
  - `preflight.sh` — system checks (disk, RAM, internet, ports)
  - `secrets.sh` — cryptographically random credential generation
  - `docker.sh` — Docker helpers and network management
- **Config-driven menu** — `apps.conf`, `tools.conf`, `workflows.conf` drive the orchestrator menu without hardcoded lists

#### 🛡 Security & Hardening

- **VPS Initial Setup** (`workflows/vps-initial-setup.sh`) — 12-step hardening:
  - SSH: key-only auth, custom port, strict sshd_config
  - Firewall: UFW (Debian/Ubuntu) or firewalld (RHEL)
  - Fail2Ban: SQLite persistent bans, 24h SSH lock, 7-day recidivists jail
  - Kernel hardening: ASLR, SYN flood protection, IP spoofing prevention, BPF hardening
  - Audit logging: identity, SSH, sudo, cron, kernel module changes
  - Unattended security updates
  - Sudo: NOPASSWD for admin group + full I/O command logging
- **Proxmox Host Hardening** (`workflows/proxmox-host-setup.sh`) — 8-step Debian 13 hardening with intelligent cluster detection (skips steps safely if Proxmox cluster already present)
- **Admin user flexibility** — polkit rules for passwordless `reboot`/`poweroff`/`systemctl`, docker/adm/systemd-journal group membership
- **Restricted operations** — admin user cannot change passwords or create new accounts

#### 📦 Applications (29 installers across 7 categories)

- **AI**: Ollama, Open WebUI, Llama.cpp
- **Automation**: n8n (PostgreSQL + Redis backed), XyOps
- **Databases**: PostgreSQL (Docker + Native + pgvector), Redis (Docker + Native), MongoDB, MariaDB
- **Infrastructure**: Docker Engine, Nginx, Portainer, Arcane, Certbot
- **Monitoring**: Grafana (Docker + Native), Prometheus (Docker + Native), Netdata, Uptime Kuma
- **Security**: HashiCorp Vault, WireGuard, Fail2Ban, Security Audit
- **System**: Node.js v25 (NodeSource), Log Maintenance

#### 🔧 Management Tools

- `health-check.sh` — CPU/RAM, active containers, SSL expiry
- `backup-databases.sh` — Postgres/Mongo/MariaDB dumps to `/opt/backups`
- `backup-credentials.sh` — encrypted `~/.vps-secrets` archive
- `update.sh` — pull new Docker images and recreate containers
- `setup-dashboard.sh` — terminal status dashboard
- `generate-self-signed-cert.sh` — TLS certificates for local development

#### 🧪 Quality & CI

- `shellcheckrc`, `.editorconfig`, `.shfmt.toml` — consistent code style project-wide
- `tests/` — bats-core test suite: constants, init loader, syntax validation for all scripts
- `.github/workflows/lint.yml` — CI: ShellCheck + shfmt + bats-core on every push
- `.github/workflows/release-please.yml` — automated semantic versioning via Conventional Commits
