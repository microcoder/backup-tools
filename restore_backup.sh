#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# Runtime state
PASSWORD=""
IMAGE=""
KEY_FILE=""
HEADER_FILE=""
DEST=""
LIST_MODE=0
FORCE=0
MAPPER_NAME=""
LUKS_OPEN=0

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

die() {
    log_error "$*"
    exit 1
}

close_mapper() {
    local mapper="$1"
    [[ -n "$mapper" ]] || return 0
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' -- cryptsetup close "$mapper" >/dev/null 2>&1 ||
            sudo --non-interactive -- cryptsetup close "$mapper" >/dev/null 2>&1
    else
        sudo --non-interactive -- cryptsetup close "$mapper" >/dev/null 2>&1
    fi
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP

    if ((LUKS_OPEN)) && [[ -n "$MAPPER_NAME" ]]; then
        close_mapper "$MAPPER_NAME" || true
        LUKS_OPEN=0
        MAPPER_NAME=""
    fi
    unset PASSWORD KEY_HEX BUNDLE_IMAGE_SIZE BUNDLE_IMAGE_SHA BUNDLE_LUKS_UUID 2>/dev/null || true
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
Usage: restore_backup.sh [OPTIONS] IMAGE [DEST]

List or extract a system backup image
(backup_system_..._full.squashfs.luks.img). The key bundle
(*.squashfs.key.gpg) must be next to IMAGE; the LUKS2 header backup
(*.squashfs.luks-header) is used if the image header is damaged.

The image size and SHA-256 are verified against the key bundle before
opening. The LUKS2 image is always opened read-only.

Options:
  -l, --list            List files in the image instead of extracting
  -f, --force           On SHA-256/size or LUKS UUID mismatch, or a damaged
                        LUKS2 header, skip the refusal and try a read-only
                        salvage (uses the header backup when needed)
  -h, --help            Show this help and exit

IMAGE is the .squashfs.luks.img path. DEST is the extraction directory
(required unless --list is used; it must be absent or empty).
EOF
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
    for cmd in date realpath basename mkdir ls stat sha256sum; do
        require_command "$cmd" coreutils
    done
    require_command gpg gnupg
    require_command sudo sudo
    require_command cryptsetup cryptsetup
    require_command unsquashfs squashfs-tools
    require_command sh bash
}

