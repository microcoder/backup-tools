# Shared helpers for the files module.
# Sourced by bin/files after set -Eeuo pipefail and umask 077.

: "${BACKUP_TOOLS_MODULE_DIR:?BACKUP_TOOLS_MODULE_DIR must be set}"

FILES_DEFAULT_GPG_UID="Backup Key <backup@localhost>"

# Private diagnostic descriptor so log output is not swallowed by temporary
# stdout/stderr redirections around privileged commands.
if [[ -z "${LOG_STDERR_FD:-}" ]]; then
    exec {LOG_STDERR_FD}>&2
fi

PROGRESS_PID="${PROGRESS_PID:-}"
PROGRESS_FIFO="${PROGRESS_FIFO:-}"
PROGRESS_ACTIVE="${PROGRESS_ACTIVE:-0}"
GPG_RECIPIENTS=()
GPG_CONFIG_REFS=()
GPG_NORMALIZED_REFS=()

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

die_usage() {
    log_error "$*"
    exit 2
}

die_preflight() {
    log_error "$*"
    exit 2
}

# Format an integer byte count as bytes or KiB/MiB/GiB with adaptive precision,
# matching backup_tools.formatting.format_bytes() and format_size().
format_bytes() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    if ((bytes < 1024)); then
        printf '%d bytes' "$bytes"
        return 0
    fi

    local unit scale rounded
    if ((bytes < 1048576)); then
        unit="KiB"
        scale=1024
    elif ((bytes < 1073741824)); then
        unit="MiB"
        scale=1048576
    else
        unit="GiB"
        scale=1073741824
    fi

    if ((bytes < scale * 10)); then
        rounded=$(((bytes * 100 + scale / 2) / scale))
        printf '%d.%02d %s' "$((rounded / 100))" "$((rounded % 100))" "$unit"
    elif ((bytes < scale * 100)); then
        rounded=$(((bytes * 10 + scale / 2) / scale))
        printf '%d.%d %s' "$((rounded / 10))" "$((rounded % 10))" "$unit"
    else
        rounded=$(((bytes + scale / 2) / scale))
        printf '%d %s' "$rounded" "$unit"
    fi
}

format_size() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    if ((bytes < 1024)); then
        printf '%d bytes' "$bytes"
        return 0
    fi
    printf '%s (%d bytes)' "$(format_bytes "$bytes")" "$bytes"
}

progress_enabled() {
    [[ "${BACKUP_TOOLS_PROGRESS:-1}" != "0" && "${BACKUP_TOOLS_NON_INTERACTIVE:-0}" != "1" && -t "$LOG_STDERR_FD" ]]
}

terminal_columns() {
    local cols="${COLUMNS:-}" size=""
    if [[ -t "$LOG_STDERR_FD" ]] && command -v stty >/dev/null 2>&1; then
        size="$(stty size <&"$LOG_STDERR_FD" 2>/dev/null || true)"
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
    if [[ ( -n "${PROGRESS_PID:-}" || "${PROGRESS_ACTIVE:-0}" == "1" ) && -t "$LOG_STDERR_FD" ]]; then
        printf '\r\033[2K' >&"$LOG_STDERR_FD" 2>/dev/null || true
    fi
}

