# Shared helpers for the backup scripts.
# This file is meant to be sourced after set -Eeuo pipefail and SCRIPT_DIR.

: "${SCRIPT_DIR:?backup_common.sh: SCRIPT_DIR must be set before sourcing}"

BACKUP_TOOLS_VERSION="0.6.0"

print_version() {
    local name="${1:-backup-tools}"
    if [[ "$name" == "backup-tools" ]]; then
        printf '%s %s\n' "$name" "$BACKUP_TOOLS_VERSION"
    else
        printf '%s (backup-tools) %s\n' "$name" "$BACKUP_TOOLS_VERSION"
    fi
}

# Configuration search order:
#   1. explicit BACKUP_CONFIG;
#   2. backup.conf next to the scripts (running from source);
#   3. /etc/backup-tools/backup.conf (installed package).
BACKUP_SYSTEM_CONFIG="${BACKUP_SYSTEM_CONFIG:-/etc/backup-tools/backup.conf}"
if [[ -z "${BACKUP_CONFIG:-}" ]]; then
    if [[ -f "${SCRIPT_DIR}/backup.conf" ]]; then
        BACKUP_CONFIG="${SCRIPT_DIR}/backup.conf"
    elif [[ -f "$BACKUP_SYSTEM_CONFIG" ]]; then
        BACKUP_CONFIG="$BACKUP_SYSTEM_CONFIG"
    fi
fi

BACKUP_CONFIG_DIR=""
if [[ -n "${BACKUP_CONFIG:-}" ]]; then
    BACKUP_CONFIG_DIR="$(dirname -- "$BACKUP_CONFIG")"
    if [[ -d "$BACKUP_CONFIG_DIR" ]]; then
        BACKUP_CONFIG_DIR="$(cd -- "$BACKUP_CONFIG_DIR" && pwd)"
    fi
    export BACKUP_CONFIG BACKUP_CONFIG_DIR
fi

BACKUP_SKIP_VERIFY="${BACKUP_SKIP_VERIFY:-0}"

# Keep a private descriptor for diagnostics so log messages are not swallowed
# by temporary stdout/stderr redirections around privileged commands.
if [[ -z "${LOG_STDERR_FD:-}" ]]; then
    exec {LOG_STDERR_FD}>&2
fi

PROGRESS_PID="${PROGRESS_PID:-}"
PROGRESS_FIFO="${PROGRESS_FIFO:-}"
BACKUP_LOCK_FILE="${BACKUP_LOCK_FILE:-}"
BACKUP_LOCK_HELD="${BACKUP_LOCK_HELD:-0}"

# ---------------------------------------------------------------------------
# Logging, progress and signals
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
    if [[ -t "$LOG_STDERR_FD" && -z "${NO_COLOR:-}" ]]; then
        printf '\033[2m[%s]\033[0m \033[1;33m[WARN]\033[0m %s\n' "$ts" "$*" >&"$LOG_STDERR_FD"
    else
        printf '[%s] [WARN] %s\n' "$ts" "$*" >&"$LOG_STDERR_FD"
    fi
}

log_error() {
    local ts
    ts="$(timestamp)"
    if [[ -t "$LOG_STDERR_FD" && -z "${NO_COLOR:-}" ]]; then
        printf '\033[2m[%s]\033[0m \033[1;31m[ERROR]\033[0m %s\n' "$ts" "$*" >&"$LOG_STDERR_FD"
    else
        printf '[%s] [ERROR] %s\n' "$ts" "$*" >&"$LOG_STDERR_FD"
    fi
}

die() {
    log_error "$*"
    exit 1
}

progress_enabled() {
    [[ "${BACKUP_PROGRESS:-1}" != "0" && -t "$LOG_STDERR_FD" ]]
}

terminal_columns() {
    local cols="${COLUMNS:-}" size=""
    if [[ -t "$LOG_STDERR_FD" ]] && command -v stty >/dev/null 2>&1; then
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
    if [[ -n "${PROGRESS_PID:-}" && -t "$LOG_STDERR_FD" ]]; then
        printf '\r\033[2K' >&"$LOG_STDERR_FD" 2>/dev/null || true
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
                printf '\r%*s\r' "$prev_len" '' >&"$LOG_STDERR_FD"
            fi
            if ((use_color)); then
                printf '\r\033[36m%s:\033[0m %s' "$label" "$file" >&"$LOG_STDERR_FD"
            else
                printf '\r%s %s' "$label:" "$file" >&"$LOG_STDERR_FD"
            fi
            if ((prev_len > line_len)); then
                printf '%*s' $((prev_len - line_len)) '' >&"$LOG_STDERR_FD"
            fi
            prev_len=$line_len
        done < "$fifo"
        if ((prev_len > 0)); then
            printf '\r%*s\r' "$prev_len" '' >&"$LOG_STDERR_FD"
        fi
    ) &
    PROGRESS_PID=$!

    if ! exec {PROGRESS_FIFO_FD}>"$fifo"; then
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
        exec {PROGRESS_FIFO_FD}>&- || true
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
        exec {PROGRESS_FIFO_FD}>&- || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
    fi
    if [[ -n "${PROGRESS_FIFO:-}" ]]; then
        rm -f -- "$PROGRESS_FIFO" 2>/dev/null || true
        PROGRESS_FIFO=""
    fi
}

