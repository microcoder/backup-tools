# files create action

DRY_RUN=0
FORCE_FULL=0
DATETIME=""
MNOW=""
BACKUP_DIR_FILES=""
BACKUP_DIR_REAL=""
BACKUP_EXCLUDE_PATTERNS=()
TEMP_PATHS=()
PART_FILES=()
FILES_ARCHIVE_PATH=""
FILES_ARCHIVE_BYTES=0
CREATE_COMMITTED=0
CREATE_ARCHIVE_PUBLISHED=""
CREATE_SNAR_PATH=""
CREATE_SNAR_BACKUP=""
CREATE_SNAR_EXISTED=0
CREATE_SNAR_TOUCHED=0
CREATE_MANIFEST_PATH=""
CREATE_MANIFEST_BACKUP=""
CREATE_MANIFEST_EXISTED=0
CREATE_MANIFEST_TOUCHED=0

rollback_create_publication() {
    if ((CREATE_COMMITTED)); then
        return 0
    fi
    if [[ -n "$CREATE_ARCHIVE_PUBLISHED" ]] || ((CREATE_SNAR_TOUCHED || CREATE_MANIFEST_TOUCHED)); then
        log_warn "Rolling back published archive and chain metadata"
    fi

    local failed=0
    if [[ -n "$CREATE_ARCHIVE_PUBLISHED" && -e "$CREATE_ARCHIVE_PUBLISHED" ]]; then
        if ! rm -f -- "$CREATE_ARCHIVE_PUBLISHED" 2>/dev/null; then
            log_error "Failed to remove published archive during rollback: $CREATE_ARCHIVE_PUBLISHED"
            failed=1
        fi
    fi
    CREATE_ARCHIVE_PUBLISHED=""

    if ((CREATE_SNAR_TOUCHED)); then
        if ((CREATE_SNAR_EXISTED)); then
            if [[ -f "$CREATE_SNAR_BACKUP" ]]; then
                if ! mv -f -- "$CREATE_SNAR_BACKUP" "$CREATE_SNAR_PATH" 2>/dev/null; then
                    log_error "Failed to restore snapshot during rollback: $CREATE_SNAR_PATH"
                    failed=1
                fi
            else
                log_error "Snapshot backup is missing during rollback: $CREATE_SNAR_BACKUP"
                failed=1
            fi
        elif [[ -e "$CREATE_SNAR_PATH" ]]; then
            if ! rm -f -- "$CREATE_SNAR_PATH" 2>/dev/null; then
                log_error "Failed to remove new snapshot during rollback: $CREATE_SNAR_PATH"
                failed=1
            fi
        fi
        CREATE_SNAR_TOUCHED=0
    fi

    if ((CREATE_MANIFEST_TOUCHED)); then
        if ((CREATE_MANIFEST_EXISTED)); then
            if [[ -f "$CREATE_MANIFEST_BACKUP" ]]; then
                if ! mv -f -- "$CREATE_MANIFEST_BACKUP" "$CREATE_MANIFEST_PATH" 2>/dev/null; then
                    log_error "Failed to restore manifest during rollback: $CREATE_MANIFEST_PATH"
                    failed=1
                fi
            else
                log_error "Manifest backup is missing during rollback: $CREATE_MANIFEST_BACKUP"
                failed=1
            fi
        elif [[ -e "$CREATE_MANIFEST_PATH" ]]; then
            if ! rm -f -- "$CREATE_MANIFEST_PATH" 2>/dev/null; then
                log_error "Failed to remove new manifest during rollback: $CREATE_MANIFEST_PATH"
                failed=1
            fi
        fi
        CREATE_MANIFEST_TOUCHED=0
    fi

    if ((failed)); then
        log_error "Backup rollback is incomplete; inspect $BACKUP_DIR_FILES manually"
    fi
    return 0
}

cleanup_create() {
    local rc=$?
    trap - EXIT INT TERM HUP
    abort_progress
    rollback_create_publication || true
    local p
    for p in "${PART_FILES[@]:-}"; do
        [[ -n "$p" && -e "$p" ]] && rm -f -- "$p" 2>/dev/null || true
    done
    for p in "${TEMP_PATHS[@]:-}"; do
        [[ -n "$p" && -e "$p" ]] && rm -rf -- "$p" 2>/dev/null || true
    done
    exit "$rc"
}

