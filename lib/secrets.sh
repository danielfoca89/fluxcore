#!/usr/bin/env bash

# ==============================================================================
# SECRET MANAGEMENT LIBRARY
# Manages secure storage, generation, and retrieval of application credentials
# ==============================================================================

# Prevent double-sourcing
[[ -n "${_FLUXCORE_SECRETS_LOADED:-}" ]] && return 0
readonly _FLUXCORE_SECRETS_LOADED=1

set -euo pipefail

# Source required libraries
SECRETS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SECRETS_LIB_DIR}/utils.sh" ]]; then
    source "${SECRETS_LIB_DIR}/utils.sh"
fi

readonly SECRETS_DIR="${HOME}/.vps-secrets"
readonly BACKUP_DIR="${SECRETS_DIR}/.backup"
readonly INDEX_FILE="${SECRETS_DIR}/.secrets_index.json"

# Initialize secrets directory structure
init_secrets_dir() {
    if [[ ! -d "$SECRETS_DIR" ]]; then
        mkdir -p "$SECRETS_DIR"
        chmod 700 "$SECRETS_DIR"
        log_info "Created secrets directory: $SECRETS_DIR"
    fi
    
    if [[ ! -d "$BACKUP_DIR" ]]; then
        mkdir -p "$BACKUP_DIR"
        chmod 700 "$BACKUP_DIR"
    fi
    
    if [[ ! -f "$INDEX_FILE" ]]; then
        echo '{}' > "$INDEX_FILE"
        chmod 600 "$INDEX_FILE"
    fi
}

# Read random characters from /dev/urandom until exactly $2 characters are
# produced. Reading a fixed amount and filtering it (the previous approach)
# could return fewer characters than requested — especially for numeric-only
# passwords, which often produced 6-15 chars instead of 32.
# Args: $1 = tr character set, $2 = length
_random_chars() {
    local set=$1
    local length=$2
    local out=""

    while [[ ${#out} -lt $length ]]; do
        out+=$(LC_ALL=C tr -dc "$set" < /dev/urandom 2>/dev/null | head -c "$length" || true)
    done

    printf '%s' "${out:0:$length}"
}

# Generate a cryptographically secure password
# Args: $1 = length (default: 32), $2 = character set (default: alphanumeric + special)
generate_secure_password() {
    local length=${1:-32}
    local charset=${2:-"alphanumeric_special"}
    local set

    case "$charset" in
        alphanumeric)
            set='A-Za-z0-9'
            ;;
        alphanumeric_special)
            # No '-' inside the set: tr would treat it as a range (e.g. )-_).
            # No '$', '`', '\\', quotes or '!' to stay safe in .env files.
            set='A-Za-z0-9!@%^&*()_=+'
            ;;
        numeric)
            set='0-9'
            ;;
        *)
            set='A-Za-z0-9'
            ;;
    esac

    _random_chars "$set" "$length"
}

# Generate a strong password for OS-level accounts (user/root)
# Uses /dev/urandom with a shell-safe charset (no backticks, $, etc.)
# Args: $1 = length (default: 20)
# Returns: password string via stdout
generate_system_password() {
    # Charset: uppercase, lowercase, digits, safe specials.
    # No ':' (chpasswd field separator), '$', '`', '\', quotes or '!'.
    _random_chars 'A-Za-z0-9@%^&*()_=+.,' "${1:-20}"
    echo ""  # ensure newline for command substitution
}

# Generate a secure database name (alphanumeric only)
generate_db_name() {
    local prefix=${1:-"db"}
    echo "${prefix}_$(openssl rand -hex 4)"
}

# Save a secret for an application
# Args: $1 = app_name, $2 = var_name, $3 = value
save_secret() {
    local app_name=$1
    local var_name=$2
    local value=$3
    
    init_secrets_dir
    
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    # Remove existing entry if present, then append — avoids sed injection
    # (values can contain &, |, \ which break sed replacement syntax)
    if [[ -f "$env_file" ]] && grep -q "^${var_name}=" "$env_file"; then
        sed -i "/^${var_name}=/d" "$env_file"
    fi
    printf '%s=%s\n' "$var_name" "$value" >> "$env_file"
    
    chmod 600 "$env_file"
    
    # Update index
    update_secrets_index "$app_name" "$var_name"
    
    log_info "Secret saved: ${app_name}.${var_name}"
}

