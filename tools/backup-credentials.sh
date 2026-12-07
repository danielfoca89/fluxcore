#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2155,SC2086,SC2181,SC2010,SC2162

# ==============================================================================
# CREDENTIALS BACKUP SCRIPT
# Backs up all application credentials from ~/.vps-secrets.
# Backups are encrypted by default (GPG or OpenSSL) and stored with mode 600.
# ==============================================================================

set -Eeuo pipefail

SCRIPT_DIR="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
source "${SCRIPT_DIR}/lib/utils.sh"

SECRETS_DIR="${HOME}/.vps-secrets"
BACKUP_DIR="${SECRETS_DIR}/.backup"
RETENTION_DAYS=${RETENTION_DAYS:-30}
# auto | gpg | openssl | none
BACKUP_ENCRYPTION=${BACKUP_ENCRYPTION:-auto}

# Trap for unexpected errors
BACKUP_FAILED=false
cleanup_on_error() {
    if [ "$BACKUP_FAILED" = true ]; then
        log_error "Credentials backup encountered an error."
        audit_log "BACKUP_FAILED" "backup-credentials" "Check backup dir: $BACKUP_DIR"
    fi
}
trap 'BACKUP_FAILED=true; cleanup_on_error' ERR INT TERM

init_backup_dir() {
    if [ ! -d "$BACKUP_DIR" ]; then
        mkdir -p "$BACKUP_DIR"
        chmod 700 "$BACKUP_DIR"
        log_info "Created backup directory: $BACKUP_DIR"
    fi
}

# Resolve the encryption backend. Returns one of: gpg, openssl, none.
detect_encryption() {
    case "$BACKUP_ENCRYPTION" in
        gpg)
            command -v gpg >/dev/null 2>&1 && { echo "gpg"; return 0; }
            ;;
        openssl)
            command -v openssl >/dev/null 2>&1 && { echo "openssl"; return 0; }
            ;;
        none)
            echo "none"
            return 0
            ;;
        auto|*)
            if command -v gpg >/dev/null 2>&1; then
                echo "gpg"
                return 0
            fi
            if command -v openssl >/dev/null 2>&1; then
                echo "openssl"
                return 0
            fi
            ;;
    esac

    echo "none"
}

backup_credentials() {
    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)

    log_info "Starting credentials backup..."

    # Collect credential files safely (no word splitting / no glob surprises).
    local cred_files=()
    while IFS= read -r file; do
        cred_files+=("$file")
    done < <(find "$SECRETS_DIR" -maxdepth 1 -type f -name '.env_*' -printf '%f\n' 2>/dev/null | sort)

    if [[ ${#cred_files[@]} -eq 0 ]]; then
        log_warn "No credentials found to backup"
        return 1
    fi

    local encryption
    encryption=$(detect_encryption)

    case "$encryption" in
        gpg)
            command -v gpg >/dev/null 2>&1 || {
                log_error "GPG requested but not installed"
                return 1
            }
            ;;
        openssl)
            command -v openssl >/dev/null 2>&1 || {
                log_error "OpenSSL requested but not installed"
                return 1
            }
            ;;
        none)
            log_warn "No encryption backend available (gpg/openssl)."
            log_warn "The backup will be a plaintext archive with mode 600."
            ;;
    esac

    local suffix=".tar.gz"
    [[ "$encryption" == "gpg" ]] && suffix=".tar.gz.gpg"
    [[ "$encryption" == "openssl" ]] && suffix=".tar.gz.enc"

    local backup_file="${BACKUP_DIR}/credentials_${timestamp}${suffix}"
    local temp_file
    temp_file=$(mktemp "${BACKUP_DIR}/.credentials_${timestamp}.XXXXXX")
    chmod 600 "$temp_file"

    log_info "Encryption: ${encryption}"
    if [[ "$encryption" != "none" ]]; then
        log_info "You will be prompted for a passphrase. Store it separately!"
    fi

    local rc=0
    case "$encryption" in
        gpg)
            if ! tar -czf - -C "$SECRETS_DIR" "${cred_files[@]}" \
                | gpg --yes --symmetric --cipher-algo AES256 --output "$temp_file"; then
                rc=1
            fi
            ;;
        openssl)
            if ! tar -czf - -C "$SECRETS_DIR" "${cred_files[@]}" \
                | openssl enc -aes-256-cbc -pbkdf2 -salt -out "$temp_file"; then
                rc=1
            fi
            ;;
        none)
            if ! tar -czf "$temp_file" -C "$SECRETS_DIR" "${cred_files[@]}"; then
                rc=1
            fi
            ;;
    esac

    if [[ $rc -ne 0 || ! -s "$temp_file" ]]; then
        rm -f "$temp_file"
        log_error "Backup failed"
        return 1
    fi

    mv "$temp_file" "$backup_file"
    chmod 600 "$backup_file"

    log_success "Credentials backed up to: $backup_file"
    log_info "Backed up ${#cred_files[@]} credential files"
    audit_log "BACKUP_CREDENTIALS" "system" "${#cred_files[@]} files backed up (${encryption})"
    return 0
}

