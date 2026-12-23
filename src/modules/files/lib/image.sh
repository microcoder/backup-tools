# files mount/umount/list/extract actions

IMAGE=""
IMAGE_MODE=""
KEY_FILE=""
HEADER_FILE=""
KEY_HEX=""
BUNDLE_IMAGE_SIZE=""
BUNDLE_IMAGE_SHA=""
BUNDLE_LUKS_UUID=""
DEST=""
MOUNT_POINT=""
UMOUNT_POINT=""
CREATED_MOUNTPOINT=""
MAPPER_NAME=""
LUKS_OPEN=0
HEADER_MODE="embedded"

remove_created_mountpoint_image() {
    local dir="$1"
    [[ -n "$dir" && -d "$dir" ]] || return 0
    rmdir -- "$dir" 2>/dev/null || sudo_n rmdir -- "$dir" >/dev/null 2>&1 || true
}

cleanup_image() {
    local rc=$?
    trap - EXIT INT TERM HUP

    if ((LUKS_OPEN)) && [[ -n "$MAPPER_NAME" ]]; then
        close_mapper "$MAPPER_NAME" || true
        LUKS_OPEN=0
        MAPPER_NAME=""
    fi
    if [[ -n "$CREATED_MOUNTPOINT" && -d "$CREATED_MOUNTPOINT" ]]; then
        remove_created_mountpoint_image "$CREATED_MOUNTPOINT"
        CREATED_MOUNTPOINT=""
    fi
    unset KEY_HEX BUNDLE_IMAGE_SIZE BUNDLE_IMAGE_SHA BUNDLE_LUKS_UUID 2>/dev/null || true
    exit "$rc"
}

image_usage() {
    cat <<'EOF'
Usage:
  backup-tools files mount IMAGE MOUNTPOINT
  backup-tools files umount MOUNTPOINT
  backup-tools files list IMAGE
  backup-tools files extract IMAGE DEST

Option forms (--key=value preferred; --key value also accepted):
  backup-tools files mount --image=IMAGE --mountpoint=MOUNTPOINT
  backup-tools files umount --mountpoint=MOUNTPOINT
  backup-tools files list --image=IMAGE
  backup-tools files extract --image=IMAGE --destination=DEST

Work with a repacked files image. Encrypted images use the suffix
.squashfs.luks.img and require the matching .luks-key.gpg bundle (and
.luks-header backup for recovery). Plain images use the suffix
.squashfs.img and require no GPG keys or LUKS2 tools.

Commands:
  mount IMAGE MOUNTPOINT
      Mount IMAGE read-only at an empty directory.
  umount MOUNTPOINT
      Unmount MOUNTPOINT and close its LUKS mapper, if any.
  list IMAGE
      List files in IMAGE without extracting.
  extract IMAGE DEST
      Extract IMAGE into DEST (which must be absent or empty).

Options:
  -h, --help            Show this help and exit

Global options (before files):
  --dry-run             Show planned actions without changing files
EOF
}