handle_signal() {
    local name="$1"
    local rc="$2"
    clear_progress_line
    log_warn "Interrupted by SIG${name}; cleaning up..."
    exit "$rc"
}

# ---------------------------------------------------------------------------
# Configuration and common checks
# ---------------------------------------------------------------------------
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

load_backup_config() {
    local var
    local -a keys=("$@")
    local -A from_env=()

    for var in "${keys[@]}"; do
        if [[ -v "$var" ]]; then
            from_env["$var"]="${!var}"
        fi
    done

    if [[ -z "${BACKUP_CONFIG:-}" ]]; then
        die "Config file not found (set BACKUP_CONFIG, create backup.conf next to the scripts, or install /etc/backup-tools/backup.conf)"
    fi
    if [[ ! -f "$BACKUP_CONFIG" || ! -r "$BACKUP_CONFIG" ]]; then
        die "Config file not found or unreadable: $BACKUP_CONFIG (set BACKUP_CONFIG, create backup.conf next to the scripts, or install /etc/backup-tools/backup.conf)"
    fi
    # shellcheck source=/dev/null
    source "$BACKUP_CONFIG"

    # Environment variables always override values from backup.conf.
    for var in "${keys[@]}"; do
        if [[ -n "${from_env[$var]+x}" ]]; then
            printf -v "$var" '%s' "${from_env[$var]}"
        fi
    done
}

require_command() {
    local cmd="$1"
    local pkg="${2:-$1}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
    fi
}

existing_ancestor() {
    local p="$1"
    while [[ ! -e "$p" ]]; do
        p="$(dirname "$p")"
    done
    printf '%s\n' "$p"
}

check_mount_and_space() {
    local root="$1"
    local existing avail_kb min_kb
    existing="$(existing_ancestor "$root")"

    [[ -d "$existing" ]] || die "Cannot find directory for BACKUP_DIR: $root"
    [[ -w "$existing" ]] || die "No write permission for BACKUP_DIR parent: $existing"

    if [[ "${BACKUP_SKIP_MOUNT_CHECK:-0}" != "1" ]]; then
        require_command findmnt util-linux
        local mount_target
        mount_target="$(findmnt -n -o TARGET -T "$existing" 2>/dev/null || true)"
        if [[ -z "$mount_target" || "$mount_target" == "/" ]]; then
            die "BACKUP_DIR '$root' is on the root filesystem (is the backup disk mounted?)"
        fi
    fi

    avail_kb="$(df -Pk -- "$existing" | awk 'NR==2 {print $4}')"
    [[ "$avail_kb" =~ ^[0-9]+$ ]] || die "Cannot determine free space for: $existing"
    if [[ "${BACKUP_MIN_FREE_MB:-0}" =~ ^[0-9]+$ ]] && ((BACKUP_MIN_FREE_MB > 0)); then
        min_kb=$((BACKUP_MIN_FREE_MB * 1024))
        if ((avail_kb < min_kb)); then
            die "Not enough free space on $existing: ${avail_kb} KiB available, ${min_kb} KiB required"
        fi
    fi
}

check_writable_dir() {
    local dir="$1"
    if [[ -e "$dir" && ! -w "$dir" ]]; then
        die "No write permission for backup directory: $dir"
    fi
}

# ---------------------------------------------------------------------------
# Shared backup lock
# ---------------------------------------------------------------------------
acquire_backup_lock() {
    local root="$1"

    # A wrapper may already hold the common lock while running child scripts.
    if [[ "${BACKUP_LOCK_INHERITED:-0}" == "1" ]]; then
        return 0
    fi

    mkdir -p -- "$root" || die "Cannot create BACKUP_DIR: $root"
    BACKUP_LOCK_FILE="${root}/.backup.lock"
    exec 9>"$BACKUP_LOCK_FILE" || die "Cannot open lock file: $BACKUP_LOCK_FILE"
    if ! flock -n 9; then
        die "Another backup process is already running (lock: $BACKUP_LOCK_FILE)"
    fi
    BACKUP_LOCK_HELD=1
}

