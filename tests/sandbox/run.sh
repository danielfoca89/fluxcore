#!/usr/bin/env bash
# ==============================================================================
# FluxCore sandbox runner
# ------------------------------------------------------------------------------
# Runs every application installer/checker, tool and workflow inside a
# bubblewrap sandbox:
#   * the host filesystem is an overlay with throw-away writes
#   * the repository is mounted read-only
#   * /run and /tmp are fresh tmpfs mounts
#   * external commands (docker, systemctl, apt, curl, ...) are mocked
#
# Nothing on the host is modified. Mock state and logs live under
# /tmp/opencode/fluxcore-sandbox by default (override with SANDBOX_WORKDIR).
#
# Usage:
#   tests/sandbox/run.sh                 # run everything
#   tests/sandbox/run.sh --list          # list targets
#   tests/sandbox/run.sh --only ollama   # substring filter
#   tests/sandbox/run.sh --real-apt      # let apt/dpkg run for real (slow)
# ==============================================================================

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORKDIR="${SANDBOX_WORKDIR:-/tmp/opencode/fluxcore-sandbox}"
# Real package installs need more space than the tmpfs overlay provides, so
# real-apt mode stores overlay writes on disk and removes them after each run.
DISK_OVERLAY_ROOT="${SANDBOX_OVERLAY_ROOT:-/var/tmp/fluxcore-sandbox-overlay}"
MOCK_SRC="${REPO_ROOT}/tests/sandbox/mock-bin"
BIN_DIR="${WORKDIR}/bin"
STATE_DIR="${WORKDIR}/state"
HOME_DIR="${WORKDIR}/home"
LOG_DIR="${WORKDIR}/logs"
RESULTS="${WORKDIR}/results.tsv"

ONLY=""
REAL_APT=0
LIST_ONLY=0
TIMEOUT="${SANDBOX_TIMEOUT:-240}"

while (($#)); do
    case "$1" in
        --only) ONLY="${2:-}"; shift 2 ;;
        --only=*) ONLY="${1#*=}"; shift ;;
        --real-apt) REAL_APT=1; shift ;;
        --list) LIST_ONLY=1; shift ;;
        --timeout) TIMEOUT="${2:-240}"; shift 2 ;;
        -h|--help)
            sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

if ! command -v bwrap >/dev/null 2>&1; then
    echo "ERROR: bwrap (bubblewrap) is required." >&2
    exit 1
fi
if ! sudo -n true 2>/dev/null; then
    echo "ERROR: passwordless sudo is required to build the overlay sandbox." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Targets
# ------------------------------------------------------------------------------
TARGETS=()
ANSWER_KEYS=()
TARGET_ARGS=()

add_target() {
    TARGETS+=("$1")
    ANSWER_KEYS+=("${2:-default}")
    TARGET_ARGS+=("${3:-}")
}

add_target "apps/ai/llama-cpp/install.sh"
add_target "apps/ai/ollama/install.sh"
add_target "apps/ai/open-webui/install.sh"
add_target "apps/automation/n8n/install.sh" "n8n"
add_target "apps/automation/xyops/install.sh" "domain"
add_target "apps/databases/mariadb/install.sh"
add_target "apps/databases/mongodb/install.sh"
add_target "apps/databases/postgres/install.sh"
add_target "apps/databases/postgres-native/install.sh"
add_target "apps/databases/redis/check.sh"
add_target "apps/databases/redis-docker/install.sh"
add_target "apps/databases/redis/install.sh"
add_target "apps/infrastructure/arcane/install.sh"
add_target "apps/infrastructure/certbot/check.sh"
add_target "apps/infrastructure/certbot/install.sh" "certbot"
add_target "apps/infrastructure/docker-engine/check.sh"
add_target "apps/infrastructure/docker-engine/install.sh" "docker-engine"
add_target "apps/infrastructure/nginx/check.sh"
add_target "apps/infrastructure/nginx/install.sh"
add_target "apps/infrastructure/portainer/install.sh"
add_target "apps/monitoring/grafana/install.sh"
add_target "apps/monitoring/grafana-native/install.sh"
add_target "apps/monitoring/netdata/install.sh"
add_target "apps/monitoring/prometheus/install.sh"
add_target "apps/monitoring/prometheus-native/install.sh"
add_target "apps/monitoring/uptime-kuma/install.sh"
add_target "apps/security/fail2ban/install.sh"
add_target "apps/security/security-audit/install.sh"
add_target "apps/security/vault/check.sh"
add_target "apps/security/vault/install.sh"
add_target "apps/security/wireguard/install.sh" "wireguard"
add_target "apps/system/log-maintenance/install.sh"
add_target "apps/system/nodejs/install.sh"