parse_image_single_arg() {
    local action="$1"
    shift
    local -a positional=()
    while (($#)); do
        case "$1" in
            -h|--help)
                image_usage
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
                die_usage "Unknown option: $1 (use --help)"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done
    if ((${#positional[@]} != 1)); then
        die_usage "files ${action} requires exactly one argument (use --help)"
    fi
    if [[ "$action" == "umount" ]]; then
        UMOUNT_POINT="${positional[0]}"
    else
        IMAGE="${positional[0]}"
    fi
}

parse_image_two_args() {
    local action="$1"
    shift
    local -a positional=()
    while (($#)); do
        case "$1" in
            -h|--help)
                image_usage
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
                die_usage "Unknown option: $1 (use --help)"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done
    if ((${#positional[@]} != 2)); then
        die_usage "files ${action} requires IMAGE and DEST/MOUNTPOINT arguments (use --help)"
    fi
    IMAGE="${positional[0]}"
    if [[ "$action" == "extract" ]]; then
        DEST="${positional[1]}"
    else
        MOUNT_POINT="${positional[1]}"
    fi
}

image_check_dependencies() {
    local action="$1"
    local cmd
    for cmd in date realpath sha256sum stat basename mkdir; do
        require_command "$cmd" coreutils
    done
    if needs_sudo; then
        require_command sudo sudo
    fi

    case "$action" in
        umount)
            require_command umount util-linux
            ;;
        mount)
            require_command mount util-linux
            ;;
        extract)
            require_command unsquashfs squashfs-tools
            require_command sh coreutils
            ;;
        list)
            require_command unsquashfs squashfs-tools
            ;;
    esac

    if [[ "$action" != "umount" && "$IMAGE_MODE" == "gpg" ]]; then
        require_command gpg gnupg
        require_command cryptsetup cryptsetup
    fi
}

resolve_image_and_mode() {
    [[ -f "$IMAGE" && -r "$IMAGE" ]] || die "Image not found or not readable: $IMAGE"
    IMAGE="$(realpath -- "$IMAGE")" || die "Cannot resolve image path"
    case "$IMAGE" in
        *.squashfs.luks.img)
            IMAGE_MODE="gpg"
            local base="${IMAGE%.squashfs.luks.img}"
            local sidecar_base="${base%_full}"
            KEY_FILE="${sidecar_base}.luks-key.gpg"
            HEADER_FILE="${sidecar_base}.luks-header"
            ;;
        *.squashfs.img)
            IMAGE_MODE="none"
            ;;
        *)
            die "Image name must end with .squashfs.luks.img or .squashfs.img: $IMAGE"
            ;;
    esac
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
        log_warn "Image integrity check failed: ${details}"
        log_warn "Continuing in read-only salvage mode"
    fi
}

check_image_header() {
    local image="$1"
    local actual_uuid

    HEADER_MODE="embedded"
    if actual_uuid="$(sudo_n cryptsetup luksUUID "$image" 2>/dev/null)"; then
        actual_uuid="${actual_uuid//$'\r'/}"
        actual_uuid="${actual_uuid//$'\n'/}"
        if [[ "${actual_uuid,,}" != "$BUNDLE_LUKS_UUID" ]]; then
            log_warn "LUKS UUID mismatch (bundle=${BUNDLE_LUKS_UUID}, actual=${actual_uuid,,}); continuing in read-only salvage mode"
        fi
        return 0
    fi

    if [[ -f "$HEADER_FILE" && -r "$HEADER_FILE" ]]; then
        log_warn "Image LUKS header is damaged or invalid; trying header backup: $HEADER_FILE"
        HEADER_MODE="backup"
        return 0
    fi
    die "Cannot read LUKS UUID from image and header backup is missing: $HEADER_FILE ($image)"
}

open_luks_readonly() {
    local image="$1" mapper="$2" header="${3:-}"
    local -a header_args=()

    if [[ -n "$header" ]]; then
        header_args=(--header "$header")
    fi
    printf '%s' "$KEY_HEX" | sudo_n cryptsetup open \
        --readonly "${header_args[@]}" --key-file - "$image" "$mapper"
}

open_image() {
    local image="$1" mapper="$2"

    if [[ "$HEADER_MODE" == "backup" ]]; then
        open_luks_readonly "$image" "$mapper" "$HEADER_FILE" || return 1
    else
        if open_luks_readonly "$image" "$mapper"; then
            :
        elif [[ -f "$HEADER_FILE" && -r "$HEADER_FILE" ]]; then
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
    if sudo_n mkdir -p -- "$MOUNT_POINT"; then
        CREATED_MOUNTPOINT="$MOUNT_POINT"
        return 0
    fi
    return 1
}

validate_image_destination() {
    if [[ "$IMAGE_MODE" == "gpg" ]]; then
        [[ -f "$KEY_FILE" && -r "$KEY_FILE" ]] ||
            die "Key bundle not found or not readable: $KEY_FILE"
    fi
    if [[ "$ACTION_FOR_IMAGE" == "extract" ]]; then
        DEST="$(realpath -m -- "$DEST" 2>/dev/null || true)"
        [[ -n "$DEST" ]] || die "Invalid destination path"
        [[ "$DEST" != "/" ]] || die "Refusing to extract directly into /; choose an empty directory"
        if [[ -e "$DEST" ]]; then
            [[ -d "$DEST" ]] || die "Destination exists and is not a directory: $DEST"
            [[ -z "$(ls -A -- "$DEST")" ]] || die "Destination directory is not empty: $DEST"
        fi
    elif [[ "$ACTION_FOR_IMAGE" == "mount" ]]; then
        MOUNT_POINT="$(realpath -m -- "$MOUNT_POINT" 2>/dev/null || true)"
        [[ -n "$MOUNT_POINT" ]] || die "Invalid mount point path"
        [[ "$MOUNT_POINT" != "/" ]] || die "Refusing to mount image at /; choose another directory"
        if [[ -e "$MOUNT_POINT" ]]; then
            [[ -d "$MOUNT_POINT" ]] || die "Mount point exists and is not a directory: $MOUNT_POINT"
            [[ -z "$(ls -A -- "$MOUNT_POINT")" ]] || die "Mount point directory is not empty: $MOUNT_POINT"
        fi
    fi
}

prepare_gpg_image_access() {
    log_info "Reading key bundle: $KEY_FILE"
    read_key_bundle "$KEY_FILE" "$(basename -- "$IMAGE")"
    log_info "Verifying image integrity (size and SHA-256): $IMAGE"
    verify_image_integrity "$IMAGE"
    check_image_header "$IMAGE"
}

mount_image_path() {
    validate_image_destination
    if ! ensure_mountpoint; then
        log_error "Cannot create mount point: $MOUNT_POINT"
        return 1
    fi

    if [[ "$IMAGE_MODE" == "none" ]]; then
        if ! sudo_n mount -t squashfs -o ro,nosuid,nodev -- "$IMAGE" "$MOUNT_POINT"; then
            log_error "Failed to mount SquashFS image at: $MOUNT_POINT"
            return 1
        fi
        CREATED_MOUNTPOINT=""
        log_info "Mounted image read-only at: $MOUNT_POINT"
        log_info "Unmount with: backup-tools files umount $MOUNT_POINT"
        return 0
    fi

    prepare_gpg_image_access
    local mapper
    mapper="$(mapper_name_for_mountpoint "$MOUNT_POINT")"
    log_info "Opening LUKS2 image read-only..."
    if ! open_image "$IMAGE" "$mapper"; then
        die "Failed to open LUKS2 image read-only: $IMAGE"
    fi
    if ! sudo_n mount -t squashfs -o ro,nosuid,nodev -- \
        "/dev/mapper/$mapper" "$MOUNT_POINT"; then
        log_error "Failed to mount SquashFS image at: $MOUNT_POINT"
        return 1
    fi

    LUKS_OPEN=0
    MAPPER_NAME=""
    CREATED_MOUNTPOINT=""
    log_info "Mounted image read-only at: $MOUNT_POINT"
    log_info "LUKS mapper: /dev/mapper/$mapper"
    log_info "Unmount and close LUKS with: backup-tools files umount $MOUNT_POINT"
    return 0
}

umount_image_path() {
    UMOUNT_POINT="$(realpath -m -- "$UMOUNT_POINT" 2>/dev/null || true)"
    [[ -n "$UMOUNT_POINT" ]] || die "Invalid mount point path"
    [[ "$UMOUNT_POINT" != "/" ]] || die "Refusing to unmount /"

    local mapper umount_ok=0 close_ok=0 mapper_active=0
    mapper="$(mapper_name_for_mountpoint "$UMOUNT_POINT")"

    if sudo_n umount -- "$UMOUNT_POINT"; then
        umount_ok=1
        log_info "Unmounted filesystem: $UMOUNT_POINT"
    else
        log_warn "Failed to unmount filesystem at $UMOUNT_POINT (it may not be mounted)"
    fi

    if command -v cryptsetup >/dev/null 2>&1; then
        if close_mapper "$mapper"; then
            close_ok=1
            if ((umount_ok)); then
                log_info "Closed LUKS mapper: $mapper"
            fi
        elif sudo_n cryptsetup status "$mapper" >/dev/null 2>&1; then
            mapper_active=1
        fi
    fi

    if ((umount_ok && !mapper_active)); then
        log_info "Unmount complete: $UMOUNT_POINT"
        return 0
    fi
    if ((!umount_ok && close_ok)); then
        log_warn "Mount point was not mounted; closed leftover LUKS mapper: $mapper"
        return 0
    fi
    if ((umount_ok && mapper_active)); then
        log_error "Unmounted filesystem $UMOUNT_POINT but failed to close LUKS mapper: $mapper"
        return 1
    fi
    log_error "Nothing unmounted and no LUKS mapper closed: $UMOUNT_POINT"
    return 1
}

list_image_path() {
    resolve_image_and_mode
    image_check_dependencies list
    if [[ "$IMAGE_MODE" == "none" ]]; then
        if ! sudo_n unsquashfs -ll "$IMAGE"; then
            log_warn "Failed to list SquashFS filesystem"
            return 1
        fi
        log_info "Listed image: $IMAGE"
        return 0
    fi

    [[ -f "$KEY_FILE" && -r "$KEY_FILE" ]] ||
        die "Key bundle not found or not readable: $KEY_FILE"
    prepare_gpg_image_access
    local mapper="backup-image-$$-${RANDOM}"
    log_info "Opening LUKS2 image read-only..."
    if ! open_image "$IMAGE" "$mapper"; then
        die "Failed to open LUKS2 image read-only: $IMAGE"
    fi
    local rc=0
    if ! sudo_n unsquashfs -ll "/dev/mapper/$mapper"; then
        log_warn "Failed to list SquashFS filesystem"
        rc=1
    fi
    if ! close_mapper "$mapper"; then
        log_error "Failed to close LUKS2 mapper: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    if ((rc == 0)); then
        log_info "Listed image: $IMAGE"
    fi
    return "$rc"
}

extract_image_path() {
    resolve_image_and_mode
    image_check_dependencies extract
    validate_image_destination

    if [[ "$IMAGE_MODE" == "none" ]]; then
        if [[ ! -e "$DEST" ]]; then
            mkdir -p -- "$DEST" || die "Cannot create destination directory: $DEST"
        fi
        if ! sudo_n sh -c \
            'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
            sh "$DEST" "$IMAGE"; then
            log_error "Failed to extract image to: $DEST (partially restored files may remain)"
            return 1
        fi
        log_info "Extracted image to: $DEST"
        return 0
    fi

    prepare_gpg_image_access
    local mapper="backup-image-$$-${RANDOM}"
    log_info "Opening LUKS2 image read-only..."
    if ! open_image "$IMAGE" "$mapper"; then
        die "Failed to open LUKS2 image read-only: $IMAGE"
    fi
    if [[ ! -e "$DEST" ]]; then
        mkdir -p -- "$DEST" || die "Cannot create destination directory: $DEST"
    fi
    local rc=0
    if ! sudo_n sh -c \
        'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
        sh "$DEST" "/dev/mapper/$mapper"; then
        log_error "Failed to extract image to: $DEST (partially restored files may remain)"
        rc=1
    else
        log_info "Extracted image to: $DEST"
    fi
    if ! close_mapper "$mapper"; then
        log_error "Failed to close LUKS2 mapper: $mapper"
        return 1
    fi
    LUKS_OPEN=0
    MAPPER_NAME=""
    return "$rc"
}

cmd_mount() {
    ACTION_FOR_IMAGE="mount"
    trap cleanup_image EXIT
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP
    parse_image_two_args mount "$@"
    load_files_config
    resolve_image_and_mode
    image_check_dependencies mount
    mount_image_path
}

cmd_umount() {
    ACTION_FOR_IMAGE="umount"
    trap cleanup_image EXIT
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP
    parse_image_single_arg umount "$@"
    load_files_config
    image_check_dependencies umount
    umount_image_path
}

cmd_list() {
    ACTION_FOR_IMAGE="list"
    trap cleanup_image EXIT
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP
    parse_image_single_arg list "$@"
    load_files_config
    list_image_path
}

cmd_extract() {
    ACTION_FOR_IMAGE="extract"
    trap cleanup_image EXIT
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP
    parse_image_two_args extract "$@"
    load_files_config
    extract_image_path
}
