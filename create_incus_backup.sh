#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

# shellcheck source=backup_common.sh
source "${SCRIPT_DIR}/backup_common.sh"

# Runtime options
DRY_RUN=0

# Runtime state
DATETIME=""
MNOW=""
BACKUP_DIR_INCUS=""
TEMP_PATHS=()
PART_FILES=()
INCUS_FILES_CREATED=0
INCUS_BYTES_CREATED=0

# ---------------------------------------------------------------------------
# Command line and configuration
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: create_incus_backup.sh [OPTIONS]

Create Incus backups (instances, profiles, networks and databases) in monthly
subdirectories of BACKUP_DIR.  Incus backups do not require sudo or GPG.

Persistent settings are read from backup.conf next to the scripts (source
tree), from /etc/backup-tools/backup.conf (installed package), or from
BACKUP_CONFIG; environment variables override values from backup.conf.
Inside backup.conf, BACKUP_CONFIG_DIR is the directory of the selected config.

Options:
  -h, --help            Show this help and exit
  -v, --version         Show version and exit
  --dry-run             Show the planned actions without changing files

Environment:
  BACKUP_CONFIG         Shared config file override (default search:
                        backup.conf next to the scripts, then
                        /etc/backup-tools/backup.conf)
  BACKUP_DIR            Backup root (from backup.conf)
  INCUS_SOCKET          Optional Incus socket override for the incus CLI
                        (incus also honors INCUS_DIR; the socket path, including
                        unix.socket.user, is resolved by incus itself)
  ZSTD_INCUS_LEVEL      zstd level for Incus archives (from backup.conf)
  ZSTD_THREADS          zstd threads, 0 = auto (from backup.conf)
  BACKUP_MIN_FREE_MB    Minimum free space on target FS (from backup.conf)
  BACKUP_SKIP_MOUNT_CHECK=1  Disable mountpoint check (for tests)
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
            *)
                die "Unknown argument: $1 (use --help)"
                ;;
        esac
    done
}

load_config() {
    load_backup_config BACKUP_DIR ZSTD_INCUS_LEVEL ZSTD_THREADS BACKUP_MIN_FREE_MB
    require_config_value BACKUP_DIR
    require_config_uint ZSTD_INCUS_LEVEL
    require_config_uint ZSTD_THREADS
    require_config_uint BACKUP_MIN_FREE_MB
}

# ---------------------------------------------------------------------------
# Preflight helpers
# ---------------------------------------------------------------------------
check_dependencies() {
    local cmd
    for cmd in date realpath mktemp cp mv rm chmod mkdir sync stat df dirname basename; do
        require_command "$cmd" coreutils
    done
    require_command awk gawk
    require_command flock util-linux
    require_command tar tar

    if command -v incus >/dev/null 2>&1; then
        require_command zstd zstd
        require_command jq jq
    fi
}

