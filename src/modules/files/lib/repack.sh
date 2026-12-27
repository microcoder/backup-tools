# files repack action

TARGET_DIR=""
REPACK_TARGET_GIVEN=0
STAGING_DIR=""
MANIFEST_TMP=""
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
MANIFEST_TYPES=()
MANIFEST_FILES=()
MANIFEST_SIZES=()
MANIFEST_SHAS=()
REPACK_VERIFIED="false"
REPACK_SECRET_KEY_AVAILABLE=0

remove_repack_path() {
    local path="$1"
    [[ -n "$path" && -e "$path" ]] || return 0
    rm -f -- "$path" 2>/dev/null || sudo_n rm -f -- "$path" >/dev/null 2>&1 || true
}

remove_repack_tree() {
    local path="$1"
    [[ -n "$path" && -e "$path" ]] || return 0
    if ! rm -rf -- "$path" 2>/dev/null; then
        sudo_n rm -rf -- "$path" >/dev/null 2>&1 || true
    fi
}

cleanup_repack() {
    local rc=$?
    local f
    trap - EXIT INT TERM HUP

    abort_progress
    cleanup_luks_mapper
    if ((COMMITTED == 0)); then
        for f in "${PUBLISHED_FILES[@]:-}"; do
            [[ -n "$f" ]] && remove_repack_path "$f"
        done
    fi
    for f in "$IMAGE_PART" "$KEY_PART" "$HEADER_PART" "$MANIFEST_TMP"; do
        [[ -n "$f" ]] && remove_repack_path "$f"
    done
    if [[ -n "$STAGING_DIR" && -e "$STAGING_DIR" ]]; then
        remove_repack_tree "$STAGING_DIR"
    fi
    exit "$rc"
}

repack_usage() {
    cat <<'EOF'
Usage: backup-tools files repack [DIRECTORY]

Repack a full files archive and its incremental archives described in
manifest.txt into one mountable SquashFS image. With encryption = "gpg" the
image is stored inside a LUKS2 container with a GPG-encrypted key bundle
(.luks-key.gpg) and LUKS2 header backup (.luks-header).
With encryption = "none" a plain SquashFS image (.squashfs.img) is created
without LUKS2 or GPG.

DIRECTORY must be inside BACKUP_DIR and defaults to the current month's
files directory (BACKUP_DIR/YYYY.MM/files). Pass an explicit path to repack
an older month.

Options:
  -h, --help            Show this help and exit

Global options (before files):
  --dry-run             Show planned actions without changing files
EOF
}

print_repack_dry_run() {
    local full_count=0 type
    for type in "${MANIFEST_TYPES[@]}"; do
        [[ "$type" == "full" ]] && full_count=$((full_count + 1))
    done
    log_info "Dry run: no files will be created or changed"
    log_info "Target directory: $TARGET_DIR"
    log_info "Loaded manifest: ${#MANIFEST_FILES[@]} archive(s) (full: ${full_count}, inc: $((${#MANIFEST_FILES[@]} - full_count)))"
    log_info "Encryption mode: $FILES_ENCRYPTION (verify = $FILES_VERIFY)"
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        log_info "Would create LUKS2 image, GPG-encrypted key bundle and LUKS2 header backup in: $TARGET_DIR"
    else
        log_info "Would create plain SquashFS image in: $TARGET_DIR"
    fi
    log_info "Source archives and .snar files would be removed after successful verification and manifest update"
    write_response 1 0 "dry run: would repack ${#MANIFEST_FILES[@]} archive(s)"
    return 0
}

parse_repack_args() {
    parse_optional_directory_arg repack_usage TARGET_DIR REPACK_TARGET_GIVEN "$@"
}

repack_check_dependencies() {
    local -a checks=(
        date:coreutils realpath:coreutils mktemp:coreutils mkfifo:coreutils
        cp:coreutils mv:coreutils rm:coreutils chmod:coreutils chown:coreutils
        mkdir:coreutils sync:coreutils stat:coreutils sha256sum:coreutils
        id:coreutils cat:coreutils truncate:coreutils dd:coreutils od:coreutils
        tr:coreutils cmp:coreutils
        awk:gawk find:findutils tar:tar zstd:zstd
        mksquashfs:squashfs-tools unsquashfs:squashfs-tools bash:bash
    )
    if ((!DRY_RUN)) && needs_sudo; then
        checks+=(sudo:sudo)
    fi
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        checks+=(gpg:gnupg cryptsetup:cryptsetup)
    fi
    require_commands "${checks[@]}" || exit 2
}

