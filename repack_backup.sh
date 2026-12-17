#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ---------------------------------------------------------------------------
# Configuration (can be overridden through environment variables)
# ---------------------------------------------------------------------------
BACKUP_DIR="${BACKUP_DIR:-/mnt/data1/@archive/backups}"
GPG_KEY_UID="${BACKUP_GPG_UID:-Backup Key <backup@localhost>}"
GPG_KEY_FPR="${BACKUP_GPG_KEY:-}"
ZSTD_SYSTEM_LEVEL="${ZSTD_SYSTEM_LEVEL:-19}"
ZSTD_THREADS="${ZSTD_THREADS:-0}"
BACKUP_SKIP_VERIFY="${BACKUP_SKIP_VERIFY:-0}"

# Runtime state
PASSWORD=""
TARGET_DIR=""
STAGING_DIR=""
NEW_PART=""
MANIFEST_TMP=""

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log_info() {
    printf '[%s] [INFO] %s\n' "$(timestamp)" "$*"
}

log_warn() {
    printf '[%s] [WARN] %s\n' "$(timestamp)" "$*" >&2
}

log_error() {
    printf '[%s] [ERROR] %s\n' "$(timestamp)" "$*" >&2
}

die() {
    log_error "$*"
    exit 1
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP

    if [[ -n "$NEW_PART" && -e "$NEW_PART" ]]; then
        rm -f -- "$NEW_PART" 2>/dev/null || true
    fi
    if [[ -n "$MANIFEST_TMP" && -e "$MANIFEST_TMP" ]]; then
        rm -f -- "$MANIFEST_TMP" 2>/dev/null || true
    fi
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
manifest.txt into one new full archive. Old chain files and .snar are deleted
only after the new archive is created and verified.

DIRECTORY defaults to the current directory (usually .../YYYY.MM/system).

Options:
  -h, --help            Show this help and exit

Environment:
  BACKUP_DIR            Backup root (default: /mnt/data1/@archive/backups)
  BACKUP_GPG_UID        GPG key UID (default: Backup Key <backup@localhost>)
  BACKUP_GPG_KEY        GPG key fingerprint override
  ZSTD_SYSTEM_LEVEL     zstd level for the new archive (default: 19)
  ZSTD_THREADS          zstd threads, 0 = auto (default: 0)
  BACKUP_SKIP_VERIFY=1  Skip decrypt verification of the new archive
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

require_command() {
    local cmd="$1"
    local pkg="${2:-$1}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
    fi
}

check_dependencies() {
    local cmd
    for cmd in date realpath mktemp cp mv rm chmod mkdir sync stat sha256sum; do
        require_command "$cmd" coreutils
    done
    require_command awk gawk
    require_command find findutils
    require_command tar tar
    require_command zstd zstd
    require_command gpg gnupg
    require_command sudo sudo
    require_command bash bash
}

gpg_key_usable() {
    local ref="$1"
    gpg --batch --with-colons --list-secret-keys "$ref" 2>/dev/null |
        awk -F: '$1=="sec" || $1=="ssb" { if ($12 ~ /[eE]/) found=1 } END { exit(found ? 0 : 1) }'
}

gpg_encryption_fpr() {
    local ref="$1"
    gpg --batch --with-colons --list-secret-keys "$ref" 2>/dev/null |
        awk -F: '
            $1=="sec" || $1=="ssb" { enc = ($12 ~ /[eE]/); next }
            $1=="fpr" && enc { print $10; exit }
        '
}

resolve_gpg_key() {
    local ref="${GPG_KEY_FPR:-$GPG_KEY_UID}"
    if ! gpg_key_usable "$ref"; then
        die "GPG key not found or has no encryption capability: $ref"
    fi
    GPG_KEY_FPR="$(gpg_encryption_fpr "$ref")"
    [[ -n "$GPG_KEY_FPR" ]] || die "Cannot determine encryption key fingerprint for GPG key: $ref"
    log_info "Using GPG key: ${ref} (${GPG_KEY_FPR})"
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
    printf '%s\n' "$PASSWORD" |
        sudo --stdin --prompt='' --validate >/dev/null 2>&1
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

write_manifest_full() {
    local mpath="${TARGET_DIR}/manifest.txt"
    local filename="$1"
    local created="$2"
    local size="$3"
    local sha="$4"
    local header=$'# type\tfilename\tcreated\tsize_bytes\tsha256'

    MANIFEST_TMP="$(mktemp "${TARGET_DIR}/.manifest.XXXXXX")" || die "Cannot create temporary manifest"
    {
        printf '%s\n' "$header"
        printf '%s\t%s\t%s\t%s\t%s\n' "full" "$filename" "$created" "$size" "$sha"
    } > "$MANIFEST_TMP" || die "Cannot write temporary manifest"
    mv -f -- "$MANIFEST_TMP" "$mpath" || die "Cannot replace manifest: $mpath"
    MANIFEST_TMP=""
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

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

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
    resolve_gpg_key
    load_and_verify_manifest

    local full_count=0
    local type
    for type in "${MANIFEST_TYPES[@]}"; do
        [[ "$type" == "full" ]] && full_count=$((full_count + 1))
    done
    log_info "Loaded manifest: ${#MANIFEST_FILES[@]} archive(s) (full: ${full_count}, inc: $((${#MANIFEST_FILES[@]} - full_count)))"

    get_sudo_password

    STAGING_DIR="$(mktemp -d "${backup_real}/.tmp-repack-XXXXXX")" ||
        die "Cannot create staging directory under ${backup_real}"
    local extract_dir="${STAGING_DIR}/extract"
    mkdir -p -- "$extract_dir" || die "Cannot create extraction directory"
    chmod 700 -- "$STAGING_DIR" "$extract_dir" || die "Cannot set permissions on staging directory"

    local i archive
    for i in "${!MANIFEST_FILES[@]}"; do
        archive="${TARGET_DIR}/${MANIFEST_FILES[$i]}"
        log_info "Extracting ${MANIFEST_TYPES[$i]}: ${MANIFEST_FILES[$i]}"
        sudo_validate || die "sudo authentication failed"
        set +e
        gpg --quiet --decrypt "$archive" |
            zstd --decompress --stdout |
            sudo --non-interactive -- tar \
                --numeric-owner --same-owner \
                --xattrs --xattrs-include='*' --acls \
                --listed-incremental=/dev/null \
                -xpf - -C "$extract_dir"
        local -a ps=("${PIPESTATUS[@]}")
        set -e
        if ((${ps[0]:-1} != 0 || ${ps[1]:-1} != 0 || ${ps[2]:-1} != 0)); then
            die "Failed to extract ${MANIFEST_FILES[$i]} (gpg=${ps[0]:-1}, zstd=${ps[1]:-1}, tar/sudo=${ps[2]:-1})"
        fi
    done

    local repack_datetime new_name new_final
    repack_datetime="$(date '+%Y.%m.%d-%H%M%S')"
    new_name="backup_system_${repack_datetime}_full.tar.zst.gpg"
    new_final="${TARGET_DIR}/${new_name}"
    [[ -e "$new_final" ]] && die "New archive already exists: $new_final"
    NEW_PART="${TARGET_DIR}/.${new_name}.part"

    log_info "Creating new full archive: $new_final"
    sudo_validate || die "sudo authentication failed"
    set +e
    sudo --non-interactive -- tar \
        --create --numeric-owner \
        --xattrs --xattrs-include='*' --acls --sparse \
        -C "$extract_dir" -f - . |
        zstd --threads="$ZSTD_THREADS" "-${ZSTD_SYSTEM_LEVEL}" |
        gpg --batch --yes --trust-model always \
            --encrypt --recipient "$GPG_KEY_FPR" \
            --compress-algo=none \
            --output "$NEW_PART"
    local -a create_ps=("${PIPESTATUS[@]}")
    set -e
    if ((${create_ps[0]:-1} != 0 || ${create_ps[1]:-1} != 0 || ${create_ps[2]:-1} != 0)); then
        die "Failed to create new full archive (tar/sudo=${create_ps[0]:-1}, zstd=${create_ps[1]:-1}, gpg=${create_ps[2]:-1})"
    fi

    if [[ "$BACKUP_SKIP_VERIFY" != "1" ]]; then
        log_info "Verifying new archive (GnuPG may ask for the key passphrase)..."
        set +e
        gpg --quiet --decrypt "$NEW_PART" | zstd --test --quiet
        local -a verify_ps=("${PIPESTATUS[@]}")
        set -e
        if ((${verify_ps[0]:-1} != 0 || ${verify_ps[1]:-1} != 0)); then
            die "Verification of new archive failed (gpg=${verify_ps[0]:-1}, zstd=${verify_ps[1]:-1})"
        fi
    fi

    if [[ -e "$new_final" ]]; then
        die "New archive already exists: $new_final"
    fi
    mv -f -- "$NEW_PART" "$new_final" || die "Cannot move new archive to final path: $new_final"
    NEW_PART=""
    sync "$new_final" 2>/dev/null || log_warn "sync failed for $new_final"

    local new_size new_sha
    new_size="$(stat -c '%s' -- "$new_final")" || die "Cannot get size of $new_final"
    new_sha="$(sha256_of_file "$new_final")" || die "Cannot compute sha256 of $new_final"
    [[ -n "$new_sha" ]] || die "Empty sha256 for $new_final"
    write_manifest_full "$new_name" "$repack_datetime" "$new_size" "$new_sha"

    local delete_failed=0
    local old_file
    for old_file in "${MANIFEST_FILES[@]}"; do
        log_info "Removing old archive: $old_file"
        if ! rm -f -- "${TARGET_DIR}/${old_file}"; then
            log_warn "Failed to remove old archive: ${TARGET_DIR}/${old_file}"
            delete_failed=1
        fi
    done
    if ! remove_snar_files; then
        delete_failed=1
    fi

    log_info "Done: ${new_final} (${new_size} bytes, removed ${#MANIFEST_FILES[@]} old archive(s))"
    if ((delete_failed)); then
        log_error "Some old files could not be removed; see warnings above"
        return 1
    fi
    return 0
}

main "$@"
