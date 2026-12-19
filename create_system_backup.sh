#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

# shellcheck source=backup_common.sh
source "${SCRIPT_DIR}/backup_common.sh"

# Runtime options
DRY_RUN=0
FORCE_FULL=0

# Runtime state
PASSWORD=""
DATETIME=""
MNOW=""
BACKUP_DIR_SYSTEM=""
TEMP_PATHS=()
PART_FILES=()
SYSTEM_ARCHIVE_PATH=""
SYSTEM_ARCHIVE_BYTES=0
GPG_RECIPIENTS=()

# ---------------------------------------------------------------------------
# Command line and configuration
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
Usage: create_system_backup.sh [OPTIONS]

Create system backups in monthly subdirectories of BACKUP_DIR.
Persistent settings are read from backup.conf next to this script (or from
BACKUP_CONFIG); environment variables override values from backup.conf.

Options:
  -h, --help            Show this help and exit
  --dry-run             Show the planned actions without changing files
  --full                Force a full system backup and start a new chain
                        (ignores the current .snar; existing archives are kept)

Environment:
  BACKUP_CONFIG         Shared config file (default: <script_dir>/backup.conf)
  BACKUP_DIR            Backup root (from backup.conf)
  INCLUDE_LIST          Path to system include list (from backup.conf)
  EXCLUDE_LIST          Path to system exclude list (from backup.conf)
  BACKUP_GPG_KEYS       Comma-separated GPG recipients (UIDs, key IDs or
                        fingerprints; from backup.conf); archive can be
                        decrypted by any of them
  ZSTD_SYSTEM_LEVEL     zstd level for system archive (from backup.conf)
  ZSTD_THREADS          zstd threads, 0 = auto (from backup.conf)
  BACKUP_MIN_FREE_MB    Minimum free space on target FS (from backup.conf)
  BACKUP_SKIP_MOUNT_CHECK=1  Disable mountpoint check (for tests)
  BACKUP_SKIP_VERIFY=1  Skip decrypt verification of system archive
  BACKUP_PROGRESS=0     Disable the current-file tar progress line
  NO_COLOR=1            Disable colored log prefixes in interactive terminals
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            -h|--help)
                usage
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
            *)
                die "Unknown argument: $1 (use --help)"
                ;;
        esac
    done
}

load_config() {
    load_backup_config BACKUP_DIR BACKUP_GPG_KEYS INCLUDE_LIST EXCLUDE_LIST \
        ZSTD_SYSTEM_LEVEL ZSTD_THREADS BACKUP_MIN_FREE_MB
    require_config_value BACKUP_DIR
    require_config_value BACKUP_GPG_KEYS
    require_config_value INCLUDE_LIST
    require_config_value EXCLUDE_LIST
    require_config_uint ZSTD_SYSTEM_LEVEL
    require_config_uint ZSTD_THREADS
    require_config_uint BACKUP_MIN_FREE_MB
}

# ---------------------------------------------------------------------------
# Preflight helpers
# ---------------------------------------------------------------------------
check_dependencies() {
    local cmd
    for cmd in date realpath mktemp mkfifo cp mv rm chmod mkdir sync stat sha256sum df dirname basename id; do
        require_command "$cmd" coreutils
    done
    require_command awk gawk
    require_command flock util-linux
    require_command tar tar
    require_command sudo sudo
    require_command zstd zstd
    require_command gpg gnupg
    require_command bash bash
}

validate_files() {
    [[ -f "${SCRIPT_DIR}/help.md" && -r "${SCRIPT_DIR}/help.md" ]] ||
        die "Help file not found: ${SCRIPT_DIR}/help.md"
    [[ -f "$INCLUDE_LIST" && -r "$INCLUDE_LIST" ]] || die "Include list not found or unreadable: $INCLUDE_LIST"
    [[ -f "$EXCLUDE_LIST" && -r "$EXCLUDE_LIST" ]] || die "Exclude list not found or unreadable: $EXCLUDE_LIST"
}