load_and_verify_manifest() {
    local verify_content="${1:-1}"
    local mpath="${TARGET_DIR}/manifest.txt"

    manifest_parse "$mpath" 0
    if [[ "$MANIFEST_MODE" != "$FILES_ENCRYPTION" ]]; then
        die_preflight "Encryption mode mismatch for existing chain: manifest uses '$MANIFEST_MODE', configuration uses '$FILES_ENCRYPTION' (use a new month or create a new full chain)"
    fi

    if ((verify_content)); then
        local i file size sha fpath actual_size actual_sha
        for i in "${!MANIFEST_FILES[@]}"; do
            file="${MANIFEST_FILES[$i]}"
            size="${MANIFEST_SIZES[$i]}"
            sha="${MANIFEST_SHAS[$i]}"
            fpath="${TARGET_DIR}/${file}"
            [[ -f "$fpath" && -r "$fpath" ]] || die "Archive listed in manifest does not exist: $fpath"

            actual_size="$(stat -c '%s' -- "$fpath")" || die "Cannot get size: $fpath"
            if [[ "$actual_size" != "$size" ]]; then
                die "Size mismatch for $file (manifest=${size}, actual=${actual_size})"
            fi
            log_info "Verifying $file ..."
            actual_sha="$(sha256_of_file "$fpath")" || die "Cannot compute sha256: $fpath"
            if [[ "${actual_sha,,}" != "${sha,,}" ]]; then
                die "SHA-256 mismatch for $file (manifest=${sha}, actual=${actual_sha})"
            fi
        done
    fi
}

write_manifest_image() {
    local created="$1"
    local image_name="$2" image_size="$3" image_sha="$4"
    local verified="$5"
    shift 5

    MANIFEST_TMP="$(mktemp "${TARGET_DIR}/.manifest.XXXXXX")" || die "Cannot create temporary manifest"
    {
        manifest_header "$FILES_ENCRYPTION" "$verified"
        manifest_line "image" "$image_name" "$created" "$image_size" "$image_sha"
        if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
            local key_name="$1" key_size="$2" key_sha="$3"
            local header_name="$4" header_size="$5" header_sha="$6"
            manifest_line "key" "$key_name" "$created" "$key_size" "$key_sha"
            manifest_line "header" "$header_name" "$created" "$header_size" "$header_sha"
        fi
    } > "$MANIFEST_TMP" || die "Cannot write temporary manifest"
}