add_target "tools/backup-credentials.sh" "backup-credentials" "backup"
add_target "tools/backup-databases.sh" "backup-databases" "all"
add_target "tools/generate-self-signed-cert.sh" "self-signed" "sandbox.example.com"
add_target "tools/health-check.sh" "health-check"
add_target "tools/setup-dashboard.sh" "setup-dashboard"
add_target "tools/update.sh" "update"

add_target "workflows/vps-initial-setup.sh" "vps-workflow"
add_target "workflows/proxmox-host-setup.sh" "proxmox-workflow"

# ------------------------------------------------------------------------------
# Answers for scripts that read from stdin (FORCE_YES does not cover these)
# ------------------------------------------------------------------------------
answer_file() {
    local key=$1 path="${WORKDIR}/answers/${1}.txt"
    mkdir -p "${WORKDIR}/answers"
    case "$key" in
        default)          printf 'example.com\nadmin@example.com\n1\n1\n1\ny\ny\ny\ny\ny\n' > "$path" ;;
        domain)           printf 'app.example.com\n' > "$path" ;;
        n8n)              printf 'n8n.example.com\nadmin@example.com\n1\n' > "$path" ;;
        certbot)          printf '1\n' > "$path" ;;
        wireguard)        printf 'vpn.example.com\n51820\n3\n' > "$path" ;;
        docker-engine)    printf 'y\n' > "$path" ;;
        self-signed)      printf 'example.com\n' > "$path" ;;
        backup-credentials) printf 'y\n' > "$path" ;;
        backup-databases) printf 'y\n' > "$path" ;;
        vps-workflow)     printf 'fluxadmin\n2222\nyes\n\ny\nFORCE\nYES\n' > "$path" ;;
        proxmox-workflow) printf 'proxmox\nfluxadmin\n2222\nyes\n\ny\nFORCE\nYES\n' > "$path" ;;
        *)                printf 'example.com\nadmin@example.com\n1\ny\n' > "$path" ;;
    esac
    printf '%s\n' "$path"
}

# ------------------------------------------------------------------------------
# Mock command symlinks
# ------------------------------------------------------------------------------
build_mock_bin() {
    mkdir -p "$BIN_DIR"
    # Use relative symlinks to a local copy: some scripts re-exec commands as
    # an unprivileged user (e.g. `runuser -u postgres psql`), which cannot
    # traverse a 0700 home directory to reach the repository.
    cp "${MOCK_SRC}/dispatch" "${BIN_DIR}/dispatch"
    chmod 755 "$BIN_DIR" "${BIN_DIR}/dispatch"
    local cmds=(
        sudo su service systemctl loginctl hostnamectl timedatectl
        apt-get apt dnf yum pacman zypper dpkg dpkg-query
        add-apt-repository apt-key apt-mark
        docker docker-compose
        curl wget gpg openssl nginx certbot ufw firewall-cmd fail2ban-client
        redis-cli redis-server psql pg_isready mysql mysqladmin mongosh mongo
        prometheus promtool
        node npm ollama wg wg-quick
        auditctl ausearch aureport
        ss netstat lsof iptables ip6tables sysctl modprobe
        mount umount swapon swapoff ip hostname journalctl crontab
        update-grub grub-install locale-gen update-alternatives
        debconf-set-selections dpkg-reconfigure ldconfig
        systemd-resolve resolvectl update-ca-certificates update-initramfs ping vault qrencode
        htpasswd
    )
    local c
    for c in "${cmds[@]}"; do
        ln -sfn dispatch "${BIN_DIR}/${c}"
    done
}