validate_files() {
    [[ -f "$FILES_INCLUDE_LIST" && -r "$FILES_INCLUDE_LIST" ]] ||
        die_preflight "Include list not found or unreadable: $FILES_INCLUDE_LIST"
    [[ -s "$FILES_INCLUDE_LIST" ]] ||
        die_preflight "Include list is empty: $FILES_INCLUDE_LIST"
    [[ -f "$FILES_EXCLUDE_LIST" && -r "$FILES_EXCLUDE_LIST" ]] ||
        die_preflight "Exclude list not found or unreadable: $FILES_EXCLUDE_LIST"
}

check_create_dependencies() {
    local -a checks=(
        date:coreutils realpath:coreutils mktemp:coreutils mkfifo:coreutils
        cp:coreutils mv:coreutils rm:coreutils chmod:coreutils chown:coreutils
        mkdir:coreutils sync:coreutils stat:coreutils sha256sum:coreutils
        dirname:coreutils basename:coreutils id:coreutils cat:coreutils
        awk:gawk tar:tar zstd:zstd bash:bash
    )
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        checks+=(gpg:gnupg)
    fi
    if ((!DRY_RUN)) && needs_sudo; then
        checks+=(sudo:sudo)
    fi
    require_commands "${checks[@]}" || exit 2
}

add_backup_exclude_pattern() {
    local pattern="$1"
    [[ -n "$pattern" ]] || return 0
    local existing
    for existing in "${BACKUP_EXCLUDE_PATTERNS[@]:-}"; do
        if [[ "$existing" == "$pattern" ]]; then
            return 0
        fi
    done
    BACKUP_EXCLUDE_PATTERNS+=("$pattern")
}

