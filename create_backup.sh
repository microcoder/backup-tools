#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

# ---------------------------------------------------------------------------
# Configuration (persistent settings live in backup.conf)
# ---------------------------------------------------------------------------
BACKUP_CONFIG="${BACKUP_CONFIG:-${SCRIPT_DIR}/backup.conf}"
BACKUP_SKIP_MOUNT_CHECK="${BACKUP_SKIP_MOUNT_CHECK:-0}"
BACKUP_SKIP_VERIFY="${BACKUP_SKIP_VERIFY:-0}"

# Runtime options
DRY_RUN=0
FORCE_FULL=0
ONLY=""
RUN_SYSTEM=1
RUN_INCUS=1

# Runtime state
PASSWORD=""
DATETIME=""
MNOW=""
BACKUP_DIR_SYSTEM=""
BACKUP_DIR_INCUS=""
TEMP_PATHS=()
PART_FILES=()
SYSTEM_ARCHIVE_PATH=""
SYSTEM_ARCHIVE_BYTES=0
INCUS_FILES_CREATED=0
INCUS_BYTES_CREATED=0
LOCK_FILE=""
LOCK_HELD=0
PROGRESS_PID=""
PROGRESS_FIFO=""
GPG_RECIPIENTS=()

# ---------------------------------------------------------------------------
# Logging, progress and cleanup
# ---------------------------------------------------------------------------
timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log_info() {
    local ts
    ts="$(timestamp)"
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        printf '\033[2m[%s]\033[0m \033[1;32m[INFO]\033[0m %s\n' "$ts" "$*"
    else
        printf '[%s] [INFO] %s\n' "$ts" "$*"
    fi
}

log_warn() {
    local ts
    ts="$(timestamp)"
    if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
        printf '\033[2m[%s]\033[0m \033[1;33m[WARN]\033[0m %s\n' "$ts" "$*" >&2
    else
        printf '[%s] [WARN] %s\n' "$ts" "$*" >&2
    fi
}

log_error() {
    local ts
    ts="$(timestamp)"
    if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
        printf '\033[2m[%s]\033[0m \033[1;31m[ERROR]\033[0m %s\n' "$ts" "$*" >&2
    else
        printf '[%s] [ERROR] %s\n' "$ts" "$*" >&2
    fi
}

progress_enabled() {
    [[ "${BACKUP_PROGRESS:-1}" != "0" && -t 2 ]]
}

terminal_columns() {
    local cols="${COLUMNS:-}" size=""
    if [[ -t 2 ]] && command -v stty >/dev/null 2>&1; then
        size="$(stty size < /dev/tty 2>/dev/null || true)"
        if [[ "$size" =~ ^[0-9]+[[:space:]]+([0-9]+)$ ]]; then
            cols="${BASH_REMATCH[1]}"
        fi
    fi
    if [[ ! "$cols" =~ ^[0-9]+$ ]] || ((cols < 30)); then
        cols=80
    fi
    printf '%s\n' "$cols"
}

clear_progress_line() {
    if [[ -n "${PROGRESS_PID:-}" && -t 2 ]]; then
        printf '\r\033[2K' >&2 2>/dev/null || true
    fi
}