commit_manifest() {
    local mpath="${TARGET_DIR}/manifest.txt"

    trap '' INT TERM HUP
    if ! mv -f -- "$MANIFEST_TMP" "$mpath"; then
        install_signal_traps
        die "Cannot replace manifest: $mpath"
    fi
    MANIFEST_TMP=""
    COMMITTED=1
    install_signal_traps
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
    local -a opts=(-noappend -comp xz -b 1M -Xdict-size 100% -Xbcj x86 -xattrs)
    local -a ps=()
    local rc=0

    if ! : > "$log"; then
        log_error "Cannot create mksquashfs log: $log"
        return 1
    fi
    if progress_enabled; then
        opts+=(-quiet -percentage)
        PROGRESS_ACTIVE=1
        set +e
        sudo_n mksquashfs "$src" "$out" "${opts[@]}" 2>>"$log" |
            progress_filter_percentage "Building SquashFS filesystem" "$log"
        ps=("${PIPESTATUS[@]}")
        set -e
        PROGRESS_ACTIVE=0
        rc="${ps[0]:-1}"
        if (( ${ps[1]:-1} != 0 )); then
            rc=1
        fi
    else
        opts+=(-no-progress)
        if sudo_n mksquashfs "$src" "$out" "${opts[@]}" >"$log" 2>&1; then
            rc=0
        else
            rc=$?
        fi
    fi
    if ((rc != 0)); then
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

verify_plain_image() {
    local image="$1"
    if ! unsquashfs -s "$image" >/dev/null 2>&1; then
        log_error "SquashFS verification failed: $image"
        return 1
    fi
    if ! unsquashfs -ll "$image" >/dev/null 2>&1; then
        log_error "SquashFS listing verification failed: $image"
        return 1
    fi
    log_info "Verified plain SquashFS image"
    return 0
}

create_luks_image() {
    local sqfs="$1" image="$2" key_hex="$3" mapper="$4"
    local sqfs_size padded image_size
    local dd_log="${STAGING_DIR}/dd.stderr"
    local -a ps=()
    local dd_rc=0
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
    log_info "Writing SquashFS into LUKS2 container..."
    if ! : > "$dd_log"; then
        log_error "Cannot create dd stderr log: $dd_log"
        return 1
    fi
    if progress_enabled; then
        PROGRESS_ACTIVE=1
        set +e
        LC_ALL=C sudo_n dd if="$sqfs" of="/dev/mapper/$mapper" \
            bs=4M status=progress conv=fsync 2>&1 >/dev/null |
            tr '\r' '\n' |
            progress_filter_bytes "Writing SquashFS into LUKS2 container" \
                "$sqfs_size" "$dd_log"
        ps=("${PIPESTATUS[@]}")
        set -e
        PROGRESS_ACTIVE=0
        dd_rc="${ps[0]:-1}"
        if (( ${ps[1]:-1} != 0 || ${ps[2]:-1} != 0 )); then
            dd_rc=1
        fi
    else
        if sudo_n dd if="$sqfs" of="/dev/mapper/$mapper" \
            bs=4M status=none conv=fsync; then
            dd_rc=0
        else
            dd_rc=$?
        fi
    fi
    if ((dd_rc != 0)); then
        if [[ -s "$dd_log" ]]; then
            cat -- "$dd_log" >&2
        fi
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

    if [[ "$FILES_VERIFY" == "never" ]]; then
        if ! printf '%s' "$key_hex" | sudo_n cryptsetup open \
            --test-passphrase --key-file - "$image" >/dev/null 2>&1; then
            log_error "LUKS key does not unlock the new image: $image"
            return 1
        fi
        log_info "Skipping LUKS2 key bundle decrypt and mount verification (verify = never)"
        return 0
    fi

    if [[ "$FILES_VERIFY" == "always" ]] && ((REPACK_SECRET_KEY_AVAILABLE == 0)); then
        log_error "No recipient GPG key has a usable secret key (verify = always requires one)"
        return 1
    fi
    if ((REPACK_SECRET_KEY_AVAILABLE == 0)); then
        log_warn "No recipient GPG key has a usable secret key; skipping LUKS2 verification (verify = auto)"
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
        log_error "Failed to open new LUKS image for verification (device-mapper unavailable?): $image"
        return 1
    fi
    LUKS_OPEN=1
    MAPPER_NAME="$mapper"
    check_mapper_squashfs "$mapper" 1
    if ((!MAPPER_SQUASHFS_S_OK)); then
        log_error "SquashFS verification inside the new LUKS image failed"
        return 1
    fi
    if ((!MAPPER_SQUASHFS_LL_OK)); then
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

extract_tar_stream() {
    local extract_dir="$1" tar_err_log="$2"
    shift 2
    sudo_n tar \
        --numeric-owner --same-owner \
        --xattrs --xattrs-include='*' --acls \
        --listed-incremental=/dev/null \
        "$@" \
        -xpf - -C "$extract_dir" 2>"$tar_err_log"
}

extract_manifest_archives() {
    local extract_dir="$1"
    local i archive tar_err_log dd_err_log label archive_size
    local tar_progress_fifo filter_pid filter_rc
    local dd_rc gpg_rc zstd_rc tar_rc
    local -a ps=()
    for i in "${!MANIFEST_FILES[@]}"; do
        archive="${TARGET_DIR}/${MANIFEST_FILES[$i]}"
        label="Extracting ${MANIFEST_TYPES[$i]}"
        log_info "${label}: ${MANIFEST_FILES[$i]} -> ${extract_dir}"

        tar_err_log="${STAGING_DIR}/tar.stderr"
        dd_err_log="${STAGING_DIR}/extract.dd.stderr"
        : > "$tar_err_log" || die "Cannot create tar stderr log: $tar_err_log"
        : > "$dd_err_log" || die "Cannot create extraction dd stderr log: $dd_err_log"
        filter_pid=""
        filter_rc=0

        if progress_enabled; then
            archive_size="$(stat -c '%s' -- "$archive")" ||
                die "Cannot get archive size: $archive"
            [[ "$archive_size" =~ ^[0-9]+$ && "$archive_size" -gt 0 ]] ||
                die "Invalid archive size: $archive"

            tar_progress_fifo="${STAGING_DIR}/extract-progress.fifo"
            rm -f -- "$tar_progress_fifo" 2>/dev/null || true
            mkfifo -- "$tar_progress_fifo" ||
                die "Cannot create extraction progress FIFO: $tar_progress_fifo"
            PROGRESS_ACTIVE=1
            set +e
            (
                tr '\r' '\n' < "$tar_progress_fifo" |
                    progress_filter_bytes "$label" "$archive_size" "$dd_err_log"
            ) &
            filter_pid=$!
            if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
                LC_ALL=C dd if="$archive" bs=4M status=progress \
                    2>"$tar_progress_fifo" |
                    gpg --quiet --decrypt |
                    zstd --decompress --stdout |
                    extract_tar_stream "$extract_dir" "$tar_err_log"
                ps=("${PIPESTATUS[@]}")
            else
                LC_ALL=C dd if="$archive" bs=4M status=progress \
                    2>"$tar_progress_fifo" |
                    zstd --decompress --stdout |
                    extract_tar_stream "$extract_dir" "$tar_err_log"
                ps=("${PIPESTATUS[@]}")
            fi
            wait "$filter_pid"
            filter_rc=$?
            set -e
            PROGRESS_ACTIVE=0
            rm -f -- "$tar_progress_fifo" 2>/dev/null || true
            if ((filter_rc != 0)); then
                log_warn "Extraction progress filter failed for ${MANIFEST_FILES[$i]}"
            fi
        else
            set +e
            if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
                LC_ALL=C dd if="$archive" bs=4M status=none \
                    2>"$dd_err_log" |
                    gpg --quiet --decrypt |
                    zstd --decompress --stdout |
                    extract_tar_stream "$extract_dir" "$tar_err_log"
                ps=("${PIPESTATUS[@]}")
            else
                LC_ALL=C dd if="$archive" bs=4M status=none \
                    2>"$dd_err_log" |
                    zstd --decompress --stdout |
                    extract_tar_stream "$extract_dir" "$tar_err_log"
                ps=("${PIPESTATUS[@]}")
            fi
            set -e
        fi

        if [[ -s "$tar_err_log" ]]; then
            if ! cat -- "$tar_err_log" >&2; then
                log_warn "Failed to read tar stderr log: $tar_err_log"
            fi
        fi
        if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
            dd_rc="${ps[0]:-1}"
            gpg_rc="${ps[1]:-1}"
            zstd_rc="${ps[2]:-1}"
            tar_rc="${ps[3]:-1}"
            if ((dd_rc != 0 || gpg_rc != 0 || zstd_rc != 0 || tar_rc != 0)); then
                if [[ -s "$dd_err_log" ]]; then
                    cat -- "$dd_err_log" >&2 ||
                        log_warn "Failed to read dd stderr log: $dd_err_log"
                fi
                die "Failed to extract ${MANIFEST_FILES[$i]} (dd=${dd_rc}, gpg=${gpg_rc}, zstd=${zstd_rc}, tar/sudo=${tar_rc})"
            fi
        else
            dd_rc="${ps[0]:-1}"
            zstd_rc="${ps[1]:-1}"
            tar_rc="${ps[2]:-1}"
            if ((dd_rc != 0 || zstd_rc != 0 || tar_rc != 0)); then
                if [[ -s "$dd_err_log" ]]; then
                    cat -- "$dd_err_log" >&2 ||
                        log_warn "Failed to read dd stderr log: $dd_err_log"
                fi
                die "Failed to extract ${MANIFEST_FILES[$i]} (dd=${dd_rc}, zstd=${zstd_rc}, tar/sudo=${tar_rc})"
            fi
        fi
    done
}

cmd_repack() {
    STAGING_DIR=""
    MANIFEST_TMP=""
    REPACK_SECRET_KEY_AVAILABLE=0
    install_cleanup_traps cleanup_repack

    parse_repack_args "$@"
    load_files_config
    DRY_RUN="${BACKUP_TOOLS_DRY_RUN:-0}"
    if [[ "$REPACK_TARGET_GIVEN" == "0" ]]; then
        TARGET_DIR="$(files_current_month_dir)"
    fi

    local target_path="$TARGET_DIR" backup_real target_real
    [[ -n "$target_path" && -d "$target_path" ]] ||
        die_preflight "Target directory does not exist: $target_path"
    [[ -d "$BACKUP_DIR" ]] || die_preflight "BACKUP_DIR does not exist: $BACKUP_DIR"

    backup_real="$(realpath -- "$BACKUP_DIR")" || die_preflight "Cannot resolve BACKUP_DIR: $BACKUP_DIR"
    target_real="$(realpath -- "$target_path")" || die_preflight "Cannot resolve target directory: $target_path"
    case "${target_real}/" in
        "${backup_real}/"*) ;;
        *) die_preflight "Target directory must be inside BACKUP_DIR (${backup_real}): ${target_real}" ;;
    esac
    TARGET_DIR="$target_real"

    [[ -w "$TARGET_DIR" ]] || die_preflight "Target directory is not writable: $TARGET_DIR"
    [[ -w "$backup_real" ]] || die_preflight "BACKUP_DIR is not writable: $backup_real"

    repack_check_dependencies

    if ((DRY_RUN)); then
        if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
            gpg_normalize_recipient_refs ||
                die_preflight "No GPG recipient keys configured (set modules.files.gpg_recipients in backup.toml)"
        fi
        load_and_verify_manifest 0
        print_repack_dry_run
        return 0
    fi

    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        resolve_gpg_keys 0
        if gpg_secret_recipient_available; then
            REPACK_SECRET_KEY_AVAILABLE=1
        else
            die_preflight "No recipient GPG key has a usable secret key to decrypt the source archives (import the private key in gpg_home/keyring)"
        fi
    fi

    load_and_verify_manifest 1
    local full_count=0 type
    for type in "${MANIFEST_TYPES[@]}"; do
        [[ "$type" == "full" ]] && full_count=$((full_count + 1))
    done
    log_info "Loaded manifest: ${#MANIFEST_FILES[@]} archive(s) (full: ${full_count}, inc: $((${#MANIFEST_FILES[@]} - full_count)))"

    STAGING_DIR="$(make_staging_subdir repack)" || die "Cannot create staging directory under ${backup_real}"
    local extract_dir="${STAGING_DIR}/extract"
    mkdir -p -- "$extract_dir" || die "Cannot create extraction directory"
    chmod 700 -- "$STAGING_DIR" "$extract_dir" || die "Cannot set permissions on staging directory"
    log_info "Extraction staging directory: ${extract_dir} (live filesystem is not modified)"

    extract_manifest_archives "$extract_dir"

    local repack_datetime base image_name key_name header_name
    local image_final key_final header_final
    local image_size image_sha key_size key_sha header_size header_sha
    local luks_uuid="" key_hex="" mapper
    repack_datetime="$(date '+%Y.%m.%d-%H%M%S')"
    base="backup_files_${repack_datetime}"

    image_final=""
    key_final=""
    header_final=""
    key_name=""
    header_name=""
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        image_name="${base}_full.squashfs.luks.img"
        key_name="${base}.luks-key.gpg"
        header_name="${base}.luks-header"
        image_final="${TARGET_DIR}/${image_name}"
        key_final="${TARGET_DIR}/${key_name}"
        header_final="${TARGET_DIR}/${header_name}"
        local final_path
        for final_path in "$image_final" "$key_final" "$header_final"; do
            [[ -e "$final_path" ]] && die "New archive already exists: $final_path"
        done
    else
        image_name="${base}_full.squashfs.img"
        image_final="${TARGET_DIR}/${image_name}"
        [[ -e "$image_final" ]] && die "New archive already exists: $image_final"
    fi

    IMAGE_PART="${TARGET_DIR}/.${image_name}.part"
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        KEY_PART="${TARGET_DIR}/.${key_name}.part"
        HEADER_PART="${TARGET_DIR}/.${header_name}.part"
    fi
    SQFS_FILE="${STAGING_DIR}/${base}_full.squashfs"
    local mksq_log="${STAGING_DIR}/mksquashfs.log"
    mapper="backup-repack-$$"

    log_info "Building SquashFS filesystem for: ${image_name}"
    build_squashfs "$extract_dir" "$SQFS_FILE" "$mksq_log" ||
        die "Failed to create SquashFS image"

    log_info "Removing extracted files to free space: ${extract_dir}"
    if ! sudo_n rm -rf -- "$extract_dir"; then
        die "Failed to remove extraction directory: $extract_dir"
    fi

    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        key_hex="$(generate_luks_key)" || die "Failed to generate LUKS key"
        [[ "$key_hex" =~ ^[0-9a-f]{64}$ ]] || die "Generated LUKS key has invalid format"

        log_info "Creating LUKS2 container for: ${image_final}"
        create_luks_image "$SQFS_FILE" "$IMAGE_PART" "$key_hex" "$mapper" ||
            die "Failed to create LUKS2 image"

        log_info "Removing SquashFS staging file to free space: ${SQFS_FILE}"
        if ! sudo_n rm -f -- "$SQFS_FILE"; then
            log_warn "Failed to remove SquashFS staging file: $SQFS_FILE"
        else
            SQFS_FILE=""
        fi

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

        BUNDLE_TMP="${STAGING_DIR}/key-bundle.txt"
        write_key_bundle "$BUNDLE_TMP" "$repack_datetime" \
            "$image_name" "$image_size" "$image_sha" \
            "$luks_uuid" "$key_hex" ||
            die "Failed to write key bundle"

        local -a recipient_args=()
        gpg_recipient_args recipient_args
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
        if ! verify_luks_image "$IMAGE_PART" "$key_hex" "$KEY_PART" "$BUNDLE_TMP" "$mapper"; then
            die "Verification of new LUKS2 image failed"
        fi
        if [[ "$FILES_VERIFY" != "never" ]]; then
            REPACK_VERIFIED="true"
        fi
    else
        if [[ "$FILES_VERIFY" != "never" ]]; then
            verify_plain_image "$SQFS_FILE" || die "Verification of new SquashFS image failed"
            REPACK_VERIFIED="true"
        fi
        if [[ -e "$IMAGE_PART" ]]; then
            rm -f -- "$IMAGE_PART" || true
        fi
        if ! mv -f -- "$SQFS_FILE" "$IMAGE_PART"; then
            die "Cannot move SquashFS image to staging path: $IMAGE_PART"
        fi
        SQFS_FILE=""
        chmod 600 -- "$IMAGE_PART" || die "Cannot set permissions on SquashFS image"
        image_size="$(stat -c '%s' -- "$IMAGE_PART")" || die "Cannot get size of SquashFS image"
        image_sha="$(sha256_of_file "$IMAGE_PART")" || die "Cannot compute sha256 of SquashFS image"
    fi

    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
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
            "$image_name" "$image_size" "$image_sha" "$REPACK_VERIFIED" \
            "$key_name" "$key_size" "$key_sha" \
            "$header_name" "$header_size" "$header_sha"
    else
        mv -f -- "$IMAGE_PART" "$image_final" || die "Cannot move SquashFS image to final path: $image_final"
        IMAGE_PART=""
        PUBLISHED_FILES+=("$image_final")
        sync "$image_final" 2>/dev/null || log_warn "sync failed for $image_final"

        write_manifest_image "$repack_datetime" \
            "$image_name" "$image_size" "$image_sha" "$REPACK_VERIFIED"
    fi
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
        write_response 0 0 "source archive cleanup failed" "$image_final"
        return 1
    fi
    local -a artifacts=("$image_final")
    [[ -n "$key_final" ]] && artifacts+=("$key_final")
    [[ -n "$header_final" ]] && artifacts+=("$header_final")
    write_response 1 0 "$image_name" "${artifacts[@]}"
    return 0
}
