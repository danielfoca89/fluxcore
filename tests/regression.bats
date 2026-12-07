#!/usr/bin/env bats
# ==============================================================================
# FluxCore — Regression Tests
# Guards against bugs that were fixed after the initial release.
# ==============================================================================

setup() {
    FLUXCORE_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
    export FLUXCORE_ROOT
    source "${FLUXCORE_ROOT}/lib/constants.sh"
    source "${FLUXCORE_ROOT}/lib/utils.sh"
    source "${FLUXCORE_ROOT}/lib/secrets.sh"
}

@test "password generator: numeric output has the requested length" {
    run generate_secure_password 32 numeric
    [ "$status" -eq 0 ]
    [ "${#output}" -eq 32 ]
    [[ "$output" =~ ^[0-9]+$ ]]
}

@test "password generator: special output has the requested length" {
    run generate_secure_password 64 alphanumeric_special
    [ "$status" -eq 0 ]
    [ "${#output}" -eq 64 ]
}

@test "secrets: load_secrets does not source the env file" {
    ! grep -q 'source "$env_file"' "${FLUXCORE_ROOT}/lib/secrets.sh"
}

@test "preflight: does not use fatal post-increment counters" {
    ! grep -qE '\(\(issues\+\+\)\)' "${FLUXCORE_ROOT}/lib/preflight.sh"
}

@test "secrets: get_secret tolerates a missing key" {
    grep -q 'grep "\^${var_name}=" "$env_file".*|| true' "${FLUXCORE_ROOT}/lib/secrets.sh"
    grep -q '^    return 0$' "${FLUXCORE_ROOT}/lib/secrets.sh"
}

@test "backup-databases: counters do not abort under set -e" {
    ! grep -qE '\(\((success|failed)\+\+\)\)' "${FLUXCORE_ROOT}/tools/backup-databases.sh"
}

@test "workflows: create audit rules directory before writing" {
    grep -q 'mkdir -p /etc/audit/rules.d' "${FLUXCORE_ROOT}/workflows/vps-initial-setup.sh"
    grep -q 'mkdir -p /etc/audit/rules.d' "${FLUXCORE_ROOT}/workflows/proxmox-host-setup.sh"
}

@test "orchestrator: menu paths are anchored to SCRIPT_DIR" {
    grep -q '"\${SCRIPT_DIR}"/apps/' "${FLUXCORE_ROOT}/orchestrator.sh"
    grep -q '"\${SCRIPT_DIR}"/workflows/' "${FLUXCORE_ROOT}/orchestrator.sh"
    grep -q '"\${SCRIPT_DIR}"/tools/' "${FLUXCORE_ROOT}/orchestrator.sh"
}

@test "config: every app directory has an entry in apps.conf" {
    local missing=0
    for dir in "${FLUXCORE_ROOT}"/apps/*/*/; do
        local name
        name=$(basename "$dir")
        if ! grep -q "^\[${name}\]" "${FLUXCORE_ROOT}/config/apps.conf"; then
            echo "Missing config entry: $name" >&2
            missing=$((missing + 1))
        fi
    done
    [ "$missing" -eq 0 ]
}

@test "config: Open WebUI is registered" {
    grep -q '^\[open-webui\]' "${FLUXCORE_ROOT}/config/apps.conf"
}

@test "ssh: hardened password setting comes before the drop-in include" {
    # sshd_config uses the FIRST obtained value, so the include must be last
    # for the hardened values to win over vendor/cloud-init drop-ins.
    local include_line password_line
    include_line=$(grep -n '^Include /etc/ssh/sshd_config.d' "${FLUXCORE_ROOT}/workflows/vps-initial-setup.sh" | head -1 | cut -d: -f1)
    password_line=$(grep -n '^PasswordAuthentication \$password_auth' "${FLUXCORE_ROOT}/workflows/vps-initial-setup.sh" | head -1 | cut -d: -f1)
    [ -n "$include_line" ]
    [ -n "$password_line" ]
    [ "$password_line" -lt "$include_line" ]
}

@test "sudo: restriction file loads after the ALL rule" {
    grep -q '00-hardening' "${FLUXCORE_ROOT}/lib/utils.sh"
    grep -q '99-restrict-sensitive-cmds' "${FLUXCORE_ROOT}/workflows/vps-initial-setup.sh"
}

@test "backup: credentials are encrypted with GPG or OpenSSL" {
    grep -q 'gpg --yes --symmetric --cipher-algo AES256' "${FLUXCORE_ROOT}/tools/backup-credentials.sh"
    grep -q 'openssl enc -aes-256-cbc -pbkdf2' "${FLUXCORE_ROOT}/tools/backup-credentials.sh"
}