escape_tar_exclude_literal() {
    local input="$1" output="" ch i
    for ((i = 0; i < ${#input}; i++)); do
        ch="${input:i:1}"
        case "$ch" in
            \\|\*|\?|\[|\]) output+="\\$ch" ;;
            *) output+="$ch" ;;
        esac
    done
    printf '%s' "$output"
}

prepare_backup_excludes() {
    BACKUP_DIR_REAL="$(realpath -m -- "$BACKUP_DIR")" ||
        die_preflight "Cannot resolve BACKUP_DIR: $BACKUP_DIR"
    BACKUP_EXCLUDE_PATTERNS=()
    add_backup_exclude_pattern "$BACKUP_DIR_REAL"
    add_backup_exclude_pattern "$BACKUP_DIR"

    # Tar matches relative include entries against the path exactly as
    # traversed from the current directory, so also exclude those spellings.
    local rel=""
    if rel="$(realpath -m --relative-to="$PWD" -- "$BACKUP_DIR_REAL" 2>/dev/null)"; then
        add_backup_exclude_pattern "$rel"
        if [[ "$rel" != /* && "$rel" != . && "$rel" != ./* && "$rel" != .. && "$rel" != ../* ]]; then
            add_backup_exclude_pattern "./$rel"
        fi
    fi
    if [[ "$BACKUP_DIR" != "$BACKUP_DIR_REAL" ]] &&
        rel="$(realpath -ms --relative-to="$PWD" -- "$BACKUP_DIR" 2>/dev/null)"; then
        add_backup_exclude_pattern "$rel"
        if [[ "$rel" != /* && "$rel" != . && "$rel" != ./* && "$rel" != .. && "$rel" != ../* ]]; then
            add_backup_exclude_pattern "./$rel"
        fi
    fi
}

check_files_chain_state() {
    local snar_file="${BACKUP_DIR_FILES}/backup_files_${MNOW}.snar"
    local mpath="${BACKUP_DIR_FILES}/manifest.txt"

    if ((FORCE_FULL)); then
        return 0
    fi

    local existing_mode
    if [[ -f "$mpath" ]]; then
        [[ -r "$mpath" ]] || die_preflight "Manifest is not readable: $mpath"
        existing_mode="$(manifest_encryption "$mpath")"
        if [[ -z "$existing_mode" ]]; then
            die_preflight "Manifest is missing encryption metadata: $mpath (use --full to start a new chain or use a new month)"
        fi
        if [[ "$existing_mode" != "$FILES_ENCRYPTION" ]]; then
            die_preflight "Encryption mode mismatch for existing chain: manifest uses '$existing_mode', configuration uses '$FILES_ENCRYPTION' (use --full to start a new chain or use a new month)"
        fi
    fi
    if [[ -f "$snar_file" ]]; then
        [[ -r "$snar_file" ]] || die_preflight "Snapshot file is not readable: $snar_file"
        if [[ ! -f "$mpath" ]]; then
            die_preflight "Manifest is missing for existing incremental chain: $mpath (use --full to start a new chain)"
        fi
    fi
}

print_dry_run() {
    local snar_file="${BACKUP_DIR_FILES}/backup_files_${MNOW}.snar"
    local archive_type="full" ext=".tar.zst"
    [[ "$FILES_ENCRYPTION" == "gpg" ]] && ext=".tar.zst.gpg"
    if ((!FORCE_FULL)) && [[ -f "$snar_file" ]]; then
        archive_type="inc"
    fi

    log_info "Dry run: no files will be created or changed"
    log_info "Backup root: $BACKUP_DIR"
    log_info "Month directory: ${BACKUP_DIR}/${MNOW}"
    log_info "Include list: $FILES_INCLUDE_LIST"
    log_info "Exclude list: $FILES_EXCLUDE_LIST"
    log_info "One file system: $FILES_ONE_FILE_SYSTEM"
    log_info "Check device: $FILES_CHECK_DEVICE"
    log_info "Verify: $FILES_VERIFY"
    log_info "Zstd level: $FILES_ZSTD_LEVEL"
    log_info "Threads: $FILES_THREADS"
    log_info "Files: would create ${archive_type} archive ${BACKUP_DIR_FILES}/backup_files_${DATETIME}_${archive_type}${ext}"
    write_response 1 0 "dry run: would create ${archive_type} archive"
    return 0
}

expand_include_list() {
    local input="$1"
    local output="$2"
    local warnings="${output}.warnings"
    local warning rc=0

    : > "$output" || return 1
    : > "$warnings" || return 1

    # Expand paths and globs under the same privileges as tar so entries
    # inside root-only directories are not silently skipped. Warnings are
    # appended to a file path because sudo closes inherited descriptors > 2.
    sudo_n bash -c '
        set -e
        input="$1"
        warnings="$2"
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ -z "$line" || "$line" == \#* ]]; then
                continue
            fi

            if [[ "$line" == *"*"* || "$line" == *"?"* || "$line" == *"["* ]]; then
                matches=()
                while IFS= read -r match; do
                    if [[ -n "$match" ]]; then
                        matches+=("$match")
                    fi
                done < <(compgen -G "$line" || true)

                if ((${#matches[@]} == 0)); then
                    printf "%s\n" "Include pattern matched nothing, skipping: $line" >> "$warnings"
                    continue
                fi
                for match in "${matches[@]}"; do
                    printf "%s\n" "$match"
                done
            elif [[ -e "$line" || -L "$line" ]]; then
                printf "%s\n" "$line"
            else
                printf "%s\n" "Include path not found, skipping: $line" >> "$warnings"
            fi
        done < "$input"
    ' '_' "$input" "$warnings" >"$output" || rc=$?

    while IFS= read -r warning || [[ -n "$warning" ]]; do
        log_warn "$warning"
    done < "$warnings"
    rm -f -- "$warnings" || true
    return "$rc"
}

update_manifest() {
    local dir="$1"
    local type="$2"
    local filename="$3"
    local full_path="$4"
    local created="$5"
    local verified="$6"

    local mpath
    mpath="$(manifest_path "$dir")"
    local size sha tmp
    size="$(stat -c '%s' -- "$full_path")" || return 1
    sha="$(sha256_of_file "$full_path")" || return 1
    [[ -n "$sha" ]] || return 1

    tmp="$(mktemp "${dir}/.manifest.XXXXXX")" || return 1
    PART_FILES+=("$tmp")

    if [[ "$type" == "full" ]]; then
        {
            manifest_header "$FILES_ENCRYPTION" "$verified"
            manifest_line "$type" "$filename" "$created" "$size" "$sha"
        } > "$tmp" || return 1
    else
        if [[ ! -f "$mpath" ]]; then
            log_error "Manifest is missing for existing incremental chain: $mpath (use --full to start a new chain)"
            return 1
        fi
        local existing_mode
        existing_mode="$(manifest_encryption "$mpath")"
        if [[ "$existing_mode" != "$FILES_ENCRYPTION" ]]; then
            log_error "Encryption mode mismatch for existing chain: manifest uses '$existing_mode', configuration uses '$FILES_ENCRYPTION'"
            return 1
        fi
        {
            manifest_header "$FILES_ENCRYPTION" "$verified"
            awk '!/^#/ && NF { print }' "$mpath"
            manifest_line "$type" "$filename" "$created" "$size" "$sha"
        } > "$tmp" || return 1
    fi

    mv -f -- "$tmp" "$mpath" || return 1
    # Avoid removing the temporary path twice after a successful rename.
    local i
    for i in "${!PART_FILES[@]}"; do
        if [[ "${PART_FILES[$i]}" == "$tmp" ]]; then
            unset 'PART_FILES[i]'
        fi
    done
    PART_FILES=("${PART_FILES[@]}")
    return 0
}

create_tar_archive_stream() {
    local include_file="$1" tmp_snar="$2" progress_fifo="$3" tar_err_log="$4"
    local incremental="${5:-0}"
    local -a backup_exclude_args=()
    local pattern
    for pattern in "${BACKUP_EXCLUDE_PATTERNS[@]}"; do
        backup_exclude_args+=("--exclude=$(escape_tar_exclude_literal "$pattern")")
    done

    # check_device=false avoids false full dumps when st_dev changes (for
    # example Btrfs subvolume anonymous device numbers across reboots); true
    # restores GNU tar device checking. one_file_system=true adds GNU tar
    # --one-file-system so tar stays on the starting filesystem. Directory
    # warnings are explicitly enabled for incremental runs and disabled for
    # full runs because verbose progress output (--verbose) otherwise makes
    # GNU tar report every directory as new. Built-in BACKUP_DIR patterns are
    # glob-escaped and anchored, then --no-anchored restores default matching
    # for user --exclude-from patterns. Do not pass --wildcards explicitly:
    # GNU tar 1.35 lets it override --listed-incremental wildcard handling and
    # omit directory dump entries from the snapshot.
    sudo_n bash -c '
        exclude_file="$1"
        include_file="$2"
        tmp_snar="$3"
        owner_uid="$4"
        owner_gid="$5"
        progress_file="$6"
        check_device="$7"
        incremental="$8"
        one_file_system="$9"
        shift 9
        extra_opts=()
        if [ -n "$progress_file" ]; then
            extra_opts=(--verbose "--index-file=$progress_file")
        fi
        device_opts=(--no-check-device)
        if [ "$check_device" = "true" ]; then
            device_opts=(--check-device)
        fi
        filesystem_opts=()
        if [ "$one_file_system" = "true" ]; then
            filesystem_opts=(--one-file-system)
        fi
        warning_opts=()
        if [ "$incremental" = "1" ]; then
            warning_opts=(--warning=rename-directory --warning=new-directory)
        else
            warning_opts=(--warning=no-rename-directory --warning=no-new-directory)
        fi
        backup_exclude_opts=(--anchored "$@")
        tar --create "${extra_opts[@]}" "${device_opts[@]}" "${filesystem_opts[@]}" \
            "${warning_opts[@]}" \
            --ignore-failed-read \
            "${backup_exclude_opts[@]}" \
            --no-anchored \
            --exclude-from="$exclude_file" \
            --files-from="$include_file" \
            --listed-incremental="$tmp_snar" \
            --xattrs --xattrs-include="*" --acls --sparse \
            -f -
        rc=$?
        if [ "$rc" -eq 1 ]; then
            rc=10
        fi
        if [ -e "$tmp_snar" ]; then
            chown "$owner_uid:$owner_gid" -- "$tmp_snar" 2>/dev/null || true
            chmod 600 -- "$tmp_snar" 2>/dev/null || true
        fi
        exit "$rc"
    ' '_' "$FILES_EXCLUDE_LIST" "$include_file" "$tmp_snar" "$(id -u)" "$(id -g)" "$progress_fifo" \
        "$FILES_CHECK_DEVICE" "$incremental" "$FILES_ONE_FILE_SYSTEM" "${backup_exclude_args[@]}" 2>"$tar_err_log"
}

backup_files() {
    local files_dir="$BACKUP_DIR_FILES"
    local snar_file="${files_dir}/backup_files_${MNOW}.snar"
    local work_dir="" include_expanded archive_type base_name ext=".tar.zst"
    local final_archive part_archive tmp_snar tar_incremental=0
    local -a ps=()

    mkdir -p -- "$files_dir" || {
        log_error "Cannot create files backup directory: $files_dir"
        return 1
    }

    work_dir="$(make_staging_subdir files-work)" || {
        log_error "Cannot create temporary directory under $BACKUP_DIR"
        return 1
    }
    TEMP_PATHS+=("$work_dir")

    include_expanded="${work_dir}/include.txt"
    if ! expand_include_list "$FILES_INCLUDE_LIST" "$include_expanded"; then
        log_error "Failed to prepare expanded include list"
        return 1
    fi
    if [[ ! -s "$include_expanded" ]]; then
        log_error "Include list is empty after filtering: $FILES_INCLUDE_LIST"
        return 1
    fi

    if ((FORCE_FULL)) || [[ ! -f "$snar_file" ]]; then
        archive_type="full"
    else
        archive_type="inc"
        if [[ ! -f "${files_dir}/manifest.txt" ]]; then
            log_error "Manifest is missing for existing incremental chain: ${files_dir}/manifest.txt (use --full to start a new chain)"
            return 1
        fi
    fi

    [[ "$FILES_ENCRYPTION" == "gpg" ]] && ext=".tar.zst.gpg"
    base_name="backup_files_${DATETIME}_${archive_type}${ext}"
    final_archive="${files_dir}/${base_name}"
    if [[ -e "$final_archive" ]]; then
        log_error "Archive already exists: $final_archive"
        return 1
    fi

    part_archive="${files_dir}/.${base_name}.part"
    PART_FILES+=("$part_archive")
    tmp_snar="${work_dir}/snapshot.snar"

    if [[ "$archive_type" == "inc" ]]; then
        tar_incremental=1
        cp -- "$snar_file" "$tmp_snar" || {
            log_error "Cannot copy existing snapshot file: $snar_file"
            return 1
        }
    fi

    local progress_fifo="" tar_err_log="${work_dir}/tar.stderr"
    local -a recipient_args=()
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        gpg_recipient_args recipient_args
    fi

    log_info "Creating ${archive_type} files backup: $final_archive"

    : > "$tar_err_log" || {
        log_error "Cannot create tar stderr log: $tar_err_log"
        return 1
    }
    if start_progress "${work_dir}/progress.fifo" "Archiving"; then
        progress_fifo="$PROGRESS_FIFO"
    fi

    # Run tar inside sudo; map tar exit code 1 (warnings) to 10 so it can be
    # distinguished from sudo authentication failure (exit code 1).
    set +e
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        create_tar_archive_stream "$include_expanded" "$tmp_snar" "$progress_fifo" "$tar_err_log" "$tar_incremental" |
            zstd --threads="$FILES_THREADS" "-${FILES_ZSTD_LEVEL}" |
            gpg --batch --yes --trust-model always \
                --encrypt "${recipient_args[@]}" \
                --compress-algo=none \
                --output "$part_archive"
        ps=("${PIPESTATUS[@]}")
    else
        create_tar_archive_stream "$include_expanded" "$tmp_snar" "$progress_fifo" "$tar_err_log" "$tar_incremental" |
            zstd --threads="$FILES_THREADS" "-${FILES_ZSTD_LEVEL}" > "$part_archive"
        ps=("${PIPESTATUS[@]}")
    fi
    set -e
    stop_progress
    if [[ -s "$tar_err_log" ]]; then
        if ! cat -- "$tar_err_log" >&2; then
            log_warn "Failed to read tar stderr log: $tar_err_log"
        fi
    fi

    local sudo_rc="${ps[0]:-1}"
    local zstd_rc="${ps[1]:-1}"
    local gpg_rc=0
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        gpg_rc="${ps[2]:-1}"
    fi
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
        log_error "Files backup failed; archive was not saved and snapshot was not updated"
        return 1
    fi

    local verified="false"
    if [[ "$FILES_VERIFY" == "never" ]]; then
        log_info "Skipping files archive verification (verify = never)"
    elif [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        if gpg_secret_recipient_available; then
            log_info "Verifying encrypted files archive (GnuPG may ask for the key passphrase)..."
            if ! verify_tar_archive_stream "$part_archive" gpg; then
                log_error "Archive verification failed (gpg=${ARCHIVE_TEST_GPG_STATUS}, zstd=${ARCHIVE_TEST_ZSTD_STATUS}); partial archive removed; snapshot and manifest unchanged"
                rm -f -- "$part_archive" || true
                return 1
            fi
            verified="true"
        else
            if [[ "$FILES_VERIFY" == "always" ]]; then
                log_error "No recipient GPG key has a usable secret key (verify = always requires one)"
                rm -f -- "$part_archive" || true
                return 1
            fi
            log_warn "No recipient GPG key has a usable secret key; skipping files archive verification (verify = auto)"
        fi
    else
        log_info "Verifying files archive with zstd..."
        if ! verify_tar_archive_stream "$part_archive" none; then
            log_error "Archive verification failed (zstd); partial archive removed; snapshot and manifest unchanged"
            rm -f -- "$part_archive" || true
            return 1
        fi
        verified="true"
    fi

    local mpath="${files_dir}/manifest.txt"
    CREATE_SNAR_PATH="$snar_file"
    CREATE_MANIFEST_PATH="$mpath"
    if [[ -f "$snar_file" ]]; then
        CREATE_SNAR_EXISTED=1
        CREATE_SNAR_BACKUP="${work_dir}/snapshot.previous"
        if ! cp -p -- "$snar_file" "$CREATE_SNAR_BACKUP"; then
            log_error "Cannot back up snapshot file before update: $snar_file"
            return 1
        fi
    fi
    if [[ -f "$mpath" ]]; then
        CREATE_MANIFEST_EXISTED=1
        CREATE_MANIFEST_BACKUP="${work_dir}/manifest.previous"
        if ! cp -p -- "$mpath" "$CREATE_MANIFEST_BACKUP"; then
            log_error "Cannot back up manifest before update: $mpath"
            return 1
        fi
    fi

    if ! mv -f -- "$part_archive" "$final_archive"; then
        log_error "Failed to move archive to final path: $final_archive"
        return 1
    fi
    CREATE_ARCHIVE_PUBLISHED="$final_archive"
    sync "$final_archive" 2>/dev/null || log_warn "sync failed for $final_archive"

    CREATE_SNAR_TOUCHED=1
    if ! mv -f -- "$tmp_snar" "$snar_file"; then
        log_error "Failed to update snapshot file: $snar_file"
        return 1
    fi
    sync "$snar_file" 2>/dev/null || true

    CREATE_MANIFEST_TOUCHED=1
    if ! update_manifest "$files_dir" "$archive_type" "$base_name" "$final_archive" "$DATETIME" "$verified"; then
        log_error "Failed to update manifest in $files_dir"
        return 1
    fi
    CREATE_COMMITTED=1

    FILES_ARCHIVE_PATH="$final_archive"
    FILES_ARCHIVE_BYTES="$(stat -c '%s' -- "$final_archive" 2>/dev/null || echo 0)"
    log_info "Files backup created: $final_archive"
    return 0
}

cmd_create() {
    if (($#)); then
        die_usage "files create does not accept positional arguments (use 'backup-tools files create --help')"
    fi
    load_files_config
    DRY_RUN="${BACKUP_TOOLS_DRY_RUN:-0}"
    FORCE_FULL="${BACKUP_TOOLS_FULL:-0}"
    DATETIME="${BACKUP_TOOLS_DATETIME:-$(date '+%Y.%m.%d-%H%M%S')}"
    MNOW="${BACKUP_TOOLS_MONTH:-${DATETIME:0:7}}"
    BACKUP_DIR_FILES="${BACKUP_DIR}/${MNOW}/files"

    install_cleanup_traps cleanup_create

    validate_files
    check_create_dependencies
    check_writable_dir "$BACKUP_DIR_FILES"
    check_files_chain_state
    prepare_backup_excludes
    log_info "Excluding BACKUP_DIR from archive: $BACKUP_DIR_REAL"

    if ((DRY_RUN)); then
        if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
            resolve_gpg_keys 1
        fi
        print_dry_run
        return 0
    fi

    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        resolve_gpg_keys 1
        if [[ "$FILES_VERIFY" == "always" ]] && ! gpg_secret_recipient_available; then
            die_preflight "No recipient GPG key has a usable secret key (verify = always requires one)"
        fi
    fi

    if ! backup_files; then
        log_error "Files backup failed"
        return 1
    fi
    write_response 1 0 "1 file, $(format_size "$FILES_ARCHIVE_BYTES")" "$FILES_ARCHIVE_PATH"
    return 0
}