parse_args() {
    local -a positional=()
    while (($#)); do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -l|--list)
                LIST_MODE=1
                shift
                ;;
            -f|--force)
                FORCE=1
                shift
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

    if ((LIST_MODE)); then
        ((${#positional[@]} == 1)) || die "--list requires exactly one IMAGE argument (use --help)"
        IMAGE="${positional[0]}"
    else
        ((${#positional[@]} == 2)) || die "Expected IMAGE and DEST arguments (use --help)"
        IMAGE="${positional[0]}"
        DEST="${positional[1]}"
    fi
}

get_sudo_password() {
    PASSWORD=""
    if ! IFS= read -rsp "Password for sudo: " -t 30 PASSWORD; then
        echo ""
        die "Password input failed (timeout, EOF or Ctrl+D)"
    fi
    echo ""
    [[ -n "$PASSWORD" ]] || die "Empty password is not allowed"

    sudo -k >/dev/null 2>&1 || true
    if ! printf '%s\n' "$PASSWORD" |
        sudo --stdin --prompt='' --validate >/dev/null 2>&1; then
        PASSWORD=""
        die "Wrong sudo password"
    fi
}

read_key_bundle() {
    local key_file="$1"
    local expected_image="$2"
    local line key value
    local -A meta=()

    local bundle
    if ! bundle="$(gpg --quiet --decrypt "$key_file")"; then
        die "Failed to decrypt key bundle: $key_file (is a private recipient GPG key available?)"
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        [[ "$line" == *=* ]] || die "Malformed key bundle line: $line"
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            format|created|image|image_size|image_sha256|luks_uuid|key_hex) ;;
            *) die "Unknown key bundle field: $key" ;;
        esac
        [[ -z "${meta[$key]+x}" ]] || die "Duplicate key bundle field: $key"
        meta["$key"]="$value"
    done <<< "$bundle"
    unset bundle

    for key in format created image image_size image_sha256 luks_uuid key_hex; do
        [[ -n "${meta[$key]:-}" ]] || die "Key bundle is missing field: $key"
    done
    [[ "${meta[format]}" == "squashfs-luks-key-v1" ]] ||
        die "Unsupported key bundle format: ${meta[format]}"
    [[ "${meta[image]}" == "$expected_image" ]] ||
        die "Key bundle is for a different image: ${meta[image]} (expected ${expected_image})"
    [[ "${meta[image_size]}" =~ ^[0-9]+$ && "${meta[image_size]}" -gt 0 ]] ||
        die "Invalid image_size in key bundle: ${meta[image_size]}"
    [[ "${meta[image_sha256]}" =~ ^[0-9a-fA-F]{64}$ ]] ||
        die "Invalid image_sha256 in key bundle: ${meta[image_sha256]}"
    [[ "${meta[luks_uuid]}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] ||
        die "Invalid luks_uuid in key bundle: ${meta[luks_uuid]}"
    [[ "${meta[key_hex]}" =~ ^[0-9a-f]{64}$ ]] ||
        die "Invalid key_hex in key bundle"

    BUNDLE_IMAGE_SIZE="${meta[image_size]}"
    BUNDLE_IMAGE_SHA="${meta[image_sha256],,}"
    BUNDLE_LUKS_UUID="${meta[luks_uuid],,}"
    KEY_HEX="${meta[key_hex]}"
    unset 'meta[key_hex]'
}

verify_image_integrity() {
    local image="$1"
    local actual_size actual_sha
    local mismatch=0 details=""

    actual_size="$(stat -c '%s' -- "$image")" || die "Cannot get image size: $image"
    if [[ "$actual_size" != "$BUNDLE_IMAGE_SIZE" ]]; then
        mismatch=1
        details="size mismatch (bundle=${BUNDLE_IMAGE_SIZE}, actual=${actual_size})"
    fi

    actual_sha="$(sha256sum -- "$image")" ||
        die "Cannot compute SHA-256 of image: $image"
    actual_sha="${actual_sha%% *}"
    if [[ "${actual_sha,,}" != "$BUNDLE_IMAGE_SHA" ]]; then
        mismatch=1
        [[ -n "$details" ]] && details+="; "
        details+="SHA-256 mismatch (bundle=${BUNDLE_IMAGE_SHA}, actual=${actual_sha,,})"
    fi

    if ((mismatch)); then
        if ((FORCE)); then
            log_warn "Image integrity check failed: ${details}"
            log_warn "Continuing in read-only salvage mode (--force)"
        else
            die "Image integrity check failed: ${details} (use --force for a read-only salvage attempt)"
        fi
    fi
}

check_image_header() {
    local image="$1"
    local actual_uuid

    HEADER_MODE="embedded"
    if actual_uuid="$(sudo --non-interactive -- cryptsetup luksUUID "$image" 2>/dev/null)"; then
        actual_uuid="${actual_uuid//$'\r'/}"
        actual_uuid="${actual_uuid//$'\n'/}"
        if [[ "${actual_uuid,,}" != "$BUNDLE_LUKS_UUID" ]]; then
            if ((FORCE)); then
                log_warn "LUKS UUID mismatch (bundle=${BUNDLE_LUKS_UUID}, actual=${actual_uuid,,}); continuing in salvage mode"
            else
                die "LUKS UUID mismatch (bundle=${BUNDLE_LUKS_UUID}, actual=${actual_uuid,,})"
            fi
        fi
        return 0
    fi

    if ((FORCE)); then
        if [[ -f "$HEADER_FILE" && -r "$HEADER_FILE" ]]; then
            log_warn "Image LUKS header is damaged or invalid; trying header backup: $HEADER_FILE"
            HEADER_MODE="backup"
            return 0
        fi
        die "Image LUKS header is damaged and header backup is missing: $HEADER_FILE"
    fi
    die "Cannot read LUKS UUID from image (header damaged? try --force to use the header backup): $image"
}

open_luks_readonly() {
    local image="$1" mapper="$2" header="${3:-}"
    local -a header_args=()

    if [[ -n "$header" ]]; then
        header_args=(--header "$header")
    fi
    printf '%s' "$KEY_HEX" | sudo --non-interactive -- cryptsetup open \
        --readonly "${header_args[@]}" --key-file - "$image" "$mapper"
}

open_image() {
    local image="$1" mapper="$2"

    if [[ "$HEADER_MODE" == "backup" ]]; then
        open_luks_readonly "$image" "$mapper" "$HEADER_FILE" || return 1
    else
        if open_luks_readonly "$image" "$mapper"; then
            :
        elif ((FORCE)) && [[ -f "$HEADER_FILE" && -r "$HEADER_FILE" ]]; then
            log_warn "Could not open image with its embedded LUKS header; trying header backup: $HEADER_FILE"
            open_luks_readonly "$image" "$mapper" "$HEADER_FILE" || return 1
        else
            return 1
        fi
    fi
    LUKS_OPEN=1
    MAPPER_NAME="$mapper"
    return 0
}

main() {
    parse_args "$@"
    check_dependencies

    [[ -f "$IMAGE" && -r "$IMAGE" ]] || die "Image not found or not readable: $IMAGE"
    IMAGE="$(realpath -- "$IMAGE")" || die "Cannot resolve image path"
    [[ "$IMAGE" == *.luks.img ]] ||
        die "Image name must end with .luks.img: $IMAGE"
    local base="${IMAGE%.luks.img}"
    KEY_FILE="${base}.key.gpg"
    HEADER_FILE="${base}.luks-header"
    [[ -f "$KEY_FILE" && -r "$KEY_FILE" ]] || die "Key bundle not found or not readable: $KEY_FILE"

    read_key_bundle "$KEY_FILE" "$(basename -- "$IMAGE")"
    verify_image_integrity "$IMAGE"

    if ((!LIST_MODE)); then
        DEST="$(realpath -m -- "$DEST" 2>/dev/null || true)"
        [[ -n "$DEST" ]] || die "Invalid destination path"
        [[ "$DEST" != "/" ]] || die "Refusing to extract directly into /; choose an empty directory"
        if [[ -e "$DEST" ]]; then
            [[ -d "$DEST" ]] || die "Destination exists and is not a directory: $DEST"
            [[ -z "$(ls -A -- "$DEST")" ]] || die "Destination directory is not empty: $DEST"
        fi
    fi

    get_sudo_password
    check_image_header "$IMAGE"

    local mapper="backup-restore-$$-${RANDOM}"
    if ! open_image "$IMAGE" "$mapper"; then
        die "Failed to open LUKS2 image read-only: $IMAGE"
    fi

    if ((!LIST_MODE)) && [[ ! -e "$DEST" ]]; then
        mkdir -p -- "$DEST" || die "Cannot create destination directory: $DEST"
    fi

    local rc=0
    if ((LIST_MODE)); then
        if ! sudo --non-interactive -- unsquashfs -ll "/dev/mapper/$mapper"; then
            log_warn "Failed to list SquashFS filesystem"
            rc=1
        fi
    else
        # sudo normally applies its own umask; clear it inside the child so
        # unsquashfs restores the exact file modes stored in SquashFS.
        if ! sudo --non-interactive -- sh -c \
            'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
            sh "$DEST" "/dev/mapper/$mapper"; then
            if ((FORCE)); then
                log_warn "Salvage extraction was incomplete; partially restored files are in: $DEST"
            else
                log_error "Failed to extract image to: $DEST"
            fi
            rc=1
        else
            log_info "Restored image to: $DEST"
        fi
    fi

    if ! close_mapper "$mapper"; then
        log_error "Failed to close LUKS2 mapper: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    if ((rc == 0)); then
        if ((LIST_MODE)); then
            log_info "Listed image: $IMAGE"
        fi
    fi
    return "$rc"
}

main "$@"
