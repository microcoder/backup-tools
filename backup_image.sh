#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# Runtime state
PASSWORD=""
IMAGE=""
KEY_FILE=""
HEADER_FILE=""
DEST=""
MOUNT_POINT=""
UNMOUNT_POINT=""
MODE=""
FORCE=0
CREATED_MOUNTPOINT=""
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

remove_created_mountpoint() {
    local dir="$1"
    [[ -n "$dir" && -d "$dir" ]] || return 0
    if rmdir -- "$dir" 2>/dev/null; then
        return 0
    fi
    if [[ -n "$PASSWORD" ]]; then
        printf '%s\n' "$PASSWORD" |
            sudo --stdin --prompt='' -- rmdir -- "$dir" >/dev/null 2>&1 || true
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
    if [[ -n "$CREATED_MOUNTPOINT" && -d "$CREATED_MOUNTPOINT" ]]; then
        remove_created_mountpoint "$CREATED_MOUNTPOINT"
        CREATED_MOUNTPOINT=""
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
Usage: backup_image.sh [OPTIONS] IMAGE [MOUNTPOINT]
       backup_image.sh [OPTIONS] --extract DEST IMAGE
       backup_image.sh [OPTIONS] --list IMAGE
       backup_image.sh --unmount MOUNTPOINT

Mount (default), list, extract, or unmount a system backup image
(backup_system_..._full.squashfs.luks.img). The key bundle
(*.squashfs.key.gpg) must be next to IMAGE; the LUKS2 header backup
(*.squashfs.luks-header) is used if the image header is damaged.

The image size and SHA-256 are verified against the key bundle before
opening. The LUKS2 image is always opened read-only.

Modes:
  (default)             Mount IMAGE read-only at MOUNTPOINT. The LUKS mapper
                        stays open while mounted; use --unmount to unmount
                        and close it
  -m, --mount DIR       Same as default, with the mount point given as an
                        option (IMAGE is the only positional argument)
  -x, --extract DEST    Extract IMAGE into DEST (must be absent or empty)
  -l, --list            List files in IMAGE without extracting
  -u, --unmount DIR     Unmount DIR and close its LUKS mapper

Options:
  -f, --force           On SHA-256/size or LUKS UUID mismatch, or a damaged
                        LUKS2 header, skip the refusal and try a read-only
                        salvage (uses the header backup when needed)
  -h, --help            Show this help and exit

Examples:
  backup_image.sh IMAGE /mnt/backup
  backup_image.sh --unmount /mnt/backup
  backup_image.sh --list IMAGE
  backup_image.sh --extract /mnt/restore IMAGE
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
    for cmd in date realpath sha256sum; do
        require_command "$cmd" coreutils
    done
    require_command sudo sudo
    require_command cryptsetup cryptsetup

    case "$MODE" in
        unmount)
            require_command umount util-linux
            ;;
        mount)
            for cmd in basename mkdir ls stat; do
                require_command "$cmd" coreutils
            done
            require_command mount util-linux
            ;;
        extract)
            for cmd in basename mkdir ls stat; do
                require_command "$cmd" coreutils
            done
            require_command unsquashfs squashfs-tools
            require_command sh coreutils
            ;;
        list)
            for cmd in basename ls stat; do
                require_command "$cmd" coreutils
            done
            require_command unsquashfs squashfs-tools
            ;;
    esac
}

set_mode() {
    local new_mode="$1"
    if [[ -n "$MODE" && "$MODE" != "$new_mode" ]]; then
        die "Conflicting operation modes: $MODE and $new_mode (use --help)"
    fi
    MODE="$new_mode"
}

