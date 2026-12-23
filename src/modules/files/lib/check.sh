# files check action

cmd_check() {
    if (($#)); then
        die_usage "files check accepts no arguments"
    fi
    load_files_config

    local failures=0
    local cmd pkg
    local -a checks=(
        "date coreutils" "realpath coreutils" "mktemp coreutils" "mkfifo coreutils"
        "cp coreutils" "mv coreutils" "rm coreutils" "chmod coreutils"
        "chown coreutils" "mkdir coreutils" "sync coreutils" "stat coreutils"
        "sha256sum coreutils" "df coreutils" "dirname coreutils" "basename coreutils"
        "id coreutils" "truncate coreutils" "dd coreutils" "od coreutils"
        "tr coreutils" "cmp coreutils" "tar tar" "zstd zstd" "awk gawk"
        "find findutils" "findmnt util-linux" "sudo sudo" "bash bash"
        "mksquashfs squashfs-tools" "unsquashfs squashfs-tools"
    )
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        checks+=("gpg gnupg" "cryptsetup cryptsetup")
    fi

    for entry in "${checks[@]}"; do
        cmd="${entry%% *}"
        pkg="${entry#* }"
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Command '$cmd' is not installed. Please install package: sudo pacman -S $pkg"
            failures=$((failures + 1))
        fi
    done

    local list label
    for pair in "include:$FILES_INCLUDE_LIST" "exclude:$FILES_EXCLUDE_LIST"; do
        label="${pair%%:*}"
        list="${pair#*:}"
        if [[ ! -f "$list" || ! -r "$list" ]]; then
            log_error "Files ${label} list not found or unreadable: $list"
            failures=$((failures + 1))
        else
            log_info "Files ${label} list: $list"
        fi
    done

    log_info "Files encryption mode: $FILES_ENCRYPTION (verify = $FILES_VERIFY)"
    if [[ -n "${FILES_GPG_HOME_RAW:-}" ]]; then
        if [[ ! -d "$FILES_GPG_HOME" || ! -r "$FILES_GPG_HOME" ]]; then
            log_error "GPG home directory not found or not readable: $FILES_GPG_HOME"
            failures=$((failures + 1))
        else
            log_info "GPG home: $FILES_GPG_HOME"
        fi
    fi
    if [[ "$FILES_ENCRYPTION" == "gpg" ]]; then
        if ((${#GPG_CONFIG_REFS[@]} == 0)); then
            log_error "No GPG recipient keys configured (modules.files.gpg_recipients)"
            failures=$((failures + 1))
        elif command -v gpg >/dev/null 2>&1; then
            GPG_RECIPIENTS=()
            local ref fpr missing=0 duplicate existing
            for ref in "${GPG_CONFIG_REFS[@]}"; do
                ref="${ref#"${ref%%[![:space:]]*}"}"
                ref="${ref%"${ref##*[![:space:]]}"}"
                [[ -n "$ref" ]] || continue
                fpr="$(gpg_encryption_fpr "$ref" public)"
                if [[ -z "$fpr" ]]; then
                    log_error "GPG key not found or has no encryption capability: $ref"
                    failures=$((failures + 1))
                    missing=1
                    continue
                fi
                duplicate=0
                for existing in "${GPG_RECIPIENTS[@]:-}"; do
                    [[ "$existing" == "$fpr" ]] && duplicate=1
                done
                ((duplicate)) || GPG_RECIPIENTS+=("$fpr")
                log_info "Using GPG key: ${ref} (${fpr})"
            done
            if ((!missing)); then
                if gpg_secret_recipient_available; then
                    log_info "Private GPG key available: verification and encrypted image access enabled"
                elif [[ "$FILES_VERIFY" == "always" ]]; then
                    log_error "No recipient GPG key has a usable secret key (verify = always requires one)"
                    failures=$((failures + 1))
                else
                    log_warn "No recipient GPG key has a usable secret key: verification and encrypted image access are unavailable"
                fi
            fi
        fi
    fi

    if ((failures > 0)); then
        write_response 0 0 "${failures} error(s)"
        return 1
    fi
    write_response 1 0 "all checks passed"
    log_info "Files module check passed"
    return 0
}