check_system_chain_state() {
    local snar_file="${BACKUP_DIR_SYSTEM}/backup_system_${MNOW}.snar"
    local mpath="${BACKUP_DIR_SYSTEM}/manifest.txt"

    if ((FORCE_FULL)); then
        return 0
    fi

    if [[ -f "$snar_file" ]]; then
        [[ -r "$snar_file" ]] || die "Snapshot file is not readable: $snar_file"
        if [[ ! -f "$mpath" ]]; then
            die "Manifest is missing for existing incremental chain: $mpath (use --full to start a new chain)"
        fi
        [[ -r "$mpath" ]] || die "Manifest is not readable: $mpath"
    fi
}

# ---------------------------------------------------------------------------
# Cleanup and dry run
# ---------------------------------------------------------------------------
cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP

    abort_progress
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
    unset PASSWORD || true
    release_backup_lock
    exit "$rc"
}

trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

print_dry_run() {
    local snar_file="${BACKUP_DIR_SYSTEM}/backup_system_${MNOW}.snar"
    local archive_type="full"

    if ((!FORCE_FULL)) && [[ -f "$snar_file" ]]; then
        archive_type="inc"
    fi

    log_info "Dry run: no files will be created or changed"
    log_info "Backup root: $BACKUP_DIR"
    log_info "Month directory: ${BACKUP_DIR}/${MNOW}"
    log_info "System: would create ${archive_type} archive ${BACKUP_DIR_SYSTEM}/backup_system_${DATETIME}_${archive_type}.tar.zst.gpg"
    log_info "System: would copy help.md to ${BACKUP_DIR_SYSTEM}"
    return 0
}