# ------------------------------------------------------------------------------
# Single sandbox run
# ------------------------------------------------------------------------------
run_target() {
    local idx=$1
    local target="${TARGETS[$idx]}" key="${ANSWER_KEYS[$idx]}" args="${TARGET_ARGS[$idx]}"
    local name log answers start_ms end_ms rc duration
    name=$(printf '%s' "$target" | tr '/' '_' | sed 's/\.sh$//')
    log="${LOG_DIR}/${name}.log"
    answers=$(answer_file "$key")

    sudo -n rm -rf "$STATE_DIR" "$HOME_DIR"
    mkdir -p "$STATE_DIR" "$HOME_DIR" "$LOG_DIR"
    chmod 700 "$HOME_DIR"
    # Commands re-executed as an unprivileged user (e.g. runuser -u postgres)
    # must still be able to append to the mock call log.
    chmod 777 "$STATE_DIR"
    : > "$STATE_DIR/calls.log"
    chmod 666 "$STATE_DIR/calls.log"

    local inner
    inner=$(cat <<'INNER'
marker=/tmp/.fluxcore-sandbox-marker
rm -f "$marker"; touch "$marker"
# Never let real package postinst scripts start services in the sandbox.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d 2>/dev/null || true
chmod +x /usr/sbin/policy-rc.d 2>/dev/null || true
chmod 1777 /tmp /run 2>/dev/null || true
# Check scripts are read-only and must return 0 when the app is installed and
# running. Seed the mock service state so their positive path is exercised.
case "$FLUXCORE_TARGET" in
    */check.sh)
        case "$FLUXCORE_TARGET" in
            *redis*)        echo 'redis-server|true|true' >> "$SANDBOX_STATE/services" ;;
            *nginx*)        echo 'nginx|true|true' >> "$SANDBOX_STATE/services" ;;
            *docker-engine*) echo 'docker|true|true' >> "$SANDBOX_STATE/services" ;;
        esac
        ;;
esac
# Directories normally created by the dependency packages (nginx, docker,
# fail2ban). Creating them keeps the app script focused on its own logic.
mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/conf.d \
         /etc/docker /etc/fail2ban
# n8n depends on running Redis and PostgreSQL credentials.
case "$FLUXCORE_TARGET" in
    *n8n/install.sh)
        mkdir -p /sandbox-home/.vps-secrets
        printf 'REDIS_PASSWORD=sandbox-redis-password\n' > /sandbox-home/.vps-secrets/.env_redis-docker
        printf 'POSTGRES_USER=postgres\nDB_PASSWORD=sandbox-postgres-password\n' > /sandbox-home/.vps-secrets/.env_postgres
        printf 'redis|true|redis:7-alpine\n' >> "$SANDBOX_STATE/containers"
        printf 'postgres|true|postgres:17\n' >> "$SANDBOX_STATE/containers"
        printf 'vps_network|172.18.0.0/16|net-vps_network\n' >> "$SANDBOX_STATE/networks"
        printf 'n8n_network|172.19.0.0/16|net-n8n_network\n' >> "$SANDBOX_STATE/networks"
        ;;
    # Backup tools need something to back up.
    *tools/backup-credentials.sh)
        mkdir -p /sandbox-home/.vps-secrets
        printf 'DUMMY_SECRET=sandbox-value\n' > /sandbox-home/.vps-secrets/.env_sandbox
        chmod 600 /sandbox-home/.vps-secrets/.env_sandbox
        ;;
    *tools/backup-databases.sh)
        mkdir -p /sandbox-home/.vps-secrets
        printf 'POSTGRES_USER=postgres\nDB_PASSWORD=sandbox\n' > /sandbox-home/.vps-secrets/.env_postgres
        printf 'DB_USER=root\nDB_PASSWORD=sandbox\n' > /sandbox-home/.vps-secrets/.env_mariadb
        printf 'MONGO_INITDB_ROOT_USERNAME=root\nMONGO_INITDB_ROOT_PASSWORD=sandbox\n' > /sandbox-home/.vps-secrets/.env_mongodb
        printf 'postgres|true|postgres:17\n' >> "$SANDBOX_STATE/containers"
        printf 'mariadb|true|mariadb:11\n' >> "$SANDBOX_STATE/containers"
        printf 'mongodb|true|mongo:7\n' >> "$SANDBOX_STATE/containers"
        ;;
    # Mocked package installs do not create the package's service user or its
    # default config file. Recreate the minimum expected by the installer.
    *apps/databases/redis/install.sh)
        id redis >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin redis 2>/dev/null || true
        mkdir -p /etc/redis
        cat > /etc/redis/redis.conf <<'EOF'
