# files verify action

VERIFY_TARGET_DIR=""
V_BACKUP_DIR=""
V_MANIFEST_MODE=""
V_MANIFEST_VERIFIED=""
V_KIND=""
V_ROW_TYPES=()
V_ROW_FILES=()
V_ROW_CREATED=()
V_ROW_SIZES=()
V_ROW_SHAS=()
V_ROW_ACTUAL_SIZES=()
V_ROW_ACTUAL_SHAS=()
V_ROW_SIZE_MISMATCH=()
V_ROW_SHA_MISMATCH=()
V_FAILURES=0

verify_usage() {
    cat <<'EOF'
Usage: backup-tools files verify [DIRECTORY]

Verify an existing files backup directory without modifying any files.
DIRECTORY must be inside BACKUP_DIR and defaults to the current directory
(usually .../YYYY.MM/files).

The encryption mode is taken from manifest.txt metadata, not from the
configured modules.files.encryption value; an explicit verify also runs even
when modules.files.verify = "never". Tar chains are checked for existence,
size, SHA-256, zstd integrity, and GPG decryption in gpg mode. Repacked images
are checked for manifest metadata, file checksums, SquashFS integrity, and in
gpg mode for the key bundle, LUKS2 UUID/header backup, and successful read-only
opening. Temporary leftovers and overly open permissions are reported as
warnings.

Options:
  -h, --help            Show this help and exit

Global options (before files):
  --dry-run             Show the verification plan without checking or changing files
EOF
}

cleanup_verify() {
    local rc=$?
    trap - EXIT INT TERM HUP

    if ((LUKS_OPEN)) && [[ -n "$MAPPER_NAME" ]]; then
        close_mapper "$MAPPER_NAME" || true
        LUKS_OPEN=0
        MAPPER_NAME=""
    fi
    unset KEY_HEX BUNDLE_IMAGE_SIZE BUNDLE_IMAGE_SHA BUNDLE_LUKS_UUID 2>/dev/null || true
    exit "$rc"
}

v_fail() {
    log_error "$*"
    V_FAILURES=$((V_FAILURES + 1))
}