cleanup_old_backups() {
    log_info "Cleaning up backups older than $RETENTION_DAYS days..."

    local before after deleted
    before=$(find "$BACKUP_DIR" -type f -name "credentials_*.tar.gz*" | wc -l)
    find "$BACKUP_DIR" -type f -name "credentials_*.tar.gz*" -mtime +"$RETENTION_DAYS" -delete
    after=$(find "$BACKUP_DIR" -type f -name "credentials_*.tar.gz*" | wc -l)
    deleted=$((before - after))

    if [ "$deleted" -gt 0 ]; then
        log_success "Deleted $deleted old backup(s)"
    else
        log_info "No old backups to delete"
    fi
}

list_backups() {
    log_info "Available credential backups:"
    echo ""

    if [ ! -d "$BACKUP_DIR" ]; then
        echo "  No backups found"
        return
    fi

    local backups
    backups=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "credentials_*.tar.gz*" -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn | cut -d' ' -f2-)

    if [ -z "$backups" ]; then
        echo "  No backups found"
        return
    fi

    printf "  %-40s %-15s %-10s\n" "BACKUP FILE" "DATE" "SIZE"
    printf "  %-40s %-15s %-10s\n" "-----------" "----" "----"

    while IFS= read -r backup; do
        local filename date size
        filename=$(basename "$backup")
        date=$(stat -c %y "$backup" | cut -d' ' -f1)
        size=$(du -h "$backup" | cut -f1)

        printf "  %-40s %-15s %-10s\n" "$filename" "$date" "$size"
    done <<< "$backups"

    echo ""
}

restore_backup() {
    local backup_file=$1

    if [ ! -f "$backup_file" ]; then
        log_error "Backup file not found: $backup_file"
        return 1
    fi

    log_warn "This will overwrite existing credentials!"
    read -p "Continue? (y/N): " confirm

    if [[ ! $confirm =~ ^[Yy]$ ]]; then
        log_info "Restore cancelled"
        return 1
    fi

    log_info "Restoring credentials from: $backup_file"

    local rc=0
    case "$backup_file" in
        *.gpg)
            if ! gpg --decrypt "$backup_file" | tar -xzf - -C "$SECRETS_DIR"; then
                rc=1
            fi
            ;;
        *.enc)
            if ! openssl enc -d -aes-256-cbc -pbkdf2 -in "$backup_file" | tar -xzf - -C "$SECRETS_DIR"; then
                rc=1
            fi
            ;;
        *.tar.gz)
            if ! tar -xzf "$backup_file" -C "$SECRETS_DIR"; then
                rc=1
            fi
            ;;
        *)
            log_error "Unsupported backup format: $backup_file"
            return 1
            ;;
    esac

    if [ "$rc" -eq 0 ]; then
        log_success "Credentials restored successfully"
        return 0
    else
        log_error "Restore failed"
        return 1
    fi
}

usage() {
    cat << EOF
Usage: $(basename "$0") [COMMAND] [OPTIONS]

Commands:
  backup              Create a new (encrypted) credentials backup
  list                List all available backups
  restore <file>      Restore credentials from a backup file
  cleanup             Remove backups older than retention period

Options:
  RETENTION_DAYS=N          Set retention period (default: 30 days)
  BACKUP_ENCRYPTION=MODE    auto|gpg|openssl|none (default: auto)

Examples:
  $(basename "$0") backup
  $(basename "$0") list
  $(basename "$0") restore credentials_20251228_103045.tar.gz.gpg
  RETENTION_DAYS=7 $(basename "$0") cleanup

EOF
}

# Main execution
main() {
    local command=${1:-backup}

    init_backup_dir

    case "$command" in
        backup)
            backup_credentials
            cleanup_old_backups
            ;;
        list)
            list_backups
            ;;
        restore)
            if [ -z "${2:-}" ]; then
                log_error "Please specify backup file to restore"
                usage
                exit 1
            fi
            local target="$2"
            [[ -f "$target" ]] || target="${BACKUP_DIR}/${2}"
            restore_backup "$target"
            ;;
        cleanup)
            cleanup_old_backups
            ;;
        -h|--help|help)
            usage
            ;;
        *)
            log_error "Unknown command: $command"
            usage
            exit 1
            ;;
    esac
}

main "$@"
