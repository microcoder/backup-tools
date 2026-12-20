#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

# shellcheck source=backup_common.sh
source "${SCRIPT_DIR}/backup_common.sh"

# Runtime options
DRY_RUN=0
FORCE_FULL=0
ONLY=""

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: create_backup.sh [OPTIONS]

Run Incus and system backups in monthly subdirectories of BACKUP_DIR.
For direct standalone use, call create_system_backup.sh or
create_incus_backup.sh; this script is a thin wrapper that runs them in turn.

Persistent settings are read from backup.conf next to the scripts (source
tree), from /etc/backup-tools/backup.conf (installed package), or from
BACKUP_CONFIG; environment variables override values from backup.conf.
Inside backup.conf, BACKUP_CONFIG_DIR is the directory of the selected config.

Options:
  -h, --help            Show this help and exit
  -v, --version         Show version and exit
  --dry-run             Show the planned actions without changing files
  --only system|incus   Back up only the selected part
  --full                Force a full system backup and start a new chain
                        (ignores the current .snar; existing archives are kept)

Environment:
  BACKUP_CONFIG         Shared config file override (default search:
                        backup.conf next to the scripts, then
                        /etc/backup-tools/backup.conf)
  BACKUP_DIR            Backup root (from backup.conf)
  INCLUDE_LIST          Path to system include list (from backup.conf)
  EXCLUDE_LIST          Path to system exclude list (from backup.conf)
  BACKUP_GPG_KEYS       Comma-separated GPG recipients (UIDs, key IDs or
                        fingerprints; from backup.conf); archive can be
                        decrypted by any of them
  INCUS_SOCKET          Optional Incus socket override for the incus CLI
                        (incus also honors INCUS_DIR; the socket path, including
                        unix.socket.user, is resolved by incus itself)
  ZSTD_SYSTEM_LEVEL     zstd level for system archive (from backup.conf)
  ZSTD_INCUS_LEVEL      zstd level for Incus archives (from backup.conf)
  ZSTD_THREADS          zstd threads, 0 = auto (from backup.conf)
  BACKUP_MIN_FREE_MB    Minimum free space on target FS (from backup.conf)
  BACKUP_SKIP_MOUNT_CHECK=1  Disable mountpoint check (for tests)
  BACKUP_SKIP_VERIFY=1  Skip decrypt verification of system archive
  BACKUP_PROGRESS=0     Disable the current-file tar progress line
  NO_COLOR=1            Disable colored log prefixes in interactive terminals

Documentation:
  /usr/share/doc/backup-tools/help.md (installed package)
  help.md next to the scripts (source tree)
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -v|--version)
                print_version "$(basename -- "$0")"
                exit 0
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --full)
                FORCE_FULL=1
                shift
                ;;
            --only)
                [[ $# -ge 2 ]] || die "--only requires an argument: system or incus"
                case "$2" in
                    system|incus) ONLY="$2" ;;
                    *) die "Invalid value for --only: $2 (expected system or incus)" ;;
                esac
                shift 2
                ;;
            --only=*)
                case "${1#--only=}" in
                    system|incus) ONLY="${1#--only=}" ;;
                    *) die "Invalid value for --only: ${1#--only=} (expected system or incus)" ;;
                esac
                shift
                ;;
            *)
                die "Unknown argument: $1 (use --help)"
                ;;
        esac
    done
}

system_args() {
    SYSTEM_ARGS=()
    if ((DRY_RUN)); then SYSTEM_ARGS+=(--dry-run); fi
    if ((FORCE_FULL)); then SYSTEM_ARGS+=(--full); fi
}

incus_args() {
    INCUS_ARGS=()
    if ((DRY_RUN)); then INCUS_ARGS+=(--dry-run); fi
}

run_system() {
    system_args
    "${SCRIPT_DIR}/create_system_backup.sh" "${SYSTEM_ARGS[@]}"
}

run_incus() {
    incus_args
    "${SCRIPT_DIR}/create_incus_backup.sh" "${INCUS_ARGS[@]}"
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP
    release_backup_lock
    exit "$rc"
}

trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

main() {
    parse_args "$@"

    if [[ "$ONLY" == "system" ]]; then
        log_info "  Incus:  skipped (--only)"
        system_args
        exec "${SCRIPT_DIR}/create_system_backup.sh" "${SYSTEM_ARGS[@]}"
    fi

    if [[ "$ONLY" == "incus" ]]; then
        log_info "  System: skipped (--only)"
        export BACKUP_REQUIRE_INCUS=1
        incus_args
        exec "${SCRIPT_DIR}/create_incus_backup.sh" "${INCUS_ARGS[@]}"
    fi

    if ((DRY_RUN)); then
        local incus_rc=0 system_rc=0
        if command -v incus >/dev/null 2>&1; then
            run_incus || incus_rc=$?
        else
            log_info "Incus: not installed, backup would be skipped"
        fi
        run_system || system_rc=$?
        if ((system_rc != 0)); then
            return 1
        fi
        if ((incus_rc != 0)); then
            return 1
        fi
        return 0
    fi

    load_backup_config BACKUP_DIR
    require_config_value BACKUP_DIR
    acquire_backup_lock "$BACKUP_DIR"
    export BACKUP_LOCK_INHERITED=1

    local incus_available=0
    if command -v incus >/dev/null 2>&1; then
        incus_available=1
    fi

    local incus_rc=0
    local incus_ran=0
    if ((incus_available)); then
        incus_ran=1
        if ! run_incus; then
            incus_rc=1
            log_error "Incus backup failed; continuing with system backup"
        fi
    else
        log_warn "Incus is not installed; Incus backup skipped"
    fi

    local system_rc=0
    if ! run_system; then
        system_rc=1
    fi

    if ((system_rc != 0)); then
        return 1
    fi
    if ((incus_ran && incus_rc != 0)); then
        return 2
    fi
    return 0
}

main "$@"
