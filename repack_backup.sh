#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# Preserve the original stderr so diagnostics and signal messages are not
# swallowed when a helper command temporarily redirects its own output.
exec {LOG_STDERR_FD}>&2

SCRIPT_DIR="$(dirname "$(realpath "$0")")"

# ---------------------------------------------------------------------------
# Configuration (persistent settings live in backup.conf)
# ---------------------------------------------------------------------------
BACKUP_CONFIG="${BACKUP_CONFIG:-${SCRIPT_DIR}/backup.conf}"
BACKUP_SKIP_VERIFY="${BACKUP_SKIP_VERIFY:-0}"

# Runtime state
PASSWORD=""
TARGET_DIR=""
STAGING_DIR=""
MANIFEST_TMP=""
PROGRESS_PID=""
PROGRESS_FIFO=""
GPG_RECIPIENTS=()
SQFS_FILE=""
BUNDLE_TMP=""
VERIFY_BUNDLE=""
IMAGE_PART=""
KEY_PART=""
HEADER_PART=""
PUBLISHED_FILES=()
MAPPER_NAME=""
LUKS_OPEN=0
COMMITTED=0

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
    if [[ -n "${PROGRESS_PID:-}" && -t "$LOG_STDERR_FD" ]]; then
        printf '\r\033[2K' >&"$LOG_STDERR_FD" 2>/dev/null || true
    fi
}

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

remove_path() {
    local path="$1"
    [[ -n "$path" && -e "$path" ]] || return 0
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' -- rm -f -- "$path" >/dev/null 2>&1 ||
            sudo --non-interactive -- rm -f -- "$path" >/dev/null 2>&1 ||
            rm -f -- "$path" 2>/dev/null || true
    else
        rm -f -- "$path" 2>/dev/null || true
    fi
}

close_mapper() {
    local mapper="$1"
    [[ -n "$mapper" ]] || return 0
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' -- cryptsetup close "$mapper" >/dev/null 2>&1 ||
            sudo --non-interactive -- cryptsetup close "$mapper" >/dev/null 2>&1 || true
    else
        sudo --non-interactive -- cryptsetup close "$mapper" >/dev/null 2>&1 || true
    fi
}

cleanup() {
    local rc=$?
    local f
    trap - EXIT INT TERM HUP

    abort_progress
    if ((LUKS_OPEN)) && [[ -n "$MAPPER_NAME" ]]; then
        close_mapper "$MAPPER_NAME"
        LUKS_OPEN=0
        MAPPER_NAME=""
    fi
    if ((COMMITTED == 0)); then
        for f in "${PUBLISHED_FILES[@]}"; do
            remove_path "$f"
        done
    fi
    for f in "$IMAGE_PART" "$KEY_PART" "$HEADER_PART" "$MANIFEST_TMP"; do
        remove_path "$f"
    done
    if [[ -n "$STAGING_DIR" && -e "$STAGING_DIR" ]]; then
        if [[ -n "$PASSWORD" ]]; then
            printf '%s\n' "$PASSWORD" |
                sudo --stdin --prompt='' -- rm -rf -- "$STAGING_DIR" >/dev/null 2>&1 ||
                rm -rf -- "$STAGING_DIR" 2>/dev/null || true
        else
            rm -rf -- "$STAGING_DIR" 2>/dev/null || true
        fi
    fi
    unset PASSWORD || true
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
Usage: repack_backup.sh [OPTIONS] [DIRECTORY]

Repack a full system archive and its incremental archives described in
manifest.txt into one mountable SquashFS image inside a LUKS2 container.
Creates:
  backup_system_..._full.squashfs.luks.img
  backup_system_..._full.squashfs.key.gpg
  backup_system_..._full.squashfs.luks-header
Source tar archives and .snar are deleted only after the new image is created
and verified.

DIRECTORY must be inside BACKUP_DIR and defaults to the current directory
(usually .../YYYY.MM/system). The script lives with create_backup.sh and
backup.conf; it is not copied into backup directories, so run it from the
system directory or pass that directory explicitly:
  repack_backup.sh /path/to/BACKUP_DIR/YYYY.MM/system

Persistent settings are read from backup.conf next to this script (or from
BACKUP_CONFIG); environment variables override values from backup.conf.

Options:
  -h, --help            Show this help and exit

Environment:
  BACKUP_CONFIG         Shared config file (default: <script_dir>/backup.conf)
  BACKUP_DIR            Backup root (from backup.conf)
  BACKUP_GPG_KEYS       Comma-separated GPG recipients (UIDs, key IDs or
                        fingerprints; from backup.conf); the key bundle can be
                        decrypted by any of them
  BACKUP_SKIP_VERIFY=1  Skip decrypting the key bundle and mounting the new
                        LUKS image for verification
  BACKUP_PROGRESS=0     Disable the current-file tar progress line while
                        extracting the tar archive chain
  NO_COLOR=1            Disable colored log prefixes in interactive terminals
EOF
}