progress_bar_render() {
    local label="$1" percent="$2"
    local width bar_width filled empty fill_chars empty_chars percent_text use_color
    progress_enabled || return 0
    [[ "$percent" =~ ^[0-9]+$ ]] || percent=0
    (( percent < 0 )) && percent=0
    (( percent > 100 )) && percent=100

    width="$(terminal_columns)"
    printf -v percent_text '%d%%' "$percent"
    # ": [" + "] " + percentage + 3-column right margin = 8 + ${#percent_text}.
    bar_width=$((width - ${#label} - ${#percent_text} - 8))
    (( bar_width < 8 )) && bar_width=8
    filled=$((percent * bar_width / 100))
    # Square fill and middle-dot empty glyphs avoid programming-font ligatures
    # (for example JetBrains Mono "##" and "--") that break cell alignment, and
    # stay vertically inside the brackets.
    printf -v fill_chars '%*s' "$filled" ''
    fill_chars="${fill_chars// /■}"
    printf -v empty_chars '%*s' "$((bar_width - filled))" ''
    empty_chars="${empty_chars// /·}"

    use_color=0
    [[ -z "${NO_COLOR:-}" ]] && use_color=1
    if ((use_color)); then
        printf '\r\033[2K\033[36m%s:\033[0m [%s%s] %s' \
            "$label" "$fill_chars" "$empty_chars" "$percent_text" >&"$LOG_STDERR_FD"
    else
        printf '\r\033[2K%s: [%s%s] %s' \
            "$label" "$fill_chars" "$empty_chars" "$percent_text" >&"$LOG_STDERR_FD"
    fi
}

progress_bar_clear() {
    if [[ -t "$LOG_STDERR_FD" ]]; then
        printf '\r\033[2K' >&"$LOG_STDERR_FD" 2>/dev/null || true
    fi
}

progress_filter_percentage() {
    local label="$1" log="${2:-}"
    local line percent last_percent=-1
    progress_bar_render "$label" 0
    last_percent=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*([0-9]{1,3})[[:space:]]*$ ]]; then
            percent="${BASH_REMATCH[1]}"
            (( percent > 100 )) && percent=100
            if (( percent != last_percent )); then
                progress_bar_render "$label" "$percent"
                last_percent=$percent
            fi
        elif [[ -n "$line" && -n "$log" ]]; then
            printf '%s\n' "$line" >> "$log" || true
        fi
    done
    progress_bar_clear
}

progress_filter_bytes() {
    local label="$1" total_bytes="$2" log="${3:-}"
    local line bytes percent last_percent=-1
    [[ "$total_bytes" =~ ^[0-9]+$ && "$total_bytes" -gt 0 ]] || total_bytes=1
    progress_bar_render "$label" 0
    last_percent=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ (.*[^0-9]|^)([0-9]+)\ bytes ]]; then
            bytes="${BASH_REMATCH[2]}"
            percent=$((bytes * 100 / total_bytes))
            (( percent < 0 )) && percent=0
            (( percent > 100 )) && percent=100
            if (( percent != last_percent )); then
                progress_bar_render "$label" "$percent"
                last_percent=$percent
            fi
        elif [[ -n "$line" && -n "$log" ]]; then
            printf '%s\n' "$line" >> "$log" || true
        fi
    done
    progress_bar_clear
}