# Load secrets for an application into the environment.
# Parses KEY=VALUE pairs instead of sourcing the file, so a tampered secrets
# file cannot execute arbitrary shell code.
# Args: $1 = app_name
load_secrets() {
    local app_name=$1
    local env_file="${SECRETS_DIR}/.env_${app_name}"

    if [[ ! -f "$env_file" ]]; then
        log_warn "No secrets found for: $app_name"
        return 1
    fi

    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue

        key="${line%%=*}"
        value="${line#*=}"

        # Normalise whitespace around the key and validate its name.
        key="${key//[[:space:]]/}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue

        # Strip one pair of surrounding quotes, if present.
        if [[ ${#value} -ge 2 ]]; then
            if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
                value="${value:1:${#value}-2}"
            fi
        fi

        export "$key=$value"
    done < "$env_file"

    log_info "Loaded secrets for: $app_name"
    return 0
}

# Check if an application has credentials stored
# Args: $1 = app_name
has_credentials() {
    local app_name=$1
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    [[ -f "$env_file" ]] && [[ -s "$env_file" ]]
}

# Get a specific secret value
# Args: $1 = app_name, $2 = var_name
get_secret() {
    local app_name=$1
    local var_name=$2
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    # A missing key is not an error: callers test for an empty result and then
    # generate a new secret. Returning non-zero here would abort under `set -e`.
    if [[ -f "$env_file" ]]; then
        grep "^${var_name}=" "$env_file" | cut -d'=' -f2- | tr -d "'" || true
    fi
    return 0
}

# Backup all credentials to a timestamped, encrypted archive.
# Delegates to tools/backup-credentials.sh so there is a single implementation
# (GPG/OpenSSL encryption, retention cleanup, restore support).
backup_all_secrets() {
    init_secrets_dir

    local backup_tool="${SECRETS_LIB_DIR}/../tools/backup-credentials.sh"
    if [[ ! -f "$backup_tool" ]]; then
        log_error "Credentials backup tool not found: $backup_tool"
        return 1
    fi

    bash "$backup_tool" backup
}

# Restore credentials from backup
# Args: $1 = backup_file
restore_secrets_from_backup() {
    local backup_file=$1
    
    if [[ ! -f "$backup_file" ]]; then
        log_error "Backup file not found: $backup_file"
        return 1
    fi
    
    if tar -xzf "$backup_file" -C "$SECRETS_DIR"; then
        log_success "Credentials restored from: $backup_file"
        return 0
    else
        log_error "Restore failed"
        return 1
    fi
}

# Display connection information for an application
# Args: $1 = app_name
display_connection_info() {
    local app_name=$1
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    if [[ ! -f "$env_file" ]]; then
        log_error "No credentials found for: $app_name"
        return 1
    fi
    
    echo ""
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    echo "${GREEN}  Connection Information: ${app_name}${NC}"
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    
    # Load and display (masked for security)
    while IFS='=' read -r key value; do
        if [[ -n "$key" ]] && [[ ! "$key" =~ ^# ]]; then
            # Show first 4 and last 4 characters, mask the rest
            local clean_value
            clean_value=$(echo "$value" | tr -d "'\"")
            local value_length=${#clean_value}
            
            local masked
            if [[ "$value_length" -gt 8 ]]; then
                local mask_len=$((value_length - 8))
                masked="${clean_value:0:4}$(printf '%*s' "$mask_len" '' | tr ' ' '*')${clean_value: -4}"
            else
                masked="****"
            fi
            
            echo "  ${BLUE}${key}${NC}: ${masked}"
        fi
    done < "$env_file"
    
    echo ""
    echo "  ${YELLOW}Full credentials:${NC} $env_file"
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    echo ""
}

# Update the secrets index (JSON format)
# Args: $1 = app_name, $2 = var_name
update_secrets_index() {
    local app_name=$1
    local var_name=$2
    
    if ! command -v jq &> /dev/null; then
        # Skip if jq not available
        return 0
    fi
    
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    
    # Update or create entry
    if [[ -f "$INDEX_FILE" ]]; then
        local temp_file
        temp_file=$(mktemp)
        jq --arg app "$app_name" \
           --arg var "$var_name" \
           --arg ts "$timestamp" \
           '.[$app] += {($var): {"updated": $ts}}' \
           "$INDEX_FILE" > "$temp_file" 2>/dev/null || echo '{}' > "$temp_file"
        mv "$temp_file" "$INDEX_FILE"
        chmod 600 "$INDEX_FILE"
    fi
}

# List all applications with stored secrets
list_all_secrets() {
    init_secrets_dir
    
    echo ""
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    echo "${GREEN}  Stored Application Credentials${NC}"
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    echo ""
    
    local count=0
    for env_file in "${SECRETS_DIR}"/.env_*; do
        if [[ -f "$env_file" ]]; then
            local app_name
            app_name=$(basename "$env_file" | sed 's/^\.env_//')
            local var_count
            var_count=$(grep -c "^[^#]" "$env_file" 2>/dev/null || echo "0")
            local modified
            modified=$(stat -c %y "$env_file" 2>/dev/null | cut -d' ' -f1 || echo "unknown")
            
            echo "  ${BLUE}[$((++count))]${NC} ${YELLOW}${app_name}${NC}"
            echo "      Variables: ${var_count}"
            echo "      Modified: ${modified}"
            echo "      Location: ${env_file}"
            echo ""
        fi
    done
    
    if [[ "$count" -eq 0 ]]; then
        echo "  ${YELLOW}No credentials stored yet.${NC}"
        echo ""
    fi
    
    echo "${GREEN}═══════════════════════════════════════════${NC}"
    echo ""
}

# Backup all secrets (alias kept for backward compatibility)
backup_secrets() {
    backup_all_secrets
}

# Regenerate secrets for an application
# Args: $1 = app_name
regenerate_secrets() {
    local app_name=$1
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    if [[ ! -f "$env_file" ]]; then
        log_error "No secrets found for: $app_name"
        return 1
    fi
    
    echo ""
    echo "${YELLOW}WARNING: This will regenerate ALL secrets for ${app_name}${NC}"
    echo "${YELLOW}The application will need to be reconfigured with new credentials.${NC}"
    echo ""
    read -rp "Are you sure? (yes/no): " confirm
    
    if [[ "$confirm" != "yes" ]]; then
        log_info "Operation cancelled"
        return 0
    fi
    
    # Backup current secrets
    local backup_file
    backup_file="${env_file}.backup_$(date +%Y%m%d_%H%M%S)"
    cp "$env_file" "$backup_file"
    chmod 600 "$backup_file"
    log_info "Current secrets backed up to: $backup_file"
    
    # Regenerate each variable
    while IFS='=' read -r key value; do
        if [[ -n "$key" ]] && [[ ! "$key" =~ ^# ]]; then
            local new_value
            new_value=$(generate_secure_password)
            save_secret "$app_name" "$key" "$new_value"
        fi
    done < "$env_file"
    
    log_success "Secrets regenerated for: $app_name"
    echo ""
    echo "${YELLOW}Remember to update the application configuration!${NC}"
    echo ""
}

# Delete secrets for an application
# Args: $1 = app_name
delete_secrets() {
    local app_name=$1
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    if [[ ! -f "$env_file" ]]; then
        log_error "No secrets found for: $app_name"
        return 1
    fi
    
    echo ""
    echo "${RED}WARNING: This will permanently delete secrets for ${app_name}${NC}"
    echo ""
    read -rp "Are you sure? (yes/no): " confirm
    
    if [[ "$confirm" != "yes" ]]; then
        log_info "Operation cancelled"
        return 0
    fi
    
    # Backup before deletion
    local backup_file
    backup_file="${env_file}.deleted_$(date +%Y%m%d_%H%M%S)"
    mv "$env_file" "$backup_file"
    chmod 600 "$backup_file"
    
    log_success "Secrets deleted for: $app_name"
    log_info "Backup available at: $backup_file"
}

# Export secrets to a file (for migration)
# Args: $1 = app_name, $2 = output_file
export_secrets() {
    local app_name=$1
    local output_file=$2
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    if [[ ! -f "$env_file" ]]; then
        log_error "No secrets found for: $app_name"
        return 1
    fi
    
    cp "$env_file" "$output_file"
    chmod 600 "$output_file"
    log_success "Secrets exported to: $output_file"
}

# Import secrets from a file
# Args: $1 = app_name, $2 = input_file
import_secrets() {
    local app_name=$1
    local input_file=$2
    
    if [[ ! -f "$input_file" ]]; then
        log_error "Input file not found: $input_file"
        return 1
    fi
    
    init_secrets_dir
    
    local env_file="${SECRETS_DIR}/.env_${app_name}"
    
    # Backup existing if present
    if [[ -f "$env_file" ]]; then
        cp "$env_file" "${env_file}.backup_$(date +%Y%m%d_%H%M%S)"
    fi
    
    cp "$input_file" "$env_file"
    chmod 600 "$env_file"
    
    log_success "Secrets imported for: $app_name"
}