# ---------------------------------------------------------------------------
# Cleanup and dry run
# ---------------------------------------------------------------------------
cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP

    local p
    if ((${#PART_FILES[@]})); then
        for p in "${PART_FILES[@]}"; do
            [[ -e "$p" ]] && rm -f -- "$p" 2>/dev/null || true
        done
    fi
    if ((${#TEMP_PATHS[@]})); then
        for p in "${TEMP_PATHS[@]}"; do
            [[ -e "$p" ]] && rm -rf -- "$p" 2>/dev/null || true
        done
    fi
    release_backup_lock
    exit "$rc"
}

trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

print_dry_run() {
    log_info "Dry run: no files will be created or changed"
    log_info "Backup root: $BACKUP_DIR"
    log_info "Month directory: ${BACKUP_DIR}/${MNOW}"
    if command -v incus >/dev/null 2>&1; then
        log_info "Incus: would create separate archives in ${BACKUP_DIR_INCUS}"
    else
        log_info "Incus: not installed, backup would be skipped"
    fi
    return 0
}

# ---------------------------------------------------------------------------
create_incus_archive_from_dir() {
    local work_dir="$1"
    local subdir="$2"
    local final_archive="$3"
    local part_file

    if [[ -e "$final_archive" ]]; then
        log_error "Archive already exists: $final_archive"
        return 1
    fi

    part_file="${BACKUP_DIR_INCUS}/.$(basename -- "$final_archive").part"
    PART_FILES+=("$part_file")

    if ! tar -C "$work_dir" --xattrs --acls -cf - "$subdir" |
        zstd --threads="$ZSTD_THREADS" "-${ZSTD_INCUS_LEVEL}" > "$part_file"; then
        log_error "Failed to create archive: $final_archive"
        rm -f -- "$part_file" || true
        return 1
    fi

    if ! zstd --test --quiet "$part_file"; then
        log_error "Archive verification failed: $final_archive"
        rm -f -- "$part_file" || true
        return 1
    fi

    if ! mv -f -- "$part_file" "$final_archive"; then
        log_error "Failed to move archive to final path: $final_archive"
        return 1
    fi
    sync "$final_archive" 2>/dev/null || log_warn "sync failed for $final_archive"

    local size
    size="$(stat -c '%s' -- "$final_archive" 2>/dev/null || echo 0)"
    INCUS_FILES_CREATED=$((INCUS_FILES_CREATED + 1))
    INCUS_BYTES_CREATED=$((INCUS_BYTES_CREATED + size))
    log_info "Created Incus archive: $final_archive"
    return 0
}

backup_incus() {
    if ! command -v incus >/dev/null 2>&1; then
        log_info "Incus is not installed; skipping Incus backup"
        return 0
    fi

    local incus_dir="$BACKUP_DIR_INCUS"
    local containers_dir="${incus_dir}/containers"
    local work_dir=""
    local failures=0
    local cname pname nname tmp_file final_file part_file size

    if ! mkdir -p -- "$containers_dir"; then
        log_error "Cannot create Incus backup directory: $containers_dir"
        return 1
    fi

    work_dir="$(mktemp -d "${incus_dir}/.tmp-incus-XXXXXX")" || {
        log_error "Cannot create temporary directory under $incus_dir"
        return 1
    }
    TEMP_PATHS+=("$work_dir")
    mkdir -p -- "${work_dir}/containers" "${work_dir}/profiles" "${work_dir}/networks" "${work_dir}/database" || {
        log_error "Cannot create Incus temporary directories"
        rm -rf -- "$work_dir" || true
        return 1
    }

    # --- Instances ---------------------------------------------------------
    local containers_list="${work_dir}/containers.list"
    if ! incus list --format=csv --columns=n > "$containers_list"; then
        log_error "Failed to get Incus instance list"
        failures=$((failures + 1))
    else
        while IFS= read -r cname; do
            [[ -z "$cname" ]] && continue
            if [[ "$cname" == */* ]]; then
                log_error "Skipping instance with invalid name: $cname"
                failures=$((failures + 1))
                continue
            fi
            tmp_file="${work_dir}/containers/${cname}_${DATETIME}.tar.gz"
            final_file="${containers_dir}/${cname}_${DATETIME}.tar.gz"
            log_info "Exporting Incus instance: $cname"
            if ! incus export "$cname" "$tmp_file" --instance-only; then
                log_error "Failed to export Incus instance: $cname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            if [[ ! -s "$tmp_file" ]]; then
                log_error "Incus export produced empty file for: $cname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            if [[ -e "$final_file" ]]; then
                log_error "Instance backup already exists: $final_file"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            if ! mv -f -- "$tmp_file" "$final_file"; then
                log_error "Failed to move instance export: $final_file"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            sync "$final_file" 2>/dev/null || log_warn "sync failed for $final_file"
            size="$(stat -c '%s' -- "$final_file" 2>/dev/null || echo 0)"
            INCUS_FILES_CREATED=$((INCUS_FILES_CREATED + 1))
            INCUS_BYTES_CREATED=$((INCUS_BYTES_CREATED + size))
            log_info "Exported Incus instance: $final_file"
        done < "$containers_list"
    fi

    # --- Profiles ----------------------------------------------------------
    local profiles_list="${work_dir}/profiles.list"
    if ! incus query /1.0/profiles |
        jq -r '.[] | split("/") | last' > "$profiles_list"; then
        log_error "Failed to get Incus profiles list"
        failures=$((failures + 1))
    else
        while IFS= read -r pname; do
            [[ -z "$pname" ]] && continue
            tmp_file="${work_dir}/profiles/${pname}.json"
            if ! incus query "/1.0/profiles/${pname}" > "$tmp_file"; then
                log_error "Failed to fetch Incus profile: $pname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            if [[ ! -s "$tmp_file" ]]; then
                log_error "Empty Incus profile response: $pname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
            fi
        done < "$profiles_list"

        final_file="${incus_dir}/profiles_${DATETIME}.tar.zst"
        create_incus_archive_from_dir "$work_dir" "profiles" "$final_file" || failures=$((failures + 1))
    fi

    # --- Networks ----------------------------------------------------------
    local networks_list="${work_dir}/networks.list"
    if ! incus query /1.0/networks |
        jq -r '.[] | split("/") | last' > "$networks_list"; then
        log_error "Failed to get Incus networks list"
        failures=$((failures + 1))
    else
        while IFS= read -r nname; do
            [[ -z "$nname" ]] && continue
            tmp_file="${work_dir}/networks/${nname}.json"
            if ! incus query "/1.0/networks/${nname}" > "$tmp_file"; then
                log_error "Failed to fetch Incus network: $nname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
                continue
            fi
            if [[ ! -s "$tmp_file" ]]; then
                log_error "Empty Incus network response: $nname"
                rm -f -- "$tmp_file" || true
                failures=$((failures + 1))
            fi
        done < "$networks_list"

        final_file="${incus_dir}/networks_${DATETIME}.tar.zst"
        create_incus_archive_from_dir "$work_dir" "networks" "$final_file" || failures=$((failures + 1))
    fi

    # --- Incus databases ---------------------------------------------------
    local db_global="${work_dir}/database/global.sql"
    local db_local="${work_dir}/database/local.sql"
    local db_ok=0

    if incus admin sql global .dump > "$db_global"; then
        if [[ -s "$db_global" ]]; then
            db_ok=1
        else
            log_error "Incus global database dump is empty"
            failures=$((failures + 1))
            rm -f -- "$db_global" || true
        fi
    else
        log_error "Failed to dump Incus global database"
        failures=$((failures + 1))
        rm -f -- "$db_global" || true
    fi

    if incus admin sql local .dump > "$db_local"; then
        if [[ -s "$db_local" ]]; then
            db_ok=1
        else
            log_error "Incus local database dump is empty"
            failures=$((failures + 1))
            rm -f -- "$db_local" || true
        fi
    else
        log_error "Failed to dump Incus local database"
        failures=$((failures + 1))
        rm -f -- "$db_local" || true
    fi

    if ((db_ok)); then
        final_file="${incus_dir}/database_${DATETIME}.tar.zst"
        create_incus_archive_from_dir "$work_dir" "database" "$final_file" || failures=$((failures + 1))
    else
        log_error "No Incus database dumps available"
    fi

    rm -rf -- "$work_dir" 2>/dev/null || true

    if ((failures > 0)); then
        log_error "Incus backup completed with $failures error(s)"
        return 1
    fi
    log_info "Incus backup completed successfully"
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    SECONDS=0
    parse_args "$@"
    load_config

    DATETIME="$(date '+%Y.%m.%d-%H%M%S')"
    MNOW="${DATETIME:0:7}"
    BACKUP_DIR_INCUS="${BACKUP_DIR}/${MNOW}/incus"

    check_dependencies
    check_mount_and_space "$BACKUP_DIR"
    check_writable_dir "$BACKUP_DIR_INCUS"

    if ((DRY_RUN)); then
        print_dry_run
        return 0
    fi

    mkdir -p -- "$BACKUP_DIR" || die "Cannot create BACKUP_DIR: $BACKUP_DIR"
    acquire_backup_lock "$BACKUP_DIR"

    local incus_available=0
    if command -v incus >/dev/null 2>&1; then
        incus_available=1
    fi

    local rc=0
    if ((incus_available)); then
        if ! backup_incus; then
            rc=1
            log_error "Incus backup failed"
        fi
    elif [[ "${BACKUP_REQUIRE_INCUS:-0}" == "1" ]]; then
        die "incus is not installed, but --only incus was requested"
    else
        log_warn "Incus is not installed; Incus backup skipped"
    fi

    log_info "Backup summary (${SECONDS}s):"
    if ((!incus_available)); then
        log_info "  Incus:  skipped (not installed)"
    elif ((rc == 0)); then
        log_info "  Incus:  OK (${INCUS_FILES_CREATED} file(s), ${INCUS_BYTES_CREATED} bytes) -> ${BACKUP_DIR_INCUS}"
    else
        log_error "  Incus:  FAILED (${INCUS_FILES_CREATED} file(s) created in ${BACKUP_DIR_INCUS})"
    fi
    return "$rc"
}

main "$@"