start_progress() {
    local fifo="$1" label="${2:-Working}"
    local use_color
    PROGRESS_PID=""
    PROGRESS_FIFO=""

    progress_enabled || return 1
    mkfifo -- "$fifo" 2>/dev/null || return 1
    use_color=0
    [[ -z "${NO_COLOR:-}" ]] && use_color=1

    (
        local file width prefix="${label}: " max prev_len=0 line_len
        while IFS= read -r file; do
            width="$(terminal_columns)"
            max=$((width - ${#prefix} - 1))
            ((max < 16)) && max=16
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
    PROGRESS_ACTIVE=0
}

abort_progress() {
    if [[ -n "${PROGRESS_PID:-}" ]]; then
        clear_progress_line
        kill "$PROGRESS_PID" 2>/dev/null || true
        exec {PROGRESS_FIFO_FD}>&- || true
        wait "$PROGRESS_PID" 2>/dev/null || true
        PROGRESS_PID=""
    elif [[ "${PROGRESS_ACTIVE:-0}" == "1" ]]; then
        clear_progress_line
    fi
    if [[ -n "${PROGRESS_FIFO:-}" ]]; then
        rm -f -- "$PROGRESS_FIFO" 2>/dev/null || true
        PROGRESS_FIFO=""
    fi
    PROGRESS_ACTIVE=0
}

handle_signal() {
    local rc="$1"
    trap '' INT TERM HUP
    clear_progress_line
    exit "$rc"
}

install_signal_traps() {
    trap 'handle_signal 130' INT
    trap 'handle_signal 143' TERM
    trap 'handle_signal 129' HUP
}

install_cleanup_traps() {
    local cleanup_fn="$1"
    trap "$cleanup_fn" EXIT
    install_signal_traps
}

# Parse positional arguments shared by module actions. Supports -h/--help,
# --, and rejects unknown options; the caller supplies the usage function and
# the array variable that receives positional arguments.
parse_positional_args() {
    local usage_fn="$1"
    local -n out_ref="$2"
    shift 2
    out_ref=()
    while (($#)); do
        case "$1" in
            -h|--help)
                "$usage_fn"
                exit 0
                ;;
            --)
                shift
                while (($#)); do
                    out_ref+=("$1")
                    shift
                done
                ;;
            -*)
                die_usage "Unknown option: $1 (use --help)"
                ;;
            *)
                out_ref+=("$1")
                shift
                ;;
        esac
    done
}

# Parse an optional single DIRECTORY argument into target_var and set given_var
# to 1 when an argument was supplied or 0 when it was omitted. Callers with a
# command-specific default leave target_var empty on omission.
parse_optional_directory_arg() {
    local usage_fn="$1" target_var="$2" given_var="${3:-}"
    shift 2
    if [[ -n "$given_var" ]]; then
        shift
    fi
    local -a positional=()
    parse_positional_args "$usage_fn" positional "$@"
    if ((${#positional[@]} > 1)); then
        die_usage "Too many arguments (use --help)"
    fi
    local target=""
    if ((${#positional[@]} == 1)); then
        target="${positional[0]}"
        if [[ -n "$given_var" ]]; then
            printf -v "$given_var" '1'
        fi
    elif [[ -n "$given_var" ]]; then
        printf -v "$given_var" '0'
    fi
    printf -v "$target_var" '%s' "$target"
}

# ---------------------------------------------------------------------------
# Configuration helpers (provided by the core through the module contract)
# ---------------------------------------------------------------------------
cfg_get() {
    local key="$1" default="${2-}"
    local var="BACKUP_TOOLS_MODULE_CFG_${key}"
    if [[ -n "${!var+x}" ]]; then
        printf '%s' "${!var}"
    else
        printf '%s' "$default"
    fi
}

cfg_list() {
    local key="$1"
    local var="BACKUP_TOOLS_MODULE_CFG_${key}"
    [[ -n "${!var+x}" ]] || return 0
    local value="${!var}"
    [[ -n "$value" ]] || return 0
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && printf '%s\n' "$line"
    done <<< "$value"
    return 0
}

resolve_config_relative() {
    local path="$1"
    if [[ -z "$path" || "$path" == /* ]]; then
        printf '%s\n' "$path"
    else
        printf '%s/%s\n' "${BACKUP_TOOLS_CONFIG_DIR:-.}" "$path"
    fi
}

# Default directory for files repack/verify when DIRECTORY is omitted, matching
# the path files create uses for the current month.
files_current_month_dir() {
    local datetime month
    datetime="${BACKUP_TOOLS_DATETIME:-$(date '+%Y.%m.%d-%H%M%S')}"
    month="${BACKUP_TOOLS_MONTH:-${datetime:0:7}}"
    printf '%s/%s/files\n' "$BACKUP_DIR" "$month"
}

require_uint_value() {
    local name="$1" value="$2"
    if [[ ! "$value" =~ ^[0-9]+$ ]]; then
        die_preflight "Setting '$name' must be a non-negative integer (got '$value')"
    fi
}

validate_module_config_keys() {
    local known=" ENCRYPTION VERIFY INCLUDE_LIST EXCLUDE_LIST CHECK_DEVICE ONE_FILE_SYSTEM ZSTD_LEVEL THREADS GPG_RECIPIENTS GPG_HOME "
    local var key
    while IFS= read -r var; do
        key="${var#BACKUP_TOOLS_MODULE_CFG_}"
        case "$known" in
            *" $key "*) ;;
            *) die_preflight "Unknown setting 'modules.files.${key,,}'" ;;
        esac
    done < <(compgen -e | grep '^BACKUP_TOOLS_MODULE_CFG_' || true)
}

load_files_config() {
    validate_module_config_keys
    BACKUP_DIR="${BACKUP_TOOLS_BACKUP_DIR:-}"
    [[ -n "$BACKUP_DIR" ]] || die_preflight "Required setting 'general.backup_dir' is missing"

    FILES_ENCRYPTION="$(cfg_get ENCRYPTION gpg)"
    case "$FILES_ENCRYPTION" in
        gpg|none) ;;
        *) die_preflight "Setting 'modules.files.encryption' must be 'gpg' or 'none' (got '$FILES_ENCRYPTION')" ;;
    esac

    FILES_VERIFY="$(cfg_get VERIFY auto)"
    case "$FILES_VERIFY" in
        auto|always|never) ;;
        *) die_preflight "Setting 'modules.files.verify' must be 'auto', 'always' or 'never' (got '$FILES_VERIFY')" ;;
    esac

    FILES_INCLUDE_LIST_RAW="$(cfg_get INCLUDE_LIST include_list.txt)"
    FILES_EXCLUDE_LIST_RAW="$(cfg_get EXCLUDE_LIST exclude_list.txt)"
    FILES_INCLUDE_LIST="$(resolve_config_relative "$FILES_INCLUDE_LIST_RAW")"
    FILES_EXCLUDE_LIST="$(resolve_config_relative "$FILES_EXCLUDE_LIST_RAW")"

    FILES_CHECK_DEVICE="$(cfg_get CHECK_DEVICE false)"
    case "$FILES_CHECK_DEVICE" in
        true|false) ;;
        *) die_preflight "Setting 'modules.files.check_device' must be true or false (got '$FILES_CHECK_DEVICE')" ;;
    esac

    FILES_ONE_FILE_SYSTEM="$(cfg_get ONE_FILE_SYSTEM false)"
    case "$FILES_ONE_FILE_SYSTEM" in
        true|false) ;;
        *) die_preflight "Setting 'modules.files.one_file_system' must be true or false (got '$FILES_ONE_FILE_SYSTEM')" ;;
    esac

    FILES_ZSTD_LEVEL="$(cfg_get ZSTD_LEVEL 19)"
    FILES_THREADS="$(cfg_get THREADS 0)"
    require_uint_value 'modules.files.zstd_level' "$FILES_ZSTD_LEVEL"
    require_uint_value 'modules.files.threads' "$FILES_THREADS"

    FILES_GPG_HOME_RAW="$(cfg_get GPG_HOME "")"
    if [[ -n "$FILES_GPG_HOME_RAW" ]]; then
        FILES_GPG_HOME="$(resolve_config_relative "$FILES_GPG_HOME_RAW")"
        export GNUPGHOME="$FILES_GPG_HOME"
    fi

    GPG_CONFIG_REFS=()
    mapfile -t GPG_CONFIG_REFS < <(cfg_list GPG_RECIPIENTS)
}

# Check command specs of the form "cmd[:package]". Reports every missing
# command, sets REQUIRE_COMMANDS_FAILURES, and returns non-zero if any are
# missing so callers can either exit with code 2 or aggregate check failures.
REQUIRE_COMMANDS_FAILURES=0
require_commands() {
    local spec cmd pkg failures=0
    for spec in "$@"; do
        if [[ "$spec" == *:* ]]; then
            cmd="${spec%%:*}"
            pkg="${spec#*:}"
        else
            cmd="$spec"
            pkg="$cmd"
        fi
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
            failures=$((failures + 1))
        fi
    done
    REQUIRE_COMMANDS_FAILURES="$failures"
    ((failures == 0))
}

# When the whole tool runs as root, no sudo wrapper is needed.
needs_sudo() {
    [[ "${EUID:-$(id -u)}" -ne 0 ]]
}

sudo_n() {
    if needs_sudo; then
        sudo --non-interactive -- "$@"
    else
        "$@"
    fi
}

close_mapper() {
    local mapper="$1"
    [[ -n "$mapper" ]] || return 0
    sudo_n cryptsetup close "$mapper" >/dev/null 2>&1
}

cleanup_luks_mapper() {
    if (( ${LUKS_OPEN:-0} )) && [[ -n "${MAPPER_NAME:-}" ]]; then
        close_mapper "$MAPPER_NAME" || true
        LUKS_OPEN=0
        MAPPER_NAME=""
    fi
}

# Check SquashFS metadata and listing through an already opened LUKS mapper.
# Results are exposed via MAPPER_SQUASHFS_S_OK and MAPPER_SQUASHFS_LL_OK so
# callers can report failures with their own messages. With stop_after_s=1 the
# listing check is skipped when the metadata check fails.
MAPPER_SQUASHFS_S_OK=0
MAPPER_SQUASHFS_LL_OK=0
check_mapper_squashfs() {
    local mapper="$1" stop_after_s="${2:-0}"
    MAPPER_SQUASHFS_S_OK=0
    MAPPER_SQUASHFS_LL_OK=0
    if sudo_n unsquashfs -s "/dev/mapper/$mapper" >/dev/null 2>&1; then
        MAPPER_SQUASHFS_S_OK=1
    elif ((stop_after_s)); then
        return 0
    fi
    if sudo_n unsquashfs -ll "/dev/mapper/$mapper" >/dev/null 2>&1; then
        MAPPER_SQUASHFS_LL_OK=1
    fi
    return 0
}

sha256_of_file() {
    local output hash
    if ! output="$(sha256sum -- "$1")"; then
        return 1
    fi
    hash="${output%%[[:space:]]*}"
    [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
    printf '%s\n' "${hash,,}"
}

# Verify a tar/zstd archive stream. In gpg mode the archive is decrypted and
# checked by zstd --test; in none mode only zstd --test runs. Pipeline exit
# statuses are exposed through ARCHIVE_TEST_GPG_STATUS and
# ARCHIVE_TEST_ZSTD_STATUS for diagnostics at the call site.
ARCHIVE_TEST_GPG_STATUS=0
ARCHIVE_TEST_ZSTD_STATUS=0
verify_tar_archive_stream() {
    local archive="$1" mode="$2"
    local -a ps=()
    ARCHIVE_TEST_GPG_STATUS=0
    ARCHIVE_TEST_ZSTD_STATUS=0
    if [[ "$mode" == "gpg" ]]; then
        set +e
        gpg --quiet --decrypt "$archive" | zstd --test --quiet
        ps=("${PIPESTATUS[@]}")
        set -e
        ARCHIVE_TEST_GPG_STATUS="${ps[0]:-1}"
        ARCHIVE_TEST_ZSTD_STATUS="${ps[1]:-1}"
    else
        set +e
        zstd --test --quiet "$archive"
        ARCHIVE_TEST_ZSTD_STATUS=$?
        set -e
    fi
    ((ARCHIVE_TEST_GPG_STATUS == 0 && ARCHIVE_TEST_ZSTD_STATUS == 0))
}

check_writable_dir() {
    local dir="$1"
    if [[ -e "$dir" && ! -w "$dir" ]]; then
        die_preflight "No write permission for backup directory: $dir"
    fi
}

make_staging_subdir() {
    local prefix="$1"
    if [[ -n "${BACKUP_TOOLS_STAGING_DIR:-}" && -d "${BACKUP_TOOLS_STAGING_DIR}" ]]; then
        mktemp -d "${BACKUP_TOOLS_STAGING_DIR}/${prefix}-XXXXXX"
    else
        mktemp -d "${BACKUP_DIR}/.tmp-${prefix}-XXXXXX"
    fi
}

# ---------------------------------------------------------------------------
# Response JSON
# ---------------------------------------------------------------------------
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

write_response() {
    local ok="$1" skipped="$2" summary="$3"
    shift 3 || true
    local response="${BACKUP_TOOLS_RESPONSE:-}"
    [[ -n "$response" ]] || return 0

    local esc_summary artifacts="" sep="" artifact escaped
    esc_summary="$(json_escape "$summary")"
    for artifact in "$@"; do
        escaped="$(json_escape "$artifact")"
        artifacts+="${sep}\"${escaped}\""
        sep=","
    done
    local ok_json="false" skipped_json="false"
    [[ "$ok" == "1" ]] && ok_json="true"
    [[ "$skipped" == "1" ]] && skipped_json="true"
    printf '{"ok":%s,"skipped":%s,"summary":"%s","artifacts":[%s]}\n' \
        "$ok_json" "$skipped_json" "$esc_summary" "$artifacts" > "$response" || true
    return 0
}

# ---------------------------------------------------------------------------
# GPG key handling
# ---------------------------------------------------------------------------
# Trim configured recipients and drop empty entries into GPG_NORMALIZED_REFS.
# Returns 1 when no usable recipient string remains.
gpg_normalize_recipient_refs() {
    local raw ref
    GPG_NORMALIZED_REFS=()
    for raw in "${GPG_CONFIG_REFS[@]:-}"; do
        ref="$raw"
        ref="${ref#"${ref%%[![:space:]]*}"}"
        ref="${ref%"${ref##*[![:space:]]}"}"
        [[ -n "$ref" ]] && GPG_NORMALIZED_REFS+=("$ref")
    done
    ((${#GPG_NORMALIZED_REFS[@]} > 0))
}

# Add a resolved fingerprint to GPG_RECIPIENTS. Returns 1 on duplicates.
gpg_register_recipient() {
    local fpr="$1" existing
    if ((${#GPG_RECIPIENTS[@]})); then
        for existing in "${GPG_RECIPIENTS[@]}"; do
            if [[ "$existing" == "$fpr" ]]; then
                return 1
            fi
        done
    fi
    GPG_RECIPIENTS+=("$fpr")
    return 0
}

# Fill the named array with --recipient arguments for all resolved recipients.
gpg_recipient_args() {
    local -n out_ref="$1"
    local fpr
    out_ref=()
    for fpr in "${GPG_RECIPIENTS[@]}"; do
        out_ref+=(--recipient "$fpr")
    done
}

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

gpg_any_secret_key_available() {
    gpg --batch --with-colons --list-secret-keys 2>/dev/null |
        awk -F: '
            $1=="sec" || $1=="ssb" { enc = ($12 ~ /[eE]/); next }
            $1=="fpr" && enc { found=1; exit }
            END { exit found ? 0 : 1 }
        '
}

# Resolve configured recipients.  allow_create=1 is used by the files create
# action so the interactive default-key prompt keeps working; repack passes 0.
resolve_gpg_keys() {
    local allow_create="${1:-0}"
    local using_default=0 ref fpr answer=""

    if ! gpg_normalize_recipient_refs; then
        die_preflight "No GPG recipient keys configured (set modules.files.gpg_recipients in backup.toml)"
    fi
    if ((${#GPG_NORMALIZED_REFS[@]} == 1)) &&
        [[ "${GPG_NORMALIZED_REFS[0]}" == "$FILES_DEFAULT_GPG_UID" ]]; then
        using_default=1
    fi

    GPG_RECIPIENTS=()

    for ref in "${GPG_NORMALIZED_REFS[@]}"; do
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
                    die_preflight "GPG key '$ref' is missing; run the backup interactively to create it"
                fi
                printf "Create GPG key '%s' now? [y/N]: " "$ref"
                IFS= read -r answer || answer=""
                if [[ ! "$answer" =~ ^[Yy]$ ]]; then
                    die_preflight "GPG key '$ref' is required; configure a usable encryption key in modules.files.gpg_recipients"
                fi
                log_info "Generating GPG key: $ref (GnuPG may ask for a passphrase)"
                gpg --quick-generate-key "$ref" rsa4096 encr 0 || die "Failed to create GPG key: $ref"
                fpr="$(gpg_encryption_fpr "$ref" public)"
                if [[ -z "$fpr" ]]; then
                    die "GPG key was not created or is not usable: $ref"
                fi
            else
                die_preflight "GPG key '$ref' is required; configure a usable encryption key in modules.files.gpg_recipients"
            fi
        fi

        if ! gpg_register_recipient "$fpr"; then
            log_warn "Duplicate GPG recipient skipped: $ref ($fpr)"
            continue
        fi
        log_info "Using GPG key: ${ref} (${fpr})"
    done

    if ((${#GPG_RECIPIENTS[@]} == 0)); then
        (( ${DRY_RUN:-0} )) && return 0
        die_preflight "No usable GPG recipient keys configured"
    fi
}

# ---------------------------------------------------------------------------
# Manifest helpers
# ---------------------------------------------------------------------------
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

manifest_header() {
    local mode="$1" verified="$2"
    printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
    printf '# encryption\t%s\n' "$mode"
    printf '# verified\t%s\n' "$verified"
}

manifest_encryption() {
    local mpath="$1"
    awk -F '\t' '$1=="# encryption" { print $2; exit }' "$mpath"
}

# Parse and validate manifest.txt into MANIFEST_* globals:
# MANIFEST_MODE, MANIFEST_VERIFIED, MANIFEST_KIND, MANIFEST_TYPES,
# MANIFEST_FILES, MANIFEST_CREATED, MANIFEST_SIZES, MANIFEST_SHAS.
# With allow_image=0 only tar chains are accepted and image manifests are
# rejected as already repacked; allow_image=1 accepts a tar chain or one
# repacked image manifest.
manifest_parse() {
    local mpath="$1"
    local allow_image="${2:-1}"
    local tab=$'\t'
    local line line_no=0 stage=0 seen_full=0
    local -A seen_names=()
    local type file created size sha row_kind value count
    local -a fields=()
    local rest

    MANIFEST_MODE=""
    MANIFEST_VERIFIED=""
    MANIFEST_KIND=""
    MANIFEST_TYPES=()
    MANIFEST_FILES=()
    MANIFEST_CREATED=()
    MANIFEST_SIZES=()
    MANIFEST_SHAS=()

    [[ -f "$mpath" ]] || die_preflight "Manifest not found: $mpath"
    [[ -r "$mpath" ]] || die_preflight "Manifest is not readable: $mpath"

    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        [[ -z "$line" ]] && continue

        if [[ "$line" == \#* ]]; then
            if ((stage == 3)); then
                die_preflight "Unexpected manifest metadata after entries on line ${line_no}"
            fi
            if ((stage == 0)); then
                if [[ "$line" != "# type${tab}filename${tab}created${tab}size_bytes${tab}sha256" ]]; then
                    die_preflight "Manifest must start with the header row: $mpath"
                fi
                stage=1
            elif ((stage == 1)); then
                if [[ "$line" != "# encryption${tab}"* ]]; then
                    die_preflight "Manifest is missing encryption metadata: $mpath"
                fi
                value="${line#"# encryption${tab}"}"
                if [[ "$value" == *"$tab"* || ("$value" != "gpg" && "$value" != "none") ]]; then
                    die_preflight "Invalid encryption metadata in manifest on line ${line_no}: $value"
                fi
                MANIFEST_MODE="$value"
                stage=2
            else
                if [[ "$line" != "# verified${tab}"* ]]; then
                    die_preflight "Manifest is missing verification metadata: $mpath"
                fi
                value="${line#"# verified${tab}"}"
                if [[ "$value" == *"$tab"* || ("$value" != "true" && "$value" != "false") ]]; then
                    die_preflight "Invalid verification metadata in manifest on line ${line_no}: $value"
                fi
                MANIFEST_VERIFIED="$value"
                stage=3
            fi
            continue
        fi

        if ((stage < 3)); then
            if ((stage == 0)); then
                die_preflight "Manifest must start with the header row: $mpath"
            elif ((stage == 1)); then
                die_preflight "Manifest is missing encryption metadata: $mpath"
            else
                die_preflight "Manifest is missing verification metadata: $mpath"
            fi
        fi

        fields=()
        rest="$line"
        while [[ "$rest" == *"$tab"* ]]; do
            fields+=("${rest%%"$tab"*}")
            rest="${rest#*"$tab"}"
        done
        fields+=("$rest")
        if ((${#fields[@]} > 5)); then
            die_preflight "Unexpected extra field in manifest on line ${line_no}"
        fi
        if ((${#fields[@]} < 5)); then
            die_preflight "Invalid manifest entry on line ${line_no}: expected 5 tab-separated fields"
        fi

        type="${fields[0]}"
        file="${fields[1]}"
        created="${fields[2]}"
        size="${fields[3]}"
        sha="${fields[4]}"

        case "$type" in
            full|inc)
                row_kind="tar"
                ;;
            image|key|header)
                if ((allow_image == 0)); then
                    die_preflight "Directory is already repacked (manifest describes a SquashFS image): $mpath"
                fi
                row_kind="image"
                ;;
            *)
                die_preflight "Invalid manifest entry type on line ${line_no}: $type"
                ;;
        esac
        if [[ -z "$file" || "$file" == */* || "$file" == "." || "$file" == ".." ]]; then
            die_preflight "Invalid filename in manifest on line ${line_no}: $file"
        fi
        if [[ -n "${seen_names[$file]+x}" ]]; then
            die_preflight "Duplicate filename in manifest on line ${line_no}: $file"
        fi
        seen_names["$file"]=1
        if [[ ! "$size" =~ ^[0-9]+$ ]]; then
            die_preflight "Invalid size in manifest on line ${line_no}: $size"
        fi
        if [[ ! "$sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
            die_preflight "Invalid sha256 in manifest on line ${line_no}: $sha"
        fi
        if [[ -z "$created" ]]; then
            die_preflight "Missing creation timestamp in manifest on line ${line_no}"
        fi
        if [[ ! "$created" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$ ]]; then
            die_preflight "Invalid creation timestamp in manifest on line ${line_no}: $created"
        fi

        if [[ -z "$MANIFEST_KIND" ]]; then
            MANIFEST_KIND="$row_kind"
        elif [[ "$MANIFEST_KIND" != "$row_kind" ]]; then
            die_preflight "Manifest mixes archive and image entries on line ${line_no}"
        fi
        count=${#MANIFEST_FILES[@]}

        if [[ "$row_kind" == "tar" ]]; then
            if [[ "$type" == "full" ]]; then
                if ((seen_full)); then
                    die_preflight "Manifest contains more than one full archive (line ${line_no})"
                fi
                if ((count != 0)); then
                    die_preflight "Manifest must start with a full archive (line ${line_no})"
                fi
                seen_full=1
            else
                if ((!seen_full)); then
                    die_preflight "Manifest must start with a full archive (line ${line_no})"
                fi
            fi
            if [[ "$MANIFEST_MODE" == "gpg" ]]; then
                if [[ "$file" != *.tar.zst.gpg ]]; then
                    die_preflight "Archive filename does not match gpg encryption mode on line ${line_no}: $file"
                fi
            else
                if [[ "$file" != *.tar.zst ]]; then
                    die_preflight "Archive filename does not match none encryption mode on line ${line_no}: $file"
                fi
            fi
        elif [[ "$MANIFEST_MODE" == "none" ]]; then
            if [[ "$type" != "image" ]]; then
                die_preflight "Manifest entry type '$type' is not valid for encryption mode 'none' on line ${line_no}"
            fi
            if ((count != 0)); then
                die_preflight "Plain repacked manifest must contain exactly one image entry (line ${line_no})"
            fi
            if [[ "$file" != *.squashfs.img ]]; then
                die_preflight "Image filename does not match none encryption mode on line ${line_no}: $file"
            fi
        else
            case "${count}:${type}" in
                0:image)
                    [[ "$file" == *.squashfs.luks.img ]] ||
                        die_preflight "Image filename does not match gpg encryption mode on line ${line_no}: $file"
                    ;;
                1:key)
                    [[ "$file" == *.luks-key.gpg ]] ||
                        die_preflight "Invalid key bundle filename in manifest on line ${line_no}: $file"
                    ;;
                2:header)
                    [[ "$file" == *.luks-header ]] ||
                        die_preflight "Invalid header backup filename in manifest on line ${line_no}: $file"
                    ;;
                *)
                    die_preflight "Invalid entry order or type in repacked gpg manifest on line ${line_no}: expected image, key, header"
                    ;;
            esac
        fi

        MANIFEST_TYPES+=("$type")
        MANIFEST_FILES+=("$file")
        MANIFEST_CREATED+=("$created")
        MANIFEST_SIZES+=("$size")
        MANIFEST_SHAS+=("$sha")
    done < "$mpath"

    if ((stage == 0)); then
        die_preflight "Manifest is empty or missing header: $mpath"
    fi
    if ((stage == 1)); then
        die_preflight "Manifest is missing encryption metadata: $mpath"
    fi
    if ((stage == 2)); then
        die_preflight "Manifest is missing verification metadata: $mpath"
    fi
    if ((${#MANIFEST_FILES[@]} == 0)); then
        die_preflight "Manifest contains no entries: $mpath"
    fi
    if [[ "$MANIFEST_KIND" == "image" && "$MANIFEST_MODE" == "gpg" ]] &&
        ((${#MANIFEST_TYPES[@]} != 3)); then
        die_preflight "Repacked gpg manifest must contain image, key and header entries: $mpath"
    fi
    if [[ "$MANIFEST_KIND" == "image" && "$MANIFEST_MODE" == "none" ]] &&
        ((${#MANIFEST_TYPES[@]} != 1)); then
        die_preflight "Repacked plain manifest must contain exactly one image entry: $mpath"
    fi
    if [[ "$MANIFEST_KIND" == "image" && "$MANIFEST_MODE" == "gpg" ]]; then
        local image_base="${MANIFEST_FILES[0]%.squashfs.luks.img}"
        local sidecar_base="${image_base%_full}"
        local expected_key="${sidecar_base}.luks-key.gpg"
        local expected_header="${sidecar_base}.luks-header"
        if [[ "${MANIFEST_FILES[1]}" != "$expected_key" ]]; then
            die_preflight "Key bundle filename does not match image sidecar naming: ${MANIFEST_FILES[1]} (expected ${expected_key})"
        fi
        if [[ "${MANIFEST_FILES[2]}" != "$expected_header" ]]; then
            die_preflight "Header backup filename does not match image sidecar naming: ${MANIFEST_FILES[2]} (expected ${expected_header})"
        fi
    fi
}