# ---------------------------------------------------------------------------
expand_include_list() {
    local input="$1"
    local output="$2"
    local line match
    local -a matches=()

    : > "$output" || return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue

        if [[ "$line" == *'*'* || "$line" == *'?'* || "$line" == *'['* ]]; then
            matches=()
            while IFS= read -r match; do
                [[ -n "$match" ]] && matches+=("$match")
            done < <(compgen -G "$line" || true)

            if ((${#matches[@]} == 0)); then
                log_warn "Include pattern matched nothing, skipping: $line"
                continue
            fi
            for match in "${matches[@]}"; do
                printf '%s\n' "$match" >> "$output" || return 1
            done
        else
            if [[ -e "$line" || -L "$line" ]]; then
                printf '%s\n' "$line" >> "$output" || return 1
            else
                log_warn "Include path not found, skipping: $line"
            fi
        fi
    done < "$input"
}

copy_help_file() {
    local dir="$1"
    local tmp
    tmp="$(mktemp "${dir}/.help.md.XXXXXX")" || return 1
    PART_FILES+=("$tmp")
    if cp -f -- "${SCRIPT_DIR}/help.md" "$tmp" &&
        chmod 644 -- "$tmp" &&
        mv -f -- "$tmp" "${dir}/help.md"; then
        return 0
    fi
    log_error "Failed to copy help.md to $dir"
    return 1
}

manifest_path() {
    printf '%s/manifest.txt\n' "$1"
}

manifest_line() {
    local type="$1"
    local filename="$2"
    local created="$3"
    local size="$4"
    local sha="$5"
    printf '%s\t%s\t%s\t%s\t%s\n' "$type" "$filename" "$created" "$size" "$sha"
}

update_manifest() {
    local dir="$1"
    local type="$2"
    local filename="$3"
    local full_path="$4"
    local created="$5"

    local mpath
    mpath="$(manifest_path "$dir")"
    local header=$'# type\tfilename\tcreated\tsize_bytes\tsha256'

    local size sha tmp
    size="$(stat -c '%s' -- "$full_path")" || return 1
    sha="$(sha256sum -- "$full_path" | awk '{print $1}')" || return 1
    [[ -n "$sha" ]] || return 1

    tmp="$(mktemp "${dir}/.manifest.XXXXXX")" || return 1
    PART_FILES+=("$tmp")

    if [[ "$type" == "full" ]]; then
        {
            printf '%s\n' "$header"
            manifest_line "$type" "$filename" "$created" "$size" "$sha"
        } > "$tmp" || return 1
    else
        if [[ ! -f "$mpath" ]]; then
            log_error "Manifest is missing for existing incremental chain: $mpath (use --full to start a new chain)"
            return 1
        fi
        cp -f -- "$mpath" "$tmp" || return 1
        manifest_line "$type" "$filename" "$created" "$size" "$sha" >> "$tmp" || return 1
    fi

    mv -f -- "$tmp" "$mpath" || return 1
    return 0
}

backup_system() {
    local system_dir="$BACKUP_DIR_SYSTEM"
    local snar_file="${system_dir}/backup_system_${MNOW}.snar"
    local work_dir="" include_expanded archive_type base_name
    local final_archive part_archive tmp_snar
    local -a ps=()

    mkdir -p -- "$system_dir" || {
        log_error "Cannot create system backup directory: $system_dir"
        return 1
    }
    copy_help_file "$system_dir" || return 1

    work_dir="$(mktemp -d "${BACKUP_DIR}/.tmp-system-XXXXXX")" || {
        log_error "Cannot create temporary directory under $BACKUP_DIR"
        return 1
    }
    TEMP_PATHS+=("$work_dir")

    include_expanded="${work_dir}/include.txt"
    if ! expand_include_list "$INCLUDE_LIST" "$include_expanded"; then
        log_error "Failed to prepare expanded include list"
        return 1
    fi
    if [[ ! -s "$include_expanded" ]]; then
        log_error "Include list is empty after filtering: $INCLUDE_LIST"
        return 1
    fi

    if ((FORCE_FULL)) || [[ ! -f "$snar_file" ]]; then
        archive_type="full"
    else
        archive_type="inc"
        if [[ ! -f "${system_dir}/manifest.txt" ]]; then
            log_error "Manifest is missing for existing incremental chain: ${system_dir}/manifest.txt (use --full to start a new chain)"
            return 1
        fi
    fi

    base_name="backup_system_${DATETIME}_${archive_type}.tar.zst.gpg"
    final_archive="${system_dir}/${base_name}"
    if [[ -e "$final_archive" ]]; then
        log_error "Archive already exists: $final_archive"
        return 1
    fi

    part_archive="${system_dir}/.${base_name}.part"
    PART_FILES+=("$part_archive")
    tmp_snar="${work_dir}/snapshot.snar"

    if [[ "$archive_type" == "inc" ]]; then
        cp -- "$snar_file" "$tmp_snar" || {
            log_error "Cannot copy existing snapshot file: $snar_file"
            return 1
        }
    fi

    local progress_fifo="" tar_err_log="${work_dir}/tar.stderr"

    log_info "Creating ${archive_type} system backup: $final_archive"

    : > "$tar_err_log" || {
        log_error "Cannot create tar stderr log: $tar_err_log"
        return 1
    }
    if start_progress "${work_dir}/progress.fifo" "Archiving"; then
        progress_fifo="$PROGRESS_FIFO"
    fi

    local -a recipient_args=()
    local fpr
    for fpr in "${GPG_RECIPIENTS[@]}"; do
        recipient_args+=(--recipient "$fpr")
    done

    # Run tar inside sudo; map tar exit code 1 (warnings) to 10 so it can be
    # distinguished from sudo authentication failure (exit code 1).  The tar
    # stderr log is opened by this shell (not by root) so it stays readable
    # after sudo exits; sudo only inherits the already-open descriptor.
    printf '%s\n' "$PASSWORD" |
        sudo --stdin --prompt='' -- bash -c '
            extra_opts=()
            if [ -n "$6" ]; then
                extra_opts=(--verbose "--index-file=$6")
            fi
            tar --create "${extra_opts[@]}" \
                --ignore-failed-read \
                --exclude-from="$1" \
                --files-from="$2" \
                --listed-incremental="$3" \
                --xattrs --xattrs-include="*" --acls --sparse \
                -f -
            rc=$?
            if [ "$rc" -eq 1 ]; then
                rc=10
            fi
            if [ -e "$3" ]; then
                chown "$4:$5" -- "$3" 2>/dev/null || true
                chmod 600 -- "$3" 2>/dev/null || true
            fi
            exit "$rc"
        ' bash "$EXCLUDE_LIST" "$include_expanded" "$tmp_snar" "$(id -u)" "$(id -g)" "$progress_fifo" \
            2>"$tar_err_log" |
        zstd --threads="$ZSTD_THREADS" "-${ZSTD_SYSTEM_LEVEL}" |
        gpg --batch --yes --trust-model always \
            --encrypt "${recipient_args[@]}" \
            --compress-algo=none \
            --output "$part_archive"
    ps=("${PIPESTATUS[@]}")
    stop_progress
    if [[ -s "$tar_err_log" ]]; then
        if ! cat -- "$tar_err_log" >&2; then
            log_warn "Failed to read tar stderr log: $tar_err_log"
        fi
    fi

    local sudo_rc="${ps[1]:-1}"
    local zstd_rc="${ps[2]:-1}"
    local gpg_rc="${ps[3]:-1}"
    local failed=0

    if ((sudo_rc == 10)); then
        log_warn "tar reported warnings (some files changed or disappeared during backup); continuing"
        sudo_rc=0
    fi
    if ((sudo_rc != 0)); then
        log_error "tar/sudo failed with status $sudo_rc"
        failed=1
    fi
    if ((zstd_rc != 0)); then
        log_error "zstd failed with status $zstd_rc"
        failed=1
    fi
    if ((gpg_rc != 0)); then
        log_error "gpg encryption failed with status $gpg_rc"
        failed=1
    fi

    if ((failed)); then
        rm -f -- "$part_archive" || true
        log_error "System backup failed; archive was not saved and snapshot was not updated"
        return 1
    fi

    if [[ "$BACKUP_SKIP_VERIFY" != "1" ]]; then
        log_info "Verifying encrypted system archive (GnuPG may ask for the key passphrase)..."
        gpg --quiet --decrypt "$part_archive" | zstd --test --quiet
        local -a verify_ps=("${PIPESTATUS[@]}")
        if ((${verify_ps[0]:-1} != 0 || ${verify_ps[1]:-1} != 0)); then
            log_error "Archive verification failed (gpg=${verify_ps[0]:-1}, zstd=${verify_ps[1]:-1}); partial archive removed; snapshot and manifest unchanged"
            rm -f -- "$part_archive" || true
            return 1
        fi
    fi

    if ! mv -f -- "$part_archive" "$final_archive"; then
        log_error "Failed to move archive to final path: $final_archive"
        return 1
    fi
    sync "$final_archive" 2>/dev/null || log_warn "sync failed for $final_archive"

    if ! mv -f -- "$tmp_snar" "$snar_file"; then
        log_error "Failed to update snapshot file: $snar_file"
        return 1
    fi
    sync "$snar_file" 2>/dev/null || true

    if ! update_manifest "$system_dir" "$archive_type" "$base_name" "$final_archive" "$DATETIME"; then
        log_error "Failed to update manifest in $system_dir"
        return 1
    fi

    SYSTEM_ARCHIVE_PATH="$final_archive"
    SYSTEM_ARCHIVE_BYTES="$(stat -c '%s' -- "$final_archive" 2>/dev/null || echo 0)"
    log_info "System backup created: $final_archive"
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
    BACKUP_DIR_SYSTEM="${BACKUP_DIR}/${MNOW}/system"

    validate_files
    check_dependencies
    check_mount_and_space "$BACKUP_DIR"
    check_writable_dir "$BACKUP_DIR_SYSTEM"
    check_system_chain_state

    if ((DRY_RUN)); then
        resolve_gpg_keys 1
        print_dry_run
        return 0
    fi

    mkdir -p -- "$BACKUP_DIR" || die "Cannot create BACKUP_DIR: $BACKUP_DIR"
    acquire_backup_lock "$BACKUP_DIR"
    resolve_gpg_keys 1
    if [[ "$BACKUP_SKIP_VERIFY" != "1" ]] && ! gpg_secret_recipient_available; then
        die "No recipient GPG key has a usable secret key for archive verification (import the private key or set BACKUP_SKIP_VERIFY=1)"
    fi
    get_sudo_password

    local rc=0
    if ! backup_system; then
        rc=1
        log_error "System backup failed"
    fi

    log_info "Backup summary (${SECONDS}s):"
    if ((rc == 0)); then
        log_info "  System: OK (${SYSTEM_ARCHIVE_BYTES} bytes) -> ${SYSTEM_ARCHIVE_PATH}"
    else
        log_error "  System: FAILED"
    fi
    return "$rc"
}

main "$@"