require_option_arg() {
    local opt="$1"
    (($# >= 2)) || die "Option $opt requires an argument (use --help)"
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
                set_mode list
                shift
                ;;
            -f|--force)
                FORCE=1
                shift
                ;;
            -m|--mount)
                require_option_arg "$@"
                shift
                set_mode mount
                MOUNT_POINT="$1"
                shift
                ;;
            --mount=*)
                set_mode mount
                MOUNT_POINT="${1#--mount=}"
                [[ -n "$MOUNT_POINT" ]] ||
                    die "Option --mount requires an argument (use --help)"
                shift
                ;;
            -x|--extract)
                require_option_arg "$@"
                shift
                set_mode extract
                DEST="$1"
                shift
                ;;
            --extract=*)
                set_mode extract
                DEST="${1#--extract=}"
                [[ -n "$DEST" ]] ||
                    die "Option --extract requires an argument (use --help)"
                shift
                ;;
            -u|--unmount)
                require_option_arg "$@"
                shift
                set_mode unmount
                UNMOUNT_POINT="$1"
                shift
                ;;
            --unmount=*)
                set_mode unmount
                UNMOUNT_POINT="${1#--unmount=}"
                [[ -n "$UNMOUNT_POINT" ]] ||
                    die "Option --unmount requires an argument (use --help)"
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

    if [[ -z "$MODE" ]]; then
        MODE="mount"
    fi

    case "$MODE" in
        unmount)
            ((${#positional[@]} == 0)) ||
                die "--unmount does not accept positional arguments (use --help)"
            [[ -n "$UNMOUNT_POINT" ]] ||
                die "--unmount requires MOUNTPOINT (use --help)"
            ;;
        list)
            ((${#positional[@]} == 1)) ||
                die "--list requires exactly one IMAGE argument (use --help)"
            IMAGE="${positional[0]}"
            ;;
        extract)
            ((${#positional[@]} == 1)) ||
                die "--extract requires DEST and exactly one IMAGE argument (use --help)"
            [[ -n "$DEST" ]] || die "--extract requires DEST (use --help)"
            IMAGE="${positional[0]}"
            ;;
        mount)
            if [[ -n "$MOUNT_POINT" ]]; then
                ((${#positional[@]} == 1)) ||
                    die "--mount requires exactly one IMAGE argument (use --help)"
                IMAGE="${positional[0]}"
            else
                ((${#positional[@]} == 2)) ||
                    die "Expected IMAGE and MOUNTPOINT arguments (use --help)"
                IMAGE="${positional[0]}"
                MOUNT_POINT="${positional[1]}"
            fi
            ;;
    esac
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

mapper_name_for_mountpoint() {
    local point="$1"
    local hash
    hash="$(printf '%s' "$point" | sha256sum)"
    hash="${hash%% *}"
    printf 'backup-image-%s\n' "${hash:0:16}"
}

ensure_mountpoint() {
    if [[ -d "$MOUNT_POINT" ]]; then
        return 0
    fi
    if mkdir -p -- "$MOUNT_POINT" 2>/dev/null; then
        CREATED_MOUNTPOINT="$MOUNT_POINT"
        return 0
    fi
    if sudo --non-interactive -- mkdir -p -- "$MOUNT_POINT"; then
        CREATED_MOUNTPOINT="$MOUNT_POINT"
        return 0
    fi
    return 1
}

mount_image() {
    local mapper="$1"

    if ! ensure_mountpoint; then
        log_error "Cannot create mount point: $MOUNT_POINT"
        return 1
    fi

    if ! sudo --non-interactive -- mount -t squashfs -o ro,nosuid,nodev -- \
        "/dev/mapper/$mapper" "$MOUNT_POINT"; then
        log_error "Failed to mount SquashFS image at: $MOUNT_POINT"
        return 1
    fi

    # Keep the mount and its LUKS mapper alive after this script exits.
    LUKS_OPEN=0
    MAPPER_NAME=""
    CREATED_MOUNTPOINT=""

    log_info "Mounted image read-only at: $MOUNT_POINT"
    log_info "LUKS mapper: /dev/mapper/$mapper"
    log_info "Unmount and close LUKS with: $(basename -- "$0") --unmount $MOUNT_POINT"
    return 0
}

unmount_image() {
    UNMOUNT_POINT="$(realpath -m -- "$UNMOUNT_POINT" 2>/dev/null || true)"
    [[ -n "$UNMOUNT_POINT" ]] || die "Invalid mount point path"
    [[ "$UNMOUNT_POINT" != "/" ]] || die "Refusing to unmount /"

    get_sudo_password

    local mapper umount_ok=0 close_ok=0
    mapper="$(mapper_name_for_mountpoint "$UNMOUNT_POINT")"

    if sudo --non-interactive -- umount -- "$UNMOUNT_POINT"; then
        umount_ok=1
        log_info "Unmounted: $UNMOUNT_POINT"
    else
        log_warn "Failed to unmount $UNMOUNT_POINT (it may not be mounted)"
    fi

    if close_mapper "$mapper"; then
        close_ok=1
        log_info "Closed LUKS mapper: $mapper"
    else
        log_warn "Failed to close LUKS mapper (not open?): $mapper"
    fi

    if ((umount_ok && close_ok)); then
        log_info "Unmounted image: $UNMOUNT_POINT"
        return 0
    fi
    if ((!umount_ok && close_ok)); then
        log_warn "Mount point was not mounted; closed leftover LUKS mapper: $mapper"
        return 0
    fi
    if ((umount_ok && !close_ok)); then
        log_error "Unmounted $UNMOUNT_POINT but failed to close LUKS mapper: $mapper"
        return 1
    fi
    log_error "Nothing unmounted and no LUKS mapper closed: $UNMOUNT_POINT"
    return 1
}

main() {
    parse_args "$@"
    check_dependencies

    if [[ "$MODE" == "unmount" ]]; then
        if unmount_image; then
            return 0
        else
            return 1
        fi
    fi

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

    if [[ "$MODE" == "extract" ]]; then
        DEST="$(realpath -m -- "$DEST" 2>/dev/null || true)"
        [[ -n "$DEST" ]] || die "Invalid destination path"
        [[ "$DEST" != "/" ]] || die "Refusing to extract directly into /; choose an empty directory"
        if [[ -e "$DEST" ]]; then
            [[ -d "$DEST" ]] || die "Destination exists and is not a directory: $DEST"
            [[ -z "$(ls -A -- "$DEST")" ]] || die "Destination directory is not empty: $DEST"
        fi
    elif [[ "$MODE" == "mount" ]]; then
        MOUNT_POINT="$(realpath -m -- "$MOUNT_POINT" 2>/dev/null || true)"
        [[ -n "$MOUNT_POINT" ]] || die "Invalid mount point path"
        [[ "$MOUNT_POINT" != "/" ]] || die "Refusing to mount image at /; choose another directory"
        if [[ -e "$MOUNT_POINT" ]]; then
            [[ -d "$MOUNT_POINT" ]] || die "Mount point exists and is not a directory: $MOUNT_POINT"
            [[ -z "$(ls -A -- "$MOUNT_POINT")" ]] || die "Mount point directory is not empty: $MOUNT_POINT"
        fi
    fi

    get_sudo_password
    check_image_header "$IMAGE"

    local mapper
    if [[ "$MODE" == "mount" ]]; then
        mapper="$(mapper_name_for_mountpoint "$MOUNT_POINT")"
    else
        mapper="backup-image-$$-${RANDOM}"
    fi
    if ! open_image "$IMAGE" "$mapper"; then
        die "Failed to open LUKS2 image read-only: $IMAGE"
    fi

    if [[ "$MODE" == "mount" ]]; then
        if mount_image "$mapper"; then
            return 0
        else
            return 1
        fi
    fi

    if [[ "$MODE" == "extract" ]] && [[ ! -e "$DEST" ]]; then
        mkdir -p -- "$DEST" || die "Cannot create destination directory: $DEST"
    fi

    local rc=0
    if [[ "$MODE" == "list" ]]; then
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
            log_info "Extracted image to: $DEST"
        fi
    fi

    if ! close_mapper "$mapper"; then
        log_error "Failed to close LUKS2 mapper: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    if ((rc == 0)); then
        if [[ "$MODE" == "list" ]]; then
            log_info "Listed image: $IMAGE"
        fi
    fi
    return "$rc"
}

main "$@"