bind 127.0.0.1 -::1
protected-mode yes
port 6379
daemonize yes
supervised no
logfile ""
dir /var/lib/redis
appendonly no
# requirepass foobared
# maxmemory-policy noeviction
EOF
        ;;
    *apps/monitoring/prometheus-native/install.sh)
        id prometheus >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin prometheus 2>/dev/null || true
        ;;
esac
# Real-apt mode: only use the official Debian repositories. The host's extra
# third-party repositories are hidden by the overlay, not modified.
if [[ "${SANDBOX_REAL_APT:-0}" == "1" ]]; then
    rm -f /etc/apt/sources.list.d/* 2>/dev/null || true
    cat > /etc/apt/sources.list <<'EOF'
deb http://deb.debian.org/debian trixie main
deb http://deb.debian.org/debian trixie-updates main
deb http://security.debian.org/debian-security trixie-security main
EOF
fi
cd "$FLUXCORE_ROOT" || exit 90
if [[ -n "${FLUXCORE_ARGS:-}" ]]; then
    read -r -a _target_args <<< "$FLUXCORE_ARGS"
    bash "$FLUXCORE_TARGET" "${_target_args[@]}"
else
    bash "$FLUXCORE_TARGET"
fi
rc=$?
echo ""
echo "=== SANDBOX EXIT: $rc ==="
echo "=== CHANGED FILES ==="
timeout 15 find /etc /opt /var/lib /var/spool /usr/local /root /sandbox-home \
    -maxdepth 5 -newer "$marker" -type f 2>/dev/null | sort > "$SANDBOX_STATE/changed.txt"
echo "changed: $(wc -l < "$SANDBOX_STATE/changed.txt" 2>/dev/null || echo 0)"
head -60 "$SANDBOX_STATE/changed.txt" 2>/dev/null || true
echo "=== SANDBOX FILES ==="
timeout 15 find /opt /sandbox-home /etc/nginx /etc/letsencrypt /var/lib/fluxcore \
    -maxdepth 4 -type f 2>/dev/null | sort > "$SANDBOX_STATE/artifacts.txt"
echo "artifacts: $(wc -l < "$SANDBOX_STATE/artifacts.txt" 2>/dev/null || echo 0)"
head -40 "$SANDBOX_STATE/artifacts.txt" 2>/dev/null || true
if [[ -f "$SANDBOX_STATE/calls.log" ]]; then
    echo "=== MOCK CALLS: $(wc -l < "$SANDBOX_STATE/calls.log") ==="
else
    echo "=== MOCK CALLS: 0 ==="
fi
exit "$rc"
INNER
)

    local -a overlay_args
    if ((REAL_APT)); then
        sudo -n rm -rf "$DISK_OVERLAY_ROOT"
        sudo -n mkdir -p "$DISK_OVERLAY_ROOT/upper" "$DISK_OVERLAY_ROOT/work"
        overlay_args=(--overlay-src / --overlay "$DISK_OVERLAY_ROOT/upper" "$DISK_OVERLAY_ROOT/work" /)
    else
        overlay_args=(--overlay-src / --tmp-overlay /)
    fi

    start_ms=$(date +%s%3N)
    timeout "$TIMEOUT" sudo -n bwrap \
        "${overlay_args[@]}" \
        --ro-bind "$REPO_ROOT" "$REPO_ROOT" \
        --ro-bind "$BIN_DIR" /sandbox-bin \
        --bind "$STATE_DIR" /sandbox-state \
        --bind "$HOME_DIR" /sandbox-home \
        --tmpfs /opt --tmpfs /run --tmpfs /tmp \
        --proc /proc --dev /dev \
        --unshare-pid --unshare-ipc --unshare-uts \
        --hostname fluxcore-sandbox \
        --setenv PATH "/sandbox-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        --setenv HOME /sandbox-home \
        --setenv USER root \
        --setenv SANDBOX_STATE /sandbox-state \
        --setenv FLUXCORE_ARGS "$args" \
        --setenv SANDBOX_REAL_APT "$REAL_APT" \
        --setenv FLUXCORE_ROOT "$REPO_ROOT" \
        --setenv FLUXCORE_TARGET "$target" \
        --setenv FORCE_YES 1 \
        --setenv CI true \
        --setenv TERM dumb \
        --setenv DEBIAN_FRONTEND noninteractive \
        --chdir "$REPO_ROOT" \
        -- /bin/bash -c "$inner" \
        < "$answers" > "$log" 2>&1
    rc=$?
    end_ms=$(date +%s%3N)
    duration=$((end_ms - start_ms))
    ((REAL_APT)) && sudo -n rm -rf "$DISK_OVERLAY_ROOT"

    local status="FAIL"
    [[ $rc -eq 0 ]] && status="PASS"
    [[ $rc -eq 124 ]] && status="TIMEOUT"

    printf '%s\t%s\t%s\t%s\t%s\n' "$status" "$rc" "${duration}ms" "$target" "$log" >> "$RESULTS"
    printf '%-8s %-55s %6sms\n' "$status" "$target" "$duration"
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    if ((LIST_ONLY)); then
        local i
        for i in "${!TARGETS[@]}"; do printf '%s\n' "${TARGETS[$i]}"; done
        return 0
    fi

    mkdir -p "$WORKDIR" "$LOG_DIR"
    build_mock_bin
    : > "$RESULTS"
    printf 'status\trc\tduration\ttarget\tlog\n' >> "$RESULTS"

    echo "Sandbox workdir: $WORKDIR"
    echo "APT mode:        $( ((REAL_APT)) && echo real || echo mocked )"
    echo ""

    local i ran=0
    for i in "${!TARGETS[@]}"; do
        if [[ -n "$ONLY" && "${TARGETS[$i]}" != *"$ONLY"* ]]; then
            continue
        fi
        run_target "$i"
        ran=$((ran + 1))
    done

    if ((ran == 0)); then
        echo "No target matched: $ONLY" >&2
        return 2
    fi

    echo ""
    echo "=== SUMMARY ==="
    awk -F'\t' 'NR>1 {count[$1]++} END {for (s in count) printf "%-8s %d\n", s, count[s]}' "$RESULTS" | sort
    echo "Logs: $LOG_DIR"
    echo "Details: $RESULTS"

    awk -F'\t' 'NR>1 && $1 != "PASS" {print}' "$RESULTS" | while IFS=$'\t' read -r st rc dur tgt log; do
        echo ""
        echo "--- $st: $tgt (rc=$rc) ---"
        tail -30 "$log"
    done

    awk -F'\t' 'NR>1 && $1 != "PASS" {found=1} END {exit(found ? 1 : 0)}' "$RESULTS"
}

main "$@"