# Start a background reader that turns tar verbose filenames into a single
# updating line on stderr.  The FIFO is kept open on fd 8 by this shell so the
# reader always receives EOF when stop_progress closes that descriptor, even
# if the archive command never opened the FIFO itself.
start_progress() {
    local fifo="$1" label="${2:-Working}"
    local width use_color
    PROGRESS_PID=""
    PROGRESS_FIFO=""

    progress_enabled || return 1
    mkfifo -- "$fifo" 2>/dev/null || return 1
    width="$(terminal_columns)"
    use_color=0
    [[ -z "${NO_COLOR:-}" ]] && use_color=1

    (
        local file prefix="${label}: " max prev_len=0 line_len
        max=$((width - ${#prefix} - 1))
        ((max < 16)) && max=16
        while IFS= read -r file; do
            file="${file#./}"
            if ((${#file} > max)); then
                file="...${file: -$((max - 3))}"
            fi
            line_len=$((${#prefix} + ${#file}))
            if ((prev_len > 0)); then
                printf '\r%*s\r' "$prev_len" '' >&2
            fi
            if ((use_color)); then
                printf '\r\033[36m%s:\033[0m %s' "$label" "$file" >&2
            else
                printf '\r%s %s' "$label:" "$file" >&2
            fi
            if ((prev_len > line_len)); then
                printf '%*s' $((prev_len - line_len)) '' >&2
            fi
            prev_len=$line_len
        done < "$fifo"
        if ((prev_len > 0)); then
            printf '\r%*s\r' "$prev_len" '' >&2
        fi
    ) &
    PROGRESS_PID=$!

    if ! exec 8>"$fifo"; then
        kill "$PROGRESS_PID" 2>/dev/null || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
        rm -f -- "$fifo" 2>/dev/null || true
        return 1
    fi
    PROGRESS_FIFO="$fifo"
    return 0
}

stop_progress() {
    if [[ -n "${PROGRESS_PID:-}" ]]; then
        exec 8>&- || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
    fi
    if [[ -n "${PROGRESS_FIFO:-}" ]]; then
        rm -f -- "$PROGRESS_FIFO" 2>/dev/null || true
        PROGRESS_FIFO=""
    fi
}

abort_progress() {
    if [[ -n "${PROGRESS_PID:-}" ]]; then
        clear_progress_line
        kill "$PROGRESS_PID" 2>/dev/null || true
        exec 8>&- || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
    fi
    if [[ -n "${PROGRESS_FIFO:-}" ]]; then
        rm -f -- "$PROGRESS_FIFO" 2>/dev/null || true
        PROGRESS_FIFO=""
    fi
}

die() {
    log_error "$*"
    exit 1
}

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
    # Remove the lock file only if this process acquired the lock.  The file
    # is unlinked while the lock is still held, so a rejected concurrent
    # instance can never delete another process's lock file.
    if ((LOCK_HELD)) && [[ -n "$LOCK_FILE" ]]; then
        rm -f -- "$LOCK_FILE" 2>/dev/null || true
    fi
    exit "$rc"
}

handle_signal() {
    local name="$1"
    local rc="$2"
    clear_progress_line
    log_warn "Interrupted by SIG${name}; cleaning up..."
    exit "$rc"
}

trap cleanup EXIT
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

usage() {
    cat <<'EOF'
Usage: create_backup.sh [OPTIONS]

Create Incus and system backups in monthly subdirectories of BACKUP_DIR.

Persistent settings are read from backup.conf next to this script (or from
BACKUP_CONFIG); environment variables override values from backup.conf.

Options:
  -h, --help            Show this help and exit
  --dry-run             Show the planned actions without changing files
  --only system|incus   Back up only the selected part
  --full                Force a full system backup and start a new chain
                        (ignores the current .snar; old archives are kept)

Environment:
  BACKUP_CONFIG         Shared config file (default: <script_dir>/backup.conf)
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

    if [[ "$ONLY" == "system" ]]; then
        RUN_INCUS=0
    elif [[ "$ONLY" == "incus" ]]; then
        RUN_SYSTEM=0
    fi
}

require_config_value() {
    local name="$1"
    [[ -n "${!name:-}" ]] ||
        die "Required setting '$name' is missing (set it in ${BACKUP_CONFIG} or environment)"
}

require_config_uint() {
    local name="$1"
    [[ "${!name:-}" =~ ^[0-9]+$ ]] ||
        die "Setting '$name' must be a non-negative integer (got '${!name:-}')"
}

load_config() {
    local var
    local -a keys=(
        BACKUP_DIR BACKUP_GPG_KEYS INCLUDE_LIST EXCLUDE_LIST
        ZSTD_SYSTEM_LEVEL ZSTD_INCUS_LEVEL ZSTD_THREADS BACKUP_MIN_FREE_MB
    )
    local -A from_env=()

    for var in "${keys[@]}"; do
        if [[ -v "$var" ]]; then
            from_env["$var"]="${!var}"
        fi
    done

    if [[ ! -f "$BACKUP_CONFIG" || ! -r "$BACKUP_CONFIG" ]]; then
        die "Config file not found or unreadable: $BACKUP_CONFIG (set BACKUP_CONFIG or create backup.conf next to the scripts)"
    fi
    # shellcheck source=/dev/null
    source "$BACKUP_CONFIG"

    # Environment variables always override values from backup.conf.
    for var in "${keys[@]}"; do
        if [[ -n "${from_env[$var]+x}" ]]; then
            printf -v "$var" '%s' "${from_env[$var]}"
        fi
    done

    require_config_value BACKUP_DIR
    require_config_uint BACKUP_MIN_FREE_MB
    require_config_uint ZSTD_THREADS
    if ((RUN_SYSTEM)); then
        require_config_value BACKUP_GPG_KEYS
        require_config_value INCLUDE_LIST
        require_config_value EXCLUDE_LIST
        require_config_uint ZSTD_SYSTEM_LEVEL
    fi
    if ((RUN_INCUS)); then
        require_config_uint ZSTD_INCUS_LEVEL
    fi
}

# ---------------------------------------------------------------------------
# Preflight helpers
# ---------------------------------------------------------------------------
require_command() {
    local cmd="$1"
    local pkg="${2:-$1}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
    fi
}

check_dependencies() {
    local cmd
    for cmd in date realpath mktemp mkfifo cp mv rm chmod mkdir sync stat sha256sum df dirname basename id; do
        require_command "$cmd" coreutils
    done
    require_command awk gawk
    require_command flock util-linux
    require_command tar tar

    if ((RUN_SYSTEM)); then
        require_command sudo sudo
        require_command zstd zstd
        require_command gpg gnupg
        require_command bash bash
    fi

    if ((RUN_INCUS)) && command -v incus >/dev/null 2>&1; then
        require_command zstd zstd
        require_command jq jq
    fi
}

validate_files() {
    [[ -f "${SCRIPT_DIR}/help.md" && -r "${SCRIPT_DIR}/help.md" ]] ||
        die "Help file not found: ${SCRIPT_DIR}/help.md"
    if ((RUN_SYSTEM)); then
        [[ -f "$INCLUDE_LIST" && -r "$INCLUDE_LIST" ]] || die "Include list not found or unreadable: $INCLUDE_LIST"
        [[ -f "$EXCLUDE_LIST" && -r "$EXCLUDE_LIST" ]] || die "Exclude list not found or unreadable: $EXCLUDE_LIST"
    fi
}

existing_ancestor() {
    local p="$1"
    while [[ ! -e "$p" ]]; do
        p="$(dirname "$p")"
    done
    printf '%s\n' "$p"
}

check_writable_dirs() {
    if ((RUN_SYSTEM)) && [[ -e "$BACKUP_DIR_SYSTEM" && ! -w "$BACKUP_DIR_SYSTEM" ]]; then
        die "No write permission for backup directory: $BACKUP_DIR_SYSTEM"
    fi
    if ((RUN_INCUS)) && [[ -e "$BACKUP_DIR_INCUS" && ! -w "$BACKUP_DIR_INCUS" ]]; then
        die "No write permission for backup directory: $BACKUP_DIR_INCUS"
    fi
}

check_system_chain_state() {
    local snar_file="${BACKUP_DIR_SYSTEM}/backup_system_${MNOW}.snar"
    local mpath="${BACKUP_DIR_SYSTEM}/manifest.txt"

    if ((!RUN_SYSTEM)) || ((FORCE_FULL)); then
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

check_mount_and_space() {
    local existing
    existing="$(existing_ancestor "$BACKUP_DIR")"

    [[ -d "$existing" ]] || die "Cannot find directory for BACKUP_DIR: $BACKUP_DIR"
    [[ -w "$existing" ]] || die "No write permission for BACKUP_DIR parent: $existing"

    if [[ "$BACKUP_SKIP_MOUNT_CHECK" != "1" ]]; then
        require_command findmnt util-linux
        local mount_target
        mount_target="$(findmnt -n -o TARGET -T "$existing" 2>/dev/null || true)"
        if [[ -z "$mount_target" || "$mount_target" == "/" ]]; then
            die "BACKUP_DIR '$BACKUP_DIR' is on the root filesystem (is the backup disk mounted?)"
        fi
    fi

    local avail_kb min_kb
    avail_kb="$(df -Pk -- "$existing" | awk 'NR==2 {print $4}')"
    [[ "$avail_kb" =~ ^[0-9]+$ ]] || die "Cannot determine free space for: $existing"
    if [[ "$BACKUP_MIN_FREE_MB" =~ ^[0-9]+$ ]] && ((BACKUP_MIN_FREE_MB > 0)); then
        min_kb=$((BACKUP_MIN_FREE_MB * 1024))
        if ((avail_kb < min_kb)); then
            die "Not enough free space on $existing: ${avail_kb} KiB available, ${min_kb} KiB required"
        fi
    fi
}

# ---------------------------------------------------------------------------
# GPG key handling
# ---------------------------------------------------------------------------
gpg_encryption_fpr() {
    local ref="$1" mode="${2:-public}"
    local list_opt="--list-keys" primary_type="pub" sub_type="sub"
    if [[ "$mode" == "secret" ]]; then
        list_opt="--list-secret-keys"
        primary_type="sec"
        sub_type="ssb"
    fi
    gpg --batch --with-colons "$list_opt" "$ref" 2>/dev/null |
        awk -F: -v primary="$primary_type" -v subrec="$sub_type" '
            $1==primary || $1==subrec { enc = ($12 ~ /[eE]/); next }
            $1=="fpr" && enc { print $10; exit }
        ' || true
}

gpg_configured_key_refs() {
    local raw="${BACKUP_GPG_KEYS:-}"
    local part
    local -a parts=()
    raw="${raw//$'\r'/}"
    raw="${raw//$'\n'/,}"
    IFS=',' read -r -a parts <<< "$raw" || true
    for part in "${parts[@]}"; do
        part="${part#"${part%%[![:space:]]*}"}"
        part="${part%"${part##*[![:space:]]}"}"
        [[ -n "$part" ]] && printf '%s\n' "$part"
    done
    return 0
}

gpg_secret_recipient_available() {
    local fpr
    ((${#GPG_RECIPIENTS[@]})) || return 1
    for fpr in "${GPG_RECIPIENTS[@]}"; do
        if [[ -n "$(gpg_encryption_fpr "$fpr" secret)" ]]; then
            return 0
        fi
    done
    return 1
}

resolve_gpg_keys() {
    local -a refs=()
    local using_default=0 ref fpr existing dup=0
    local answer=""
    mapfile -t refs < <(gpg_configured_key_refs)
    ((${#refs[@]})) || die "No GPG recipient keys configured (check BACKUP_GPG_KEYS in backup.conf)"
    [[ "${BACKUP_GPG_KEYS:-}" == "Backup Key <backup@localhost>" ]] && using_default=1

    GPG_RECIPIENTS=()

    for ref in "${refs[@]}"; do
        fpr="$(gpg_encryption_fpr "$ref" public)"
        if [[ -z "$fpr" ]]; then
            if ((DRY_RUN)); then
                if ((using_default)); then
                    log_warn "GPG key not found or not encryption-capable: $ref (a real run would offer to create it)"
                else
                    log_warn "GPG key not found or has no encryption capability: $ref (dry run: no key will be created)"
                fi
                continue
            fi
            log_warn "GPG key not found or has no encryption capability: $ref"
            if ((using_default)); then
                if [[ ! -t 0 ]]; then
                    die "GPG key '$ref' is missing; run the script interactively to create it"
                fi
                printf "Create GPG key '%s' now? [y/N]: " "$ref"
                IFS= read -r answer || answer=""
                if [[ ! "$answer" =~ ^[Yy]$ ]]; then
                    die "GPG key '$ref' is required for the system backup"
                fi
                log_info "Generating GPG key: $ref (GnuPG may ask for a passphrase)"
                gpg --quick-generate-key "$ref" rsa4096 encr 0 || die "Failed to create GPG key: $ref"
                fpr="$(gpg_encryption_fpr "$ref" public)"
                if [[ -z "$fpr" ]]; then
                    die "GPG key was not created or is not usable: $ref"
                fi
            else
                die "GPG key '$ref' is required for the system backup"
            fi
        fi

        dup=0
        if ((${#GPG_RECIPIENTS[@]})); then
            for existing in "${GPG_RECIPIENTS[@]}"; do
                if [[ "$existing" == "$fpr" ]]; then
                    dup=1
                    break
                fi
            done
        fi
        if ((dup)); then
            log_warn "Duplicate GPG recipient skipped: $ref ($fpr)"
            continue
        fi
        GPG_RECIPIENTS+=("$fpr")
        log_info "Using GPG key: ${ref} (${fpr})"
    done

    if ((${#GPG_RECIPIENTS[@]} == 0)); then
        ((DRY_RUN)) && return 0
        die "No usable GPG recipient keys configured"
    fi

    if ((!DRY_RUN)) && [[ "$BACKUP_SKIP_VERIFY" != "1" ]] && ! gpg_secret_recipient_available; then
        die "No recipient GPG key has a usable secret key for archive verification (import the private key or set BACKUP_SKIP_VERIFY=1)"
    fi
}

# ---------------------------------------------------------------------------
# Password handling
# ---------------------------------------------------------------------------
get_sudo_password() {
    PASSWORD=""
    if ! IFS= read -rsp "Password for sudo: " -t 30 PASSWORD; then
        echo ""
        die "Password input failed (timeout, EOF or Ctrl+D)"
    fi
    echo ""
    [[ -n "$PASSWORD" ]] || die "Empty password is not allowed"

    # Drop any cached sudo credentials, validate the entered password and
    # establish a fresh timestamp for later sudo calls.  The prompt is
    # suppressed because the password is passed through stdin.
    sudo -k >/dev/null 2>&1 || true
    if ! printf '%s\n' "$PASSWORD" |
        sudo --stdin --prompt='' --validate >/dev/null 2>&1; then
        PASSWORD=""
        die "Wrong sudo password"
    fi
}

# ---------------------------------------------------------------------------
# System backup helpers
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
# Incus backup helpers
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
    copy_help_file "$incus_dir" || return 1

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
# Dry run
# ---------------------------------------------------------------------------
print_dry_run() {
    local snar_file="${BACKUP_DIR_SYSTEM}/backup_system_${MNOW}.snar"
    local archive_type="full"

    if [[ "$RUN_SYSTEM" == "1" ]] && ((!FORCE_FULL)) && [[ -f "$snar_file" ]]; then
        archive_type="inc"
    fi

    log_info "Dry run: no files will be created or changed"
    log_info "Backup root: $BACKUP_DIR"
    log_info "Month directory: ${BACKUP_DIR}/${MNOW}"
    if ((RUN_INCUS)); then
        if command -v incus >/dev/null 2>&1; then
            log_info "Incus: would create separate archives in ${BACKUP_DIR_INCUS}"
        else
            log_info "Incus: not installed, backup would be skipped"
        fi
    else
        log_info "Incus: skipped (--only)"
    fi
    if ((RUN_SYSTEM)); then
        log_info "System: would create ${archive_type} archive ${BACKUP_DIR_SYSTEM}/backup_system_${DATETIME}_${archive_type}.tar.zst.gpg"
        log_info "System: would copy help.md to ${BACKUP_DIR_SYSTEM}"
    else
        log_info "System: skipped (--only)"
    fi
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
    BACKUP_DIR_INCUS="${BACKUP_DIR}/${MNOW}/incus"

    validate_files
    check_dependencies
    check_mount_and_space
    check_writable_dirs
    check_system_chain_state

    if ((DRY_RUN)); then
        if ((RUN_SYSTEM)); then
            resolve_gpg_keys
        fi
        print_dry_run
        return 0
    fi

    mkdir -p -- "$BACKUP_DIR" || die "Cannot create BACKUP_DIR: $BACKUP_DIR"

    local lock_file="${BACKUP_DIR}/.backup.lock"
    LOCK_FILE="$lock_file"
    exec 9>"$lock_file" || die "Cannot open lock file: $lock_file"
    if ! flock -n 9; then
        die "Another backup process is already running (lock: $lock_file)"
    fi
    LOCK_HELD=1

    if ((RUN_SYSTEM)); then
        resolve_gpg_keys
    fi

    if ((RUN_INCUS)) && [[ "$ONLY" == "incus" ]] && ! command -v incus >/dev/null 2>&1; then
        die "incus is not installed, but --only incus was requested"
    fi

    if ((RUN_SYSTEM)); then
        get_sudo_password
    fi

    local system_rc=0
    local incus_rc=0
    local system_ran=0
    local incus_ran=0
    local incus_available=0
    if command -v incus >/dev/null 2>&1; then
        incus_available=1
    fi

    if ((RUN_INCUS)) && ((incus_available)); then
        incus_ran=1
        set +e
        backup_incus
        incus_rc=$?
        set -e
        if ((incus_rc != 0)); then
            if ((RUN_SYSTEM)); then
                log_error "Incus backup failed; continuing with system backup"
            else
                log_error "Incus backup failed"
            fi
        fi
    elif ((RUN_INCUS)); then
        log_warn "Incus is not installed; Incus backup skipped"
    fi

    if ((RUN_SYSTEM)); then
        system_ran=1
        set +e
        backup_system
        system_rc=$?
        set -e
        if ((system_rc != 0)); then
            log_error "System backup failed"
        fi
    fi

    # Summary ---------------------------------------------------------------
    log_info "Backup summary (${SECONDS}s):"
    if ((RUN_INCUS)); then
        if ((!incus_available)); then
            log_info "  Incus:  skipped (not installed)"
        elif ((incus_rc == 0)); then
            log_info "  Incus:  OK (${INCUS_FILES_CREATED} file(s), ${INCUS_BYTES_CREATED} bytes) -> ${BACKUP_DIR_INCUS}"
        else
            log_error "  Incus:  FAILED (${INCUS_FILES_CREATED} file(s) created in ${BACKUP_DIR_INCUS})"
        fi
    else
        log_info "  Incus:  skipped (--only)"
    fi

    if ((RUN_SYSTEM)); then
        if ((system_rc == 0)); then
            log_info "  System: OK (${SYSTEM_ARCHIVE_BYTES} bytes) -> ${SYSTEM_ARCHIVE_PATH}"
        else
            log_error "  System: FAILED"
        fi
    else
        log_info "  System: skipped (--only)"
    fi

    if ((RUN_SYSTEM)) && ((system_rc != 0)); then
        return 1
    fi
    if ((RUN_INCUS)) && ((incus_ran)) && ((incus_rc != 0)); then
        if ((RUN_SYSTEM)) && ((system_ran)); then
            return 2
        fi
        return 1
    fi
    return 0
}

main "$@"