parse_args() {
    local positional=()
    while (($#)); do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                while (($#)); do
                    positional+=("$1")
                    shift
                done
                ;;
            -*)
                die "Unknown option: $1 (use --help)"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done
    if ((${#positional[@]} > 1)); then
        die "Too many arguments (use --help)"
    fi
    if ((${#positional[@]} == 1)); then
        TARGET_DIR="${positional[0]}"
    else
        TARGET_DIR="$PWD"
    fi
}

require_config_value() {
    local name="$1"
    [[ -n "${!name:-}" ]] ||
        die "Required setting '$name' is missing (set it in ${BACKUP_CONFIG} or environment)"
}

load_config() {
    local var
    local -a keys=(BACKUP_DIR BACKUP_GPG_KEYS)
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
    require_config_value BACKUP_GPG_KEYS
}

require_command() {
    local cmd="$1"
    local pkg="${2:-$1}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
    fi
}

check_dependencies() {
    local cmd
    for cmd in date realpath mktemp mkfifo cp mv rm chmod chown mkdir sync stat sha256sum truncate dd od tr cmp; do
        require_command "$cmd" coreutils
    done
    require_command awk gawk
    require_command find findutils
    require_command tar tar
    require_command zstd zstd
    require_command gpg gnupg
    require_command sudo sudo
    require_command bash bash
    require_command mksquashfs squashfs-tools
    require_command unsquashfs squashfs-tools
    require_command cryptsetup cryptsetup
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

resolve_gpg_keys() {
    local -a refs=()
    local ref fpr existing dup=0
    mapfile -t refs < <(gpg_configured_key_refs)
    ((${#refs[@]})) || die "No GPG recipient keys configured (check BACKUP_GPG_KEYS in backup.conf)"

    GPG_RECIPIENTS=()

    for ref in "${refs[@]}"; do
        fpr="$(gpg_encryption_fpr "$ref" public)"
        if [[ -z "$fpr" ]]; then
            die "GPG key not found or has no encryption capability: $ref"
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
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' --validate >/dev/null 2>&1
    else
        sudo --non-interactive --validate >/dev/null 2>&1
    fi
}

# Refresh the sudo timestamp immediately before a privileged command.  A
# repack can spend a long time in tar/mksquashfs/dd, so relying on a timestamp
# obtained at script start is not enough: it can expire before the next sudo
# call and turn a successful long step into a confusing permission error.
sudo_n() {
    sudo_validate || return 1
    sudo --non-interactive -- "$@"
}

sha256_of_file() {
    sha256sum -- "$1" | awk '{print $1}'
}

# ---------------------------------------------------------------------------
# Manifest handling
# ---------------------------------------------------------------------------
MANIFEST_TYPES=()
MANIFEST_FILES=()
MANIFEST_SIZES=()
MANIFEST_SHAS=()

load_and_verify_manifest() {
    local mpath="${TARGET_DIR}/manifest.txt"
    [[ -f "$mpath" ]] || die "Manifest not found: $mpath"

    local type file created size sha extra
    local line_no=0
    local seen_full=0

    while IFS=$'\t' read -r type file created size sha extra || [[ -n "${type:-}" ]]; do
        line_no=$((line_no + 1))
        [[ -z "${type:-}" || "$type" == \#* ]] && continue

        if [[ "$type" == "image" || "$type" == "key" || "$type" == "header" ]]; then
            die "Directory is already repacked (manifest describes a SquashFS/LUKS image): ${mpath}"
        fi
        if [[ "$type" != "full" && "$type" != "inc" ]]; then
            die "Invalid manifest entry type on line ${line_no}: ${type}"
        fi
        if [[ -z "${file:-}" || "$file" == */* || "$file" == "." || "$file" == ".." ]]; then
            die "Invalid filename in manifest on line ${line_no}: ${file:-}"
        fi
        if [[ ! "${size:-}" =~ ^[0-9]+$ ]]; then
            die "Invalid size in manifest on line ${line_no}: ${size:-}"
        fi
        if [[ ! "${sha:-}" =~ ^[0-9a-fA-F]{64}$ ]]; then
            die "Invalid sha256 in manifest on line ${line_no}: ${sha:-}"
        fi
        if [[ -n "${extra:-}" ]]; then
            die "Unexpected extra field in manifest on line ${line_no}"
        fi
        if [[ -z "${created:-}" ]]; then
            die "Missing creation timestamp in manifest on line ${line_no}"
        fi

        if [[ "$type" == "full" ]]; then
            if ((seen_full)); then
                die "Manifest contains more than one full archive (line ${line_no})"
            fi
            if ((${#MANIFEST_FILES[@]} != 0)); then
                die "Manifest must start with a full archive (line ${line_no})"
            fi
            seen_full=1
        else
            if ((!seen_full)); then
                die "Manifest must start with a full archive (line ${line_no})"
            fi
        fi

        local fpath="${TARGET_DIR}/${file}"
        [[ -f "$fpath" && -r "$fpath" ]] || die "Archive listed in manifest does not exist: $fpath"

        local actual_size actual_sha
        actual_size="$(stat -c '%s' -- "$fpath")" || die "Cannot get size: $fpath"
        if [[ "$actual_size" != "$size" ]]; then
            die "Size mismatch for $file (manifest=${size}, actual=${actual_size})"
        fi
        log_info "Verifying $file ..."
        actual_sha="$(sha256_of_file "$fpath")" || die "Cannot compute sha256: $fpath"
        if [[ "${actual_sha,,}" != "${sha,,}" ]]; then
            die "SHA-256 mismatch for $file (manifest=${sha}, actual=${actual_sha})"
        fi

        MANIFEST_TYPES+=("$type")
        MANIFEST_FILES+=("$file")
        MANIFEST_SIZES+=("$size")
        MANIFEST_SHAS+=("$sha")
    done < "$mpath"

    if ((${#MANIFEST_FILES[@]} == 0)); then
        die "Manifest contains no entries: $mpath"
    fi
    if [[ "${MANIFEST_TYPES[0]}" != "full" ]]; then
        die "Manifest must start with a full archive: $mpath"
    fi
}

write_manifest_image() {
    local created="$1"
    local image_name="$2" image_size="$3" image_sha="$4"
    local key_name="$5" key_size="$6" key_sha="$7"
    local header_name="$8" header_size="$9" header_sha="${10}"
    local header=$'# type\tfilename\tcreated\tsize_bytes\tsha256'

    MANIFEST_TMP="$(mktemp "${TARGET_DIR}/.manifest.XXXXXX")" || die "Cannot create temporary manifest"
    {
        printf '%s\n' "$header"
        printf '%s\t%s\t%s\t%s\t%s\n' "image" "$image_name" "$created" "$image_size" "$image_sha"
        printf '%s\t%s\t%s\t%s\t%s\n' "key" "$key_name" "$created" "$key_size" "$key_sha"
        printf '%s\t%s\t%s\t%s\t%s\n' "header" "$header_name" "$created" "$header_size" "$header_sha"
    } > "$MANIFEST_TMP" || die "Cannot write temporary manifest"
}

commit_manifest() {
    local mpath="${TARGET_DIR}/manifest.txt"

    # Block signals while swapping the manifest: it is the commit point.
    trap '' INT TERM HUP
    if ! mv -f -- "$MANIFEST_TMP" "$mpath"; then
        trap 'handle_signal INT 130' INT
        trap 'handle_signal TERM 143' TERM
        trap 'handle_signal HUP 129' HUP
        die "Cannot replace manifest: $mpath"
    fi
    MANIFEST_TMP=""
    COMMITTED=1
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP
    sync "$mpath" 2>/dev/null || true
}

remove_snar_files() {
    local found=0
    local f
    while IFS= read -r -d '' f; do
        found=1
        log_info "Removing snapshot file: $f"
        if ! rm -f -- "$f"; then
            log_warn "Failed to remove snapshot file: $f"
            return 1
        fi
    done < <(find "$TARGET_DIR" -maxdepth 1 -type f -name '*.snar' -print0)
    ((found == 1)) || log_info "No .snar files found in $TARGET_DIR"
    return 0
}

generate_luks_key() {
    local hex
    hex="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
    [[ "$hex" =~ ^[0-9a-f]{64}$ ]] || {
        log_error "Failed to generate random LUKS key"
        return 1
    }
    printf '%s' "$hex"
}

write_key_bundle() {
    local out="$1"
    local created="$2"
    local image_name="$3" image_size="$4" image_sha="$5"
    local luks_uuid="$6" key_hex="$7"

    {
        printf 'format=squashfs-luks-key-v1\n'
        printf 'created=%s\n' "$created"
        printf 'image=%s\n' "$image_name"
        printf 'image_size=%s\n' "$image_size"
        printf 'image_sha256=%s\n' "$image_sha"
        printf 'luks_uuid=%s\n' "$luks_uuid"
        printf 'key_hex=%s\n' "$key_hex"
    } > "$out" || return 1
    chmod 600 -- "$out" || return 1
    return 0
}

build_squashfs() {
    local src="$1" out="$2" log="$3"
    local -a opts=(-noappend -comp xz -b 1M -Xdict-size 100% -Xbcj x86 -xattrs -no-progress)

    if ! sudo_n mksquashfs "$src" "$out" "${opts[@]}" >"$log" 2>&1; then
        if [[ -s "$log" ]]; then
            cat -- "$log" >&2
        fi
        log_error "Failed to create SquashFS image"
        return 1
    fi
    if ! sudo_n chown "$(id -u):$(id -g)" "$out"; then
        log_error "Failed to set ownership of SquashFS image: $out"
        return 1
    fi
    chmod 600 -- "$out" || return 1
    if ! unsquashfs -s "$out" >/dev/null 2>&1; then
        log_error "SquashFS verification failed: $out"
        return 1
    fi
    return 0
}

create_luks_image() {
    local sqfs="$1" image="$2" key_hex="$3" mapper="$4"
    local sqfs_size padded image_size
    sqfs_size="$(stat -c '%s' -- "$sqfs")" || return 1
    [[ "$sqfs_size" =~ ^[0-9]+$ && "$sqfs_size" -gt 0 ]] || {
        log_error "Invalid SquashFS image size: $sqfs"
        return 1
    }
    padded=$(( (sqfs_size + 4095) / 4096 * 4096 ))
    image_size=$(( 16 * 1024 * 1024 + padded ))

    truncate -s "$image_size" -- "$image" || return 1
    chmod 600 -- "$image" || return 1

    if ! printf '%s' "$key_hex" | sudo_n cryptsetup luksFormat \
        --batch-mode --type luks2 --cipher aes-xts-plain64 --key-size 512 \
        --pbkdf argon2id --key-file - "$image"; then
        log_error "Failed to format LUKS2 container: $image"
        return 1
    fi
    MAPPER_NAME="$mapper"
    if ! printf '%s' "$key_hex" | sudo_n cryptsetup open \
        --key-file - "$image" "$mapper"; then
        log_error "Failed to open LUKS2 container: $image"
        return 1
    fi
    LUKS_OPEN=1
    if ! sudo_n dd if="$sqfs" of="/dev/mapper/$mapper" \
        bs=4M status=none conv=fsync; then
        log_error "Failed to write SquashFS into LUKS2 container"
        return 1
    fi
    if ! sudo_n cryptsetup close "$mapper"; then
        log_error "Failed to close LUKS2 mapper: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    sync "$image" 2>/dev/null || true
    return 0
}

create_header_backup() {
    local image="$1" header="$2" key_hex="$3"
    if ! sudo_n cryptsetup luksHeaderBackup "$image" \
        --header-backup-file "$header"; then
        log_error "Failed to back up LUKS2 header: $header"
        return 1
    fi
    if ! sudo_n chown "$(id -u):$(id -g)" "$header"; then
        log_error "Failed to set ownership of LUKS2 header backup: $header"
        return 1
    fi
    chmod 600 -- "$header" || return 1
    [[ -s "$header" ]] || {
        log_error "LUKS2 header backup is empty: $header"
        return 1
    }
    if ! printf '%s' "$key_hex" | sudo_n cryptsetup open \
        --test-passphrase --header "$header" --key-file - "$image" >/dev/null 2>&1; then
        log_error "LUKS2 header backup cannot unlock the image: $header"
        return 1
    fi
    return 0
}

verify_luks_image() {
    local image="$1" key_hex="$2" key_part="$3" bundle="$4" mapper="$5"

    if [[ "$BACKUP_SKIP_VERIFY" == "1" ]]; then
        if ! printf '%s' "$key_hex" | sudo_n cryptsetup open \
            --test-passphrase --key-file - "$image" >/dev/null 2>&1; then
            log_error "LUKS key does not unlock the new image: $image"
            return 1
        fi
        log_info "Skipping key bundle decrypt and LUKS mount verification (BACKUP_SKIP_VERIFY=1)"
        return 0
    fi

    VERIFY_BUNDLE="${STAGING_DIR}/verify-bundle.txt"
    if ! gpg --quiet --decrypt "$key_part" > "$VERIFY_BUNDLE"; then
        log_error "Failed to decrypt new key bundle for verification: $key_part"
        return 1
    fi
    chmod 600 -- "$VERIFY_BUNDLE" 2>/dev/null || true
    if ! cmp -s -- "$bundle" "$VERIFY_BUNDLE"; then
        log_error "Decrypted key bundle does not match the generated bundle"
        return 1
    fi

    if ! printf '%s' "$key_hex" | sudo_n cryptsetup open \
        --readonly --key-file - "$image" "$mapper"; then
        log_error "Failed to open new LUKS image for verification (device-mapper unavailable? set BACKUP_SKIP_VERIFY=1): $image"
        return 1
    fi
    LUKS_OPEN=1
    MAPPER_NAME="$mapper"
    if ! sudo_n unsquashfs -s "/dev/mapper/$mapper" >/dev/null 2>&1; then
        log_error "SquashFS verification inside the new LUKS image failed"
        return 1
    fi
    if ! sudo_n unsquashfs -ll "/dev/mapper/$mapper" >/dev/null 2>&1; then
        log_error "SquashFS listing verification inside the new LUKS image failed"
        return 1
    fi
    if ! sudo_n cryptsetup close "$mapper"; then
        log_error "Failed to close LUKS2 mapper after verification: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    log_info "Verified LUKS2 image and SquashFS filesystem"
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"
    load_config

    TARGET_DIR="$(realpath -- "$TARGET_DIR" 2>/dev/null || true)"
    [[ -n "$TARGET_DIR" && -d "$TARGET_DIR" ]] || die "Target directory does not exist"
    [[ -d "$BACKUP_DIR" ]] || die "BACKUP_DIR does not exist: $BACKUP_DIR"

    local backup_real target_real
    backup_real="$(realpath -- "$BACKUP_DIR")" || die "Cannot resolve BACKUP_DIR: $BACKUP_DIR"
    target_real="$(realpath -- "$TARGET_DIR")" || die "Cannot resolve target directory: $TARGET_DIR"
    case "${target_real}/" in
        "${backup_real}/"*) ;;
        *) die "Target directory must be inside BACKUP_DIR (${backup_real}): ${target_real}" ;;
    esac
    TARGET_DIR="$target_real"

    [[ -w "$TARGET_DIR" ]] || die "Target directory is not writable: $TARGET_DIR"
    [[ -w "$backup_real" ]] || die "BACKUP_DIR is not writable: $backup_real"

    check_dependencies
    resolve_gpg_keys
    if [[ "$BACKUP_SKIP_VERIFY" != "1" ]] && ! gpg_secret_recipient_available; then
        die "No recipient GPG key has a usable secret key for key bundle verification (import the private key or set BACKUP_SKIP_VERIFY=1)"
    fi

    # Ask for sudo before the potentially long manifest/archive verification.
    # The password is kept for the whole run; sudo_n refreshes the timestamp
    # before every privileged command.
    get_sudo_password

    load_and_verify_manifest

    local full_count=0
    local type
    for type in "${MANIFEST_TYPES[@]}"; do
        [[ "$type" == "full" ]] && full_count=$((full_count + 1))
    done
    log_info "Loaded manifest: ${#MANIFEST_FILES[@]} archive(s) (full: ${full_count}, inc: $((${#MANIFEST_FILES[@]} - full_count)))"

    STAGING_DIR="$(mktemp -d "${backup_real}/.tmp-repack-XXXXXX")" ||
        die "Cannot create staging directory under ${backup_real}"
    local extract_dir="${STAGING_DIR}/extract"
    mkdir -p -- "$extract_dir" || die "Cannot create extraction directory"
    chmod 700 -- "$STAGING_DIR" "$extract_dir" || die "Cannot set permissions on staging directory"
    log_info "Extraction staging directory: ${extract_dir} (live filesystem is not modified)"

    local i archive tar_err_log
    for i in "${!MANIFEST_FILES[@]}"; do
        archive="${TARGET_DIR}/${MANIFEST_FILES[$i]}"
        log_info "Extracting ${MANIFEST_TYPES[$i]}: ${MANIFEST_FILES[$i]} -> ${extract_dir}"
        sudo_validate || die "sudo authentication failed"

        local -a tar_opts=()
        tar_err_log="${STAGING_DIR}/tar.stderr"
        : > "$tar_err_log"
        if start_progress "${STAGING_DIR}/extract-progress.fifo" "Extracting"; then
            tar_opts=(--verbose "--index-file=$PROGRESS_FIFO")
        fi
        set +e
        gpg --quiet --decrypt "$archive" |
            zstd --decompress --stdout |
            sudo_n tar \
                --numeric-owner --same-owner \
                --xattrs --xattrs-include='*' --acls \
                --listed-incremental=/dev/null \
                "${tar_opts[@]}" \
                -xpf - -C "$extract_dir" 2>"$tar_err_log"
        local -a ps=("${PIPESTATUS[@]}")
        stop_progress
        set -e
        if [[ -s "$tar_err_log" ]]; then
            if ! cat -- "$tar_err_log" >&2; then
                log_warn "Failed to read tar stderr log: $tar_err_log"
            fi
        fi
        if ((${ps[0]:-1} != 0 || ${ps[1]:-1} != 0 || ${ps[2]:-1} != 0)); then
            die "Failed to extract ${MANIFEST_FILES[$i]} (gpg=${ps[0]:-1}, zstd=${ps[1]:-1}, tar/sudo=${ps[2]:-1})"
        fi
    done

    local repack_datetime base image_name key_name header_name
    local image_final key_final header_final
    local image_size image_sha key_size key_sha header_size header_sha
    local luks_uuid key_hex mapper
    repack_datetime="$(date '+%Y.%m.%d-%H%M%S')"
    base="backup_system_${repack_datetime}_full"
    image_name="${base}.squashfs.luks.img"
    key_name="${base}.squashfs.key.gpg"
    header_name="${base}.squashfs.luks-header"
    image_final="${TARGET_DIR}/${image_name}"
    key_final="${TARGET_DIR}/${key_name}"
    header_final="${TARGET_DIR}/${header_name}"

    local final_path
    for final_path in "$image_final" "$key_final" "$header_final"; do
        [[ -e "$final_path" ]] && die "New archive already exists: $final_path"
    done

    IMAGE_PART="${TARGET_DIR}/.${image_name}.part"
    KEY_PART="${TARGET_DIR}/.${key_name}.part"
    HEADER_PART="${TARGET_DIR}/.${header_name}.part"
    SQFS_FILE="${STAGING_DIR}/${base}.squashfs"
    BUNDLE_TMP="${STAGING_DIR}/key-bundle.txt"
    local mksq_log="${STAGING_DIR}/mksquashfs.log"
    mapper="backup-repack-$$"

    log_info "Building SquashFS image: ${image_name}"
    sudo_validate || die "sudo authentication failed"
    build_squashfs "$extract_dir" "$SQFS_FILE" "$mksq_log" ||
        die "Failed to create SquashFS image"

    key_hex="$(generate_luks_key)" || die "Failed to generate LUKS key"
    [[ "$key_hex" =~ ^[0-9a-f]{64}$ ]] || die "Generated LUKS key has invalid format"

    log_info "Creating LUKS2 image: ${image_final}"
    create_luks_image "$SQFS_FILE" "$IMAGE_PART" "$key_hex" "$mapper" ||
        die "Failed to create LUKS2 image"

    log_info "Backing up LUKS2 header..."
    create_header_backup "$IMAGE_PART" "$HEADER_PART" "$key_hex" ||
        die "Failed to back up LUKS2 header"

    luks_uuid="$(sudo_n cryptsetup luksUUID "$IMAGE_PART")" ||
        die "Cannot read LUKS2 UUID"
    luks_uuid="${luks_uuid//$'\r'/}"
    luks_uuid="${luks_uuid//$'\n'/}"
    [[ -n "$luks_uuid" ]] || die "Empty LUKS2 UUID for ${IMAGE_PART}"

    image_size="$(stat -c '%s' -- "$IMAGE_PART")" || die "Cannot get size of LUKS2 image"
    image_sha="$(sha256_of_file "$IMAGE_PART")" || die "Cannot compute sha256 of LUKS2 image"
    header_size="$(stat -c '%s' -- "$HEADER_PART")" || die "Cannot get size of LUKS2 header backup"
    header_sha="$(sha256_of_file "$HEADER_PART")" || die "Cannot compute sha256 of LUKS2 header backup"

    write_key_bundle "$BUNDLE_TMP" "$repack_datetime" \
        "$image_name" "$image_size" "$image_sha" \
        "$luks_uuid" "$key_hex" ||
        die "Failed to write key bundle"

    local -a recipient_args=()
    local fpr
    for fpr in "${GPG_RECIPIENTS[@]}"; do
        recipient_args+=(--recipient "$fpr")
    done
    log_info "Encrypting key bundle for ${#GPG_RECIPIENTS[@]} GPG recipient(s)..."
    if ! gpg --batch --yes --quiet --trust-model always \
        --encrypt "${recipient_args[@]}" \
        --compress-algo=none \
        --output "$KEY_PART" < "$BUNDLE_TMP"; then
        die "Failed to encrypt key bundle"
    fi
    chmod 600 -- "$KEY_PART" || die "Cannot set permissions on key bundle"
    [[ -s "$KEY_PART" ]] || die "Encrypted key bundle is empty: $KEY_PART"

    key_size="$(stat -c '%s' -- "$KEY_PART")" || die "Cannot get size of key bundle"
    key_sha="$(sha256_of_file "$KEY_PART")" || die "Cannot compute sha256 of key bundle"

    log_info "Verifying new LUKS2 image..."
    verify_luks_image "$IMAGE_PART" "$key_hex" "$KEY_PART" "$BUNDLE_TMP" "$mapper" ||
        die "Verification of new LUKS2 image failed"

    for final_path in "$image_final" "$key_final" "$header_final"; do
        [[ -e "$final_path" ]] && die "New archive already exists: $final_path"
    done

    mv -f -- "$IMAGE_PART" "$image_final" || die "Cannot move LUKS2 image to final path: $image_final"
    IMAGE_PART=""
    PUBLISHED_FILES+=("$image_final")
    mv -f -- "$KEY_PART" "$key_final" || die "Cannot move key bundle to final path: $key_final"
    KEY_PART=""
    PUBLISHED_FILES+=("$key_final")
    mv -f -- "$HEADER_PART" "$header_final" || die "Cannot move LUKS2 header backup to final path: $header_final"
    HEADER_PART=""
    PUBLISHED_FILES+=("$header_final")

    sync "$image_final" 2>/dev/null || log_warn "sync failed for $image_final"
    sync "$key_final" 2>/dev/null || log_warn "sync failed for $key_final"
    sync "$header_final" 2>/dev/null || log_warn "sync failed for $header_final"

    write_manifest_image "$repack_datetime" \
        "$image_name" "$image_size" "$image_sha" \
        "$key_name" "$key_size" "$key_sha" \
        "$header_name" "$header_size" "$header_sha"
    commit_manifest

    local delete_failed=0
    local old_file
    for old_file in "${MANIFEST_FILES[@]}"; do
        log_info "Removing source archive: $old_file"
        if ! rm -f -- "${TARGET_DIR}/${old_file}"; then
            log_warn "Failed to remove source archive: ${TARGET_DIR}/${old_file}"
            delete_failed=1
        fi
    done
    if ! remove_snar_files; then
        delete_failed=1
    fi

    log_info "Done: ${image_final} (${image_size} bytes, removed ${#MANIFEST_FILES[@]} source archive(s))"
    if ((delete_failed)); then
        log_error "Some source files could not be removed; see warnings above"
        return 1
    fi
    return 0
}

main "$@"