release_backup_lock() {
    if (( ${BACKUP_LOCK_HELD:-0} )); then
        rm -f -- "$BACKUP_LOCK_FILE" 2>/dev/null || true
        exec 9>&- || true
        BACKUP_LOCK_HELD=0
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
    raw="${raw//$'\n'/},"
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

# Resolve configured recipients.  allow_create=1 is used by the system backup
# so the interactive default-key prompt keeps working; repack passes 0.
resolve_gpg_keys() {
    local allow_create="${1:-0}"
    local -a refs=()
    local using_default=0 ref fpr existing dup=0 answer=""
    mapfile -t refs < <(gpg_configured_key_refs)
    ((${#refs[@]})) || die "No GPG recipient keys configured (check BACKUP_GPG_KEYS in backup.conf)"
    [[ "${BACKUP_GPG_KEYS:-}" == "Backup Key <backup@localhost>" ]] && using_default=1

    GPG_RECIPIENTS=()

    for ref in "${refs[@]}"; do
        fpr="$(gpg_encryption_fpr "$ref" public)"
        if [[ -z "$fpr" ]]; then
            if (( ${DRY_RUN:-0} )); then
                if ((allow_create && using_default)); then
                    log_warn "GPG key not found or not encryption-capable: $ref (a real run would offer to create it)"
                else
                    log_warn "GPG key not found or has no encryption capability: $ref (dry run: no key will be created)"
                fi
                continue
            fi
            log_warn "GPG key not found or has no encryption capability: $ref"
            if ((allow_create && using_default)); then
                if [[ ! -t 0 ]]; then
                    die "GPG key '$ref' is missing; run the backup interactively to create it"
                fi
                printf "Create GPG key '%s' now? [y/N]: " "$ref"
                IFS= read -r answer || answer=""
                if [[ ! "$answer" =~ ^[Yy]$ ]]; then
                    die "GPG key '$ref' is required; configure a usable encryption key in BACKUP_GPG_KEYS"
                fi
                log_info "Generating GPG key: $ref (GnuPG may ask for a passphrase)"
                gpg --quick-generate-key "$ref" rsa4096 encr 0 || die "Failed to create GPG key: $ref"
                fpr="$(gpg_encryption_fpr "$ref" public)"
                if [[ -z "$fpr" ]]; then
                    die "GPG key was not created or is not usable: $ref"
                fi
            else
                die "GPG key '$ref' is required; configure a usable encryption key in BACKUP_GPG_KEYS"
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
        (( ${DRY_RUN:-0} )) && return 0
        die "No usable GPG recipient keys configured"
    fi

}

# ---------------------------------------------------------------------------
# Sudo and file helpers
# ---------------------------------------------------------------------------
get_sudo_password() {
    PASSWORD=""
    if ! IFS= read -rsp "Password for sudo: " -t 30 PASSWORD; then
        echo ""
        die "Password input failed (timeout, EOF or Ctrl+D)"
    fi
    echo ""
    [[ -n "$PASSWORD" ]] || die "Empty password is not allowed"

    # Drop cached sudo credentials, validate the password and start a fresh
    # sudo timestamp for later commands. Prompt output is suppressed.
    sudo -k >/dev/null 2>&1 || true
    if ! sudo_validate; then
        PASSWORD=""
        die "Wrong sudo password"
    fi
}

sudo_validate() {
    if [[ -n "${PASSWORD:-}" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' --validate >/dev/null 2>&1
    else
        sudo --non-interactive --validate >/dev/null 2>&1
    fi
}

# Refresh the sudo timestamp immediately before a privileged command.  Long
# operations such as tar/mksquashfs/dd can outlive the sudo timestamp.
sudo_n() {
    sudo_validate || return 1
    sudo --non-interactive -- "$@"
}

# Close a device-mapper mapping.  The stored sudo password is tried first so
# cleanup works even after the sudo timestamp has expired; when no password is
# cached (or the first attempt fails), fall back to a non-interactive call.
close_mapper() {
    local mapper="$1"
    [[ -n "$mapper" ]] || return 0
    if [[ -n "${PASSWORD:-}" ]] &&
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' -- cryptsetup close "$mapper" >/dev/null 2>&1; then
        return 0
    fi
    sudo --non-interactive -- cryptsetup close "$mapper" >/dev/null 2>&1
}

sha256_of_file() {
    sha256sum -- "$1" | awk '{print $1}'
}