parse_verify_args() {
    local -a positional=()
    while (($#)); do
        case "$1" in
            -h|--help)
                verify_usage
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
    if ((${#positional[@]} > 1)); then
        die_usage "Too many arguments (use --help)"
    fi
    if ((${#positional[@]} == 1)); then
        VERIFY_TARGET_DIR="${positional[0]}"
    else
        VERIFY_TARGET_DIR="$PWD"
    fi
}

verify_check_base_dependencies() {
    local -a checks=(
        date:coreutils realpath:coreutils stat:coreutils sha256sum:coreutils
        awk:gawk find:findutils bash:bash
    )
    if ((!DRY_RUN)) && needs_sudo; then
        checks+=(sudo:sudo)
    fi
    require_commands "${checks[@]}" || exit 2
}

verify_check_manifest_dependencies() {
    local -a checks=()
    if [[ "$V_KIND" == "tar" ]]; then
        checks+=(zstd:zstd)
    fi
    if [[ "$V_MANIFEST_MODE" == "gpg" ]]; then
        checks+=(gpg:gnupg)
    fi
    if [[ "$V_KIND" == "image" ]]; then
        checks+=(unsquashfs:squashfs-tools)
    fi
    if [[ "$V_KIND" == "image" && "$V_MANIFEST_MODE" == "gpg" ]]; then
        checks+=(cryptsetup:cryptsetup)
    fi
    if ((${#checks[@]})); then
        require_commands "${checks[@]}" || exit 2
    fi
}

parse_verify_manifest() {
    local mpath="$1"

    manifest_parse "$mpath" 1
    V_MANIFEST_MODE="$MANIFEST_MODE"
    V_MANIFEST_VERIFIED="$MANIFEST_VERIFIED"
    V_KIND="$MANIFEST_KIND"
    V_ROW_TYPES=("${MANIFEST_TYPES[@]}")
    V_ROW_FILES=("${MANIFEST_FILES[@]}")
    V_ROW_CREATED=("${MANIFEST_CREATED[@]}")
    V_ROW_SIZES=("${MANIFEST_SIZES[@]}")
    V_ROW_SHAS=("${MANIFEST_SHAS[@]}")
    V_ROW_ACTUAL_SIZES=()
    V_ROW_ACTUAL_SHAS=()
    V_ROW_SIZE_MISMATCH=()
    V_ROW_SHA_MISMATCH=()
}

verify_warn_permissions() {
    local path="$1" expected="$2" mode
    [[ -e "$path" ]] || return 0
    mode="$(stat -c '%a' -- "$path" 2>/dev/null || true)"
    [[ "$mode" =~ ^[0-7]+$ ]] || return 0
    if (( (8#$mode & 8#077) != 0 )); then
        log_warn "Overly open permissions on $path (mode $mode; expected $expected)"
    fi
}

verify_warn_residue() {
    local -A seen=()
    local path pattern
    while IFS= read -r -d '' path; do
        if [[ -z "${seen[$path]+x}" ]]; then
            seen["$path"]=1
            log_warn "Temporary residue found: $path"
        fi
    done < <(find "$VERIFY_TARGET_DIR" -mindepth 1 -maxdepth 1 \
        \( -name '*.part' -o -name '.tmp-*' -o -name '.manifest.*' \) \
        -print0 2>/dev/null)

    if [[ "$VERIFY_TARGET_DIR" != "$V_BACKUP_DIR" ]]; then
        while IFS= read -r -d '' path; do
            if [[ -z "${seen[$path]+x}" ]]; then
                seen["$path"]=1
                log_warn "Temporary residue found: $path"
            fi
        done < <(find "$V_BACKUP_DIR" -mindepth 1 -maxdepth 1 \
            \( -name '*.part' -o -name '.tmp-*' -o -name '.manifest.*' \) \
            -print0 2>/dev/null)
    fi
}

print_verify_dry_run() {
    local i type file detail
    log_info "Dry run: no files will be changed"
    log_info "Verification target: $VERIFY_TARGET_DIR"
    log_info "Manifest mode: $V_MANIFEST_MODE ($V_KIND)"
    for i in "${!V_ROW_FILES[@]}"; do
        type="${V_ROW_TYPES[$i]}"
        file="${V_ROW_FILES[$i]}"
        case "$type" in
            full|inc)
                if [[ "$V_MANIFEST_MODE" == "gpg" ]]; then
                    detail="presence, size, SHA-256, GPG decryption and zstd --test"
                else
                    detail="presence, size, SHA-256 and zstd --test"
                fi
                ;;
            image)
                if [[ "$V_MANIFEST_MODE" == "gpg" ]]; then
                    detail="presence, size, SHA-256, key bundle, LUKS2 header and SquashFS"
                else
                    detail="presence, size, SHA-256 and SquashFS"
                fi
                ;;
            key)
                detail="presence, size, SHA-256 and key bundle contents"
                ;;
            header)
                detail="presence, size, SHA-256 and LUKS2 header backup"
                ;;
            *)
                detail="manifest entry"
                ;;
        esac
        log_info "Would verify ${type}: ${file} (${detail})"
    done
}

verify_manifest_files() {
    local i type file path actual_size actual_sha
    for i in "${!V_ROW_FILES[@]}"; do
        type="${V_ROW_TYPES[$i]}"
        file="${V_ROW_FILES[$i]}"
        path="${VERIFY_TARGET_DIR}/${file}"
        if [[ ! -f "$path" || ! -r "$path" ]]; then
            if [[ "$type" == "full" || "$type" == "inc" ]]; then
                v_fail "Archive listed in manifest does not exist or is not readable: $path"
            else
                v_fail "File listed in manifest does not exist or is not readable: $path"
            fi
            continue
        fi
        verify_warn_permissions "$path" 0600

        actual_size="$(stat -c '%s' -- "$path" 2>/dev/null || true)"
        if [[ ! "$actual_size" =~ ^[0-9]+$ ]]; then
            v_fail "Cannot get size: $path"
        else
            V_ROW_ACTUAL_SIZES[$i]="$actual_size"
            if [[ "$actual_size" != "${V_ROW_SIZES[$i]}" ]]; then
                V_ROW_SIZE_MISMATCH[$i]=1
                v_fail "Size mismatch for $file (manifest=${V_ROW_SIZES[$i]}, actual=${actual_size})"
            fi
        fi

        log_info "Verifying $file ..."
        if ! actual_sha="$(sha256_of_file "$path")"; then
            v_fail "Cannot compute sha256: $path"
            continue
        fi
        actual_sha="${actual_sha,,}"
        V_ROW_ACTUAL_SHAS[$i]="$actual_sha"
        if [[ "$actual_sha" != "${V_ROW_SHAS[$i],,}" ]]; then
            V_ROW_SHA_MISMATCH[$i]=1
            v_fail "SHA-256 mismatch for $file (manifest=${V_ROW_SHAS[$i]}, actual=${actual_sha})"
        fi
    done
}

verify_tar_content() {
    local i type file path
    for i in "${!V_ROW_FILES[@]}"; do
        type="${V_ROW_TYPES[$i]}"
        file="${V_ROW_FILES[$i]}"
        [[ "$type" == "full" || "$type" == "inc" ]] || continue
        path="${VERIFY_TARGET_DIR}/${file}"
        [[ -f "$path" && -r "$path" ]] || continue

        if [[ "$V_MANIFEST_MODE" == "gpg" ]]; then
            log_info "Verifying encrypted archive stream: $file"
        else
            log_info "Verifying archive stream: $file"
        fi
        if verify_tar_archive_stream "$path" "$V_MANIFEST_MODE"; then
            log_info "Verified archive: $file"
        else
            if [[ "$V_MANIFEST_MODE" == "gpg" ]]; then
                v_fail "Archive verification failed for $file (gpg=${ARCHIVE_TEST_GPG_STATUS}, zstd=${ARCHIVE_TEST_ZSTD_STATUS})"
            else
                v_fail "Archive verification failed for $file (zstd=${ARCHIVE_TEST_ZSTD_STATUS})"
            fi
        fi
    done
}

verify_plain_image_artifact() {
    local i type file path
    for i in "${!V_ROW_FILES[@]}"; do
        type="${V_ROW_TYPES[$i]}"
        [[ "$type" == "image" ]] || continue
        file="${V_ROW_FILES[$i]}"
        path="${VERIFY_TARGET_DIR}/${file}"
        [[ -f "$path" && -r "$path" ]] || return 0
        if ! verify_plain_image "$path"; then
            V_FAILURES=$((V_FAILURES + 1))
        fi
        return 0
    done
}

verify_luks_artifacts() {
    local i type image_file="" key_file="" header_file=""
    local image_index=-1 key_index=-1 header_index=-1
    for i in "${!V_ROW_TYPES[@]}"; do
        type="${V_ROW_TYPES[$i]}"
        case "$type" in
            image) image_file="${V_ROW_FILES[$i]}"; image_index="$i" ;;
            key) key_file="${V_ROW_FILES[$i]}"; key_index="$i" ;;
            header) header_file="${V_ROW_FILES[$i]}"; header_index="$i" ;;
        esac
    done
    if [[ -z "$image_file" || -z "$key_file" || -z "$header_file" ]] ||
        ((image_index < 0 || key_index < 0 || header_index < 0)); then
        return 0
    fi

    local image_path="${VERIFY_TARGET_DIR}/${image_file}"
    local key_path="${VERIFY_TARGET_DIR}/${key_file}"
    local header_path="${VERIFY_TARGET_DIR}/${header_file}"
    local key_ok=0 image_exists=0 header_exists=0 embedded_header_failed=0
    local header_mode_before header_uuid mapper content_ok integrity_any
    local bundle_size_mismatch=0 bundle_sha_mismatch=0

    BUNDLE_IMAGE_SIZE=""
    BUNDLE_IMAGE_SHA=""
    BUNDLE_LUKS_UUID=""
    KEY_HEX=""
    HEADER_FILE="$header_path"
    HEADER_MODE="embedded"

    [[ -f "$image_path" && -r "$image_path" ]] && image_exists=1
    [[ -f "$header_path" && -r "$header_path" ]] && header_exists=1

    if [[ -f "$key_path" && -r "$key_path" ]]; then
        if read_key_bundle "$key_path" "$image_file"; then
            key_ok=1
            # Keep the bundle-vs-manifest diagnostic; the per-field failure
            # count is handled by the manifest and image integrity checks.
            if [[ "$BUNDLE_IMAGE_SIZE" != "${V_ROW_SIZES[$image_index]}" ]]; then
                bundle_size_mismatch=1
                log_error "Key bundle image size does not match manifest for $image_file (bundle=${BUNDLE_IMAGE_SIZE}, manifest=${V_ROW_SIZES[$image_index]})"
            fi
            if [[ "$BUNDLE_IMAGE_SHA" != "${V_ROW_SHAS[$image_index],,}" ]]; then
                bundle_sha_mismatch=1
                log_error "Key bundle image SHA-256 does not match manifest for $image_file (bundle=${BUNDLE_IMAGE_SHA}, manifest=${V_ROW_SHAS[$image_index],,})"
            fi
        else
            V_FAILURES=$((V_FAILURES + 1))
        fi
    fi

    if ((image_exists && key_ok)) &&
        [[ -n "${V_ROW_ACTUAL_SIZES[$image_index]:-}" && -n "${V_ROW_ACTUAL_SHAS[$image_index]:-}" ]]; then
        if ! verify_image_integrity "$image_path" 1 \
            "${V_ROW_ACTUAL_SIZES[$image_index]}" "${V_ROW_ACTUAL_SHAS[$image_index]}"; then
            integrity_any=0
            if ((IMAGE_INTEGRITY_SIZE_MISMATCH)); then
                integrity_any=1
                if [[ -z "${V_ROW_SIZE_MISMATCH[$image_index]:-}" ]]; then
                    V_FAILURES=$((V_FAILURES + 1))
                fi
            fi
            if ((IMAGE_INTEGRITY_SHA_MISMATCH)); then
                integrity_any=1
                if [[ -z "${V_ROW_SHA_MISMATCH[$image_index]:-}" ]]; then
                    V_FAILURES=$((V_FAILURES + 1))
                fi
            fi
            if ((!integrity_any)); then
                V_FAILURES=$((V_FAILURES + 1))
            fi
        fi
    else
        # Without actual image values the integrity comparison cannot attribute
        # the bundle mismatch to a manifest row, so count it here.
        if ((bundle_size_mismatch)); then
            V_FAILURES=$((V_FAILURES + 1))
        fi
        if ((bundle_sha_mismatch)); then
            V_FAILURES=$((V_FAILURES + 1))
        fi
    fi
    if ((image_exists && key_ok)); then
        if ! check_image_header "$image_path" 1; then
            embedded_header_failed=1
            V_FAILURES=$((V_FAILURES + 1))
        fi
        if ((header_exists)); then
            if [[ "$HEADER_MODE" != "backup" ]]; then
                if ! header_uuid="$(sudo_n cryptsetup luksUUID --header "$header_path" "$image_path" 2>/dev/null)"; then
                    v_fail "LUKS2 header backup is invalid or unreadable: $header_path"
                else
                    header_uuid="${header_uuid//$'\r'/}"
                    header_uuid="${header_uuid//$'\n'/}"
                    if [[ "${header_uuid,,}" != "$BUNDLE_LUKS_UUID" ]]; then
                        v_fail "LUKS2 header backup UUID mismatch (bundle=${BUNDLE_LUKS_UUID}, actual=${header_uuid,,}): $header_path"
                    fi
                fi
            fi
            if ! printf '%s' "$KEY_HEX" | sudo_n cryptsetup open \
                --test-passphrase --header "$header_path" --key-file - "$image_path" >/dev/null 2>&1; then
                v_fail "LUKS2 header backup cannot unlock the image: $header_path"
            else
                log_info "Verified LUKS2 header backup: $header_file"
            fi
        fi

        mapper="backup-image-verify-$$-${RANDOM}"
        header_mode_before="$HEADER_MODE"
        if open_image "$image_path" "$mapper"; then
            if [[ "$HEADER_MODE" == "backup" && "$header_mode_before" == "embedded" && "$embedded_header_failed" == "0" ]]; then
                v_fail "Embedded LUKS2 header could not open the image; header backup was required: $header_file"
            fi
            content_ok=1
            if ! sudo_n unsquashfs -s "/dev/mapper/$mapper" >/dev/null 2>&1; then
                v_fail "SquashFS verification inside LUKS2 image failed: $image_file"
                content_ok=0
            fi
            if ! sudo_n unsquashfs -ll "/dev/mapper/$mapper" >/dev/null 2>&1; then
                v_fail "SquashFS listing verification inside LUKS2 image failed: $image_file"
                content_ok=0
            fi
            if close_mapper "$mapper"; then
                LUKS_OPEN=0
                MAPPER_NAME=""
            else
                v_fail "Failed to close LUKS2 mapper after verification: $mapper"
            fi
            if ((content_ok)); then
                log_info "Verified LUKS2 image and SquashFS filesystem: $image_file"
            fi
        else
            v_fail "Failed to open LUKS2 image read-only: $image_file"
        fi
    fi
}

cmd_verify() {
    V_FAILURES=0
    trap cleanup_verify EXIT
    trap 'handle_signal INT 130' INT
    trap 'handle_signal TERM 143' TERM
    trap 'handle_signal HUP 129' HUP

    parse_verify_args "$@"
    load_files_config
    DRY_RUN="${BACKUP_TOOLS_DRY_RUN:-0}"

    local target backup_real target_real
    target="$(realpath -- "$VERIFY_TARGET_DIR" 2>/dev/null || true)"
    [[ -n "$target" && -d "$target" ]] || die_preflight "Target directory does not exist"
    [[ -d "$BACKUP_DIR" ]] || die_preflight "BACKUP_DIR does not exist: $BACKUP_DIR"

    backup_real="$(realpath -- "$BACKUP_DIR")" || die_preflight "Cannot resolve BACKUP_DIR: $BACKUP_DIR"
    target_real="$(realpath -- "$target")" || die_preflight "Cannot resolve target directory: $target"
    case "${target_real}/" in
        "${backup_real}/"*) ;;
        *) die_preflight "Target directory must be inside BACKUP_DIR (${backup_real}): ${target_real}" ;;
    esac
    VERIFY_TARGET_DIR="$target_real"
    V_BACKUP_DIR="$backup_real"
    [[ -r "$VERIFY_TARGET_DIR" ]] || die_preflight "Target directory is not readable: $VERIFY_TARGET_DIR"

    verify_check_base_dependencies
    parse_verify_manifest "${VERIFY_TARGET_DIR}/manifest.txt"
    verify_check_manifest_dependencies

    if [[ "$FILES_ENCRYPTION" != "$V_MANIFEST_MODE" ]]; then
        log_warn "Manifest encryption mode '$V_MANIFEST_MODE' differs from configuration '$FILES_ENCRYPTION'; verification follows manifest metadata"
    fi

    if ((DRY_RUN)); then
        print_verify_dry_run
        write_response 1 0 "dry run: would verify ${#V_ROW_FILES[@]} manifest entries"
        return 0
    fi

    if [[ "$V_MANIFEST_MODE" == "gpg" ]] && ! gpg_any_secret_key_available; then
        die_preflight "No recipient GPG key has a usable secret key for verification (configure gpg_home with the private key)"
    fi

    log_info "Verifying files backup: $VERIFY_TARGET_DIR"
    log_info "Manifest mode: $V_MANIFEST_MODE ($V_KIND)"
    if [[ "$V_MANIFEST_VERIFIED" != "true" ]]; then
        log_warn "Manifest records previous verification as incomplete (# verified $V_MANIFEST_VERIFIED)"
    fi
    verify_warn_permissions "$VERIFY_TARGET_DIR" 0700
    verify_warn_permissions "${VERIFY_TARGET_DIR}/manifest.txt" 0600
    verify_warn_residue

    verify_manifest_files
    if [[ "$V_KIND" == "tar" ]]; then
        verify_tar_content
    elif [[ "$V_KIND" == "image" ]]; then
        if [[ "$V_MANIFEST_MODE" == "none" ]]; then
            verify_plain_image_artifact
        else
            verify_luks_artifacts
        fi
    fi

    if ((V_FAILURES > 0)); then
        log_error "Files backup verification failed: ${V_FAILURES} error(s)"
        write_response 0 0 "verification failed (${V_FAILURES} errors)"
        return 1
    fi

    log_info "Files backup verification passed: ${#V_ROW_FILES[@]} manifest entries"
    write_response 1 0 "verification passed (${#V_ROW_FILES[@]} entries)"
    return 0
}
