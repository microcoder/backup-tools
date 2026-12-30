#!/usr/bin/env bash
#
# Integration tests for the modular backup-tools 0.11 core and official modules.
# All backup data is written to temporary directories; external commands that
# would need real privileges or services (sudo, incus, mount) are replaced
# with local stubs.  GnuPG, tar, zstd, cryptsetup and squashfs-tools are real.
#
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
SRC_DIR="$REPO_DIR/src"
DOCS_DIR="$REPO_DIR/docs"
HELP_EN="$DOCS_DIR/help.md"
HELP_RU="$DOCS_DIR/help.ru.md"
CLI="$SRC_DIR/backup-tools"
MODULES_DIR="$SRC_DIR/modules"
PROJECT_VERSION="0.11.0"

GPG_UID='Backup Key <backup@localhost>'
GPG_UID_2='Recovery Key <recovery@localhost>'
PASSWORD='testpass'
BASE_PATH="$PATH"
REAL_TAR="$(type -P tar)"
REAL_ZSTD="$(type -P zstd)"
REAL_DD="$(type -P dd)"
REAL_GPG="$(type -P gpg)"
REAL_CRYPTSETUP="$(type -P cryptsetup)"
REAL_MKSQUASHFS="$(type -P mksquashfs)"
REAL_SHA256SUM="$(type -P sha256sum)"
REAL_MV="$(type -P mv)"
REAL_SUDO="$(type -P sudo || true)"
if [[ -z "$REAL_CRYPTSETUP" || -z "$REAL_MKSQUASHFS" ]]; then
    echo "cryptsetup and squashfs-tools are required for tests" >&2
    exit 1
fi

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/backup-tests.XXXXXX")" || exit 1
MOCKS="$TEST_ROOT/mocks"
SHARED_GNUPGHOME="$TEST_ROOT/gnupg"
mkdir -p "$MOCKS" "$SHARED_GNUPGHOME"
chmod 700 "$SHARED_GNUPGHOME"

PASS=0
FAIL=0
FAILED_TESTS=()
SKIPPED=0
ROOT_CLEANUP_PATHS=()

cleanup_all() {
    local root_path
    if command -v gpgconf >/dev/null 2>&1; then
        GNUPGHOME="$SHARED_GNUPGHOME" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    fi
    for root_path in "${ROOT_CLEANUP_PATHS[@]:-}"; do
        [[ -n "$root_path" ]] || continue
        if [[ -n "$REAL_SUDO" ]]; then
            "$REAL_SUDO" -n rm -rf -- "$root_path" >/dev/null 2>&1 || true
        fi
    done
    rm -rf -- "$TEST_ROOT" 2>/dev/null || true
}
trap cleanup_all EXIT

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------
pass() {
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    FAILED_TESTS+=("$1")
    printf 'FAIL: %s\n' "$1"
    if [[ -n "${2:-}" ]]; then
        printf '      %s\n' "$2"
    fi
}

skip() {
    SKIPPED=$((SKIPPED + 1))
    printf 'SKIP: %s\n' "$1"
}

assert_status() {
    local expected="$1" actual="$2" msg="$3"
    if [[ "$expected" == "$actual" ]]; then
        pass "$msg"
    else
        fail "$msg" "expected exit status $expected, got $actual"
    fi
}

assert_eq() {
    local expected="$1" actual="$2" msg="$3"
    if [[ "$expected" == "$actual" ]]; then
        pass "$msg"
    else
        fail "$msg" "expected [$expected], got [${actual:0:200}]"
    fi
}

assert_true() {
    local msg="$1"
    shift
    if "$@"; then
        pass "$msg"
    else
        fail "$msg"
    fi
}

assert_file_exists() {
    local path="$1" msg="$2"
    if [[ -f "$path" ]]; then
        pass "$msg"
    else
        fail "$msg" "file missing: $path"
    fi
}

assert_file_missing() {
    local path="$1" msg="$2"
    if [[ ! -e "$path" ]]; then
        pass "$msg"
    else
        fail "$msg" "file unexpectedly exists: $path"
    fi
}

assert_lock_released() {
    local dir="$1" msg="$2"
    if [[ -d "$dir" ]] && flock -n "$dir" true 2>/dev/null; then
        pass "$msg"
    else
        fail "$msg" "backup directory missing or still locked: $dir"
    fi
}

assert_contains() {
    local file="$1" pattern="$2" msg="$3"
    if grep -Fq -- "$pattern" "$file"; then
        pass "$msg"
    else
        fail "$msg" "pattern '$pattern' not found in $file"
        if [[ -f "$file" ]]; then
            tail -n 15 "$file" | sed 's/^/        /'
        fi
    fi
}

assert_not_contains() {
    local file="$1" pattern="$2" msg="$3"
    if grep -Fq -- "$pattern" "$file"; then
        fail "$msg" "pattern '$pattern' unexpectedly found in $file"
    else
        pass "$msg"
    fi
}

assert_no_residue() {
    local root="$1" msg="$2"
    local found
    found="$(find "$root" \( -name '*.part' -o -name '.tmp-*' -o -name '.manifest.*' \) -print -quit 2>/dev/null || true)"
    if [[ -z "$found" ]]; then
        pass "$msg"
    else
        fail "$msg" "temporary residue found: $found"
    fi
}

# ---------------------------------------------------------------------------
# Mocks
# ---------------------------------------------------------------------------
cat > "$MOCKS/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_SUDO_LOG:-}" ]]; then
    log_line="$*"
    log_line="${log_line//$'\n'/ }"
    printf '%s\n' "$log_line" >> "$FAKE_SUDO_LOG"
fi

mode_stdin=0
mode_noninteractive=0
mode_validate=0
prompt_suppressed=0
orig_args="$*"
args=()

while (($#)); do
    a="$1"
    shift
    case "$a" in
        --stdin|-S) mode_stdin=1 ;;
        --non-interactive|-n) mode_noninteractive=1 ;;
        --validate|-v) mode_validate=1 ;;
        --prompt=*) prompt_suppressed=1 ;;
        -p)
            shift || true
            prompt_suppressed=1
            ;;
        -k|-lS|--reset-timestamp) ;;
        --preserve-env|-E) ;;
        --)
            args+=("$@")
            break
            ;;
        *) args+=("$a") ;;
    esac
done

if ((mode_validate)) || [[ " $orig_args " == *" -lS "* ]]; then
    if ((!prompt_suppressed)); then
        printf '[sudo] password for test: ' >&2
    fi
    IFS= read -r pw || pw=""
    if [[ "$pw" == "${FAKE_SUDO_PASSWORD:-testpass}" ]]; then
        [[ -n "${FAKE_SUDO_AUTH_FILE:-}" ]] && : > "$FAKE_SUDO_AUTH_FILE"
        exit 0
    fi
    exit 1
fi

if ((mode_stdin)); then
    if ((!prompt_suppressed)); then
        printf '[sudo] password for test: ' >&2
    fi
    IFS= read -r pw || pw=""
    if [[ "$pw" != "${FAKE_SUDO_PASSWORD:-testpass}" ]]; then
        exit 1
    fi
fi

if ((mode_noninteractive)); then
    if [[ -n "${FAKE_SUDO_AUTH_FILE:-}" && ! -e "$FAKE_SUDO_AUTH_FILE" ]]; then
        echo "sudo: a password is required" >&2
        exit 1
    fi
fi

hang_cmd="${FAKE_SUDO_HANG_CMD:-bash -c}"
if [[ -n "${FAKE_SUDO_HANG_MARKER:-}" && " ${args[*]} " == *" ${hang_cmd} "* ]]; then
    : > "$FAKE_SUDO_HANG_MARKER"
    sleep "${FAKE_SUDO_HANG_SECONDS:-30}"
fi

if [[ "${FAKE_SUDO_FAIL_TAR:-0}" == "1" && " ${args[*]} " == *" tar --create "* ]]; then
    exit 2
fi

if ((${#args[@]} == 0)); then
    exit 0
fi
if [[ -n "${FAKE_MAPPER_DIR:-}" ]]; then
    for i in "${!args[@]}"; do
        case "${args[$i]}" in
            /dev/mapper/*) args[$i]="${FAKE_MAPPER_DIR}/${args[$i]#/dev/mapper/}" ;;
            of=/dev/mapper/*) args[$i]="of=${FAKE_MAPPER_DIR}/${args[$i]#of=/dev/mapper/}" ;;
            if=/dev/mapper/*) args[$i]="if=${FAKE_MAPPER_DIR}/${args[$i]#if=/dev/mapper/}" ;;
        esac
    done
fi
exec "${args[@]}"
EOF

cat > "$MOCKS/incus" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_INCUS_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$FAKE_INCUS_LOG"
fi
if [[ -n "${FAKE_INCUS_SOCKET_LOG:-}" ]]; then
    printf '%s\n' "${INCUS_SOCKET:-}" >> "$FAKE_INCUS_SOCKET_LOG"
fi
if [[ -n "${FAKE_INCUS_HANG_MARKER:-}" && "$*" == *"${FAKE_INCUS_HANG_MATCH:-export}"* ]]; then
    : > "$FAKE_INCUS_HANG_MARKER"
    sleep "${FAKE_INCUS_HANG_SECONDS:-30}"
fi
fail=" ${FAKE_INCUS_FAIL:-} "

case "${1:-}" in
    list)
        if [[ "$fail" == *" list "* ]]; then
            echo "incus mock: list failed" >&2
            exit 1
        fi
        printf 'ct-one\nct-two\n'
        ;;
    export)
        name="${2:-}"
        out="${3:-}"
        if [[ "$fail" == *" export:$name "* ]]; then
            printf 'partial-export' > "$out"
            echo "incus mock: export failed for $name" >&2
            exit 1
        fi
        printf 'fake-export-%s\n' "$name" > "$out"
        ;;
    query)
        path="${2:-}"
        case "$path" in
            /1.0/profiles)
                if [[ "$fail" == *" profiles-list "* ]]; then
                    echo "incus mock: profiles query failed" >&2
                    exit 1
                fi
                printf '[\n\t"/1.0/profiles/default",\n\t"/1.0/profiles/custom"\n]\n'
                ;;
            /1.0/profiles/*)
                name="${path##*/}"
                if [[ "$fail" == *" profiles:$name "* ]]; then
                    echo "incus mock: profile query failed: $name" >&2
                    exit 1
                fi
                printf '{\n\t"name": "%s"\n}\n' "$name"
                ;;
            /1.0/networks)
                if [[ "$fail" == *" networks-list "* ]]; then
                    echo "incus mock: networks query failed" >&2
                    exit 1
                fi
                printf '[\n\t"/1.0/networks/incusbr0",\n\t"/1.0/networks/br1"\n]\n'
                ;;
            /1.0/networks/*)
                name="${path##*/}"
                if [[ "$fail" == *" networks:$name "* ]]; then
                    echo "incus mock: network query failed: $name" >&2
                    exit 1
                fi
                printf '{\n\t"name": "%s"\n}\n' "$name"
                ;;
            *)
                echo "incus mock: unexpected query path: $path" >&2
                exit 1
                ;;
        esac
        ;;
    admin)
        if [[ "${2:-}" == "sql" && "${3:-}" == "global" && "${4:-}" == ".dump" ]]; then
            if [[ "$fail" == *" sql-global "* ]]; then
                printf 'partial-global'
                exit 1
            fi
            echo "-- global sql dump"
        elif [[ "${2:-}" == "sql" && "${3:-}" == "local" && "${4:-}" == ".dump" ]]; then
            if [[ "$fail" == *" sql-local "* ]]; then
                printf 'partial-local'
                exit 1
            fi
            echo "-- local sql dump"
        else
            echo "incus mock: unexpected admin args: $*" >&2
            exit 1
        fi
        ;;
    *)
        echo "incus mock: unexpected args: $*" >&2
        exit 1
        ;;
esac
EOF

cat > "$MOCKS/jq" <<'PYEOF'
#!/usr/bin/env python3
import json
import sys

args = sys.argv[1:]
text = sys.stdin.read()
try:
    data = json.loads(text)
except Exception as exc:
    sys.stderr.write(f"jq mock: parse error: {exc}\n")
    sys.exit(5)

raw = ("-r" in args) or ("--raw-output" in args)
expr = args[-1] if args else ""

if raw and "split" in expr:
    items = data.get("metadata") if isinstance(data, dict) else data
    if not isinstance(items, list):
        sys.stderr.write("jq mock: expected a list\n")
        sys.exit(5)
    for item in items:
        print(str(item).rstrip("/").split("/")[-1])
elif expr == ".metadata":
    if not isinstance(data, dict) or "metadata" not in data:
        sys.stderr.write("jq mock: metadata missing\n")
        sys.exit(5)
    print(json.dumps(data["metadata"], ensure_ascii=False))
else:
    sys.stderr.write(f"jq mock: unsupported expression: {expr}\n")
    sys.exit(5)
PYEOF

cat > "$MOCKS/cryptsetup" <<'EOF_MOCK_CRYPTSETUP'
#!/usr/bin/env bash
set -u
REAL_CRYPTSETUP="@REAL_CRYPTSETUP@"
if [[ -n "${FAKE_CRYPTSETUP_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$FAKE_CRYPTSETUP_LOG"
fi

args=("$@")
action=""
action_idx=-1
i=0
while (( i < ${#args[@]} )); do
    a="${args[$i]}"
    case "$a" in
        --type|--key-file|-d|--header|--key-slot|-S|--cipher|--key-size|--pbkdf|--offset|-o|--size|-b)
            i=$((i + 2))
            continue
            ;;
        --*=*)
            i=$((i + 1))
            continue
            ;;
        -*)
            i=$((i + 1))
            continue
            ;;
        *)
            action="$a"
            action_idx=$i
            break
            ;;
    esac
done

if [[ -z "$action" ]]; then
    exec "$REAL_CRYPTSETUP" "$@"
fi

if [[ "${FAKE_CRYPTSETUP_FAIL:-}" == "$action" && "$action" != "open" && "$action" != "close" ]]; then
    exit 1
fi

if [[ "$action" == "close" ]]; then
    if [[ "${FAKE_CRYPTSETUP_FAIL:-}" == "close" ]]; then
        exit 1
    fi
    mapper="${args[$((action_idx + 1))]:-}"
    [[ -n "$mapper" ]] || exit 1
    if [[ -n "${FAKE_MAPPER_DIR:-}" ]]; then
        if [[ ! -f "$FAKE_MAPPER_DIR/maps/$mapper" ]]; then
            echo "mock cryptsetup: mapper is not open: $mapper" >&2
            exit 1
        fi
        bname="$(cat -- "$FAKE_MAPPER_DIR/maps/$mapper")"
        if [[ -f "$FAKE_MAPPER_DIR/$mapper" ]]; then
            mkdir -p -- "$FAKE_MAPPER_DIR/plain"
            cp -- "$FAKE_MAPPER_DIR/$mapper" "$FAKE_MAPPER_DIR/plain/$bname"
            rm -f -- "$FAKE_MAPPER_DIR/$mapper"
        fi
        rm -f -- "$FAKE_MAPPER_DIR/maps/$mapper"
    fi
    exit 0
fi

if [[ "$action" != "open" ]]; then
    exec "$REAL_CRYPTSETUP" "$@"
fi

test_pass=0
readonly_flag=0
header=""
key_file=""
key_file_set=0
operands=()
j=$((action_idx + 1))
while (( j < ${#args[@]} )); do
    a="${args[$j]}"
    case "$a" in
        --test-passphrase)
            test_pass=1
            j=$((j + 1))
            ;;
        --readonly|--read-only|-r)
            readonly_flag=1
            j=$((j + 1))
            ;;
        --key-file|-d)
            key_file="${args[$((j + 1))]:-}"
            key_file_set=1
            j=$((j + 2))
            ;;
        --key-file=*)
            key_file="${a#--key-file=}"
            key_file_set=1
            j=$((j + 1))
            ;;
        --header)
            header="${args[$((j + 1))]:-}"
            j=$((j + 2))
            ;;
        --header=*)
            header="${a#--header=}"
            j=$((j + 1))
            ;;
        --type|--key-slot|-S)
            j=$((j + 2))
            ;;
        -*)
            j=$((j + 1))
            ;;
        *)
            operands+=("$a")
            j=$((j + 1))
            ;;
    esac
done

if (( test_pass )); then
    if [[ "${FAKE_CRYPTSETUP_FAIL:-}" == "open-test" ]]; then
        exit 1
    fi
    exec "$REAL_CRYPTSETUP" "$@"
fi

if [[ "${FAKE_CRYPTSETUP_FAIL:-}" == "open" ]]; then
    exit 1
fi

key=""
if (( key_file_set )); then
    if [[ "$key_file" == "-" ]]; then
        key="$(cat)"
    elif [[ -f "$key_file" ]]; then
        key="$(cat -- "$key_file")"
    else
        echo "mock cryptsetup: key file not found: $key_file" >&2
        exit 1
    fi
fi

image="${operands[0]:-}"
mapper="${operands[1]:-}"
if [[ -z "$image" || -z "$mapper" || "$mapper" == */* ]]; then
    echo "mock cryptsetup: invalid open operands: image='$image' mapper='$mapper'" >&2
    exit 1
fi

header_args=()
if [[ -n "$header" ]]; then
    header_args=(--header "$header")
fi
if ! printf '%s' "$key" | "$REAL_CRYPTSETUP" open --test-passphrase \
    "${header_args[@]}" --key-file - "$image" >/dev/null 2>&1; then
    echo "mock cryptsetup: passphrase verification failed" >&2
    exit 1
fi

if [[ -z "${FAKE_MAPPER_DIR:-}" ]]; then
    echo "mock cryptsetup: FAKE_MAPPER_DIR is not set" >&2
    exit 1
fi
mkdir -p -- "$FAKE_MAPPER_DIR/plain" "$FAKE_MAPPER_DIR/maps"
if [[ -f "$FAKE_MAPPER_DIR/maps/$mapper" ]]; then
    echo "mock cryptsetup: mapper already exists: $mapper" >&2
    exit 1
fi
mapper_path="$FAKE_MAPPER_DIR/$mapper"
bname="$(basename -- "$image")"
bname="${bname#.}"
bname="${bname%.part}"
stored="$FAKE_MAPPER_DIR/plain/$bname"
if [[ -f "$stored" ]]; then
    cp -- "$stored" "$mapper_path"
else
    : > "$mapper_path"
fi
printf '%s\n' "$bname" > "$FAKE_MAPPER_DIR/maps/$mapper"
exit 0
EOF_MOCK_CRYPTSETUP
sed -i "s|@REAL_CRYPTSETUP@|$REAL_CRYPTSETUP|g" "$MOCKS/cryptsetup"

cat > "$MOCKS/mount" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_MOUNT_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$FAKE_MOUNT_LOG"
fi
if [[ "${FAKE_MOUNT_FAIL:-0}" == "1" ]]; then
    echo "mock mount: failed" >&2
    exit 1
fi
args=("$@")
count=${#args[@]}
if ((count < 2)); then
    echo "mock mount: missing source/target" >&2
    exit 1
fi
source_path="${args[$((count - 2))]}"
target_path="${args[$((count - 1))]}"
if [[ ! -e "$source_path" ]]; then
    echo "mock mount: source not found: $source_path" >&2
    exit 1
fi
if [[ -n "${FAKE_MOUNTS_FILE:-}" ]]; then
    printf '%s\t%s\n' "$source_path" "$target_path" >> "$FAKE_MOUNTS_FILE"
fi
exit 0
EOF

cat > "$MOCKS/umount" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_UMOUNT_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$FAKE_UMOUNT_LOG"
fi
if [[ "${FAKE_UMOUNT_FAIL:-0}" == "1" ]]; then
    echo "mock umount: failed" >&2
    exit 1
fi
args=("$@")
count=${#args[@]}
target="${args[$((count - 1))]:-}"
if [[ -n "${FAKE_MOUNTS_FILE:-}" && -f "$FAKE_MOUNTS_FILE" ]] &&
    grep -Fq -- $'\t'"$target" "$FAKE_MOUNTS_FILE"; then
    grep -Fv -- $'\t'"$target" "$FAKE_MOUNTS_FILE" > "$FAKE_MOUNTS_FILE.tmp" || true
    mv -f -- "$FAKE_MOUNTS_FILE.tmp" "$FAKE_MOUNTS_FILE"
    exit 0
fi
echo "mock umount: not mounted: $target" >&2
exit 32
EOF

chmod +x "$MOCKS/sudo" "$MOCKS/incus" "$MOCKS/jq" "$MOCKS/cryptsetup" \
    "$MOCKS/mount" "$MOCKS/umount"

# Generate one shared test key (empty passphrase to keep tests non-interactive).
if ! GNUPGHOME="$SHARED_GNUPGHOME" gpg --batch --passphrase '' \
    --quick-generate-key "$GPG_UID" rsa2048 encr 0 >/dev/null 2>&1; then
    echo "Failed to generate test GPG key" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Per-test environment
# ---------------------------------------------------------------------------
T=""
TEST_BACKUP_DIR=""
TEST_SUDO_LOG=""
TEST_SUDO_AUTH=""
TEST_INCLUDE=""
TEST_EXCLUDE=""
TEST_CONFIG=""

write_files_config() {
    local encryption="${1:-gpg}" verify="${2:-auto}" extra="${3:-}"
    TEST_CONFIG="$T/backup.toml"
    {
        cat <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = ["files"]
on_error = "continue"

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "$encryption"
verify = "$verify"
gpg_recipients = [
  "$GPG_UID",
]
zstd_level = 1
threads = 1
EOF
        [[ -n "$extra" ]] && printf '%s\n' "$extra"
    } > "$TEST_CONFIG"
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
}

init_case() {
    local name="$1"
    T="$TEST_ROOT/$name"
    rm -rf -- "$T"
    mkdir -p "$T/bin" "$T/data" "$T/backup" "$T/mapper/plain" "$T/mapper/maps"
    ln -s "$MOCKS/sudo" "$T/bin/sudo"
    ln -s "$MOCKS/cryptsetup" "$T/bin/cryptsetup"
    ln -s "$MOCKS/mount" "$T/bin/mount"
    ln -s "$MOCKS/umount" "$T/bin/umount"

    TEST_BACKUP_DIR="$T/backup"
    TEST_SUDO_LOG="$T/sudo.log"
    TEST_SUDO_AUTH="$T/sudo.auth"
    TEST_INCLUDE="$T/include.txt"
    TEST_EXCLUDE="$T/exclude.txt"
    : > "$TEST_INCLUDE"
    : > "$TEST_EXCLUDE"
    : > "$TEST_SUDO_LOG"

    export PATH="$T/bin:$BASE_PATH"
    export GNUPGHOME="$SHARED_GNUPGHOME"
    export FAKE_SUDO_LOG="$TEST_SUDO_LOG"
    export FAKE_SUDO_AUTH_FILE="$TEST_SUDO_AUTH"
    export FAKE_SUDO_PASSWORD="$PASSWORD"
    export FAKE_MAPPER_DIR="$T/mapper"
    export FAKE_CRYPTSETUP_LOG="$T/cryptsetup.log"
    : > "$FAKE_CRYPTSETUP_LOG"
    export FAKE_MOUNT_LOG="$T/mount.log"
    export FAKE_UMOUNT_LOG="$T/umount.log"
    export FAKE_MOUNTS_FILE="$T/mounts"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"
    unset BACKUP_TOOLS_CONFIG BACKUP_TOOLS_CONFIG_DIR BACKUP_TOOLS_SYSTEM_CONFIG BACKUP_TOOLS_PROGRESS \
        BACKUP_TOOLS_MODULES_DIR BACKUP_TOOLS_SKIP_MOUNT_CHECK \
        FAKE_INCUS_FAIL FAKE_INCUS_LOG FAKE_INCUS_SOCKET_LOG \
        FAKE_INCUS_HANG_MARKER FAKE_INCUS_HANG_MATCH FAKE_INCUS_HANG_SECONDS \
        FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_SECONDS FAKE_SUDO_HANG_CMD \
        FAKE_SUDO_FAIL_TAR INCUS_SOCKET FAKE_TAR_FORCE_EXIT1 NO_COLOR \
        FAKE_SHA256_FAIL FAKE_MV_FAIL_SNAR SIGINT_TO_PID \
        FAKE_CRYPTSETUP_FAIL FAKE_CRYPTSETUP_HANG_MARKER \
        FAKE_CRYPTSETUP_HANG_MATCH FAKE_CRYPTSETUP_HANG_SECONDS \
        FAKE_MOUNT_FAIL FAKE_UMOUNT_FAIL \
        FAKE_MKSQUASHFS_HANG_MARKER FAKE_MKSQUASHFS_HANG_SECONDS 2>/dev/null || true
    export BACKUP_TOOLS_SKIP_MOUNT_CHECK=1
    rm -f -- "$TEST_SUDO_AUTH"
    write_files_config gpg auto
}

use_incus() {
    ln -sf "$MOCKS/incus" "$T/bin/incus"
}

RUN_INPUT="$PASSWORD"

run_cli() {
    local out="$1"
    shift
    printf '%s\n' "$RUN_INPUT" | "$CLI" "$@" >"$out" 2>&1
}

run_create() {
    local out="$1"
    shift
    run_cli "$out" create "$@"
}

run_files() {
    local out="$1"
    shift
    run_cli "$out" files "$@"
}

run_files_create() {
    local out="$1"
    shift
    run_files "$out" create "$@"
}

run_repack() {
    local out="$1"
    shift
    run_files "$out" repack "$@"
}

run_image() {
    local out="$1"
    shift
    run_files "$out" "$@"
}

run_in_pty() {
    local out="$1" input="$2"
    shift 2
    python3 - "$out" "$input" "$@" <<'PY'
import fcntl
import os
import pty
import select
import signal
import struct
import subprocess
import sys
import termios
import time

out_path, input_text = sys.argv[1], sys.argv[2]
argv = sys.argv[3:]
master, slave = pty.openpty()
pty_cols = int(os.environ.get("PTY_COLS") or "0")
pty_rows = int(os.environ.get("PTY_ROWS") or "24")
if pty_cols > 0:
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", pty_rows, pty_cols, 0, 0))
proc = subprocess.Popen(
    argv,
    stdin=slave,
    stdout=slave,
    stderr=slave,
    close_fds=True,
    start_new_session=True,
    preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
)
os.close(slave)
buf = bytearray()
sent = not bool(input_text)
sigint_after = os.environ.get("PTY_SIGINT_AFTER", "")
sigint_sent = not bool(sigint_after)
deadline = time.time() + 40
while True:
    if time.time() > deadline:
        proc.kill()
        break
    ready, _, _ = select.select([master], [], [], 0.1)
    if ready:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf.extend(chunk)
        if not sent and b"Password for sudo:" in buf:
            os.write(master, (input_text + "\n").encode())
            sent = True
        if not sigint_sent and sigint_after.encode() in buf:
            try:
                os.killpg(proc.pid, signal.SIGINT)
            except OSError:
                pass
            sigint_sent = True
    elif proc.poll() is not None:
        break
try:
    proc.wait(timeout=5)
except subprocess.TimeoutExpired:
    proc.kill()
    proc.wait()
try:
    os.close(master)
except OSError:
    pass
with open(out_path, "wb") as f:
    f.write(buf)
print(proc.returncode)
PY
}

run_cli_with_sigint() {
    local out="$1" marker="$2" input="$3"
    shift 3
    python3 - "$CLI" "$out" "$marker" "$input" "$@" <<'PY'
import os
import signal
import subprocess
import sys
import time

cli, out_path, marker, input_path = sys.argv[1:5]
with open(input_path, "rb") as inp, open(out_path, "wb") as out:
    proc = subprocess.Popen(
        [cli, *sys.argv[5:]],
        stdin=inp,
        stdout=out,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
    )
    deadline = time.time() + 15
    while not os.path.exists(marker):
        if proc.poll() is not None or time.time() > deadline:
            break
        time.sleep(0.05)
    if proc.poll() is None:
        if os.environ.get("SIGINT_TO_PID") == "1":
            os.kill(proc.pid, signal.SIGINT)
        else:
            os.killpg(proc.pid, signal.SIGINT)
    try:
        rc = proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        print("TIMEOUT")
    else:
        print(rc)
PY
}

extract_archive_to() {
    local archive="$1" dest="$2"
    mkdir -p "$dest"
    if [[ "$archive" == *.gpg ]]; then
        gpg --quiet --decrypt "$archive" |
            zstd -dc |
            tar --listed-incremental=/dev/null --xattrs --acls -xpf - -C "$dest"
    else
        zstd -dc "$archive" |
            tar --listed-incremental=/dev/null --xattrs --acls -xpf - -C "$dest"
    fi
}

manifest_encryption() {
    awk -F '\t' '$1=="# encryption" { print $2; exit }' "$1"
}

manifest_verified() {
    awk -F '\t' '$1=="# verified" { print $2; exit }' "$1"
}

rewrite_snapshot_devices() {
    local snapshot="$1" new_dev="$2"
    python3 - "$snapshot" "$new_dev" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
new_dev = sys.argv[2].encode()
parts = path.read_bytes().split(b"\0")
i = 2
end = len(parts) - 1
changed = 0
while i < end:
    if i + 4 >= end:
        raise SystemExit("unexpected snapshot structure")
    parts[i + 3] = new_dev
    changed += 1
    i += 5
    if i >= end or parts[i] == b"":
        raise SystemExit("unexpected snapshot name")
    i += 1
    while i < end and parts[i] != b"":
        i += 1
    if i + 1 >= end or parts[i] != b"" or parts[i + 1] != b"":
        raise SystemExit("unexpected snapshot terminator")
    i += 2
if changed == 0:
    raise SystemExit("snapshot has no directories")
path.write_bytes(b"\0".join(parts))
PY
}

gpg_primary_fpr() {
    local uid="$1"
    gpg --batch --with-colons --list-keys "$uid" 2>/dev/null |
        awk -F: '$1=="fpr" { print $10; exit }'
}

import_secret_key() {
    local fpr="$1" home="$2"
    mkdir -p "$home"
    chmod 700 "$home"
    gpg --batch --pinentry-mode loopback --passphrase '' \
        --export-secret-keys "$fpr" 2>/dev/null |
        GNUPGHOME="$home" gpg --batch --import >/dev/null 2>&1
}

ensure_second_gpg_key() {
    if [[ -n "$(gpg_primary_fpr "$GPG_UID_2" | head -1)" ]]; then
        return 0
    fi
    gpg --batch --passphrase '' \
        --quick-generate-key "$GPG_UID_2" rsa2048 encr 0 >/dev/null 2>&1
}

make_public_only_home() {
    local uid="$1" home="$2"
    rm -rf -- "$home"
    mkdir -p "$home"
    chmod 700 "$home"
    gpg --batch --export "$uid" |
        GNUPGHOME="$home" gpg --batch --import >/dev/null 2>&1
}

decrypt_archive_in_home() {
    local archive="$1" home="$2" list="$3" rc
    GNUPGHOME="$home" gpg --batch --pinentry-mode loopback --passphrase '' \
        --quiet --decrypt "$archive" |
        zstd -dc |
        tar -tf - > "$list" 2>/dev/null
    rc=$?
    GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    return "$rc"
}

decrypt_bundle_in_home() {
    local key_file="$1" home="$2" out="$3" rc
    GNUPGHOME="$home" gpg --batch --pinentry-mode loopback --passphrase '' \
        --quiet --decrypt "$key_file" > "$out" 2>/dev/null
    rc=$?
    GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    return "$rc"
}

bundle_field() {
    local file="$1" key="$2"
    sed -n "s/^${key}=//p" "$file"
}

assert_no_mapper() {
    local dir="$1" msg="$2"
    local found
    found="$(find "$dir" -maxdepth 1 \( -name 'backup-repack-*' -o -name 'backup-restore-*' -o -name 'backup-image-*' \) -print -quit 2>/dev/null || true)"
    if [[ -z "$found" ]] && [[ -z "$(find "$dir/maps" -type f -print -quit 2>/dev/null || true)" ]]; then
        pass "$msg"
    else
        fail "$msg" "leaked mapper state: ${found:-$dir/maps}"
    fi
}

read_manifest_row() {
    # Usage: read_manifest_row FILE LINE_NUMBER; sets ROW_TYPE etc.
    local manifest="$1" wanted="$2"
    ROW_TYPE="" ROW_FILE="" ROW_CREATED="" ROW_SIZE="" ROW_SHA=""
    local a b c d e rest n=0
    while IFS=$'\t' read -r a b c d e rest; do
        [[ -z "${a:-}" || "$a" == \#* ]] && continue
        n=$((n + 1))
        if ((n == wanted)); then
            ROW_TYPE="$a"
            ROW_FILE="$b"
            ROW_CREATED="$c"
            ROW_SIZE="$d"
            ROW_SHA="$e"
            return 0
        fi
    done < "$manifest"
    return 1
}

manifest_row_count() {
    local manifest="$1"
    awk -F '\t' '!/^#/ && NF { n++ } END { print n + 0 }' "$manifest"
}

tree_snapshot() {
    find "$1" -mindepth 1 -printf '%P\t%y\t%m\t%s\t%T@\n' | sort
}

install_invocation_stubs() {
    local log="$1"
    shift
    local cmd
    : > "$log"
    for cmd in "$@"; do
        rm -f -- "$T/bin/$cmd"
        cat > "$T/bin/$cmd" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "$cmd" "\$*" >> "$log"
exit 99
EOF
        chmod +x -- "$T/bin/$cmd"
    done
}

make_nosudo_path() {
    local dest="$1"
    local tool path
    mkdir -p -- "$dest"
    for tool in python3 bash date realpath mktemp mkfifo cp mv rm chmod chown \
        mkdir sync stat sha256sum dirname basename id cat awk tar zstd grep gpg sed; do
        path="$(PATH="$BASE_PATH" command -v "$tool" 2>/dev/null || true)"
        [[ -n "$path" ]] && ln -sf -- "$path" "$dest/$tool"
    done
}

make_dependency_path() {
    local dest="$1"
    shift
    local tool path
    local -A skip=()
    for tool in "$@"; do
        skip["$tool"]=1
    done
    mkdir -p -- "$dest"
    for tool in python3 bash date realpath mktemp mkfifo cp mv rm chmod chown mkdir \
        sync stat sha256sum dirname basename id truncate dd od tr cmp cat sh ls rmdir \
        awk find sudo tar zstd gpg cryptsetup mksquashfs unsquashfs mount umount \
        grep sed; do
        [[ -n "${skip[$tool]+x}" ]] && continue
        path="$(PATH="$BASE_PATH" command -v "$tool" 2>/dev/null || true)"
        [[ -n "$path" ]] && ln -sf -- "$path" "$dest/$tool"
    done
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

test_core_cli_help_config() {
    local out rc mnow conf bad
    init_case t_core_cli
    out="$T/out"
    mnow="$(date +%Y.%m)"

    "$CLI" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools --help exits 0"
    assert_contains "$out" "Usage: backup-tools" "core help shows usage"
    assert_contains "$out" "create [--full]" "core help documents create"
    assert_contains "$out" "--config=PATH" "core help documents preferred --config=PATH"
    assert_contains "$out" "--key=value (preferred) or --key value" \
        "core help documents both value option forms"
    assert_contains "$out" "--dry-run" "core help documents global dry-run"
    assert_contains "$out" "--non-interactive" "core help documents global non-interactive"
    assert_contains "$out" "modules [info MODULE]" "core help documents modules"
    assert_contains "$out" "check [MODULE]" "core help documents check"
    assert_not_contains "$out" "doctor" "core help has no removed doctor alias"
    assert_contains "$out" "/etc/backup-tools/backup.toml" \
        "core help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "core help documents installed English help"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.ru.md" \
        "core help documents installed Russian help"
    assert_not_contains "$out" "backup.conf" "core help does not mention old backup.conf"
    assert_not_contains "$out" "--module" "core help has no --module selector"

    "$CLI" --version >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools --version exits 0"
    assert_eq "backup-tools $PROJECT_VERSION" "$(cat "$out")" "--version prints 0.11.0"
    "$CLI" -v >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools -v exits 0"
    assert_eq "backup-tools $PROJECT_VERSION" "$(cat "$out")" "-v prints 0.11.0"
    "$CLI" version >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools version exits 0"
    assert_eq "backup-tools $PROJECT_VERSION" "$(cat "$out")" "version prints 0.11.0"
    "$CLI" version extra >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "version rejects arguments"

    "$CLI" help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools help exits 0"
    "$CLI" --help >"$T/cli-help" 2>&1
    assert_true "backup-tools help matches --help" cmp -s "$out" "$T/cli-help"

    "$CLI" help create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "help create exits 0"
    assert_contains "$out" "Usage: backup-tools [GLOBAL OPTIONS] create" "help create shows usage"
    assert_contains "$out" "--full" "help create documents --full"
    assert_contains "$out" "--dry-run" "help create documents --dry-run"
    assert_contains "$out" "--non-interactive" "help create documents --non-interactive"
    assert_contains "$out" "[general].modules" "help create documents modules list"
    assert_contains "$out" "on_error" "help create documents on_error"
    "$CLI" create --help >"$T/create-help" 2>&1
    rc=$?
    assert_status 0 "$rc" "create --help exits 0"
    assert_true "create --help matches help create" cmp -s "$T/create-help" "$out"

    "$CLI" help modules >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "help modules exits 0"
    assert_contains "$out" "Usage: backup-tools modules" "help modules shows usage"
    "$CLI" modules --help >"$T/modules-help" 2>&1
    assert_true "modules --help matches help modules" cmp -s "$T/modules-help" "$out"

    "$CLI" help check >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "help check exits 0"
    assert_contains "$out" "Usage: backup-tools check [MODULE]" "help check shows usage"
    "$CLI" check --help >"$T/check-help" 2>&1
    rc=$?
    assert_status 0 "$rc" "check --help exits 0"
    assert_true "check --help matches help check" cmp -s "$T/check-help" "$out"

    "$CLI" help doctor >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "help doctor is rejected"
    assert_contains "$out" "Unknown command: doctor" "help doctor reports unknown command"

    "$CLI" doctor --help >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "doctor --help is rejected"
    assert_contains "$out" "Unknown command: doctor" "doctor --help reports unknown command"
    assert_not_contains "$out" "deprecated" "doctor command no longer emits deprecation warning"

    "$CLI" help files >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "help files exits 0"
    assert_contains "$out" "Usage: backup-tools files" "help files shows module usage"
    assert_contains "$out" "repack [DIRECTORY]" "files help documents repack"
    assert_contains "$out" "verify [DIRECTORY]" "files help documents verify"
    assert_contains "$out" "mount IMAGE MOUNTPOINT" "files help documents mount"
    assert_contains "$out" "umount MOUNTPOINT" "files help documents umount"
    assert_contains "$out" "list IMAGE" "files help documents list"
    assert_contains "$out" "extract IMAGE DEST" "files help documents extract"
    assert_not_contains "$out" "--module" "files help has no --module selector"
    assert_not_contains "$out" "backup-tools files check" "files help hides direct check action"
    assert_contains "$out" "backup-tools check files" "files help points to core check command"
    "$CLI" files --help >"$T/files-help" 2>&1
    rc=$?
    assert_status 0 "$rc" "files --help exits 0"
    assert_true "files --help matches help files" cmp -s "$T/files-help" "$out"

    "$CLI" files check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files check direct CLI action is rejected"
    assert_contains "$out" "Action 'check' for module 'files' is not available as a direct CLI action" \
        "files check rejection explains CLI restriction"
    assert_contains "$out" "use 'backup-tools check files'" \
        "files check rejection points to core check"
    "$CLI" files check --help >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files check --help direct CLI action is rejected"
    assert_contains "$out" "use 'backup-tools check files'" \
        "files check --help rejection points to core check"
    "$CLI" help files check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "help files check is rejected"
    assert_contains "$out" "use 'backup-tools check files'" \
        "help files check points to core check"
    "$CLI" files help check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files help check is rejected"
    assert_contains "$out" "use 'backup-tools check files'" \
        "files help check points to core check"

    "$CLI" files create --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files create --help exits 0"
    assert_contains "$out" "Usage: backup-tools files create" "files create help shows usage"
    assert_contains "$out" "--full" "files create help documents --full"
    assert_contains "$out" "--one-file-system[=true|false]" \
        "files create help documents --one-file-system"
    assert_contains "$out" "one_file_system" \
        "files create help documents one_file_system override"
    assert_contains "$out" "does not cross into other" \
        "files create help warns about separate filesystems"
    assert_contains "$out" "--check-device[=true|false]" \
        "files create help documents --check-device"
    assert_contains "$out" "modules.files.check_device" \
        "files create help documents check_device override"
    assert_contains "$out" "--verify=auto|always|never" \
        "files create help documents --verify"
    assert_contains "$out" "modules.files.verify" \
        "files create help documents verify override"
    assert_contains "$out" "--zstd-level=N" \
        "files create help documents --zstd-level"
    assert_contains "$out" "modules.files.zstd_level" \
        "files create help documents zstd_level override"
    assert_contains "$out" "--threads=N" \
        "files create help documents --threads"
    assert_contains "$out" "modules.files.threads" \
        "files create help documents threads override"
    assert_contains "$out" "--include-list=PATH" \
        "files create help documents --include-list"
    assert_contains "$out" "--exclude-list=PATH" \
        "files create help documents --exclude-list"
    assert_contains "$out" "current directory" \
        "files create help documents relative CLI list paths"
    assert_contains "$out" "~ is expanded" \
        "files create help documents ~ expansion"
    assert_contains "$out" "--dry-run" "files create help documents --dry-run"
    assert_contains "$out" "Excluding BACKUP_DIR from archive" \
        "files create help documents built-in BACKUP_DIR exclusion log"
    assert_not_contains "$out" "--system" "files create help has no --system"
    "$CLI" help files create >"$T/files-create-help" 2>&1
    assert_true "help files create matches files create --help" cmp -s "$T/files-create-help" "$out"

    "$CLI" files repack --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files repack --help exits 0"
    assert_contains "$out" "Usage: backup-tools files repack" "files repack help shows usage"
    assert_contains "$out" "BACKUP_DIR/YYYY.MM/files" \
        "files repack help documents default directory"
    assert_contains "$out" "LUKS2" "files repack help mentions LUKS2"
    assert_contains "$out" 'encryption = "none"' "files repack help mentions plain mode"
    assert_contains "$out" ".luks-key.gpg" "files repack help mentions key bundle"
    assert_contains "$out" ".luks-header" "files repack help mentions header backup"

    "$CLI" files verify --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files verify --help exits 0"
    assert_contains "$out" "Usage: backup-tools files verify" "files verify help shows usage"
    assert_contains "$out" "BACKUP_DIR/YYYY.MM/files" \
        "files verify help documents default directory"
    assert_contains "$out" "without modifying any files" "files verify help describes read-only verification"
    assert_contains "$out" "manifest.txt" "files verify help mentions manifest metadata"
    assert_contains "$out" "Temporary" "files verify help mentions temporary leftovers"
    "$CLI" help files verify >"$T/files-verify-help" 2>&1
    assert_true "help files verify matches files verify --help" cmp -s "$T/files-verify-help" "$out"
    "$CLI" files mount --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files mount --help exits 0"
    assert_contains "$out" "Usage: backup-tools files mount IMAGE MOUNTPOINT" \
        "files mount help shows mount usage"
    assert_contains "$out" "backup-tools files mount --image=IMAGE --mountpoint=MOUNTPOINT" \
        "files mount help documents preferred --key=value options"
    assert_contains "$out" "--key=value preferred" \
        "files mount help documents both value option forms"
    assert_contains "$out" "Mount a repacked files image read-only" \
        "files mount help describes mount action"
    assert_contains "$out" ".squashfs.img" "files mount help documents plain images"
    assert_contains "$out" "full image integrity verification" \
        "files mount help documents skipped full verification"
    assert_not_contains "$out" "backup-tools files umount" \
        "files mount help omits umount usage"
    assert_not_contains "$out" "backup-tools files list" \
        "files mount help omits list usage"
    assert_not_contains "$out" "backup-tools files extract" \
        "files mount help omits extract usage"
    assert_not_contains "$out" "--unmount" "files mount help has no old --unmount option"
    "$CLI" help files mount >"$T/files-mount-help" 2>&1
    assert_true "help files mount matches files mount --help" \
        cmp -s "$T/files-mount-help" "$out"
    "$CLI" files help mount >"$T/files-help-mount" 2>&1
    assert_true "files help mount matches files mount --help" \
        cmp -s "$T/files-help-mount" "$out"

    "$CLI" files umount --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files umount --help exits 0"
    assert_contains "$out" "Usage: backup-tools files umount MOUNTPOINT" \
        "files umount help shows umount usage"
    assert_contains "$out" "backup-tools files umount --mountpoint=MOUNTPOINT" \
        "files umount help documents preferred --key=value options"
    assert_contains "$out" "Unmount a mounted files image at MOUNTPOINT" \
        "files umount help describes umount action"
    assert_contains "$out" "leftover LUKS mapper" \
        "files umount help documents leftover mapper cleanup"
    assert_not_contains "$out" "backup-tools files mount" \
        "files umount help omits mount usage"
    assert_not_contains "$out" "backup-tools files list" \
        "files umount help omits list usage"
    assert_not_contains "$out" "backup-tools files extract" \
        "files umount help omits extract usage"
    "$CLI" help files umount >"$T/files-umount-help" 2>&1
    assert_true "help files umount matches files umount --help" \
        cmp -s "$T/files-umount-help" "$out"

    "$CLI" files list --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files list --help exits 0"
    assert_contains "$out" "Usage: backup-tools files list IMAGE" \
        "files list help shows list usage"
    assert_contains "$out" "backup-tools files list --image=IMAGE" \
        "files list help documents preferred --key=value options"
    assert_contains "$out" "List files in a repacked files image without mounting or extracting it." \
        "files list help describes list action"
    assert_contains "$out" "full image integrity verification" \
        "files list help documents skipped full verification"
    assert_not_contains "$out" "backup-tools files mount" \
        "files list help omits mount usage"
    assert_not_contains "$out" "backup-tools files umount" \
        "files list help omits umount usage"
    assert_not_contains "$out" "backup-tools files extract" \
        "files list help omits extract usage"
    "$CLI" help files list >"$T/files-list-help" 2>&1
    assert_true "help files list matches files list --help" \
        cmp -s "$T/files-list-help" "$out"

    "$CLI" files extract --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files extract --help exits 0"
    assert_contains "$out" "Usage: backup-tools files extract IMAGE DEST" \
        "files extract help shows extract usage"
    assert_contains "$out" "backup-tools files extract --image=IMAGE --destination=DEST" \
        "files extract help documents preferred --key=value options"
    assert_contains "$out" "Extract a repacked files image into DEST." \
        "files extract help describes extract action"
    assert_contains "$out" "read-only salvage mode" \
        "files extract help documents salvage behavior"
    assert_not_contains "$out" "backup-tools files mount" \
        "files extract help omits mount usage"
    assert_not_contains "$out" "backup-tools files umount" \
        "files extract help omits umount usage"
    assert_not_contains "$out" "backup-tools files list" \
        "files extract help omits list usage"
    "$CLI" help files extract >"$T/files-extract-help" 2>&1
    assert_true "help files extract matches files extract --help" \
        cmp -s "$T/files-extract-help" "$out"

    "$CLI" files >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files without action shows usage"
    assert_contains "$out" "Usage: backup-tools files" "files without action shows module usage"

    "$CLI" modules >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "modules lists installed modules"
    assert_contains "$out" "files" "modules lists files"
    assert_contains "$out" "incus" "modules lists incus"
    assert_contains "$out" "[enabled]" "modules marks enabled files module"
    assert_contains "$out" "[disabled]" "modules marks disabled incus module"
    "$CLI" modules info files >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "modules info files exits 0"
    assert_contains "$out" "Module: files" "modules info shows module id"
    assert_contains "$out" "Version: $PROJECT_VERSION" "modules info shows module version"
    assert_contains "$out" "API version: 1" "modules info shows API version"
    assert_contains "$out" "Actions: create, repack, verify, mount, umount, list, extract" \
        "modules info hides internal check from files actions"
    assert_contains "$out" "Privileged actions: create, repack, verify, mount, umount, list, extract" \
        "modules info shows privileged actions"
    assert_contains "$out" "Lock actions: create, repack" "modules info shows lock actions"
    assert_contains "$out" "Supports --full: yes" "modules info shows supports_full"
    assert_contains "$out" "Enabled: yes" "modules info shows enabled state"
    "$CLI" modules info incus >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "modules info incus exits 0"
    assert_contains "$out" "Supports --full: no" "incus does not support --full"
    assert_contains "$out" "Enabled: no" "incus is disabled by default"
    assert_contains "$out" "Actions: create" "modules info hides internal check from incus actions"
    assert_not_contains "$out" "check" "modules info does not list check for incus"

    "$CLI" incus check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "incus check direct CLI action is rejected"
    assert_contains "$out" "Action 'check' for module 'incus' is not available as a direct CLI action" \
        "incus check rejection explains CLI restriction"
    assert_contains "$out" "use 'backup-tools check incus'" \
        "incus check rejection points to core check"

    "$CLI" >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "backup-tools without command exits 2"
    assert_contains "$out" "No command specified" "missing command error is reported"
    "$CLI" bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "unknown command exits 2"
    assert_contains "$out" "Unknown command: bogus" "unknown command is named"
    "$CLI" --bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "unknown global option exits 2"
    "$CLI" help bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "help unknown command exits 2"
    "$CLI" help files bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "help files unknown action exits 2"
    "$CLI" files bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files unknown action exits 2"
    assert_contains "$out" "Unknown action for module 'files': bogus" \
        "files unknown action error is reported"
    "$CLI" files create --bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files create rejects unknown flag"
    "$CLI" create --bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "create rejects unknown flag"
    assert_contains "$out" "Unknown argument for create: --bogus" \
        "create unknown argument error is reported"
    "$CLI" modules info >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "modules info requires module"
    "$CLI" modules info bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "modules info unknown module exits 2"
    assert_contains "$out" "Unknown module: bogus" "modules info unknown module is named"
    "$CLI" modules extra >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "modules rejects unknown argument"

    # check runs the check action of enabled modules or one named module
    RUN_INPUT=""
    run_cli "$out" check
    rc=$?
    assert_status 0 "$rc" "check without module checks enabled modules"
    assert_contains "$out" "files: OK" "check without module reports enabled files OK"
    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 0 "$rc" "check files passes in initialized case"
    assert_contains "$out" "files: OK" "check reports files OK"
    assert_contains "$out" "Files module check passed" "check shows files check output"
    assert_contains "$out" "Check summary:" "check prints summary heading"

    # The removed doctor alias is rejected instead of running check.
    "$CLI" doctor files >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "doctor command is rejected"
    assert_contains "$out" "Unknown command: doctor" "doctor command reports unknown command"
    assert_not_contains "$out" "Check summary:" "doctor command does not run check"

    "$CLI" check files extra >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "check rejects extra arguments"
    assert_contains "$out" "backup-tools check accepts at most one MODULE" \
        "check extra argument error is reported"

    # Config validation errors
    conf="$T/bad.toml"
    printf '%s\n' '[general' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "invalid TOML exits 2"
    assert_contains "$out" "Invalid TOML" "invalid TOML error is reported"
    RUN_INPUT=""
    run_cli "$out" --config "$T/missing.toml" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "missing --config exits 2"
    assert_contains "$out" "Config file not found" "missing config error is reported"
    printf '%s\n' '[modules.files]' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "missing [general] exits 2"
    assert_contains "$out" "Missing [general]" "missing general error is reported"
    printf '%s\n' '[general]' 'min_free_mb = 0' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "missing backup_dir exits 2"
    assert_contains "$out" "general.backup_dir" "missing backup_dir error names setting"
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'bogus = 1' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "unknown general key exits 2"
    assert_contains "$out" "Unknown key(s) in [general]: bogus" "unknown general key is named"
    printf '%s\n' 'top = 1' '[general]' 'backup_dir = "/tmp/x"' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "unknown top-level key exits 2"
    assert_contains "$out" "Unknown top-level" "unknown top-level error is reported"
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'on_error = "maybe"' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "invalid on_error exits 2"
    assert_contains "$out" "on_error" "invalid on_error error names setting"
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'modules = ["files", "files"]' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "duplicate module exits 2"
    assert_contains "$out" "Duplicate module" "duplicate module error is reported"
    local reserved_name
    for reserved_name in create modules check help version; do
        printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' \
            "modules = [\"$reserved_name\"]" > "$conf"
        RUN_INPUT=""
        run_cli "$out" --config "$conf" --dry-run files create
        rc=$?
        assert_status 2 "$rc" "reserved module id $reserved_name exits 2"
        assert_contains "$out" "Reserved name" \
            "reserved module id $reserved_name error is reported"
    done
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'modules = ["Files"]' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "invalid module identifier exits 2"
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'modules = "files"' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "non-list modules setting exits 2"
    printf '%s\n' '[general]' 'backup_dir = "/tmp/x"' 'modules = ["missing"]' > "$conf"
    RUN_INPUT=""
    run_cli "$out" --config "$conf" --dry-run create
    rc=$?
    assert_status 2 "$rc" "unavailable enabled module exits 2"
    assert_contains "$out" "unavailable" "unavailable module error is reported"

    # Module configuration validation happens inside the module
    write_files_config gpg auto
    cat >> "$TEST_CONFIG" <<'EOF'
unknown_files_key = "x"
EOF
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "unknown files module setting exits 2"
    assert_contains "$out" "Unknown setting 'modules.files.unknown_files_key'" \
        "unknown files module setting is named"
    write_files_config gpg auto
    sed -i 's/^encryption = .*/encryption = "bogus"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "invalid encryption setting exits 2"
    assert_contains "$out" "must be 'gpg' or 'none'" "invalid encryption error is reported"
    write_files_config gpg auto
    sed -i 's/^verify = .*/verify = "bogus"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "invalid verify setting exits 2"
    assert_contains "$out" "must be 'auto', 'always' or 'never'" "invalid verify error is reported"
    write_files_config gpg auto
    sed -i 's/^zstd_level = .*/zstd_level = "high"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "non-numeric zstd_level exits 2"
    assert_contains "$out" "must be a non-negative integer" "invalid zstd_level error is reported"
    write_files_config gpg auto
    sed -i 's/^threads = .*/threads = 1\ncheck_device = "no"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "non-boolean check_device exits 2"
    assert_contains "$out" "modules.files.check_device" "invalid check_device error names setting"
    assert_contains "$out" "must be a boolean" "invalid check_device error explains boolean"
}

test_module_manifest_and_contract() {
    local out rc mdir badroot nocheck
    init_case t_contract
    out="$T/out"
    mdir="$T/custom-modules"
    mkdir -p "$mdir/arbitrary-directory"
    cat > "$mdir/arbitrary-directory/module.py" <<'PY'
from __future__ import annotations

import fcntl
import json
import os
from collections.abc import Sequence
from pathlib import Path

from backup_tools.api import BackupModule, ModuleResult, ModuleUsageError, action


def _log(line: str) -> None:

    path = os.environ.get("PROBE_LOG")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(line + "\n")


class ProbeModule(BackupModule):
    id = "probe"
    version = "1.2.3"
    description = "Probe module"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        if args:
            raise ModuleUsageError("probe check accepts no arguments")
        _log("check")
        if os.environ.get("PROBE_CHECK_FAIL") == "1":
            return ModuleResult(ok=False, summary="probe check failed", exit_code=1)
        return ModuleResult(ok=True, summary="probe ok")

    @action(privileged=True, lock=True)
    def create(self, args: Sequence[str], *, full: bool = False) -> ModuleResult:

        ctx = self.context
        lock_file_present = (Path(ctx.backup_dir) / ".backup.lock").exists()
        lock_blocked = False
        try:
            probe_fd = os.open(ctx.backup_dir, os.O_RDONLY | os.O_DIRECTORY)
        except OSError:
            pass
        else:
            try:
                try:
                    fcntl.flock(probe_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    lock_blocked = True
                else:
                    fcntl.flock(probe_fd, fcntl.LOCK_UN)
            finally:
                os.close(probe_fd)
        staging_present = bool(ctx.staging_dir and ctx.staging_dir.is_dir())
        try:
            ctx.module_config["mutated"] = "x"  # type: ignore[index]
            readonly = "no"
        except TypeError:
            readonly = "yes"
        payload = {
            "args": list(args),
            "full": full,
            "dry_run": ctx.dry_run,
            "non_interactive": ctx.non_interactive,
            "orchestrated": ctx.orchestrated,
            "privileged": ctx.privileged,
            "lock_held": ctx.lock_held,
            "lock_blocked": lock_blocked,
            "lock_file_present": lock_file_present,
            "staging_present": staging_present,
            "config_path": str(ctx.config_path),
            "config_dir": str(ctx.config_dir),
            "backup_dir": ctx.backup_dir,
            "datetime": ctx.datetime,
            "month": ctx.month,
            "readonly": readonly,
            "module_config": dict(ctx.module_config),
        }
        _log("create " + json.dumps(payload, sort_keys=True))
        if os.environ.get("PROBE_FAIL") == "1":
            return ModuleResult(ok=False, summary="forced failure")
        return ModuleResult(ok=True, summary="probe created")

    @action("echo")
    def echo(
        self, args: Sequence[str], *, count: int = 1, name: str | None = None,
        path: Path | None = None, verbose: bool = False,
        toggle: bool | None = None) -> ModuleResult:

        _log(
            "echo "
            + json.dumps(
                {
                    "args": list(args),
                    "count": count,
                    "name": name,
                    "path": None if path is None else str(path),
                    "verbose": verbose,
                    "toggle": toggle,
                },
                sort_keys=True,
            )
        )
        print("echo:" + (args[0] if args else ""))
        return ModuleResult(ok=True)

    @action()
    def required(self, args: Sequence[str], *, token: str) -> ModuleResult:

        _log("required " + json.dumps({"args": list(args), "token": token}, sort_keys=True))
        return ModuleResult(ok=True, summary="required ok")
PY
    export BACKUP_TOOLS_MODULES_DIR="$mdir"
    export PROBE_LOG="$T/probe.log"
    : > "$PROBE_LOG"

    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = ["probe"]
on_error = "stop"

[modules.probe]
str = "hello"
list = ["one", "two words", "three"]
num = 42
flag = true
off = false
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"

    "$CLI" modules >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "custom modules dir lists probe"
    assert_contains "$out" "probe" "modules lists custom probe module"
    assert_contains "$out" "[enabled]" "probe is enabled by config"
    "$CLI" modules info probe >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "modules info probe exits 0"
    assert_contains "$out" "Version: 1.2.3" "modules info reads class version"
    assert_contains "$out" "Actions: create, echo, required" "modules info hides internal check action"
    assert_contains "$out" "Privileged actions: create" "modules info reads privileged actions"
    assert_contains "$out" "Lock actions: create" "modules info reads lock actions"
    assert_contains "$out" "Supports --full: yes" "modules info detects create full option"

    # check invokes the module check action and uses the ModuleResult summary.
    RUN_INPUT=""
    run_cli "$out" check probe
    rc=$?
    assert_status 0 "$rc" "check probe succeeds"
    assert_contains "$out" "probe: OK - probe ok" "check shows module result summary"
    export PROBE_CHECK_FAIL=1
    RUN_INPUT=""
    run_cli "$out" check probe
    rc=$?
    unset PROBE_CHECK_FAIL
    assert_status 1 "$rc" "check fails when check fails"
    assert_contains "$out" "probe: FAILED" "check reports failed check"

    # Custom action positional args and typed action options.
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --count 3 --name=world --path /tmp/probe --verbose >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "module custom action with options succeeds"
    assert_eq "echo:hello" "$(cat "$out")" "module positional argument is passed"
    assert_contains "$PROBE_LOG" '"args": ["hello"]' "module args include positional argument"
    assert_contains "$PROBE_LOG" '"count": 3' "int action option is parsed"
    assert_contains "$PROBE_LOG" '"name": "world"' "string action option is parsed"
    assert_contains "$PROBE_LOG" '"path": "/tmp/probe"' "Path action option is parsed"
    assert_contains "$PROBE_LOG" '"verbose": true' "bool action option is parsed"
    assert_contains "$PROBE_LOG" '"toggle": null' "valued bool option defaults to null"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --count=4 --name other --path=/tmp/probe2 >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "module custom action with --key=value options succeeds"
    assert_contains "$PROBE_LOG" '"count": 4' "--key=value int option is parsed"
    assert_contains "$PROBE_LOG" '"name": "other"' "--key value string option is parsed"
    assert_contains "$PROBE_LOG" '"path": "/tmp/probe2"' "--key=value Path option is parsed"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "tri-state bool option bare form succeeds"
    assert_contains "$PROBE_LOG" '"toggle": true' "tri-state bool bare form means true"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle=false >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "tri-state bool option --toggle=false succeeds"
    assert_contains "$PROBE_LOG" '"toggle": false' "tri-state bool --toggle=false is parsed"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle false >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "tri-state bool option --toggle false succeeds"
    assert_contains "$PROBE_LOG" '"toggle": false' "tri-state bool --toggle false is parsed"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle=true >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "tri-state bool option --toggle=true succeeds"
    assert_contains "$PROBE_LOG" '"toggle": true' "tri-state bool --toggle=true is parsed"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle --verbose >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "tri-state bool option before another option succeeds"
    assert_contains "$PROBE_LOG" '"toggle": true' "tri-state bool before option means true"
    assert_contains "$PROBE_LOG" '"verbose": true' "option after bare tri-state bool is parsed"
    : > "$PROBE_LOG"
    "$CLI" probe echo hello --toggle=false --toggle true >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "repeated tri-state bool option succeeds"
    assert_contains "$PROBE_LOG" '"toggle": true' "last tri-state bool value wins"
    "$CLI" probe echo hello --toggle=maybe >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "invalid tri-state bool value exits 2"
    assert_contains "$out" "Invalid boolean value for --toggle" "invalid bool option is reported"
    "$CLI" probe echo hello --toggle maybe >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "invalid separated tri-state bool value exits 2"
    assert_contains "$out" "Invalid boolean value for --toggle" \
        "invalid separated bool option is reported"
    "$CLI" probe echo hello --verbose=false >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "bare bool option still rejects a value"
    assert_contains "$out" "Option --verbose does not take a value" \
        "bare bool value error is preserved"
    "$CLI" help probe echo >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "probe echo help exits 0"
    assert_contains "$out" "--verbose" "probe echo help documents bare bool option"
    assert_contains "$out" "--toggle[=BOOL]" "probe echo help documents tri-state bool option"
    "$CLI" probe echo hello --count nope >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "invalid int action option exits 2"
    assert_contains "$out" "Invalid integer value for --count" "invalid int option is reported"
    "$CLI" probe echo hello --bogus >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "unknown action option exits 2"
    "$CLI" probe echo hello --count >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "option missing value exits 2"
    "$CLI" probe required >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "missing required action option exits 2"
    assert_contains "$out" "Missing required option" "missing required option is reported"
    "$CLI" probe required --token secret >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "required action option succeeds"

    # Global options must precede the module; action options follow action.
    "$CLI" probe echo hello --dry-run >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "global option after action is rejected"
    assert_contains "$out" "Unknown option for probe echo: --dry-run" \
        "misplaced global option is reported as action option error"

    # Orchestrated create: context, config copy, lock/staging, --full.
    : > "$PROBE_LOG"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD" run_create "$out" --full
    rc=$?
    assert_status 0 "$rc" "orchestrated probe create succeeds"
    assert_contains "$out" "probe: OK - probe created" "create summary shows module result"
    assert_contains "$PROBE_LOG" '"args": []' "create action receives no positional arguments"
    assert_contains "$PROBE_LOG" '"full": true' "orchestrated create forwards --full"
    assert_contains "$PROBE_LOG" '"dry_run": false' "real run has dry_run false"
    assert_contains "$PROBE_LOG" '"non_interactive": false' "real run has non_interactive false"
    assert_contains "$PROBE_LOG" '"orchestrated": true' "orchestrated flag passed in context"
    assert_contains "$PROBE_LOG" '"privileged": true' "privileged flag passed in context"
    assert_contains "$PROBE_LOG" '"lock_held": true' "lock_held flag passed in context"
    assert_contains "$PROBE_LOG" '"lock_blocked": true' "BACKUP_DIR lock is held while module runs"
    assert_contains "$PROBE_LOG" '"lock_file_present": false' "no lock file is created in BACKUP_DIR"
    assert_contains "$PROBE_LOG" '"staging_present": true' "staging directory exists during module run"
    assert_contains "$PROBE_LOG" "\"config_path\": \"$TEST_CONFIG\"" "config path passed in context"
    assert_contains "$PROBE_LOG" "\"config_dir\": \"$T\"" "config dir passed in context"
    assert_contains "$PROBE_LOG" "\"backup_dir\": \"$TEST_BACKUP_DIR\"" "backup dir passed in context"
    assert_contains "$PROBE_LOG" '"str": "hello"' "string module config passed"
    assert_contains "$PROBE_LOG" '"num": 42' "integer module config passed"
    assert_contains "$PROBE_LOG" '"flag": true' "true bool module config passed"
    assert_contains "$PROBE_LOG" '"off": false' "false bool module config passed"
    assert_contains "$PROBE_LOG" '"list": ["one", "two words", "three"]' "list module config passed"
    assert_contains "$PROBE_LOG" '"readonly": "yes"' "module_config top-level mapping is read-only"
    assert_lock_released "$TEST_BACKUP_DIR" "lock is released after module run"
    assert_no_residue "$TEST_BACKUP_DIR" "staging directory cleaned after module run"

    # Dry run: lock not held, no staging, dry_run=true, still orchestrated.
    : > "$PROBE_LOG"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="" run_cli "$out" --dry-run create --full
    rc=$?
    assert_status 0 "$rc" "orchestrated dry-run succeeds"
    assert_contains "$PROBE_LOG" '"full": true' "dry-run forwards --full"
    assert_contains "$PROBE_LOG" '"dry_run": true' "dry-run context flag set"
    assert_contains "$PROBE_LOG" '"orchestrated": true' "dry-run is still orchestrated"
    assert_contains "$PROBE_LOG" '"lock_held": false' "dry-run does not hold lock"
    assert_contains "$PROBE_LOG" '"lock_blocked": false' "dry-run does not lock BACKUP_DIR"
    assert_contains "$PROBE_LOG" '"lock_file_present": false' "dry-run creates no lock file"
    assert_contains "$PROBE_LOG" '"staging_present": false' "dry-run creates no staging dir"
    assert_contains "$PROBE_LOG" '"privileged": false' "dry-run does not prepare privileges"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "dry-run does not request sudo"

    # Single module action.
    : > "$PROBE_LOG"
    RUN_INPUT="$PASSWORD" run_cli "$out" probe create
    rc=$?
    assert_status 0 "$rc" "single module create succeeds"
    assert_contains "$PROBE_LOG" '"orchestrated": false' "single action is not orchestrated"
    assert_contains "$PROBE_LOG" '"full": false' "single create has full=false without --full"
    assert_contains "$PROBE_LOG" '"lock_held": true' "single lock action holds lock"
    assert_contains "$PROBE_LOG" '"privileged": true' "single privileged action prepares privileges"
    RUN_INPUT="$PASSWORD" run_cli "$out" probe create --full
    rc=$?
    assert_status 0 "$rc" "single module create --full succeeds"
    assert_contains "$PROBE_LOG" '"full": true' "single create --full sets full=true"
    RUN_INPUT="" run_cli "$out" probe create --bogus
    rc=$?
    assert_status 2 "$rc" "single create rejects unknown flag"

    # Module returning ok=false with default exit code is normalized to failure.
    export PROBE_FAIL=1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 1 "$rc" "create fails when module reports ok=false"
    assert_contains "$out" "probe: FAILED" "summary reports ok=false as failure"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" probe create
    rc=$?
    unset PROBE_FAIL
    assert_status 1 "$rc" "single action fails when module reports ok=false"

    # --full rejected for modules that do not support it.
    unset BACKUP_TOOLS_MODULES_DIR
    RUN_INPUT=""
    run_cli "$out" incus create --full
    rc=$?
    assert_status 2 "$rc" "incus create rejects --full"
    assert_contains "$out" "--full is not supported" "incus --full error is reported"

    # Missing modules directory.
    BACKUP_TOOLS_MODULES_DIR="$T/no-modules" "$CLI" modules >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "missing modules directory fails"
    assert_contains "$out" "Modules directory not found" "missing modules directory error"

    # Invalid Python plugins are reported as invalid and cannot be invoked.
    badroot="$T/bad-modules"
    mkdir -p "$badroot"
    mkdir -p "$badroot"/{no_class,badapi,reserved,reserved_check,noactions,kwargs,dup_a,dup_b,missing_entry}
    cat > "$badroot/no_class/module.py" <<'PY'
value = 1
PY
    cat > "$badroot/badapi/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class BadApi(BackupModule):
    id = "badapi"
    version = "0.11.0"
    api_version = 2
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    cat > "$badroot/reserved/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class Reserved(BackupModule):
    id = "help"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    cat > "$badroot/reserved_check/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class ReservedCheck(BackupModule):
    id = "check"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    mkdir -p "$badroot/doctor_ok"
    cat > "$badroot/doctor_ok/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class DoctorModule(BackupModule):
    id = "doctor"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    cat > "$badroot/noactions/module.py" <<'PY'
from backup_tools.api import BackupModule
class NoActions(BackupModule):
    id = "noactions"
    version = "0.11.0"
PY
    cat > "$badroot/kwargs/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class BadKwargs(BackupModule):
    id = "kwargs"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str], **kwargs: object) -> ModuleResult:

        return ModuleResult(ok=True)
PY
    cat > "$badroot/dup_a/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class DupA(BackupModule):
    id = "same"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    cat > "$badroot/dup_b/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class DupB(BackupModule):
    id = "same"
    version = "0.11.0"
    @action()
    def check(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    BACKUP_TOOLS_MODULES_DIR="$badroot" "$CLI" modules >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "modules lists invalid plugins without crashing"
    assert_contains "$out" "Invalid modules:" "modules reports invalid plugins section"
    assert_contains "$out" "no_class" "missing plugin class is reported"
    assert_contains "$out" "no BackupModule subclass" "missing plugin class message is reported"
    assert_contains "$out" "unsupported module API version 2" "bad API version is reported"
    assert_contains "$out" "reserved" "reserved module id is reported"
    assert_contains "$out" "module id 'check' is reserved" "reserved check module id is reported"
    assert_not_contains "$out" "module id 'doctor' is reserved" \
        "removed doctor alias no longer reserves module id"
    assert_contains "$out" $'\n  doctor ' "doctor module id is accepted"
    assert_contains "$out" "at least one @action" "module without actions is reported"
    assert_contains "$out" "must not accept **kwargs" "**kwargs in action is reported"
    assert_contains "$out" "duplicate module id" "duplicate module id is reported"
    assert_contains "$out" "missing_entry" "directory without module.py is reported"
    assert_contains "$out" "module entry file not found" \
        "missing standardized module entry is reported"
    BACKUP_TOOLS_MODULES_DIR="$badroot" "$CLI" modules info badapi >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "modules info invalid module exits 2"
    assert_contains "$out" "is invalid" "modules info reports invalid module"
    BACKUP_TOOLS_MODULES_DIR="$badroot" "$CLI" badapi check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "invoking invalid module exits 2"
    assert_contains "$out" "is invalid" "invoking invalid module reports error"
    export BACKUP_TOOLS_MODULES_DIR="$badroot"
    RUN_INPUT=""
    run_cli "$out" check no_class
    rc=$?
    unset BACKUP_TOOLS_MODULES_DIR
    assert_status 2 "$rc" "check on invalid module exits 2"
    assert_contains "$out" "is invalid" "check reports invalid module"

    # check on a module without check action reports failure.
    nocheck="$T/nocheck-modules"
    mkdir -p "$nocheck/nocheck"
    cat > "$nocheck/nocheck/module.py" <<'PY'
from collections.abc import Sequence
from backup_tools.api import BackupModule, ModuleResult, action
class NoCheck(BackupModule):
    id = "nocheck"
    version = "0.11.0"
    @action()
    def create(self, args: Sequence[str]) -> ModuleResult: return ModuleResult(ok=True)
PY
    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
modules = ["nocheck"]
EOF
    export BACKUP_TOOLS_MODULES_DIR="$nocheck"
    RUN_INPUT=""
    run_cli "$out" check
    rc=$?
    unset BACKUP_TOOLS_MODULES_DIR
    assert_status 1 "$rc" "check fails for module without check action"
    assert_contains "$out" "does not provide a 'check' action" "missing check action is reported"

    # Python API unit checks: validation errors, fresh instances, run dispatch.
    PYTHONPATH="$SRC_DIR" python3 - <<'PY'
from __future__ import annotations

import contextlib
import io
from collections.abc import Callable, Sequence
from pathlib import Path
from types import MappingProxyType

from backup_tools.api import (
    BackupModule,
    ModuleConfigError,
    ModuleContext,
    ModuleError,
    ModuleInterrupted,
    ModulePreconditionError,
    ModuleResult,
    ModuleUsageError,
    action,
    action_options,
)
from backup_tools.formatting import format_bytes, format_duration, format_size
from backup_tools.runner import invoke_module, print_create_summary


class Base(BackupModule):
    id = "base"
    version = "0.11.0"


class Good(Base):
    id = "good"
    version = "0.11.0"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        return ModuleResult(ok=True, summary="ok")

    @action("make-it", privileged=True, lock=True)
    def make(self, args: Sequence[str], *, full: bool = False, count: int = 1) -> ModuleResult:

        return ModuleResult(ok=True, summary=f"{full}:{count}:{list(args)}")

    @action()
    def multi_word(self, args: Sequence[str], *, some_option: str = "x") -> ModuleResult:

        return ModuleResult(ok=True, summary=some_option)


class Inherited(Good):
    id = "inherited"
    version = "0.11.0"


class ValuedOptions(BackupModule):
    id = "valued"
    version = "0.11.0"

    @action()
    def run_action(self, args: Sequence[str], *, flag: bool = False, toggle: bool | None = None) -> ModuleResult:

        return ModuleResult(ok=True, summary=f"{flag}:{toggle}")


assert Good.actions == ("check", "make-it", "multi-word"), Good.actions
assert Good.privileged_actions == frozenset({"make-it"})
assert Good.lock_actions == frozenset({"make-it"})
assert Inherited.actions == (), Inherited.actions
assert action_options(Good, "make-it")[0].name == "full"
assert action_options(Good, "multi-word")[0].name == "some-option"
valued_opts = action_options(ValuedOptions, "run-action")
assert valued_opts[0].flag and not valued_opts[0].tri_state
assert not valued_opts[1].flag and valued_opts[1].tri_state
assert valued_opts[1].default is None


def expect_error(factory: Callable[[], object], exc_type: type[BaseException], needle: str) -> None:

    try:
        factory()
    except exc_type as exc:
        assert needle in str(exc), (needle, str(exc))
    else:
        raise AssertionError(f"expected {exc_type.__name__}")


def make_bad_duplicate() -> type[BackupModule]:

    class Duplicate(BackupModule):
        id = "dup"
        version = "1"
        @action()
        def one(self, args: Sequence[str]) -> None: pass
        @action("one")
        def two(self, args: Sequence[str]) -> None: pass
    return Duplicate


expect_error(make_bad_duplicate, ValueError, "Duplicate action name")


def make_bad_kwargs() -> type[BackupModule]:

    class BadKwargs(BackupModule):
        id = "badkw"
        version = "1"
        @action()
        def one(self, args: Sequence[str], **kwargs: object) -> None: pass
    return BadKwargs


expect_error(make_bad_kwargs, TypeError, "must not accept **kwargs")


def make_bad_type() -> type[BackupModule]:

    class BadType(BackupModule):
        id = "badtype"
        version = "1"
        @action()
        def one(self, args: Sequence[str], *, value: float = 1.0) -> None: pass
    return BadType


expect_error(make_bad_type, TypeError, "Unsupported type annotation")


def make_bad_default() -> type[BackupModule]:

    class BadDefault(BackupModule):
        id = "baddefault"
        version = "1"
        @action()
        def one(self, args: Sequence[str], *, count: int = "1") -> None: pass
    return BadDefault


expect_error(make_bad_default, TypeError, "Default for option")


def make_bad_default_bool() -> type[BackupModule]:

    class BadDefaultBool(BackupModule):
        id = "baddefaultbool"
        version = "1"
        @action()
        def one(self, args: Sequence[str], *, flag: bool = "yes") -> None: pass
    return BadDefaultBool


expect_error(make_bad_default_bool, TypeError, "Default for option")


def make_bad_default_tri_state() -> type[BackupModule]:

    class BadDefaultTriState(BackupModule):
        id = "baddefaulttristate"
        version = "1"
        @action()
        def one(self, args: Sequence[str], *, toggle: bool | None = "yes") -> None: pass
    return BadDefaultTriState


expect_error(make_bad_default_tri_state, TypeError, "Default for option")
expect_error(lambda: action("BadName"), ValueError, "Invalid action name")

ctx = ModuleContext(
    config_path=Path("/tmp/backup.toml"),
    config_dir=Path("/tmp"),
    backup_dir="/tmp/backup",
    month="2026.01",
    datetime="2026.01.01-000000",
    module_config={"x": [1, 2]},
)
assert isinstance(ctx.module_config, MappingProxyType)
def mutate_module_config() -> None:

    ctx.module_config["y"] = 1


expect_error(mutate_module_config, TypeError, "does not support item assignment")
assert ctx.module_config["x"] == [1, 2]
expect_error(lambda: setattr(ctx, "dry_run", True), Exception, "")

# run() validates options and dispatches.
inst = Good(ctx)
res = inst.run("make-it", ["a", "b"], full=True, count=2)
assert res.ok and res.summary == "True:2:['a', 'b']", res
assert Good(ctx).run("multi-word", [], some_option="yes").summary == "yes"
expect_error(lambda: inst.run("bogus", []), ModuleUsageError, "Unknown action")
expect_error(lambda: Good(ctx).run("check", [], extra=True), ModuleUsageError, "Unknown option")
expect_error(lambda: Good(ctx).run("make-it", [], bogus=True), ModuleUsageError, "Unknown option")
help_text = Good(ctx).help()
assert "make-it" in help_text and "multi-word" in help_text
assert "check" not in help_text
assert Good(ctx).help("check").startswith("Usage: backup-tools check good\n")
assert "--full" in Good(ctx).help("make-it")
assert "--count=INTEGER" in Good(ctx).help("make-it")
expect_error(lambda: Good(ctx).help("bogus"), ModuleUsageError, "Unknown action")
valued_help = ValuedOptions(ctx).help("run-action")
assert "--flag" in valued_help and "--flag=BOOL" not in valued_help
assert "--toggle[=BOOL]" in valued_help
assert "[--flag] [--toggle[=BOOL]]" in ValuedOptions(ctx).help()
valued_result = ValuedOptions(ctx).run("run-action", [], flag=True, toggle=False)
assert valued_result.ok and valued_result.summary == "True:False", valued_result
assert ValuedOptions(ctx).run("run-action", []).summary == "False:None"


class Required(BackupModule):
    id = "required"
    version = "1"

    @action()
    def go(self, args: Sequence[str], *, token: str) -> ModuleResult:

        return ModuleResult(ok=True)


expect_error(lambda: Required(ctx).run("go", []), ModuleUsageError, "Missing required option")

# Fresh instance per invoke_module call and exception mapping.
instances = []


class Fresh(BackupModule):
    id = "fresh"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        instances.append(self)
        return ModuleResult(ok=True)


out1 = invoke_module(Fresh, "check", [], {}, ctx)
out2 = invoke_module(Fresh, "check", [], {}, ctx)
assert out1.result.ok and out2.result.ok
assert len(instances) == 2 and instances[0] is not instances[1], instances


class ConfigFail(BackupModule):
    id = "cfg"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise ModuleConfigError("bad cfg")


assert invoke_module(ConfigFail, "check", [], {}, ctx).exit_code == 2


class PreconditionFail(BackupModule):
    id = "pre"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise ModulePreconditionError("pre failed")


assert invoke_module(PreconditionFail, "check", [], {}, ctx).exit_code == 2


class UsageFail(BackupModule):
    id = "usage"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise ModuleUsageError("bad usage")


assert invoke_module(UsageFail, "check", [], {}, ctx).exit_code == 2


class RuntimeFail(BackupModule):
    id = "run"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise RuntimeError("boom")


out = invoke_module(RuntimeFail, "check", [], {}, ctx)
assert out.exit_code == 1 and "unexpected error" in out.result.summary


class ModuleFail(BackupModule):
    id = "modfail"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise ModuleError("module failed")


out = invoke_module(ModuleFail, "check", [], {}, ctx)
assert out.exit_code == 1 and "module failed" in out.result.summary


class BadResult(BackupModule):
    id = "badresult"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        return ModuleResult(ok=False, summary="failed")


out = invoke_module(BadResult, "check", [], {}, ctx)
assert out.exit_code == 1 and out.result.exit_code == 1


class Interrupted(BackupModule):
    id = "int"
    version = "1"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        raise ModuleInterrupted(2)


out = invoke_module(Interrupted, "check", [], {}, ctx)
assert out.exit_code == 130 and out.result.exit_code == 130

assert format_bytes(0) == "0 bytes"
assert format_bytes(512) == "512 bytes"
assert format_bytes(1024) == "1.00 KiB"
assert format_bytes(1536) == "1.50 KiB"
assert format_bytes(47638024) == "45.4 MiB"
assert format_bytes(141 * 1024 ** 2) == "141 MiB"
assert format_bytes(6422195277) == "5.98 GiB"
assert format_bytes(-5) == "0 bytes"
assert format_size(512) == "512 bytes"
assert format_size(47638024) == "45.4 MiB (47638024 bytes)"
assert format_size(6422195277) == "5.98 GiB (6422195277 bytes)"
assert format_duration(0) == "0s"
assert format_duration(42.9) == "42s"
assert format_duration(141) == "2m 21s"
assert format_duration(602) == "10m 2s"
assert format_duration(3605) == "1h 0m 5s"
assert format_duration(-3) == "0s"

summary_buffer = io.StringIO()
with contextlib.redirect_stdout(summary_buffer):
    print_create_summary(
        [
            ("files", ModuleResult(ok=True, summary="1 file, 45.4 MiB (47638024 bytes)")),
            ("backup", ModuleResult(ok=True, skipped=True, summary="not installed")),
        ],
        141,
    )
summary_text = summary_buffer.getvalue()
assert "Backup summary (2m 21s):" in summary_text
assert "  files: OK - 1 file, 45.4 MiB (47638024 bytes)" in summary_text
assert "  backup: SKIPPED (not installed)" in summary_text
print("python-api-unit-ok")
PY
    if [[ $? -eq 0 ]]; then
        pass "Python API unit checks pass"
    else
        fail "Python API unit checks pass"
    fi
    unset PROBE_LOG
}

test_config_discovery_and_paths() {
    local out rc sys_conf layout src_layout
    init_case t_config_discovery
    out="$T/out"
    sys_conf="$T/system-backup.toml"
    layout="$T/installed/usr/lib/backup-tools"
    local pkg_bin="$T/installed/usr/bin"
    src_layout="$T/src-layout"
    mkdir -p "$layout" "$pkg_bin" "$src_layout"

    cp -a "$SRC_DIR/backup-tools" "$SRC_DIR/backup_tools" "$SRC_DIR/modules" "$layout/"
    ln -s "../lib/backup-tools/backup-tools" "$pkg_bin/backup-tools"
    cp -a "$SRC_DIR/backup-tools" "$SRC_DIR/backup_tools" "$SRC_DIR/modules" "$src_layout/"

    local include="$T/rel-include.txt"
    local exclude="$T/rel-exclude.txt"
    printf 'config discovery\n' > "$T/config-discovery-input.txt"
    printf '%s\n' "$T/config-discovery-input.txt" > "$include"
    : > "$exclude"

    write_simple_config() {
        local file="$1" root="$2" inc="$3" exc="$4"
        cat > "$file" <<EOF
[general]
backup_dir = "$root"
min_free_mb = 0
modules = ["files"]

[modules.files]
include_list = "$inc"
exclude_list = "$exc"
encryption = "none"
verify = "never"
zstd_level = 1
threads = 1
EOF
    }

    write_simple_config "$sys_conf" "$T/system-backup" "$include" "$exclude"
    write_simple_config "$src_layout/backup.toml" "$T/src-backup" "$include" "$exclude"
    local env_conf="$T/env-backup.toml"
    write_simple_config "$env_conf" "$T/env-backup" "$include" "$exclude"
    local explicit_conf="$T/explicit-backup.toml"
    write_simple_config "$explicit_conf" "$T/explicit-backup" "$include" "$exclude"

    # Installed layout finds system config via BACKUP_TOOLS_SYSTEM_CONFIG fallback
    env -u BACKUP_TOOLS_CONFIG BACKUP_TOOLS_SYSTEM_CONFIG="$sys_conf" RUN_INPUT="" \
        "$pkg_bin/backup-tools" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "installed layout dry-run with system config succeeds"
    assert_contains "$out" "Backup root: $T/system-backup" \
        "installed layout uses system config fallback"
    assert_contains "$out" "would create full archive" "installed layout dry-run reports plan"

    # Source layout backup.toml takes precedence over system config
    env -u BACKUP_TOOLS_CONFIG BACKUP_TOOLS_SYSTEM_CONFIG="$sys_conf" RUN_INPUT="" \
        "$src_layout/backup-tools" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "source layout dry-run succeeds"
    assert_contains "$out" "Backup root: $T/src-backup" \
        "config next to scripts takes precedence over system config"

    # BACKUP_TOOLS_CONFIG takes precedence over source layout
    env BACKUP_TOOLS_CONFIG="$env_conf" BACKUP_TOOLS_SYSTEM_CONFIG="$sys_conf" RUN_INPUT="" \
        "$src_layout/backup-tools" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "BACKUP_TOOLS_CONFIG dry-run succeeds"
    assert_contains "$out" "Backup root: $T/env-backup" \
        "BACKUP_TOOLS_CONFIG takes precedence over source config"

    # --config takes precedence over BACKUP_TOOLS_CONFIG
    env BACKUP_TOOLS_CONFIG="$env_conf" BACKUP_TOOLS_SYSTEM_CONFIG="$sys_conf" RUN_INPUT="" \
        "$src_layout/backup-tools" --config "$explicit_conf" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "--config dry-run succeeds"
    assert_contains "$out" "Backup root: $T/explicit-backup" \
        "--config takes precedence over BACKUP_TOOLS_CONFIG"
    env BACKUP_TOOLS_CONFIG="$env_conf" BACKUP_TOOLS_SYSTEM_CONFIG="$sys_conf" RUN_INPUT="" \
        "$src_layout/backup-tools" --config="$explicit_conf" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "--config= dry-run succeeds"
    assert_contains "$out" "Backup root: $T/explicit-backup" \
        "--config= takes precedence over BACKUP_TOOLS_CONFIG"

    # No config anywhere
    mv "$src_layout/backup.toml" "$T/saved-source-backup.toml"
    env -u BACKUP_TOOLS_CONFIG BACKUP_TOOLS_SYSTEM_CONFIG="$T/does-not-exist.toml" RUN_INPUT="" \
        "$src_layout/backup-tools" --dry-run create >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "missing config in all locations exits 2"
    assert_contains "$out" "Config file not found" "missing config in all locations is reported"
    mv "$T/saved-source-backup.toml" "$src_layout/backup.toml"

    # Relative paths resolve against the config directory
    local cfgdir="$T/relative-config"
    mkdir -p "$cfgdir"
    printf '%s\n' "$T/data" > "$cfgdir/inc.txt"
    : > "$cfgdir/exc.txt"
    cat > "$cfgdir/backup.toml" <<EOF
[general]
backup_dir = "backup-root"
min_free_mb = 0
modules = ["files"]

[modules.files]
include_list = "inc.txt"
exclude_list = "exc.txt"
encryption = "none"
verify = "never"
zstd_level = 1
threads = 1
EOF
    RUN_INPUT="$PASSWORD" run_cli "$out" --config "$cfgdir/backup.toml" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "relative module config paths dry-run succeeds"
    assert_contains "$out" "Backup root: $cfgdir/backup-root" \
        "relative backup_dir resolves against config directory"
    RUN_INPUT="$PASSWORD" run_cli "$out" --config "$cfgdir/backup.toml" check files
    rc=$?
    assert_status 0 "$rc" "relative include/exclude paths pass check files"
    assert_contains "$out" "Files include list: $cfgdir/inc.txt" \
        "relative include_list resolves against config directory"
    assert_contains "$out" "Files exclude list: $cfgdir/exc.txt" \
        "relative exclude_list resolves against config directory"
    sed -i 's/^include_list = .*/include_list = "missing-inc.txt"/' "$cfgdir/backup.toml"
    RUN_INPUT="$PASSWORD" run_cli "$out" --config "$cfgdir/backup.toml" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "missing relative include list exits 2"
    assert_contains "$out" "$cfgdir/missing-inc.txt" \
        "missing relative include error shows resolved path"
}

test_files_create_gpg() {
    local out rc mnow files_dir D snar snar_sha_before manifest restore old_full new_full old_inc
    local archive_size expected_summary
    local fulls incs f
    init_case t_files_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"

    mkdir -p "$D/tree" "$D/wild"
    printf 'keep-v1\n' > "$D/keep.txt"
    printf 'stay\n' > "$D/tree/stay.txt"
    printf 'remove-me\n' > "$D/tree/remove-me.txt"
    printf 'excluded\n' > "$D/tree/excluded.me"
    printf 'w1\n' > "$D/wild/w1.dat"
    printf 'w2\n' > "$D/wild/w2.dat"
    cat > "$TEST_INCLUDE" <<EOF
$D/keep.txt
$D/tree
$D/wild/*.dat
$D/not-there.txt
$D/nomatch/*.missing
EOF
    printf '%s\n' '*/excluded.me' > "$TEST_EXCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "first files gpg backup succeeds"
    assert_contains "$out" "Creating full files backup" "first run creates full archive"
    assert_contains "$out" "Include path not found, skipping: $D/not-there.txt" \
        "missing literal include is reported as warning"
    assert_contains "$out" "Include pattern matched nothing, skipping: $D/nomatch/*.missing" \
        "unmatched wildcard include is reported as warning"
    assert_contains "$out" "Files backup created:" "files backup logs created archive"
    assert_contains "$out" "files: OK" "create summary reports files success"
    assert_not_contains "$out" "[sudo] password" "files backup does not show a repeated sudo prompt"
    assert_contains "$TEST_SUDO_LOG" "--stdin --prompt= --validate" \
        "core validates sudo password"
    assert_eq 1 "$(grep -c -- '--stdin --prompt= --validate' "$TEST_SUDO_LOG" || true)" \
        "core asks for sudo password exactly once"
    assert_not_contains "$out" $'\033[' "non-interactive files log has no ANSI colors"
    assert_not_contains "$out" $'\r' "non-interactive files log has no progress updates"

    shopt -s nullglob
    local fulls=("$files_dir"/backup_files_*_full.tar.zst.gpg)
    local incs=("$files_dir"/backup_files_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "one full gpg archive created"
    assert_eq 0 "${#incs[@]}" "no incremental archive on first run"
    old_full="${fulls[0]:-}"
    assert_file_exists "$old_full" "full gpg archive file exists"
    archive_size="$(stat -c '%s' -- "$old_full")"
    expected_summary="$(PYTHONPATH="$SRC_DIR" python3 - "$archive_size" <<'PY'
import sys
from backup_tools.formatting import format_size
print(format_size(int(sys.argv[1])))
PY
)"
    assert_contains "$out" "files: OK - 1 file, $expected_summary" \
        "create summary reports files archive size in human-readable form"
    assert_not_contains "$out" "Backup summary: files archive created" \
        "files create does not duplicate archive summary line"
    if [[ "$(basename -- "$old_full")" =~ ^backup_files_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_full\.tar\.zst\.gpg$ ]]; then
        pass "full archive name has files naming and timestamp"
    else
        fail "full archive name has files naming and timestamp" "got $(basename -- "$old_full")"
    fi
    snar="$files_dir/backup_files_${mnow}.snar"
    assert_file_exists "$snar" ".snar file created"
    assert_file_missing "$files_dir/help.md" "help.md is not copied to files backup directory"
    assert_file_missing "$files_dir/manifest.txt.bak" "no manifest backup is created"

    manifest="$files_dir/manifest.txt"
    assert_file_exists "$manifest" "manifest.txt created"
    assert_eq $'# type\tfilename\tcreated\tsize_bytes\tsha256' "$(head -n1 "$manifest")" \
        "manifest has TSV header comment"
    assert_eq "gpg" "$(manifest_encryption "$manifest")" "manifest records gpg encryption"
    assert_eq "true" "$(manifest_verified "$manifest")" "manifest records successful verification"
    assert_eq 1 "$(manifest_row_count "$manifest")" "manifest contains one full entry"
    if read_manifest_row "$manifest" 1; then
        assert_eq "full" "$ROW_TYPE" "manifest entry type is full"
        assert_eq "$(basename -- "$old_full")" "$ROW_FILE" "manifest filename matches full archive"
        assert_eq "$(stat -c '%s' -- "$old_full")" "$ROW_SIZE" "manifest size matches full archive"
        assert_eq "$(sha256sum -- "$old_full" | awk '{print $1}')" "$ROW_SHA" \
            "manifest sha256 matches full archive"
    else
        fail "manifest first row is readable"
    fi
    assert_eq "600" "$(stat -c '%a' -- "$old_full")" "full archive permissions are 0600"
    assert_lock_released "$TEST_BACKUP_DIR" \
        "lock released after first backup"
    assert_no_residue "$TEST_BACKUP_DIR" "no temporary residue after first backup"

    if gpg --quiet --decrypt "$old_full" | zstd -dc | tar -tf - > "$T/full.list" 2>/dev/null; then
        pass "full archive decrypts and unpacks"
    else
        fail "full archive decrypts and unpacks"
    fi
    assert_contains "$T/full.list" "${D#/}/keep.txt" "full archive contains literal include"
    assert_contains "$T/full.list" "${D#/}/tree/stay.txt" "full archive contains directory tree"
    assert_contains "$T/full.list" "${D#/}/wild/w1.dat" "full archive contains first wildcard match"
    assert_contains "$T/full.list" "${D#/}/wild/w2.dat" "full archive contains second wildcard match"
    assert_not_contains "$T/full.list" "excluded.me" "full archive respects exclude list"
    assert_not_contains "$T/full.list" "not-there.txt" "missing include is not present in archive"

    # Second run: incremental changes.
    printf 'keep-v2\n' > "$D/keep.txt"
    rm -f -- "$D/tree/remove-me.txt"
    printf 'new-file\n' > "$D/tree/new.txt"
    printf 'w3\n' > "$D/wild/w3.dat"
    snar_sha_before="$(sha256sum -- "$snar" | awk '{print $1}')"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "second files backup succeeds"
    assert_contains "$out" "Creating inc files backup" "second run creates incremental archive"

    shopt -s nullglob
    fulls=("$files_dir"/backup_files_*_full.tar.zst.gpg)
    incs=("$files_dir"/backup_files_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "still one full archive after incremental run"
    assert_eq 1 "${#incs[@]}" "one incremental archive created"
    old_inc="${incs[0]:-}"
    if [[ "$(basename -- "$old_inc")" =~ ^backup_files_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_inc\.tar\.zst\.gpg$ ]]; then
        pass "incremental archive name uses files naming and timestamp"
    else
        fail "incremental archive name uses files naming and timestamp" "got $(basename -- "$old_inc")"
    fi
    assert_true ".snar is updated after incremental backup" \
        test "$(sha256sum -- "$snar" | awk '{print $1}')" != "$snar_sha_before"
    assert_eq 2 "$(manifest_row_count "$manifest")" "manifest has two entries after incremental"
    if read_manifest_row "$manifest" 2; then
        assert_eq "inc" "$ROW_TYPE" "second manifest entry type is inc"
        assert_eq "$(basename -- "$old_inc")" "$ROW_FILE" "second manifest entry filename matches inc archive"
        assert_eq "$(stat -c '%s' -- "$old_inc")" "$ROW_SIZE" "manifest inc size matches archive"
        assert_eq "$(sha256sum -- "$old_inc" | awk '{print $1}')" "$ROW_SHA" \
            "manifest inc sha256 matches archive"
    else
        fail "manifest second row is readable"
    fi
    assert_no_residue "$TEST_BACKUP_DIR" "no temporary residue after incremental backup"

    restore="$T/restore"
    if extract_archive_to "$old_full" "$restore" && extract_archive_to "$old_inc" "$restore"; then
        pass "full + incremental chain extracts successfully"
    else
        fail "full + incremental chain extracts successfully"
    fi
    assert_eq "keep-v2" "$(cat "$restore/${D#/}/keep.txt" 2>/dev/null || true)" \
        "restored chain has updated file content"
    assert_eq "new-file" "$(cat "$restore/${D#/}/tree/new.txt" 2>/dev/null || true)" \
        "restored chain has new file from incremental"
    assert_file_missing "$restore/${D#/}/tree/remove-me.txt" \
        "restored chain removes file deleted before incremental"
    assert_file_exists "$restore/${D#/}/wild/w3.dat" \
        "restored chain includes new wildcard match from incremental"
    assert_file_missing "$restore/${D#/}/tree/excluded.me" \
        "restored chain does not contain excluded file"

    # Third run: forced full resets active chain manifest, keeps old archives.
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --full
    rc=$?
    assert_status 0 "$rc" "forced full files backup succeeds"
    assert_contains "$out" "Creating full files backup" "forced --full creates full archive"
    shopt -s nullglob
    fulls=("$files_dir"/backup_files_*_full.tar.zst.gpg)
    incs=("$files_dir"/backup_files_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 2 "${#fulls[@]}" "old full archive is kept after --full"
    assert_eq 1 "${#incs[@]}" "old incremental archive is kept after --full"
    new_full=""
    for f in "${fulls[@]}"; do
        [[ "$f" != "$old_full" ]] && new_full="$f"
    done
    assert_file_exists "$new_full" "new forced full archive exists"
    assert_eq 1 "$(manifest_row_count "$manifest")" "manifest active chain resets to one full entry"
    if read_manifest_row "$manifest" 1; then
        assert_eq "full" "$ROW_TYPE" "manifest after --full starts with full"
        assert_eq "$(basename -- "$new_full")" "$ROW_FILE" "manifest after --full references new full archive"
    else
        fail "manifest after --full first row is readable"
    fi

    # Single module invocation also works and is documented separately.
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "single-module files create succeeds"
    assert_contains "$out" "Creating inc files backup" "single files create continues the active chain"
    assert_eq 2 "$(manifest_row_count "$manifest")" "single files create updates manifest"
    assert_no_residue "$TEST_BACKUP_DIR" "single files create leaves no residue"
}

test_files_create_none() {
    local out rc mnow files_dir D manifest snar restore gpg_marker archive
    init_case t_files_none
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    gpg_marker="$T/gpg-called"

    printf 'plain-v1\n' > "$D/plain.txt"
    printf '%s\n' "$D/plain.txt" > "$TEST_INCLUDE"

    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$gpg_marker"
exit 99
EOF
    chmod +x "$T/bin/gpg"

    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "files create with encryption = none succeeds"
    assert_contains "$out" "Creating full files backup" "plain mode creates full archive"
    assert_contains "$out" "Verifying files archive with zstd" "plain mode verifies with zstd"
    assert_contains "$out" "files: OK" "plain mode summary reports success"
    assert_file_missing "$gpg_marker" "plain mode does not invoke gpg"

    shopt -s nullglob
    local archives=("$files_dir"/backup_files_*_full.tar.zst)
    local gpg_archives=("$files_dir"/backup_files_*.gpg)
    shopt -u nullglob
    assert_eq 1 "${#archives[@]}" "plain full archive created"
    assert_eq 0 "${#gpg_archives[@]}" "no gpg archive in plain mode"
    archive="${archives[0]:-}"
    assert_file_exists "$archive" "plain full archive exists"
    manifest="$files_dir/manifest.txt"
    assert_eq "none" "$(manifest_encryption "$manifest")" "manifest records encryption none"
    assert_eq "true" "$(manifest_verified "$manifest")" "manifest records zstd verification"
    assert_eq 1 "$(manifest_row_count "$manifest")" "plain manifest has one row"
    assert_eq "600" "$(stat -c '%a' -- "$archive")" "plain archive permissions are 0600"

    restore="$T/plain-restore"
    if extract_archive_to "$archive" "$restore"; then
        pass "plain archive extracts without gpg"
    else
        fail "plain archive extracts without gpg"
    fi
    assert_eq "plain-v1" "$(cat "$restore/${D#/}/plain.txt" 2>/dev/null || true)" \
        "plain archive restores file content"

    # Incremental plain chain.
    printf 'plain-v2\n' > "$D/plain.txt"
    printf 'added\n' > "$D/added.txt"
    printf '%s\n%s\n' "$D/plain.txt" "$D/added.txt" > "$TEST_INCLUDE"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain incremental create succeeds"
    assert_contains "$out" "Creating inc files backup" "plain mode creates incremental archive"
    shopt -s nullglob
    local fulls=("$files_dir"/backup_files_*_full.tar.zst)
    local incs=("$files_dir"/backup_files_*_inc.tar.zst)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "plain chain keeps full archive"
    assert_eq 1 "${#incs[@]}" "plain chain includes incremental archive"
    assert_eq 2 "$(manifest_row_count "$manifest")" "plain manifest has two rows"
    restore="$T/plain-restore-inc"
    extract_archive_to "${fulls[0]}" "$restore"
    extract_archive_to "${incs[0]}" "$restore"
    assert_eq "plain-v2" "$(cat "$restore/${D#/}/plain.txt" 2>/dev/null || true)" \
        "plain incremental chain restores updated file"
    assert_file_exists "$restore/${D#/}/added.txt" "plain incremental chain restores added file"
    assert_file_missing "$gpg_marker" "plain incremental backup does not invoke gpg"

    # verify = never skips post-create verification.
    write_files_config none never
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/backup-never\"|" "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --full
    rc=$?
    assert_status 0 "$rc" "plain mode verify = never succeeds"
    assert_contains "$out" "Skipping files archive verification (verify = never)" \
        "verify = never logs skipped verification"
    assert_eq "false" "$(manifest_verified "$T/backup-never/$mnow/files/manifest.txt")" \
        "verify = never marks manifest unverified"
    assert_file_missing "$gpg_marker" "verify = never still does not invoke gpg in plain mode"

    # Dry-run in plain mode does not create backup directory or invoke gpg.
    write_files_config none auto
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/dry-run-backup\"|" "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run create
    rc=$?
    assert_status 0 "$rc" "plain dry-run succeeds"
    assert_contains "$out" "Backup root: $T/dry-run-backup" "plain dry-run reports backup root"
    assert_contains "$out" "would create full archive" "plain dry-run reports planned full archive"
    assert_contains "$out" ".tar.zst" "plain dry-run plans unencrypted suffix"
    assert_not_contains "$out" ".tar.zst.gpg" "plain dry-run plans no gpg suffix"
    assert_true "plain dry-run does not create BACKUP_DIR" test ! -e "$T/dry-run-backup"
    assert_file_missing "$gpg_marker" "plain dry-run does not invoke gpg"
}

test_files_exclude_backup_dir() {
    local out rc mnow D real_backup link_backup archive inc list
    local files_dir parent backup_literal sibling rel_backup

    # BACKUP_DIR reached through a symlink is excluded by its canonical path,
    # and user exclude-list patterns keep unanchored wildcard matching.
    init_case t_exclude_backup
    out="$T/out"
    mnow="$(date +%Y.%m)"
    D="$T/capture"
    real_backup="$D/storage/real-backup"
    link_backup="$T/link-backup"
    mkdir -p "$D/data/nested" "$real_backup"
    ln -s "$real_backup" "$link_backup"
    TEST_BACKUP_DIR="$link_backup"
    printf 'keep-v1\n' > "$D/data/keep.txt"
    printf 'nested-keep\n' > "$D/data/nested/keep.txt"
    printf 'skip root\n' > "$D/data/skip-me.txt"
    printf 'skip nested\n' > "$D/data/nested/skip-me.txt"
    printf 'secret\n' > "$real_backup/pre-existing.txt"
    printf '%s\n' "$D" > "$TEST_INCLUDE"
    printf '%s\n' 'skip-me.txt' > "$TEST_EXCLUDE"
    write_files_config none never

    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "files create dry-run with parent include succeeds"
    assert_contains "$out" "Excluding BACKUP_DIR from archive: $(realpath -m -- "$real_backup")" \
        "files create dry-run logs resolved BACKUP_DIR exclusion"
    assert_true "BACKUP_DIR has no month directory after dry-run" \
        test ! -e "$real_backup/$mnow"

    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "files create excludes BACKUP_DIR through symlink"
    assert_contains "$out" "Excluding BACKUP_DIR from archive: $(realpath -m -- "$real_backup")" \
        "files create logs resolved BACKUP_DIR exclusion"
    files_dir="$real_backup/$mnow/files"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "files create excluding BACKUP_DIR creates archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/exclude-full.list" 2>/dev/null; then
        pass "archive with BACKUP_DIR exclusion lists"
    else
        fail "archive with BACKUP_DIR exclusion lists"
    fi
    assert_contains "$T/exclude-full.list" "${D#/}/data/keep.txt" \
        "archive keeps included data outside BACKUP_DIR"
    assert_contains "$T/exclude-full.list" "${D#/}/data/nested/keep.txt" \
        "archive keeps nested included data"
    assert_not_contains "$T/exclude-full.list" "${D#/}/storage/real-backup" \
        "archive excludes canonical BACKUP_DIR"
    assert_not_contains "$T/exclude-full.list" "pre-existing.txt" \
        "archive excludes files inside BACKUP_DIR"
    assert_not_contains "$T/exclude-full.list" "skip-me.txt" \
        "user unanchored exclude pattern still matches nested files"

    sleep 1
    printf 'keep-v2\n' > "$D/data/keep.txt"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "files create incremental excludes BACKUP_DIR"
    inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print -quit)"
    assert_file_exists "$inc" "incremental archive excluding BACKUP_DIR exists"
    if [[ -n "$inc" ]] && zstd -dc -- "$inc" | tar -tf - > "$T/exclude-inc.list" 2>/dev/null; then
        pass "incremental archive with BACKUP_DIR exclusion lists"
    else
        fail "incremental archive with BACKUP_DIR exclusion lists"
    fi
    assert_contains "$T/exclude-inc.list" "${D#/}/data/keep.txt" \
        "incremental archive keeps changed included data"
    assert_not_contains "$T/exclude-inc.list" "${D#/}/storage/real-backup" \
        "incremental archive excludes canonical BACKUP_DIR"
    assert_no_residue "$real_backup" "BACKUP_DIR exclusion leaves no residue"

    # The built-in exclude is literal: metacharacters in BACKUP_DIR must not
    # exclude a sibling directory that only matches as a wildcard pattern.
    init_case t_exclude_literal
    out="$T/out"
    mnow="$(date +%Y.%m)"
    parent="$T/store"
    backup_literal="$parent/capture[1]/backup"
    sibling="$parent/capture1/backup"
    mkdir -p "$backup_literal" "$sibling" "$parent/data"
    printf 'keep\n' > "$parent/data/keep.txt"
    printf 'sibling\n' > "$sibling/keep.txt"
    printf 'secret\n' > "$backup_literal/secret.txt"
    printf '%s\n' "$parent" > "$TEST_INCLUDE"
    TEST_BACKUP_DIR="$backup_literal"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "files create with wildcard characters in BACKUP_DIR succeeds"
    files_dir="$backup_literal/$mnow/files"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "literal BACKUP_DIR exclusion creates archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/exclude-literal.list" 2>/dev/null; then
        pass "literal BACKUP_DIR exclusion archive lists"
    else
        fail "literal BACKUP_DIR exclusion archive lists"
    fi
    assert_contains "$T/exclude-literal.list" "${parent#/}/capture1/backup/keep.txt" \
        "literal BACKUP_DIR exclusion keeps wildcard-matching sibling"
    assert_not_contains "$T/exclude-literal.list" "${parent#/}/capture[1]/backup" \
        "literal BACKUP_DIR exclusion excludes exact path"
    assert_not_contains "$T/exclude-literal.list" "secret.txt" \
        "literal BACKUP_DIR exclusion omits backup files"

    # Relative include entries keep their member names and still exclude the
    # canonical BACKUP_DIR.
    init_case t_exclude_relative
    out="$T/out"
    mnow="$(date +%Y.%m)"
    rel_backup="$T/capture/backup"
    mkdir -p "$T/capture/data" "$rel_backup"
    printf 'keep\n' > "$T/capture/data/keep.txt"
    printf 'secret\n' > "$rel_backup/secret.txt"
    TEST_BACKUP_DIR="$rel_backup"
    printf '%s\n' './capture' > "$TEST_INCLUDE"
    write_files_config none never
    ( cd "$T" && printf '%s\n' "$PASSWORD" | "$CLI" files create >"$out" 2>&1 )
    rc=$?
    assert_status 0 "$rc" "files create with relative include excludes BACKUP_DIR"
    assert_contains "$out" "Excluding BACKUP_DIR from archive: $(realpath -m -- "$rel_backup")" \
        "relative include run logs resolved BACKUP_DIR exclusion"
    files_dir="$rel_backup/$mnow/files"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "relative include creates archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/exclude-relative.list" 2>/dev/null; then
        pass "relative include archive lists"
    else
        fail "relative include archive lists"
    fi
    assert_contains "$T/exclude-relative.list" "./capture/data/keep.txt" \
        "relative include member names are preserved"
    assert_not_contains "$T/exclude-relative.list" "./capture/backup" \
        "relative include excludes BACKUP_DIR"
    assert_not_contains "$T/exclude-relative.list" "secret.txt" \
        "relative include omits backup files"
}

install_onefs_tar_wrapper() {
    cat > "$T/bin/tar" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$T/tar.args"
exec "$REAL_TAR" "\$@"
EOF
    chmod +x "$T/bin/tar"
}

install_zstd_args_wrapper() {
    cat > "$T/bin/zstd" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/zstd.args"
exec "$REAL_ZSTD" "\$@"
EOF
    chmod +x "$T/bin/zstd"
}

test_files_one_file_system() {
    local out rc mnow files_dir D archive

    # Default one_file_system=false and dry-run plan.
    init_case t_onefs_default
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data/tree"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D" > "$TEST_INCLUDE"
    write_files_config none never
    install_onefs_tar_wrapper

    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "one_file_system default dry-run succeeds"
    assert_contains "$out" "One file system: false" \
        "dry-run plan reports default one_file_system false"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system
    rc=$?
    assert_status 0 "$rc" "one_file_system bare dry-run succeeds"
    assert_contains "$out" "One file system: true" \
        "dry-run plan reflects bare --one-file-system=true"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system false
    rc=$?
    assert_status 0 "$rc" "one_file_system space false dry-run succeeds"
    assert_contains "$out" "One file system: false" \
        "dry-run plan reflects --one-file-system false"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system=true
    rc=$?
    assert_status 0 "$rc" "one_file_system =true dry-run succeeds"
    assert_contains "$out" "One file system: true" \
        "dry-run plan reflects --one-file-system=true"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system=false
    rc=$?
    assert_status 0 "$rc" "one_file_system =false dry-run succeeds"
    assert_contains "$out" "One file system: false" \
        "dry-run plan reflects --one-file-system=false"
    assert_true "dry-run does not invoke tar" test ! -e "$T/tar.args"

    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "default one_file_system=false create succeeds"
    assert_file_exists "$T/tar.args" "default create invokes tar wrapper"
    assert_contains "$T/tar.args" "--create" "tar wrapper sees create command"
    assert_not_contains "$T/tar.args" "--one-file-system" \
        "default one_file_system=false omits tar flag"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "default one_file_system=false creates archive"

    # Config one_file_system=true applies to full and incremental archives; a
    # CLI =false overrides it for one run only.
    init_case t_onefs_config_true
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data/tree"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D" > "$TEST_INCLUDE"
    write_files_config none never 'one_file_system = true'
    install_onefs_tar_wrapper

    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "one_file_system=true config dry-run succeeds"
    assert_contains "$out" "One file system: true" \
        "dry-run plan reflects config one_file_system=true"

    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "config one_file_system=true full create succeeds"
    assert_contains "$T/tar.args" "--one-file-system" \
        "config one_file_system=true passes flag to tar for full archive"

    sleep 1
    printf 'v2\n' > "$D/keep.txt"
    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --one-file-system=false
    rc=$?
    assert_status 0 "$rc" "CLI --one-file-system=false with config true succeeds"
    assert_contains "$T/tar.args" "--create" "override create invokes tar wrapper"
    assert_not_contains "$T/tar.args" "--one-file-system" \
        "CLI --one-file-system=false overrides config true"

    sleep 1
    printf 'v3\n' > "$D/keep.txt"
    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "config one_file_system=true incremental create succeeds"
    assert_contains "$T/tar.args" "--one-file-system" \
        "config one_file_system=true passes flag to tar for incremental archive"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print -quit)"
    assert_file_exists "$archive" "incremental one_file_system=true creates archive"

    # Bare and explicit CLI true forms override config false.
    init_case t_onefs_cli_true
    out="$T/out"
    mnow="$(date +%Y.%m)"
    D="$T/data/tree"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D" > "$TEST_INCLUDE"
    write_files_config none never
    install_onefs_tar_wrapper

    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --one-file-system
    rc=$?
    assert_status 0 "$rc" "bare --one-file-system with config false succeeds"
    assert_contains "$T/tar.args" "--one-file-system" \
        "bare --one-file-system overrides config false and passes flag to tar"

    sleep 1
    printf 'v2\n' > "$D/keep.txt"
    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --one-file-system=true
    rc=$?
    assert_status 0 "$rc" "--one-file-system=true with config false succeeds"
    assert_contains "$T/tar.args" "--one-file-system" \
        "explicit --one-file-system=true passes flag to tar"

    sleep 1
    printf 'v3\n' > "$D/keep.txt"
    rm -f -- "$T/tar.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --one-file-system true
    rc=$?
    assert_status 0 "$rc" "--one-file-system true with config false succeeds"
    assert_contains "$T/tar.args" "--one-file-system" \
        "space-separated --one-file-system true passes flag to tar"

    # Config and CLI value validation, and no option for orchestrated create.
    init_case t_onefs_errors
    out="$T/out"
    write_files_config none never 'one_file_system = "yes"'
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "non-boolean one_file_system config exits 2"
    assert_contains "$out" "modules.files.one_file_system" \
        "invalid one_file_system config names setting"
    assert_contains "$out" "must be a boolean" \
        "invalid one_file_system config explains boolean"

    write_files_config none never
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system=maybe
    rc=$?
    assert_status 2 "$rc" "invalid --one-file-system=maybe exits 2"
    assert_contains "$out" "Invalid boolean value for --one-file-system" \
        "invalid --one-file-system value is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system maybe
    rc=$?
    assert_status 2 "$rc" "invalid separated --one-file-system value exits 2"
    assert_contains "$out" "Invalid boolean value for --one-file-system" \
        "invalid separated --one-file-system value is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system=
    rc=$?
    assert_status 2 "$rc" "empty --one-file-system= exits 2"
    assert_contains "$out" "Invalid boolean value for --one-file-system" \
        "empty --one-file-system value is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --one-file-system TRUE
    rc=$?
    assert_status 2 "$rc" "uppercase --one-file-system TRUE exits 2"
    assert_contains "$out" "Invalid boolean value for --one-file-system" \
        "uppercase boolean value is rejected"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --no-one-file-system
    rc=$?
    assert_status 2 "$rc" "--no-one-file-system is rejected"
    assert_contains "$out" "Unknown option for files create: --no-one-file-system" \
        "--no-one-file-system error is reported"
    RUN_INPUT=""
    run_create "$out" --one-file-system
    rc=$?
    assert_status 2 "$rc" "orchestrated create rejects --one-file-system"
    assert_contains "$out" "Unknown argument for create: --one-file-system" \
        "orchestrated create option rejection is reported"
}

test_files_cli_list_overrides() {
    local out rc mnow files_dir D archive list inc cli_inc cli_exc config_exc
    local empty_exc comments_inc missing_inc missing_exc unreadable_inc

    # Both CLI list options override nonexistent configured paths; one uses the
    # --key=value form and the other the --key value form.
    init_case t_cli_lists_both
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    mkdir -p "$D/sub"
    printf 'keep\n' > "$D/sub/keep.txt"
    printf 'skip\n' > "$D/sub/skip.txt"
    cli_inc="$T/cli-include.txt"
    cli_exc="$T/cli-exclude.txt"
    printf '%s\n' "$D/sub" > "$cli_inc"
    printf '%s\n' 'skip.txt' > "$cli_exc"
    write_files_config none never
    sed -i "s|^include_list = .*|include_list = \"$T/missing-config-include.txt\"|; s|^exclude_list = .*|exclude_list = \"$T/missing-config-exclude.txt\"|" "$TEST_CONFIG"

    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --include-list="$cli_inc" --exclude-list "$cli_exc"
    rc=$?
    assert_status 0 "$rc" "CLI include/exclude overrides succeed with missing config paths"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "CLI include/exclude overrides create archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/cli-list-both.list" 2>/dev/null; then
        pass "archive with CLI list overrides lists"
    else
        fail "archive with CLI list overrides lists"
    fi
    assert_contains "$T/cli-list-both.list" "${D#/}/sub/keep.txt" \
        "CLI include list selects included files"
    assert_not_contains "$T/cli-list-both.list" "skip.txt" \
        "CLI exclude list excludes files"
    assert_not_contains "$T/cli-list-both.list" "config.txt" \
        "overridden config include list is not used"

    # Include-only override keeps the configured exclude list.
    init_case t_cli_lists_include_only
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf 'config-skip\n' > "$D/config-skip.txt"
    cli_inc="$T/cli-include.txt"
    printf '%s\n' "$D" > "$cli_inc"
    config_exc="$T/config-exclude.txt"
    printf '%s\n' 'config-skip.txt' > "$config_exc"
    write_files_config none never
    sed -i "s|^include_list = .*|include_list = \"$T/missing-config-include.txt\"|; s|^exclude_list = .*|exclude_list = \"$config_exc\"|" "$TEST_CONFIG"

    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --include-list "$cli_inc"
    rc=$?
    assert_status 0 "$rc" "CLI include-only override succeeds"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "include-only override creates archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/cli-list-include-only.list" 2>/dev/null; then
        pass "archive with CLI include-only override lists"
    else
        fail "archive with CLI include-only override lists"
    fi
    assert_contains "$T/cli-list-include-only.list" "${D#/}/keep.txt" \
        "include-only override includes CLI files"
    assert_not_contains "$T/cli-list-include-only.list" "config-skip.txt" \
        "include-only override keeps configured exclude list"

    # Exclude-only override keeps the configured include list; an empty
    # exclude file is allowed and the missing configured exclude path is unused.
    init_case t_cli_lists_exclude_only
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D" > "$TEST_INCLUDE"
    empty_exc="$T/empty-exclude.txt"
    : > "$empty_exc"
    write_files_config none never
    sed -i "s|^exclude_list = .*|exclude_list = \"$T/missing-config-exclude.txt\"|" "$TEST_CONFIG"

    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --exclude-list="$empty_exc"
    rc=$?
    assert_status 0 "$rc" "empty CLI exclude-only override succeeds"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "exclude-only override creates archive"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$T/cli-list-exclude-only.list" 2>/dev/null; then
        pass "archive with CLI exclude-only override lists"
    else
        fail "archive with CLI exclude-only override lists"
    fi
    assert_contains "$T/cli-list-exclude-only.list" "${D#/}/keep.txt" \
        "exclude-only override keeps configured include list"

    # Relative CLI paths resolve from the current working directory and ~
    # expands normally. Dry-run does not create BACKUP_DIR; repeated options
    # use the last value.
    init_case t_cli_lists_paths
    out="$T/out"
    D="$T/data"
    mkdir -p "$D" "$T/work" "$T/home"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D/keep.txt" > "$T/work/rel-inc.txt"
    : > "$T/work/rel-exc.txt"
    printf '%s\n' "$D/keep.txt" > "$T/home/home-inc.txt"
    : > "$T/home/home-exc.txt"
    write_files_config none never
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/new-backup\"|; s|^include_list = .*|include_list = \"$T/missing-config-include.txt\"|; s|^exclude_list = .*|exclude_list = \"$T/missing-config-exclude.txt\"|" "$TEST_CONFIG"

    (
        cd "$T/work" || exit 90
        RUN_INPUT=""
        run_cli "$out" --dry-run files create \
            --include-list=rel-inc.txt --exclude-list rel-exc.txt
    )
    rc=$?
    assert_status 0 "$rc" "relative CLI list paths dry-run succeeds"
    assert_contains "$out" "Include list: $T/work/rel-inc.txt" \
        "relative CLI include path resolves from current directory"
    assert_contains "$out" "Exclude list: $T/work/rel-exc.txt" \
        "relative CLI exclude path resolves from current directory"
    assert_true "CLI list dry-run does not create BACKUP_DIR" test ! -e "$T/new-backup"

    (
        cd "$T/work" || exit 90
        HOME="$T/home" RUN_INPUT=""
        run_cli "$out" --dry-run files create \
            --include-list='~/home-inc.txt' --exclude-list='~/home-exc.txt'
    )
    rc=$?
    assert_status 0 "$rc" "CLI list paths with ~ dry-run succeeds"
    assert_contains "$out" "Include list: $T/home/home-inc.txt" \
        "CLI include path expands ~"
    assert_contains "$out" "Exclude list: $T/home/home-exc.txt" \
        "CLI exclude path expands ~"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create \
        --include-list="$T/work/first-inc.txt" --include-list "$T/work/rel-inc.txt" \
        --exclude-list="$T/work/rel-exc.txt"
    rc=$?
    assert_status 0 "$rc" "repeated CLI list option dry-run succeeds"
    assert_contains "$out" "Include list: $T/work/rel-inc.txt" \
        "last repeated CLI include list wins"
    assert_not_contains "$out" "first-inc.txt" \
        "earlier CLI include list is not used"

    # Validation errors exit 2 before tar and do not create backups.
    init_case t_cli_lists_errors
    out="$T/out"
    D="$T/data"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D/keep.txt" > "$TEST_INCLUDE"
    : > "$TEST_EXCLUDE"
    write_files_config none never
    missing_inc="$T/missing-include.txt"
    missing_exc="$T/missing-exclude.txt"
    unreadable_inc="$T/unreadable-include.txt"
    printf '%s\n' "$D/keep.txt" > "$unreadable_inc"
    chmod 000 "$unreadable_inc"
    empty_exc="$T/empty-include.txt"
    : > "$empty_exc"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --include-list="$missing_inc"
    rc=$?
    assert_status 2 "$rc" "missing CLI include list exits 2"
    assert_contains "$out" "Include list not found or unreadable: $missing_inc" \
        "missing CLI include list error names path"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --exclude-list "$missing_exc"
    rc=$?
    assert_status 2 "$rc" "missing CLI exclude list exits 2"
    assert_contains "$out" "Exclude list not found or unreadable: $missing_exc" \
        "missing CLI exclude list error names path"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --include-list="$unreadable_inc"
    rc=$?
    assert_status 2 "$rc" "unreadable CLI include list exits 2"
    assert_contains "$out" "Include list not found or unreadable: $unreadable_inc" \
        "unreadable CLI include list error names path"
    chmod 600 "$unreadable_inc"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --include-list="$empty_exc"
    rc=$?
    assert_status 2 "$rc" "empty CLI include file exits 2"
    assert_contains "$out" "Include list is empty: $empty_exc" \
        "empty CLI include file error names path"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --include-list=
    rc=$?
    assert_status 2 "$rc" "empty CLI include path exits 2"
    assert_contains "$out" "Option --include-list requires a non-empty path" \
        "empty CLI include path error is reported"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --exclude-list=
    rc=$?
    assert_status 2 "$rc" "empty CLI exclude path exits 2"
    assert_contains "$out" "Option --exclude-list requires a non-empty path" \
        "empty CLI exclude path error is reported"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --include-list
    rc=$?
    assert_status 2 "$rc" "CLI include list without value exits 2"
    assert_contains "$out" "Option --include-list requires a value" \
        "CLI include list missing value error is reported"

    # A comment-only include list is empty after filtering and keeps the
    # existing failure behavior.
    comments_inc="$T/comments-include.txt"
    printf '# only comments\n\n' > "$comments_inc"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --include-list "$comments_inc"
    rc=$?
    assert_status 1 "$rc" "comment-only CLI include list fails after filtering"
    assert_contains "$out" "Include list is empty after filtering: $comments_inc" \
        "comment-only CLI include list keeps existing filtered-empty error"

    # The options are available only on direct files create.
    RUN_INPUT=""
    run_create "$out" --include-list="$missing_inc"
    rc=$?
    assert_status 2 "$rc" "orchestrated create rejects --include-list"
    assert_contains "$out" "Unknown argument for create: --include-list=$missing_inc" \
        "orchestrated create --include-list rejection is reported"

    RUN_INPUT=""
    run_create "$out" --exclude-list "$missing_exc"
    rc=$?
    assert_status 2 "$rc" "orchestrated create rejects --exclude-list"
    assert_contains "$out" "Unknown argument for create: --exclude-list" \
        "orchestrated create --exclude-list rejection is reported"
}

test_files_incremental_device_check() {
    local out rc mnow files_dir D snar full inc restore fake_dev base

    # Default check_device = false: changed st_dev must not cause a full dump.
    init_case t_files_device_default
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    snar="$files_dir/backup_files_${mnow}.snar"
    write_files_config none never

    mkdir -p "$D/tree/keep" "$D/tree/remove" "$D/tree/oldname"
    printf 'unchanged\n' > "$D/tree/keep/same.txt"
    printf 'old\n' > "$D/tree/keep/change.txt"
    printf 'removed\n' > "$D/tree/remove/old.txt"
    printf 'moved\n' > "$D/tree/oldname/move.txt"
    printf '%s\n' "$D/tree" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "incremental device check setup full backup succeeds"
    assert_not_contains "$out" "Directory is new" \
        "full backup does not enable new-directory warnings"
    full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$full" "incremental device check full archive exists"

    fake_dev="$(( $(stat -c '%d' -- "$D/tree") + 7777 ))"
    rewrite_snapshot_devices "$snar" "$fake_dev" || fail "snapshot device rewrite succeeds"

    sleep 1
    printf 'changed\n' > "$D/tree/keep/change.txt"
    printf 'added\n' > "$D/tree/keep/new.txt"
    rm -rf -- "$D/tree/remove"
    mv -- "$D/tree/oldname" "$D/tree/renamed"
    mkdir -p "$D/tree/created"
    printf 'created\n' > "$D/tree/created/file.txt"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "incremental after st_dev change succeeds"
    assert_not_contains "$out" "Directory has been renamed" \
        "default --no-check-device ignores changed st_dev"
    assert_contains "$out" "Directory is new" \
        "incremental logs new directories"
    assert_contains "$out" "tree/created" "new-directory warning names the path"

    inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print -quit)"
    assert_file_exists "$inc" "incremental archive after st_dev change exists"
    zstd -dc -- "$inc" | tar -tf - > "$T/inc.list"
    base="${D#/}"
    assert_not_contains "$T/inc.list" "$base/tree/keep/same.txt" \
        "unchanged file is not dumped after st_dev change"
    assert_contains "$T/inc.list" "$base/tree/keep/change.txt" \
        "changed file is included after st_dev change"
    assert_contains "$T/inc.list" "$base/tree/keep/new.txt" \
        "new file is included after st_dev change"
    restore="$T/restore-default"
    extract_archive_to "$full" "$restore"
    extract_archive_to "$inc" "$restore"
    assert_eq "unchanged" "$(cat "$restore/$base/tree/keep/same.txt" 2>/dev/null || true)" \
        "incremental chain keeps unchanged file after st_dev change"
    assert_eq "changed" "$(cat "$restore/$base/tree/keep/change.txt" 2>/dev/null || true)" \
        "incremental chain restores changed file after st_dev change"
    assert_eq "moved" "$(cat "$restore/$base/tree/renamed/move.txt" 2>/dev/null || true)" \
        "incremental chain restores renamed directory after st_dev change"
    assert_file_missing "$restore/$base/tree/oldname/move.txt" \
        "incremental chain removes old renamed path after st_dev change"
    assert_file_missing "$restore/$base/tree/remove/old.txt" \
        "incremental chain removes deleted directory after st_dev change"

    # check_device = true restores device checking and redumps the subtree.
    init_case t_files_device_check
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    snar="$files_dir/backup_files_${mnow}.snar"
    write_files_config none never 'check_device = true'

    mkdir -p "$D/tree/keep"
    printf 'unchanged\n' > "$D/tree/keep/same.txt"
    printf 'old\n' > "$D/tree/keep/change.txt"
    printf '%s\n' "$D/tree" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "check_device=true setup full backup succeeds"
    fake_dev="$(( $(stat -c '%d' -- "$D/tree") + 7777 ))"
    rewrite_snapshot_devices "$snar" "$fake_dev" || fail "check_device=true snapshot rewrite succeeds"

    sleep 1
    printf 'changed\n' > "$D/tree/keep/change.txt"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "incremental with check_device=true succeeds"
    assert_contains "$out" "Directory has been renamed" \
        "check_device=true warns about changed st_dev"
    inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print -quit)"
    assert_file_exists "$inc" "check_device=true incremental archive exists"
    zstd -dc -- "$inc" | tar -tf - > "$T/check-device.list"
    base="${D#/}"
    assert_contains "$T/check-device.list" "$base/tree/keep/same.txt" \
        "check_device=true redumps unchanged file after st_dev change"
    assert_contains "$T/check-device.list" "$base/tree/keep/change.txt" \
        "check_device=true includes changed file"

    # Real renames and new directories are logged for incremental archives.
    init_case t_files_dir_warnings
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    write_files_config none never

    mkdir -p "$D/tree/olddir" "$D/tree/keep"
    printf 'move\n' > "$D/tree/olddir/file.txt"
    printf 'keep\n' > "$D/tree/keep/file.txt"
    printf '%s\n' "$D/tree" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "directory warnings setup full backup succeeds"
    sleep 1
    mv -- "$D/tree/olddir" "$D/tree/renamed"
    mkdir -p "$D/tree/created"
    printf 'new\n' > "$D/tree/created/file.txt"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "directory warnings incremental succeeds"
    assert_contains "$out" "Directory has been renamed" \
        "incremental log reports renamed directory"
    assert_contains "$out" "tree/renamed" "rename warning names new path"
    assert_contains "$out" "Directory is new" \
        "incremental log reports new directory"
    assert_contains "$out" "tree/created" "new-directory warning names created path"
}
test_files_cli_create_overrides() {
    local out rc mnow files_dir D archive pub_home arg
    local -i i

    init_case t_cli_create_overrides_dry
    out="$T/out"
    D="$T/data"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D/keep.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/dry-override-backup\"|" "$TEST_CONFIG"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "CLI override defaults dry-run succeeds"
    assert_contains "$out" "Check device: false" \
        "dry-run reports default check_device"
    assert_contains "$out" "Verify: auto" "dry-run reports default verify"
    assert_contains "$out" "Zstd level: 1" "dry-run reports default zstd level"
    assert_contains "$out" "Threads: 1" "dry-run reports default threads"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create \
        --check-device=true --verify=always --zstd-level=7 --threads=4
    rc=$?
    assert_status 0 "$rc" "CLI override --key=value dry-run succeeds"
    assert_contains "$out" "Check device: true" "dry-run reports --check-device=true"
    assert_contains "$out" "Verify: always" "dry-run reports --verify=always"
    assert_contains "$out" "Zstd level: 7" "dry-run reports --zstd-level=7"
    assert_contains "$out" "Threads: 4" "dry-run reports --threads=4"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create \
        --check-device false --verify never --zstd-level 3 --threads 2
    rc=$?
    assert_status 0 "$rc" "CLI override --key value dry-run succeeds"
    assert_contains "$out" "Check device: false" \
        "dry-run reports --check-device false"
    assert_contains "$out" "Verify: never" "dry-run reports --verify never"
    assert_contains "$out" "Zstd level: 3" "dry-run reports --zstd-level 3"
    assert_contains "$out" "Threads: 2" "dry-run reports --threads 2"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create --check-device --one-file-system=false
    rc=$?
    assert_status 0 "$rc" "bare --check-device before option dry-run succeeds"
    assert_contains "$out" "Check device: true" \
        "bare --check-device before option means true"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create \
        --check-device=true --check-device false \
        --verify=never --verify always \
        --zstd-level=2 --zstd-level 8 \
        --threads=9 --threads 1
    rc=$?
    assert_status 0 "$rc" "repeated CLI override options dry-run succeeds"
    assert_contains "$out" "Check device: false" \
        "last repeated --check-device value wins"
    assert_contains "$out" "Verify: always" \
        "last repeated --verify value wins"
    assert_contains "$out" "Zstd level: 8" \
        "last repeated --zstd-level value wins"
    assert_contains "$out" "Threads: 1" "last repeated --threads value wins"
    assert_true "CLI override dry-run does not create BACKUP_DIR" \
        test ! -e "$T/dry-override-backup"

    # Config values are used by default and CLI overrides them for one run
    # in both directions without modifying the configuration file.
    write_files_config none never 'check_device = true'
    sed -i 's/^zstd_level = .*/zstd_level = 9/; s/^threads = .*/threads = 3/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "config override defaults dry-run succeeds"
    assert_contains "$out" "Check device: true" \
        "dry-run reports config check_device=true"
    assert_contains "$out" "Verify: never" "dry-run reports config verify=never"
    assert_contains "$out" "Zstd level: 9" "dry-run reports config zstd_level=9"
    assert_contains "$out" "Threads: 3" "dry-run reports config threads=3"

    RUN_INPUT=""
    run_cli "$out" --dry-run files create \
        --check-device=false --verify=auto --zstd-level=2 --threads=0
    rc=$?
    assert_status 0 "$rc" "CLI overrides config values in dry-run"
    assert_contains "$out" "Check device: false" \
        "CLI --check-device=false overrides config true"
    assert_contains "$out" "Verify: auto" "CLI --verify=auto overrides config never"
    assert_contains "$out" "Zstd level: 2" \
        "CLI --zstd-level=2 overrides config 9"
    assert_contains "$out" "Threads: 0" "CLI --threads=0 overrides config 3"
    assert_contains "$TEST_CONFIG" "check_device = true" \
        "CLI override leaves config check_device unchanged"
    assert_contains "$TEST_CONFIG" 'verify = "never"' \
        "CLI override leaves config verify unchanged"
    assert_contains "$TEST_CONFIG" "zstd_level = 9" \
        "CLI override leaves config zstd_level unchanged"
    assert_contains "$TEST_CONFIG" "threads = 3" \
        "CLI override leaves config threads unchanged"

    # Effective values reach tar and zstd; verify=never skips verification.
    init_case t_cli_create_overrides_real
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    mkdir -p "$D"
    printf 'one\n' > "$D/one.txt"
    printf '%s\n' "$D/one.txt" > "$TEST_INCLUDE"
    write_files_config none auto 'check_device = true'
    install_onefs_tar_wrapper
    install_zstd_args_wrapper

    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --check-device=false --verify auto \
        --zstd-level=4 --threads=3
    rc=$?
    assert_status 0 "$rc" "CLI override real create succeeds"
    assert_contains "$T/tar.args" "--no-check-device" \
        "CLI --check-device=false overrides config true and passes --no-check-device"
    assert_not_contains "$T/tar.args" "--check-device" \
        "CLI --check-device=false does not pass --check-device"
    if grep -Fxq -- '--threads=3 -4' "$T/zstd.args"; then
        pass "CLI --threads and --zstd-level reach zstd"
    else
        fail "CLI --threads and --zstd-level reach zstd" \
            "expected zstd args '--threads=3 -4'; got: $(tr '\n' ';' < "$T/zstd.args")"
    fi
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "CLI override real create creates archive"
    assert_eq "true" "$(manifest_verified "$files_dir/manifest.txt")" \
        "CLI --verify=auto verifies archive in none mode"

    sleep 1
    printf 'two\n' > "$D/one.txt"
    sed -i 's/^check_device = .*/check_device = false/; s/^verify = .*/verify = "auto"/' "$TEST_CONFIG"
    rm -f -- "$T/tar.args" "$T/zstd.args"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --check-device --verify never \
        --zstd-level 5 --threads 0
    rc=$?
    assert_status 0 "$rc" "CLI bare check-device and never verify create succeeds"
    assert_contains "$T/tar.args" "--check-device" \
        "bare CLI --check-device overrides config false and passes --check-device"
    assert_not_contains "$T/tar.args" "--no-check-device" \
        "bare CLI --check-device does not pass --no-check-device"
    if grep -Fxq -- '--threads=0 -5' "$T/zstd.args"; then
        pass "CLI space-form --zstd-level and --threads reach zstd"
    else
        fail "CLI space-form --zstd-level and --threads reach zstd" \
            "expected zstd args '--threads=0 -5'; got: $(tr '\n' ';' < "$T/zstd.args")"
    fi
    assert_contains "$out" "Skipping files archive verification (verify = never)" \
        "CLI --verify never skips verification"
    if grep -Fq -- '--test' "$T/zstd.args"; then
        fail "CLI --verify never skips zstd verification" \
            "unexpected zstd --test call"
    else
        pass "CLI --verify never skips zstd verification"
    fi
    assert_eq "false" "$(manifest_verified "$files_dir/manifest.txt")" \
        "CLI --verify never records unverified manifest"
    assert_contains "$TEST_CONFIG" 'verify = "auto"' \
        "CLI --verify never leaves config unchanged"

    # GPG verify policy overrides work against a public-only keyring.
    init_case t_cli_create_overrides_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    D="$T/data"
    mkdir -p "$D"
    printf 'secret\n' > "$D/secret.txt"
    printf '%s\n' "$D/secret.txt" > "$TEST_INCLUDE"
    pub_home="$T/pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    write_files_config gpg auto "gpg_home = \"$pub_home\""

    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --verify=always
    rc=$?
    assert_status 2 "$rc" "CLI --verify=always without private key exits 2"
    assert_contains "$out" \
        "No recipient GPG key has a usable secret key (verify = always requires one)" \
        "CLI --verify=always failure reports missing private key"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "CLI --verify=always failure creates no archive"

    write_files_config gpg always "gpg_home = \"$pub_home\""
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --verify=never --full
    rc=$?
    assert_status 0 "$rc" "CLI --verify=never overrides config always without private key"
    assert_contains "$out" "Skipping files archive verification (verify = never)" \
        "CLI --verify=never reports skipped verification"
    archive="$(find "$TEST_BACKUP_DIR/$mnow/files" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$archive" "CLI --verify=never creates gpg archive"
    assert_eq "false" "$(manifest_verified "$TEST_BACKUP_DIR/$mnow/files/manifest.txt")" \
        "CLI --verify=never records unverified gpg manifest"
    assert_contains "$TEST_CONFIG" 'verify = "always"' \
        "CLI --verify=never leaves gpg config unchanged"

    # Invalid CLI values exit 2 before tar; invalid config is still rejected
    # even when a valid CLI option overrides the setting.
    init_case t_cli_create_overrides_errors
    out="$T/out"
    D="$T/data"
    mkdir -p "$D"
    printf 'keep\n' > "$D/keep.txt"
    printf '%s\n' "$D/keep.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/invalid-override-backup\"|" "$TEST_CONFIG"

    local -a bad_check=(
        '--check-device=maybe'
        '--check-device='
        '--check-device TRUE'
        '--check-device=1'
        '--verify=maybe'
        '--verify='
        '--verify=Auto'
        '--verify maybe'
        '--verify'
        '--zstd-level=abc'
        '--zstd-level=-1'
        '--zstd-level=1.5'
        '--zstd-level='
        '--zstd-level -1'
        '--zstd-level'
        '--threads=abc'
        '--threads=-1'
        '--threads='
        '--threads -2'
        '--threads'
    )
    for ((i = 0; i < ${#bad_check[@]}; i++)); do
        arg="${bad_check[i]}"
        RUN_INPUT=""
        # shellcheck disable=SC2086
        run_cli "$out" --dry-run files create $arg
        rc=$?
        assert_status 2 "$rc" "invalid CLI override '$arg' exits 2"
        if [[ "$arg" == --check-device* || "$arg" == --no-check-device ]]; then
            assert_contains "$out" "Invalid boolean value for --check-device" \
                "invalid CLI override '$arg' reports boolean error"
        elif [[ "$arg" == --verify* ]]; then
            if [[ "$arg" == "--verify" ]]; then
                assert_contains "$out" "Option --verify requires a value" \
                    "missing --verify value is reported"
            else
                assert_contains "$out" "Option --verify must be 'auto', 'always' or 'never'" \
                    "invalid --verify '$arg' is reported"
            fi
        elif [[ "$arg" == --zstd-level* ]]; then
            if [[ "$arg" == "--zstd-level" ]]; then
                assert_contains "$out" "Option --zstd-level requires a value" \
                    "missing --zstd-level value is reported"
            elif [[ "$arg" == *"-1" ]]; then
                assert_contains "$out" "Option --zstd-level must be a non-negative integer" \
                    "negative --zstd-level is reported"
            else
                assert_contains "$out" "Invalid integer value for --zstd-level" \
                    "invalid --zstd-level '$arg' is reported"
            fi
        else
            if [[ "$arg" == "--threads" ]]; then
                assert_contains "$out" "Option --threads requires a value" \
                    "missing --threads value is reported"
            elif [[ "$arg" == *"-2" || "$arg" == "--threads=-1" ]]; then
                assert_contains "$out" "Option --threads must be a non-negative integer" \
                    "negative --threads is reported"
            else
                assert_contains "$out" "Invalid integer value for --threads" \
                    "invalid --threads '$arg' is reported"
            fi
        fi
    done
    assert_true "invalid CLI overrides do not create BACKUP_DIR" \
        test ! -e "$T/invalid-override-backup"

    # --no-check-device is an unknown option rather than a boolean error.
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --no-check-device
    rc=$?
    assert_status 2 "$rc" "--no-check-device exits 2"
    assert_contains "$out" "Unknown option for files create: --no-check-device" \
        "--no-check-device is reported as unknown"

    write_files_config none auto
    sed -i 's/^verify = .*/verify = "bogus"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --verify=never
    rc=$?
    assert_status 2 "$rc" "invalid config verify is rejected despite CLI override"
    assert_contains "$out" "Setting 'modules.files.verify' must be 'auto', 'always' or 'never'" \
        "invalid config verify error is reported with CLI override"
    write_files_config none auto
    sed -i 's/^zstd_level = .*/zstd_level = "high"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --zstd-level=3
    rc=$?
    assert_status 2 "$rc" "invalid config zstd_level is rejected despite CLI override"
    assert_contains "$out" "Setting 'modules.files.zstd_level' must be a non-negative integer" \
        "invalid config zstd_level error is reported with CLI override"
    write_files_config none auto
    sed -i 's/^threads = .*/threads = -1/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --threads=2
    rc=$?
    assert_status 2 "$rc" "invalid config threads is rejected despite CLI override"
    assert_contains "$out" "Setting 'modules.files.threads' must be a non-negative integer" \
        "invalid config threads error is reported with CLI override"
    write_files_config none auto
    sed -i 's/^threads = .*/threads = 1\ncheck_device = "no"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create --check-device
    rc=$?
    assert_status 2 "$rc" "invalid config check_device is rejected despite CLI override"
    assert_contains "$out" "Setting 'modules.files.check_device' must be a boolean" \
        "invalid config check_device error is reported with CLI override"

    # The options are available only on direct files create.
    write_files_config none auto
    for arg in '--check-device' '--verify=always' '--zstd-level=3' '--threads=2'; do
        RUN_INPUT=""
        run_create "$out" "$arg"
        rc=$?
        assert_status 2 "$rc" "orchestrated create rejects $arg"
        assert_contains "$out" "Unknown argument for create: $arg" \
            "orchestrated create rejection is reported for $arg"
    done
}

test_files_include_glob_with_tar_privileges() {
    local out rc files_dir D root_dir archive list
    local use_real_sudo=0

    if [[ "$(id -u)" == "0" ]]; then
        use_real_sudo=0
    elif [[ -n "$REAL_SUDO" ]] && "$REAL_SUDO" -n true >/dev/null 2>&1; then
        use_real_sudo=1
    else
        skip "root-only include glob expansion needs root or passwordless sudo"
        return 0
    fi

    init_case t_files_root_glob
    out="$T/out"
    files_dir="$TEST_BACKUP_DIR/$(date +%Y.%m)/files"
    D="$T/data"
    root_dir="$D/root-only"
    ROOT_CLEANUP_PATHS+=("$root_dir")

    if ((use_real_sudo)); then
        "$REAL_SUDO" -n mkdir -p -- "$root_dir"
        "$REAL_SUDO" -n bash -c '
            printf "secret-one\n" > "$1/one.secret"
            printf "secret-two\n" > "$1/two.secret"
            printf "literal\n" > "$1/literal.txt"
            chown -R root:root -- "$1"
            chmod 700 -- "$1"
        ' '_' "$root_dir"
        rm -f -- "$T/bin/sudo"
        ln -s "$REAL_SUDO" "$T/bin/sudo"
    else
        mkdir -p -- "$root_dir"
        printf 'secret-one\n' > "$root_dir/one.secret"
        printf 'secret-two\n' > "$root_dir/two.secret"
        printf 'literal\n' > "$root_dir/literal.txt"
        chmod 700 -- "$root_dir"
    fi

    if ((use_real_sudo)) && [[ -n "$(compgen -G "$root_dir/*.secret" 2>/dev/null || true)" ]]; then
        skip "root-only include glob test cannot deny invoking user"
        "$REAL_SUDO" -n rm -rf -- "$root_dir" >/dev/null 2>&1 || true
        return 0
    fi

    cat > "$TEST_INCLUDE" <<EOF
$root_dir/*.secret
$root_dir/literal.txt
$root_dir/nomatch/*.missing
$root_dir/not-there.txt
EOF
    write_files_config none never

    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 0 "$rc" "root-only include glob backup succeeds"
    assert_not_contains "$out" "Include pattern matched nothing, skipping: $root_dir/*.secret" \
        "root-only include glob is expanded"
    assert_not_contains "$out" "Include path not found, skipping: $root_dir/literal.txt" \
        "root-only literal include is found"
    assert_contains "$out" "Include pattern matched nothing, skipping: $root_dir/nomatch/*.missing" \
        "root-only unmatched include glob warning is logged"
    assert_contains "$out" "Include path not found, skipping: $root_dir/not-there.txt" \
        "root-only missing include path warning is logged"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "root-only include archive exists"
    list="$T/root-glob.list"
    if [[ -n "$archive" ]] && zstd -dc -- "$archive" | tar -tf - > "$list" 2>/dev/null; then
        assert_contains "$list" "${root_dir#/}/one.secret" \
            "root-only include glob includes first match"
        assert_contains "$list" "${root_dir#/}/two.secret" \
            "root-only include glob includes second match"
        assert_contains "$list" "${root_dir#/}/literal.txt" \
            "root-only literal include is archived"
    else
        fail "root-only include archive is readable"
    fi

    if ((use_real_sudo)); then
        "$REAL_SUDO" -n rm -rf -- "$root_dir" >/dev/null 2>&1 || true
    fi
}

test_files_gpg_keys_and_verify_policies() {
    local out rc mnow pub_home archive gpg_log gpg_marker
    local fpr1 fpr2 home1 home2 bundle1 bundle2 new_image new_key
    init_case t_gpg_pubonly
    out="$T/out"
    mnow="$(date +%Y.%m)"
    pub_home="$T/pub-gnupg"
    gpg_marker="$T/gpg-decrypt-called"
    make_public_only_home "$GPG_UID" "$pub_home"
    if GNUPGHOME="$pub_home" gpg --batch --with-colons --list-secret-keys 2>/dev/null | grep -q '^sec:'; then
        fail "public-only keyring contains no secret key"
    else
        pass "public-only keyring contains no secret key"
    fi

    printf 'payload\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"

    # verify = auto without a private key: create succeeds, verification skipped.
    write_files_config gpg auto "gpg_home = \"$pub_home\""
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "gpg create without private key succeeds with verify = auto"
    assert_contains "$out" "No recipient GPG key has a usable secret key; skipping files archive verification (verify = auto)" \
        "verify = auto warns about skipped verification"
    assert_contains "$out" "files: OK" "verify = auto create summary reports success"
    archive="$(find "$TEST_BACKUP_DIR/$mnow/files" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$archive" "verify = auto creates encrypted archive with public key only"
    assert_eq "false" "$(manifest_verified "$TEST_BACKUP_DIR/$mnow/files/manifest.txt")" \
        "skipped verification is recorded in manifest"
    if gpg --quiet --decrypt "$archive" | zstd -dc | tar -tf - > "$T/pub-archive.list" 2>/dev/null; then
        pass "public-key-only archive decrypts with the matching private key"
    else
        fail "public-key-only archive decrypts with the matching private key"
    fi
    assert_contains "$T/pub-archive.list" "${T#/}/data/f.txt" \
        "public-key-only archive contains expected file"

    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 0 "$rc" "check files succeeds without private key with verify = auto"
    assert_contains "$out" "No recipient GPG key has a usable secret key" \
        "files check warns about missing private key in auto mode"

    # verify = always without a private key: create fails before writing data.
    write_files_config gpg always "gpg_home = \"$pub_home\""
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/always-backup\"|" "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "gpg create without private key fails with verify = always"
    assert_contains "$out" "No recipient GPG key has a usable secret key (verify = always requires one)" \
        "verify = always missing key error is reported"
    assert_eq "" "$(find "$T/always-backup" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "verify = always failure leaves no archive"
    assert_eq "" "$(find "$T/always-backup" -name 'manifest.txt' -print -quit 2>/dev/null)" \
        "verify = always failure leaves no manifest"
    assert_no_residue "$T/always-backup" "verify = always failure leaves no residue"

    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 1 "$rc" "check files fails without private key with verify = always"
    assert_contains "$out" "No recipient GPG key has a usable secret key (verify = always requires one)" \
        "check reports verify = always missing key error"

    # verify = never without a private key: create succeeds and does not decrypt.
    write_files_config gpg never "gpg_home = \"$pub_home\""
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/never-backup\"|" "$TEST_CONFIG"
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_marker"
for a in "\$@"; do
    if [[ "\$a" == "--decrypt" ]]; then
        echo "unexpected gpg decrypt in verify = never" >&2
        exit 2
    fi
done
exec "$REAL_GPG" "\$@"
EOF
    chmod +x "$T/bin/gpg"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --full
    rc=$?
    rm -f -- "$T/bin/gpg"
    assert_status 0 "$rc" "gpg create without private key succeeds with verify = never"
    assert_contains "$out" "Skipping files archive verification (verify = never)" \
        "verify = never logs skipped verification"
    assert_eq "false" "$(manifest_verified "$T/never-backup/$mnow/files/manifest.txt")" \
        "verify = never records unverified manifest"
    if [[ -f "$gpg_marker" ]] && grep -Fq -- "--decrypt" "$gpg_marker"; then
        fail "verify = never does not attempt decryption"
    else
        pass "verify = never does not attempt decryption"
    fi

    # Multiple recipients: both keys can decrypt archives and key bundles.
    init_case t_gpg_multi
    out="$T/out"
    mnow="$(date +%Y.%m)"
    printf 'multi-payload\n' > "$T/data/multi.txt"
    printf '%s\n' "$T/data/multi.txt" > "$TEST_INCLUDE"
    ensure_second_gpg_key
    fpr1="$(gpg_primary_fpr "$GPG_UID")"
    fpr2="$(gpg_primary_fpr "$GPG_UID_2")"
    if [[ -z "$fpr1" || -z "$fpr2" ]]; then
        fail "multi-recipient test resolves both GPG fingerprints"
        return 0
    fi
    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = ["files"]
on_error = "continue"

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "gpg"
verify = "auto"
gpg_recipients = ["$GPG_UID", "$GPG_UID_2"]
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "multi-recipient gpg create succeeds"
    assert_eq 2 "$(grep -c 'Using GPG key:' "$out" || true)" \
        "both GPG recipients are resolved"
    archive="$(find "$TEST_BACKUP_DIR/$mnow/files" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$archive" "multi-recipient archive exists"
    home1="$T/home-key1"
    home2="$T/home-key2"
    import_secret_key "$fpr1" "$home1"
    import_secret_key "$fpr2" "$home2"
    if decrypt_archive_in_home "$archive" "$home1" "$T/list-key1"; then
        pass "multi-recipient archive decrypts with first key only"
    else
        fail "multi-recipient archive decrypts with first key only"
    fi
    if decrypt_archive_in_home "$archive" "$home2" "$T/list-key2"; then
        pass "multi-recipient archive decrypts with second key only"
    else
        fail "multi-recipient archive decrypts with second key only"
    fi
    assert_contains "$T/list-key1" "${T#/}/data/multi.txt" "first key decrypts archived file"
    assert_contains "$T/list-key2" "${T#/}/data/multi.txt" "second key decrypts archived file"

    sleep 1
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$TEST_BACKUP_DIR/$mnow/files"
    rc=$?
    assert_status 0 "$rc" "multi-recipient repack succeeds"
    assert_eq 2 "$(grep -c 'Using GPG key:' "$out" || true)" \
        "repack resolves both GPG recipients"
    new_image="$(find "$TEST_BACKUP_DIR/$mnow/files" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    new_key="$(find "$TEST_BACKUP_DIR/$mnow/files" -maxdepth 1 -name 'backup_files_*.luks-key.gpg' -print -quit)"
    assert_file_exists "$new_image" "multi-recipient repacked image exists"
    assert_file_exists "$new_key" "multi-recipient key bundle exists"
    bundle1="$T/bundle-key1"
    bundle2="$T/bundle-key2"
    if decrypt_bundle_in_home "$new_key" "$home1" "$bundle1"; then
        pass "repacked key bundle decrypts with first key only"
    else
        fail "repacked key bundle decrypts with first key only"
    fi
    if decrypt_bundle_in_home "$new_key" "$home2" "$bundle2"; then
        pass "repacked key bundle decrypts with second key only"
    else
        fail "repacked key bundle decrypts with second key only"
    fi
    assert_true "both recipients receive the same key bundle" cmp -s "$bundle1" "$bundle2"
    assert_eq "$(basename -- "$new_image")" "$(bundle_field "$bundle1" image)" \
        "multi-recipient key bundle names the image"
    assert_no_residue "$TEST_BACKUP_DIR" "multi-recipient repack leaves no residue"

    # Missing and empty recipient configuration are rejected.
    init_case t_gpg_missing_recipient
    out="$T/out"
    printf 'x\n' > "$T/data/x.txt"
    printf '%s\n' "$T/data/x.txt" > "$TEST_INCLUDE"
    sed -i "s|\"$GPG_UID\",|\"$GPG_UID\", \"No Such Key <missing@localhost>\",|" "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "missing GPG recipient fails"
    assert_contains "$out" "No Such Key <missing@localhost>" "missing recipient is named in error"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "missing recipient leaves no archive"
    assert_no_residue "$TEST_BACKUP_DIR" "missing recipient leaves no residue"

    sed -i '/^gpg_recipients = \[/,/^\]/c\gpg_recipients = []' "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "empty gpg_recipients fails"
    assert_contains "$out" "No GPG recipient keys configured" "empty recipients error is reported"

    # Public-only keyring with multiple recipients: archive creation succeeds
    # without any private key, and decryption works with either recipient's key.
    init_case t_gpg_public_recipient
    out="$T/out"
    printf 'mixed\n' > "$T/data/mix.txt"
    printf '%s\n' "$T/data/mix.txt" > "$TEST_INCLUDE"
    fpr2="$(gpg_primary_fpr "$GPG_UID_2")"
    make_public_only_home "$GPG_UID" "$T/mix-gnupg"
    gpg --batch --export "$GPG_UID_2" |
        GNUPGHOME="$T/mix-gnupg" gpg --batch --import >/dev/null 2>&1
    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = ["files"]

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "gpg"
verify = "auto"
gpg_recipients = ["$GPG_UID", "$GPG_UID_2"]
gpg_home = "$T/mix-gnupg"
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "backup with public-only recipients and no private key succeeds"
    assert_contains "$out" "No recipient GPG key has a usable secret key; skipping files archive verification (verify = auto)" \
        "public-only multi-recipient create warns about skipped verification"
    assert_eq "false" "$(manifest_verified "$TEST_BACKUP_DIR/$(date +%Y.%m)/files/manifest.txt")" \
        "public-only multi-recipient manifest marked unverified"
    archive="$(find "$TEST_BACKUP_DIR/$(date +%Y.%m)/files" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    import_secret_key "$fpr2" "$T/home-mix-key2"
    if decrypt_archive_in_home "$archive" "$T/home-mix-key2" "$T/list-mix"; then
        pass "archive encrypted to public recipients decrypts with their private key"
    else
        fail "archive encrypted to public recipients decrypts with their private key"
    fi
    assert_contains "$T/list-mix" "${T#/}/data/mix.txt" \
        "archive encrypted to public recipients contains expected file"
}

test_files_dependency_and_gpg_checks() {
    local out rc mnow files_dir D dep_path tool pkg pair zero_sha gpg_log
    init_case t_dep_checks
    out="$T/out"
    write_files_config none never
    dep_path="$T/dep-path"
    make_dependency_path "$dep_path"

    PATH="$dep_path" RUN_INPUT="" run_cli "$out" check files
    rc=$?
    assert_status 0 "$rc" "check files does not require df or findmnt"
    assert_contains "$out" "Files module check passed" \
        "check files passes with dependency path without df/findmnt"

    for tool in cat sh ls rmdir; do
        dep_path="$T/dep-missing-$tool"
        make_dependency_path "$dep_path" "$tool"
        PATH="$dep_path" RUN_INPUT="" run_cli "$out" check files
        rc=$?
        assert_status 1 "$rc" "check files fails when $tool is missing"
        assert_contains "$out" \
            "Command '$tool' is not installed. Please install package: sudo pacman -S coreutils" \
            "check files reports missing $tool with package"
    done
    for pair in "find:findutils" "awk:gawk"; do
        tool="${pair%%:*}"
        pkg="${pair#*:}"
        dep_path="$T/dep-missing-$tool"
        make_dependency_path "$dep_path" "$tool"
        PATH="$dep_path" RUN_INPUT="" run_cli "$out" check files
        rc=$?
        assert_status 1 "$rc" "check files fails when $tool is missing"
        assert_contains "$out" \
            "Command '$tool' is not installed. Please install package: sudo pacman -S $pkg" \
            "check files reports missing $tool package $pkg"
    done

    # Recipient trimming and duplicate skipping are shared by create and check.
    init_case t_gpg_recipient_normalization
    out="$T/out"
    printf 'normalized\n' > "$T/data/norm.txt"
    printf '%s\n' "$T/data/norm.txt" > "$TEST_INCLUDE"
    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = ["files"]

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "gpg"
verify = "never"
gpg_recipients = ["  $GPG_UID  ", "$GPG_UID"]
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "create dry-run trims and deduplicates GPG recipients"
    assert_eq 1 "$(grep -c 'Using GPG key:' "$out" || true)" \
        "trimmed duplicate recipients resolve once in create"
    assert_contains "$out" "Duplicate GPG recipient skipped: $GPG_UID" \
        "create warns about duplicate resolved recipient"

    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 0 "$rc" "check files trims and deduplicates GPG recipients"
    assert_eq 1 "$(grep -c 'Using GPG key:' "$out" || true)" \
        "trimmed duplicate recipients resolve once in check"
    assert_contains "$out" "Duplicate GPG recipient skipped: $GPG_UID" \
        "check warns about duplicate resolved recipient"

    sed -i '/^gpg_recipients = \[/,/^\]/c\gpg_recipients = ["   ", ""]' "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 2 "$rc" "create rejects whitespace-only GPG recipients"
    assert_contains "$out" \
        "No GPG recipient keys configured (set modules.files.gpg_recipients in backup.toml)" \
        "create whitespace-only recipient error is reported"

    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 1 "$rc" "check files rejects whitespace-only GPG recipients"
    assert_contains "$out" \
        "No GPG recipient keys configured (modules.files.gpg_recipients)" \
        "check whitespace-only recipient error is reported"

    # Dependency lists report accurate packages and omit unused commands.
    init_case t_dep_create
    out="$T/out"
    printf 'dependency check\n' > "$T/data/dep.txt"
    printf '%s\n' "$T/data/dep.txt" > "$TEST_INCLUDE"
    write_files_config none never
    for tool in id cat chown; do
        dep_path="$T/dep-missing-create-$tool"
        make_dependency_path "$dep_path" "$tool"
        PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files create
        rc=$?
        assert_status 2 "$rc" "create dry-run fails when $tool is missing"
        assert_contains "$out" \
            "Command '$tool' is not installed. Please install package: sudo pacman -S coreutils" \
            "create reports missing $tool package"
    done

    init_case t_dep_repack
    out="$T/out"
    write_files_config none never
    files_dir="$TEST_BACKUP_DIR/repack-deps/files"
    mkdir -p -- "$files_dir"
    for pair in "id:coreutils" "cat:coreutils" "find:findutils" "awk:gawk"; do
        tool="${pair%%:*}"
        pkg="${pair#*:}"
        dep_path="$T/dep-missing-repack-$tool"
        make_dependency_path "$dep_path" "$tool"
        PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files repack "$files_dir"
        rc=$?
        assert_status 2 "$rc" "repack dry-run fails when $tool is missing"
        assert_contains "$out" \
            "Command '$tool' is not installed. Please install package: sudo pacman -S $pkg" \
            "repack reports missing $tool package $pkg"
    done
    zero_sha="$(printf '%064d' 0)"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\tfalse'
        printf 'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t12\t%s\n' "$zero_sha"
    } > "$files_dir/manifest.txt"
    dep_path="$T/dep-repack-ok"
    make_dependency_path "$dep_path"
    PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files repack "$files_dir"
    rc=$?
    assert_status 0 "$rc" "repack dry-run does not require df or findmnt"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "repack dry-run passes with dependency path without df/findmnt"

    init_case t_dep_image
    out="$T/out"
    write_files_config none never
    printf 'dummy\n' > "$T/plain.squashfs.img"
    for tool in ls rmdir; do
        dep_path="$T/dep-missing-image-$tool"
        make_dependency_path "$dep_path" "$tool"
        PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files mount \
            "$T/plain.squashfs.img" "$T/mountpoint"
        rc=$?
        assert_status 2 "$rc" "image mount dry-run fails when $tool is missing"
        assert_contains "$out" \
            "Command '$tool' is not installed. Please install package: sudo pacman -S coreutils" \
            "image reports missing $tool package"
    done
    dep_path="$T/dep-missing-image-sh"
    make_dependency_path "$dep_path" sh
    PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files extract \
        "$T/plain.squashfs.img" "$T/extract-dest"
    rc=$?
    assert_status 2 "$rc" "image extract dry-run fails when sh is missing"
    assert_contains "$out" \
        "Command 'sh' is not installed. Please install package: sudo pacman -S coreutils" \
        "image extract reports missing sh package"

    init_case t_dep_verify
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'verify-dep\n' > "$D/verify.txt"
    printf '%s\n' "$D/verify.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify dependency setup creates plain archive"
    dep_path="$T/dep-missing-verify-basename"
    make_dependency_path "$dep_path" basename
    PATH="$dep_path" RUN_INPUT="" run_cli "$out" --dry-run files verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify dry-run does not require basename"
    assert_contains "$out" "Dry run: no files will be changed" \
        "verify dry-run passes without basename"

    # Repack resolves private-key availability once and reuses it.
    init_case t_repack_secret_once
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    printf 'secret-once\n' > "$T/data/secret.txt"
    printf '%s\n' "$T/data/secret.txt" > "$TEST_INCLUDE"
    write_files_config gpg auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack secret-once setup creates gpg archive"
    gpg_log="$T/gpg-calls.log"
    : > "$gpg_log"
    rm -f -- "$T/bin/gpg"
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_log"
exec "$REAL_GPG" "\$@"
EOF
    chmod +x "$T/bin/gpg"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    rm -f -- "$T/bin/gpg"
    assert_status 0 "$rc" "repack succeeds while logging gpg calls"
    assert_eq 1 "$(grep -c -- '--list-secret-keys' "$gpg_log" || true)" \
        "repack checks recipient secret key availability once"
}

test_files_chain_state_and_errors() {
    local out rc mnow files_dir D
    init_case t_chain_state
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'chain\n' > "$D/chain.txt"
    printf '%s\n' "$D/chain.txt" > "$TEST_INCLUDE"

    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "chain mismatch setup none backup succeeds"

    # Changing encryption without --full is rejected.
    write_files_config gpg auto
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "encryption mode change without --full is rejected"
    assert_contains "$out" "Encryption mode mismatch for existing chain" \
        "encryption mismatch error is reported"
    assert_contains "$out" "manifest uses 'none', configuration uses 'gpg'" \
        "encryption mismatch names both modes"
    assert_eq "none" "$(manifest_encryption "$files_dir/manifest.txt")" \
        "mismatch failure keeps existing manifest"

    # A forced full chain can use a new encryption mode; old archives remain.
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_files_create "$out" --full
    rc=$?
    assert_status 0 "$rc" "forced full chain allows changing encryption mode"
    assert_eq "gpg" "$(manifest_encryption "$files_dir/manifest.txt")" \
        "new full chain records new encryption mode"
    shopt -s nullglob
    local plain=("$files_dir"/backup_files_*_full.tar.zst)
    local encrypted=("$files_dir"/backup_files_*_full.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#plain[@]}" "old plain archive kept after mode change --full"
    assert_eq 1 "${#encrypted[@]}" "new encrypted full archive created"

    # Switching back without --full is also rejected.
    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "switching encryption back without --full is rejected"
    assert_contains "$out" "manifest uses 'gpg', configuration uses 'none'" \
        "reverse encryption mismatch names both modes"

    # Repack also rejects an encryption mode mismatch.
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 2 "$rc" "repack rejects encryption mode mismatch"
    assert_contains "$out" "Encryption mode mismatch for existing chain" \
        "repack mismatch error is reported"
    assert_file_exists "${encrypted[0]}" "repack mismatch keeps source archive"

    # Manifest without encryption metadata is rejected.
    init_case t_chain_missing_meta
    out="$T/out"
    mkdir -p "$TEST_BACKUP_DIR/$mnow/files"
    printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256' > "$TEST_BACKUP_DIR/$mnow/files/manifest.txt"
    printf 'f\n' > "$T/data/m.txt"
    printf '%s\n' "$T/data/m.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "create rejects manifest without encryption metadata"
    assert_contains "$out" "Manifest is missing encryption metadata" \
        "missing encryption metadata error is reported"

    # Missing include list is a module preflight error and leaves no archive.
    init_case t_missing_include
    out="$T/out"
    sed -i "s|^include_list = .*|include_list = \"$T/does-not-exist.txt\"|" "$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "missing include list exits 2"
    assert_contains "$out" "Include list not found or unreadable: $T/does-not-exist.txt" \
        "missing include list error is reported"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "missing include leaves no archive"
    assert_no_residue "$TEST_BACKUP_DIR" "missing include leaves no residue"
}

test_files_create_failure_atomic() {
    local out rc mnow files_dir D old_full old_inc manifest snar
    local old_full_sha manifest_sha snar_sha gpg_err
    init_case t_create_fail
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'v1\n' > "$D/atomic.txt"
    printf '%s\n' "$D/atomic.txt" > "$TEST_INCLUDE"

    # tar/sudo failure removes the partial archive and leaves no manifest/snar.
    export FAKE_SUDO_FAIL_TAR=1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    unset FAKE_SUDO_FAIL_TAR
    assert_status 1 "$rc" "failed files pipeline exits 1"
    assert_contains "$out" "files: FAILED" "summary reports failed files backup"
    assert_contains "$out" "tar/sudo failed with status 2" "tar failure status is reported"
    assert_file_missing "$files_dir/manifest.txt" "manifest not updated on failed backup"
    assert_file_missing "$files_dir/backup_files_${mnow}.snar" ".snar not updated on failed backup"
    assert_eq "" "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.tar.zst.gpg' -print 2>/dev/null)" \
        "no archive left behind on failed backup"
    assert_no_residue "$TEST_BACKUP_DIR" "failed backup cleans partial and temporary files"

    # Successful full backup for subsequent incremental tests.
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "failure test setup full backup succeeds"
    old_full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    manifest="$files_dir/manifest.txt"
    snar="$files_dir/backup_files_${mnow}.snar"
    old_full_sha="$(sha256sum -- "$old_full" | awk '{print $1}')"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"
    snar_sha="$(sha256sum -- "$snar" | awk '{print $1}')"

    # tar exit code 1 (warning) must be treated as success.
    cat > "$T/bin/tar" <<EOF
#!/usr/bin/env bash
"$REAL_TAR" "\$@"
rc=\$?
if [[ "\${FAKE_TAR_FORCE_EXIT1:-0}" == "1" && " \$* " == *" --create "* ]]; then
    exit 1
fi
exit \$rc
EOF
    chmod +x "$T/bin/tar"
    export FAKE_TAR_FORCE_EXIT1=1
    printf 'v2\n' > "$D/atomic.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    unset FAKE_TAR_FORCE_EXIT1
    rm -f -- "$T/bin/tar"
    assert_status 0 "$rc" "tar warning exit code 1 does not abort backup"
    assert_contains "$out" "tar reported warnings" "tar warning is logged"
    assert_eq 2 "$(manifest_row_count "$manifest")" "manifest updated after tar warning"
    assert_file_exists "$snar" ".snar updated after tar warning"
    old_inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst.gpg' -print -quit)"
    assert_file_exists "$old_inc" "incremental archive created after tar warning"
    old_full_sha="$(sha256sum -- "$old_full" | awk '{print $1}')"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"
    snar_sha="$(sha256sum -- "$snar" | awk '{print $1}')"

    # Verification failure removes the partial archive and keeps chain state.
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" --decrypt "* ]]; then
    echo "gpg: public key decryption failed: Timeout" >&2
    echo "gpg: decryption failed: Timeout" >&2
    exit 2
fi
exec "$REAL_GPG" "\$@"
EOF
    chmod +x "$T/bin/gpg"
    printf 'v3\n' > "$D/atomic.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    rm -f -- "$T/bin/gpg"
    assert_status 1 "$rc" "verification failure fails the files backup"
    assert_contains "$out" "public key decryption failed: Timeout" \
        "verification failure reports GnuPG error"
    assert_contains "$out" "Archive verification failed (gpg=2" \
        "verification failure reports pipeline status"
    assert_contains "$out" "partial archive removed; snapshot and manifest unchanged" \
        "verification failure explains cleanup"
    assert_eq 1 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print | wc -l)" \
        "old full archive remains after verification failure"
    assert_eq 1 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst.gpg' -print | wc -l)" \
        "failed new incremental archive is removed"
    assert_eq "$old_full_sha" "$(sha256sum -- "$old_full" | awk '{print $1}')" \
        "old full archive content is unchanged after verification failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest is unchanged after verification failure"
    assert_eq "$snar_sha" "$(sha256sum -- "$snar" | awk '{print $1}')" \
        "snapshot file is unchanged after verification failure"
    assert_no_residue "$TEST_BACKUP_DIR" "verification failure cleans partial and temporary files"

    # gpg encryption failure removes the partial archive and leaves no manifest.
    init_case t_create_gpg_fail
    out="$T/out"
    mkdir -p "$T/data"
    printf 'g\n' > "$T/data/g.txt"
    printf '%s\n' "$T/data/g.txt" > "$TEST_INCLUDE"
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
    if [[ "\$a" == "--encrypt" ]]; then
        echo "simulated gpg encrypt failure" >&2
        exit 2
    fi
done
exec "$REAL_GPG" "\$@"
EOF
    chmod +x "$T/bin/gpg"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    rm -f -- "$T/bin/gpg"
    assert_status 1 "$rc" "gpg encryption failure exits 1"
    assert_contains "$out" "gpg encryption failed with status 2" \
        "gpg encryption failure is reported"
    assert_contains "$out" "simulated gpg encrypt failure" "gpg encryption stderr is shown"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "gpg encryption failure leaves no archive"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name 'manifest.txt' -print -quit 2>/dev/null)" \
        "gpg encryption failure leaves no manifest"
    assert_no_residue "$TEST_BACKUP_DIR" "gpg encryption failure leaves no residue"
}
test_files_create_atomic_rollback() {
    local out rc mnow files_dir D manifest snar old_full old_full_sha
    local manifest_sha snar_sha new_files new_manifest new_snar
    init_case t_create_rollback
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    write_files_config none auto

    printf 'rollback-v1\n' > "$D/rollback.txt"
    printf '%s\n' "$D/rollback.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "rollback test setup full backup succeeds"
    old_full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    manifest="$files_dir/manifest.txt"
    snar="$files_dir/backup_files_${mnow}.snar"
    assert_file_exists "$old_full" "rollback test setup full archive exists"
    assert_file_exists "$manifest" "rollback test setup manifest exists"
    assert_file_exists "$snar" "rollback test setup snapshot exists"

    printf 'rollback-v2\n' > "$D/rollback.txt"
    printf 'rollback-added\n' > "$D/rollback-added.txt"
    printf '%s\n%s\n' "$D/rollback.txt" "$D/rollback-added.txt" > "$TEST_INCLUDE"
    sleep 1
    old_full_sha="$(sha256sum -- "$old_full" | awk '{print $1}')"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"
    snar_sha="$(sha256sum -- "$snar" | awk '{print $1}')"

    # Fail manifest publication after the new archive and snapshot are published.
    cat > "$T/bin/sha256sum" <<EOF
#!/usr/bin/env bash
if [[ "\${FAKE_SHA256_FAIL:-0}" == "1" ]]; then
    last=""
    for arg in "\$@"; do
        last="\$arg"
    done
    if [[ "\$last" == "$files_dir"/backup_files_* ]]; then
        echo "simulated sha256sum failure during manifest update" >&2
        exit 1
    fi
fi
exec "$REAL_SHA256SUM" "\$@"
EOF
    chmod +x "$T/bin/sha256sum"
    export FAKE_SHA256_FAIL=1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    unset FAKE_SHA256_FAIL
    rm -f -- "$T/bin/sha256sum"
    assert_status 1 "$rc" "manifest update failure exits 1"
    assert_contains "$out" "Failed to update manifest in $files_dir" \
        "manifest update failure is reported"
    assert_contains "$out" "Rolling back published archive and chain metadata" \
        "manifest update failure rolls back published archive"
    assert_contains "$out" "simulated sha256sum failure during manifest update" \
        "manifest update failure includes injected error"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print | wc -l)" \
        "manifest update failure removes new incremental archive"
    assert_eq 1 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print | wc -l)" \
        "manifest update failure keeps previous full archive"
    assert_eq "$old_full_sha" "$(sha256sum -- "$old_full" | awk '{print $1}')" \
        "manifest update failure keeps previous full archive unchanged"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest update failure restores previous manifest"
    assert_eq "$snar_sha" "$(sha256sum -- "$snar" | awk '{print $1}')" \
        "manifest update failure restores previous snapshot"
    assert_eq "600" "$(stat -c '%a' -- "$manifest")" \
        "manifest rollback preserves manifest permissions"
    assert_eq "600" "$(stat -c '%a' -- "$snar")" \
        "snapshot rollback preserves snapshot permissions"
    assert_eq 1 "$(manifest_row_count "$manifest")" \
        "manifest update failure leaves previous manifest row"
    assert_no_residue "$TEST_BACKUP_DIR" "manifest update rollback leaves no residue"

    # Fail snapshot publication after the new archive is published.
    cat > "$T/bin/mv" <<EOF
#!/usr/bin/env bash
if [[ "\${FAKE_MV_FAIL_SNAR:-0}" == "1" && ! -e "$T/mv-snar-failed" ]]; then
    last=""
    for arg in "\$@"; do
        last="\$arg"
    done
    if [[ "\$last" == "$files_dir"/backup_files_*.snar ]]; then
        : > "$T/mv-snar-failed"
        echo "simulated snapshot move failure" >&2
        exit 1
    fi
fi
exec "$REAL_MV" "\$@"
EOF
    chmod +x "$T/bin/mv"
    export FAKE_MV_FAIL_SNAR=1
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    unset FAKE_MV_FAIL_SNAR
    rm -f -- "$T/mv-snar-failed" "$T/bin/mv"
    assert_status 1 "$rc" "snapshot update failure exits 1"
    assert_contains "$out" "Failed to update snapshot file: $snar" \
        "snapshot update failure is reported"
    assert_contains "$out" "simulated snapshot move failure" \
        "snapshot update failure includes injected error"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print | wc -l)" \
        "snapshot update failure removes new incremental archive"
    assert_eq 1 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print | wc -l)" \
        "snapshot update failure keeps previous full archive"
    assert_eq "$old_full_sha" "$(sha256sum -- "$old_full" | awk '{print $1}')" \
        "snapshot update failure keeps previous full archive unchanged"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "snapshot update failure keeps previous manifest"
    assert_eq "$snar_sha" "$(sha256sum -- "$snar" | awk '{print $1}')" \
        "snapshot update failure restores previous snapshot"
    assert_eq 1 "$(manifest_row_count "$manifest")" \
        "snapshot update failure leaves previous manifest row"
    assert_no_residue "$TEST_BACKUP_DIR" "snapshot update rollback leaves no residue"

    # A new month/full backup with no previous manifest or snapshot also rolls
    # back to an empty backup directory.
    init_case t_create_rollback_new
    out="$T/out"
    mnow="$(date +%Y.%m)"
    new_files="$TEST_BACKUP_DIR/$mnow/files"
    new_manifest="$new_files/manifest.txt"
    new_snar="$new_files/backup_files_${mnow}.snar"
    write_files_config none auto
    printf 'rollback-new\n' > "$T/data/new-month.txt"
    printf '%s\n' "$T/data/new-month.txt" > "$TEST_INCLUDE"

    cat > "$T/bin/sha256sum" <<EOF
#!/usr/bin/env bash
if [[ "\${FAKE_SHA256_FAIL:-0}" == "1" ]]; then
    last=""
    for arg in "\$@"; do
        last="\$arg"
    done
    if [[ "\$last" == "$new_files"/backup_files_* ]]; then
        echo "simulated sha256sum failure for new full backup" >&2
        exit 1
    fi
fi
exec "$REAL_SHA256SUM" "\$@"
EOF
    chmod +x "$T/bin/sha256sum"
    export FAKE_SHA256_FAIL=1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --full
    rc=$?
    unset FAKE_SHA256_FAIL
    rm -f -- "$T/bin/sha256sum"
    assert_status 1 "$rc" "new full backup manifest failure exits 1"
    assert_contains "$out" "Failed to update manifest in $new_files" \
        "new full backup manifest failure is reported"
    assert_contains "$out" "Rolling back published archive and chain metadata" \
        "new full backup manifest failure rolls back publication"
    assert_file_missing "$new_manifest" "new full rollback leaves no manifest"
    assert_file_missing "$new_snar" "new full rollback leaves no snapshot"
    assert_eq "" "$(find "$new_files" -maxdepth 1 -name 'backup_files_*' -print -quit 2>/dev/null || true)" \
        "new full rollback leaves no archive"
    assert_no_residue "$TEST_BACKUP_DIR" "new full rollback leaves no residue"
}
test_files_repack_gpg() {
    local out rc mnow files_dir D full inc new_image new_key new_header restore
    local manifest bundle key_hex luks_uuid tamper_dir tamper_inc badcrypt_dir badcrypt_full
    local badcrypt_sha badcrypt_manifest mksquashfs_log dd_args_log extract_staging
    local mksq_line rm_extract_line luks_format_line rm_sqfs_line header_line
    local sidecar_base keyslot_count
    init_case t_repack_gpg
    mksquashfs_log="$T/mksquashfs.args"
    dd_args_log="$T/dd.args"
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"

    mkdir -p "$D/tree" "$D/wild"
    printf 'keep-v1\n' > "$D/keep.txt"
    printf 'stay\n' > "$D/tree/stay.txt"
    printf 'remove-me\n' > "$D/tree/remove-me.txt"
    printf 'excluded\n' > "$D/tree/excluded.me"
    printf 'w1\n' > "$D/wild/w1.dat"
    cat > "$TEST_INCLUDE" <<EOF
$D/keep.txt
$D/tree
$D/wild/*.dat
EOF
    printf '%s\n' '*/excluded.me' > "$TEST_EXCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack gpg setup full backup succeeds"

    printf 'keep-v2\n' > "$D/keep.txt"
    rm -f -- "$D/tree/remove-me.txt"
    printf 'new-file\n' > "$D/tree/new.txt"
    printf 'w3\n' > "$D/wild/w3.dat"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack gpg setup incremental backup succeeds"

    shopt -s nullglob
    local fulls=("$files_dir"/backup_files_*_full.tar.zst.gpg)
    local incs=("$files_dir"/backup_files_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "repack gpg setup has one full archive"
    assert_eq 1 "${#incs[@]}" "repack gpg setup has one incremental archive"
    full="${fulls[0]:-}"
    inc="${incs[0]:-}"

    # Manifest verification failure must not modify anything.
    mkdir -p "$TEST_BACKUP_DIR/tamper"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/tamper/files"
    tamper_dir="$TEST_BACKUP_DIR/tamper/files"
    tamper_inc="$(find "$tamper_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst.gpg' -print -quit)"
    printf 'X' | dd of="$tamper_inc" bs=1 seek=10 conv=notrunc status=none
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "repack rejects archive with tampered contents"
    assert_contains "$out" "SHA-256 mismatch" "repack tamper error mentions SHA-256 mismatch"
    assert_true "sudo authentication is established before manifest verification" \
        grep -Fq -- "--validate" "$TEST_SUDO_LOG"
    assert_eq 2 "$(find "$tamper_dir" -maxdepth 1 -name 'backup_files_*.tar.zst.gpg' -print | wc -l)" \
        "tampered chain files remain intact"
    assert_no_residue "$TEST_BACKUP_DIR" "failed tampered repack leaves no staging directory"

    # Failure during extraction (after manifest verification) must clean up the
    # staging directory and leave the old chain intact.
    mkdir -p "$TEST_BACKUP_DIR/badcrypt"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badcrypt/files"
    badcrypt_dir="$TEST_BACKUP_DIR/badcrypt/files"
    badcrypt_full="$(find "$badcrypt_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    printf 'X' | dd of="$badcrypt_full" bs=1 seek=10 conv=notrunc status=none
    badcrypt_sha="$(sha256sum -- "$badcrypt_full" | awk '{print $1}')"
    badcrypt_manifest="$badcrypt_dir/manifest.txt"
    awk -F '\t' -v OFS='\t' -v sha="$badcrypt_sha" '$1=="full"{$5=sha} {print}' \
        "$badcrypt_manifest" > "$badcrypt_manifest.tmp"
    mv -f -- "$badcrypt_manifest.tmp" "$badcrypt_manifest"
    : > "$TEST_SUDO_LOG"
    rm -f -- "$TEST_SUDO_AUTH"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$badcrypt_dir"
    rc=$?
    assert_status 1 "$rc" "repack fails when archive cannot be decrypted"
    assert_contains "$out" "Failed to extract" "repack extraction failure is reported"
    assert_eq 2 "$(find "$badcrypt_dir" -maxdepth 1 -name 'backup_files_*.tar.zst.gpg' -print | wc -l)" \
        "failed extraction leaves old chain archives intact"
    assert_no_residue "$TEST_BACKUP_DIR" "failed extraction removes staging directory"
    assert_no_mapper "$FAKE_MAPPER_DIR" "failed extraction leaves no mapper"

    # Wrong password must fail before module execution and leave the chain intact.
    : > "$TEST_SUDO_LOG"
    rm -f -- "$TEST_SUDO_AUTH"
    export FAKE_SUDO_PASSWORD="correct-password"
    RUN_INPUT="wrong-password"
    run_repack "$out" "$files_dir"
    rc=$?
    export FAKE_SUDO_PASSWORD="$PASSWORD"
    assert_status 2 "$rc" "repack rejects wrong sudo password"
    assert_contains "$out" "Wrong sudo password" "repack wrong password message"
    assert_not_contains "$out" "Verifying " "repack requests sudo before manifest verification"
    assert_file_exists "$full" "old full archive kept after wrong repack password"
    assert_file_exists "$inc" "old incremental archive kept after wrong repack password"
    assert_no_residue "$TEST_BACKUP_DIR" "wrong repack password leaves no staging directory"

    cat > "$T/bin/mksquashfs" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$mksquashfs_log"
exec "$REAL_MKSQUASHFS" "\$@"
EOF
    chmod +x "$T/bin/mksquashfs"
    cat > "$T/bin/dd" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dd_args_log"
exec "$REAL_DD" "\$@"
EOF
    chmod +x "$T/bin/dd"

    # Repack must not create documentation in backup directories, but must
    # preserve legacy help.md files left by older versions.
    printf 'legacy help\n' > "$files_dir/help.md"

    # Successful repack without an explicit path uses the current month's
    # files directory even when invoked outside BACKUP_DIR.
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    (
        cd "$T" || exit 1
        printf '%s\n' "$PASSWORD" | "$CLI" files repack
    ) >"$out" 2>&1
    rc=$?
    rm -f -- "$T/bin/mksquashfs" "$T/bin/dd"
    assert_status 0 "$rc" "repack succeeds outside BACKUP_DIR without directory argument"
    assert_contains "$mksquashfs_log" ".squashfs " "SquashFS staging name has one extension"
    assert_not_contains "$mksquashfs_log" ".squashfs.squashfs" \
        "SquashFS staging name has no doubled extension"
    assert_contains "$out" "Loaded manifest: 2 archive(s) (full: 1, inc: 1)" \
        "repack reports manifest chain composition"
    assert_contains "$out" "Extraction staging directory:" "repack logs extraction staging directory"
    assert_contains "$out" "live filesystem is not modified" "repack clarifies live files are untouched"
    extract_staging="$(sed -n 's/.*Extraction staging directory: \([^ ]*\).*/\1/p' "$out" | head -1)"
    assert_contains "$out" "Extracting full: ${full##*/} -> ${extract_staging}" \
        "repack shows extraction destination for full archive"
    assert_contains "$out" "Extracting inc: ${inc##*/} -> ${extract_staging}" \
        "repack shows extraction destination for incremental archive"
    assert_true "non-interactive repack reads archives with dd status=none" \
        grep -Eq 'backup_files_[^ ]*_full\.tar\.zst\.gpg .*status=none' "$dd_args_log"
    assert_not_contains "$dd_args_log" "status=progress" \
        "non-interactive repack does not request extraction dd progress"
    assert_not_contains "$out" "Extracting full: [" \
        "non-interactive repack shows no full archive extraction progress bar"
    assert_not_contains "$out" "Extracting inc: [" \
        "non-interactive repack shows no incremental archive extraction progress bar"
    assert_contains "$out" "Building SquashFS filesystem for: backup_files_" \
        "repack logs SquashFS build stage"
    assert_not_contains "$out" "Building SquashFS image:" \
        "repack no longer claims to build the final image while building SquashFS"
    assert_contains "$mksquashfs_log" "-no-progress" \
        "non-interactive repack disables mksquashfs progress"
    assert_not_contains "$mksquashfs_log" "-percentage" \
        "non-interactive repack does not request mksquashfs percentages"
    assert_contains "$out" "Creating LUKS2 container for: ${files_dir}/backup_files_" \
        "repack logs LUKS2 container creation stage"
    assert_contains "$out" "Writing SquashFS into LUKS2 container..." \
        "repack logs LUKS2 write stage"
    assert_contains "$TEST_SUDO_LOG" "dd if=" "repack copies SquashFS with dd"
    assert_contains "$TEST_SUDO_LOG" "status=none" \
        "non-interactive repack disables dd progress"
    assert_not_contains "$TEST_SUDO_LOG" "status=progress" \
        "non-interactive repack does not request dd progress"
    assert_not_contains "$out" "Building SquashFS filesystem: [" \
        "non-interactive repack shows no SquashFS progress bar"
    assert_not_contains "$out" "Writing SquashFS into LUKS2 container: [" \
        "non-interactive repack shows no LUKS2 write progress bar"
    assert_contains "$out" "Removing extracted files to free space:" \
        "repack removes the extracted tree after SquashFS creation"
    assert_contains "$out" "Removing SquashFS staging file to free space:" \
        "repack removes the SquashFS staging file after LUKS creation"
    assert_contains "$out" "Verified LUKS2 image and SquashFS filesystem" \
        "repack verifies LUKS2 image and filesystem"
    assert_contains "$out" "Done:" "repack logs completion"
    local mksq_line rm_extract_line luks_format_line rm_sqfs_line header_line
    mksq_line="$(grep -n 'mksquashfs ' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    rm_extract_line="$(grep -n 'rm -rf -- .*repack-.*/extract' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    luks_format_line="$(grep -n 'cryptsetup luksFormat' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    rm_sqfs_line="$(grep -n 'rm -f -- .*\.squashfs' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    header_line="$(grep -n 'cryptsetup luksHeaderBackup' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    if [[ -n "$mksq_line" && -n "$rm_extract_line" && -n "$luks_format_line" &&
        -n "$rm_sqfs_line" && -n "$header_line" ]] &&
        ((mksq_line < rm_extract_line && rm_extract_line < luks_format_line &&
            luks_format_line < rm_sqfs_line && rm_sqfs_line < header_line)); then
        pass "repack frees extraction and SquashFS staging before the next disk-heavy step"
    else
        fail "repack frees extraction and SquashFS staging before the next disk-heavy step" \
            "mksquashfs=$mksq_line rm_extract=$rm_extract_line luks_format=$luks_format_line rm_sqfs=$rm_sqfs_line header=$header_line"
    fi
    assert_not_contains "$out" "[sudo] password" "repack does not show a repeated sudo prompt"
    assert_not_contains "$out" $'\033[' "non-interactive repack log has no ANSI colors"
    assert_not_contains "$out" $'\r' "non-interactive repack log has no progress updates"

    shopt -s nullglob
    local images=("$files_dir"/backup_files_*_full.squashfs.luks.img)
    local keys=("$files_dir"/backup_files_*.luks-key.gpg)
    local headers=("$files_dir"/backup_files_*.luks-header)
    local old_archives=("$files_dir"/backup_files_*.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#images[@]}" "repack creates exactly one SquashFS/LUKS image"
    assert_eq 1 "${#keys[@]}" "repack creates exactly one key bundle"
    assert_eq 1 "${#headers[@]}" "repack creates exactly one header backup"
    assert_eq 0 "${#old_archives[@]}" "repack removes all old tar chain archives"
    new_image="${images[0]:-}"
    new_key="${keys[0]:-}"
    new_header="${headers[0]:-}"
    if [[ "$new_image" != "$full" && -f "$new_image" && "$(basename -- "$new_image")" =~ ^backup_files_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_full\.squashfs\.luks\.img$ ]]; then
        pass "repack creates a new image name"
    else
        fail "repack creates a new image name" "new_image=$new_image"
    fi
    sidecar_base="$(basename -- "$new_image")"
    sidecar_base="${sidecar_base%_full.squashfs.luks.img}"
    assert_eq "${sidecar_base}.luks-key.gpg" "$(basename -- "$new_key")" \
        "key bundle name matches image sidecar naming"
    assert_eq "${sidecar_base}.luks-header" "$(basename -- "$new_header")" \
        "header backup name matches image sidecar naming"
    if [[ "$sidecar_base" =~ ^backup_files_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$ ]]; then
        pass "key and header timestamps match the image timestamp"
    else
        fail "key and header timestamps match the image timestamp" "base=$sidecar_base"
    fi
    assert_file_missing "$full" "repack removes old full archive"
    assert_file_missing "$inc" "repack removes old incremental archive"
    assert_file_missing "$files_dir/backup_files_${mnow}.snar" "repack removes .snar file"
    assert_no_residue "$TEST_BACKUP_DIR" "repack leaves no staging directory or temp files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "repack leaves no LUKS mapper"

    assert_eq "600" "$(stat -c '%a' -- "$new_image")" "image permissions are 0600"
    assert_eq "600" "$(stat -c '%a' -- "$new_key")" "key bundle permissions are 0600"
    assert_eq "600" "$(stat -c '%a' -- "$new_header")" "header backup permissions are 0600"
    assert_eq "LUKS" "$(head -c 4 -- "$new_header")" "header backup starts with LUKS magic"

    manifest="$files_dir/manifest.txt"
    assert_eq "gpg" "$(manifest_encryption "$manifest")" "repacked manifest records gpg encryption"
    assert_eq "true" "$(manifest_verified "$manifest")" "repacked manifest records verification"
    assert_eq 3 "$(manifest_row_count "$manifest")" "repack manifest contains image, key and header entries"
    if read_manifest_row "$manifest" 1; then
        assert_eq "image" "$ROW_TYPE" "manifest first entry type is image"
        assert_eq "$(basename -- "$new_image")" "$ROW_FILE" "manifest image filename matches"
        assert_eq "$(stat -c '%s' -- "$new_image")" "$ROW_SIZE" "manifest image size matches"
        assert_eq "$(sha256sum -- "$new_image" | awk '{print $1}')" "$ROW_SHA" \
            "manifest image sha256 matches"
    else
        fail "repack manifest image row is readable"
    fi
    if read_manifest_row "$manifest" 2; then
        assert_eq "key" "$ROW_TYPE" "manifest second entry type is key"
        assert_eq "$(basename -- "$new_key")" "$ROW_FILE" "manifest key filename matches"
        assert_eq "$(stat -c '%s' -- "$new_key")" "$ROW_SIZE" "manifest key size matches"
        assert_eq "$(sha256sum -- "$new_key" | awk '{print $1}')" "$ROW_SHA" \
            "manifest key sha256 matches"
    else
        fail "repack manifest key row is readable"
    fi
    if read_manifest_row "$manifest" 3; then
        assert_eq "header" "$ROW_TYPE" "manifest third entry type is header"
        assert_eq "$(basename -- "$new_header")" "$ROW_FILE" "manifest header filename matches"
        assert_eq "$(stat -c '%s' -- "$new_header")" "$ROW_SIZE" "manifest header size matches"
        assert_eq "$(sha256sum -- "$new_header" | awk '{print $1}')" "$ROW_SHA" \
            "manifest header sha256 matches"
    else
        fail "repack manifest header row is readable"
    fi
    assert_eq "legacy help" "$(cat -- "$files_dir/help.md" 2>/dev/null || true)" \
        "repack preserves legacy help.md in the files backup directory"
    assert_not_contains "$out" "Installed image help" \
        "repack does not install image help into backup directory"
    assert_file_missing "$files_dir/repack_backup.sh" "repack script is not copied into backup directory"
    assert_file_missing "$files_dir/restore_backup.sh" "restore script is not copied into backup directory"
    assert_file_missing "$files_dir/backup_image.sh" "backup_image.sh is not copied into backup directory"

    bundle="$T/bundle.txt"
    if gpg --quiet --decrypt "$new_key" > "$bundle"; then
        pass "key bundle decrypts with recipient private key"
    else
        fail "key bundle decrypts with recipient private key"
    fi
    assert_eq "squashfs-luks-key-v1" "$(bundle_field "$bundle" format)" "key bundle format is v1"
    assert_eq "$(basename -- "$new_image")" "$(bundle_field "$bundle" image)" \
        "key bundle names the image"
    assert_eq "$(stat -c '%s' -- "$new_image")" "$(bundle_field "$bundle" image_size)" \
        "key bundle image size matches"
    assert_eq "$(sha256sum -- "$new_image" | awk '{print $1}')" "$(bundle_field "$bundle" image_sha256)" \
        "key bundle image sha256 matches"
    assert_eq 7 "$(grep -c '^[a-z0-9_]*=' "$bundle" || true)" "key bundle contains exactly seven fields"
    key_hex="$(bundle_field "$bundle" key_hex)"
    if [[ "$key_hex" =~ ^[0-9a-f]{64}$ ]]; then
        pass "key bundle contains a 256-bit hex key"
    else
        fail "key bundle contains a 256-bit hex key" "key_hex=$key_hex"
    fi
    luks_uuid="$(bundle_field "$bundle" luks_uuid)"
    assert_eq "$("$REAL_CRYPTSETUP" luksUUID "$new_image" 2>/dev/null)" "$luks_uuid" \
        "key bundle LUKS UUID matches image"
    keyslot_count="$("$REAL_CRYPTSETUP" luksDump "$new_image" 2>/dev/null | awk '
        /^Keyslots:/ { in_slots = 1; next }
        /^Tokens:/ { in_slots = 0 }
        in_slots && /^  [0-9]+:/ { count++ }
        END { print count + 0 }
    ')"
    assert_eq 1 "$keyslot_count" "LUKS2 image has exactly one keyslot"
    if grep -R -F -q -- "$key_hex" "$files_dir"; then
        fail "plaintext LUKS key is not stored in backup files" "key_hex found on disk"
    else
        pass "plaintext LUKS key is not stored in backup files"
    fi
    if printf '%s' "$key_hex" | "$REAL_CRYPTSETUP" open --test-passphrase --key-file - "$new_image" >/dev/null 2>&1; then
        pass "key bundle key unlocks the LUKS2 image"
    else
        fail "key bundle key unlocks the LUKS2 image"
    fi
    if printf '%s' "$key_hex" | "$REAL_CRYPTSETUP" open --test-passphrase --header "$new_header" --key-file - "$new_image" >/dev/null 2>&1; then
        pass "LUKS2 header backup unlocks the image"
    else
        fail "LUKS2 header backup unlocks the image"
    fi

    RUN_INPUT="$PASSWORD"
    run_image "$out" list "$new_image"
    rc=$?
    assert_status 0 "$rc" "files list on repacked gpg image succeeds"
    assert_contains "$out" "${D#/}/keep.txt" "image list contains archived file"
    assert_no_mapper "$FAKE_MAPPER_DIR" "image list closes LUKS mapper"

    restore="$T/repacked-restore"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$new_image" "$restore"
    rc=$?
    assert_status 0 "$rc" "files extract restores the gpg image"
    assert_contains "$out" "Extracted image to:" "image extraction logs result"
    assert_eq "keep-v2" "$(cat "$restore/${D#/}/keep.txt" 2>/dev/null || true)" \
        "restored image has latest file content"
    assert_eq "new-file" "$(cat "$restore/${D#/}/tree/new.txt" 2>/dev/null || true)" \
        "restored image includes file from incremental"
    assert_file_exists "$restore/${D#/}/wild/w3.dat" "restored image includes wildcard file from incremental"
    assert_file_missing "$restore/${D#/}/tree/remove-me.txt" "restored image omits deleted file"
    assert_file_missing "$restore/${D#/}/tree/excluded.me" "restored image omits excluded file"
    assert_no_mapper "$FAKE_MAPPER_DIR" "restore extraction closes LUKS mapper"

    # Repack error paths.
    mkdir -p "$T/outside"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$T/outside"
    rc=$?
    assert_status 2 "$rc" "repack rejects directory outside BACKUP_DIR"
    assert_contains "$out" "inside BACKUP_DIR" "repack outside path error message"

    mkdir -p "$TEST_BACKUP_DIR/empty/files"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$TEST_BACKUP_DIR/empty/files"
    rc=$?
    assert_status 2 "$rc" "repack rejects directory without manifest"
    assert_contains "$out" "Manifest not found" "repack missing manifest error message"

    mkdir -p "$TEST_BACKUP_DIR/bad/files"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tgpg'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\tfake.tar.zst.gpg\t2026.01.01-000000\t12\tnot-a-sha256\n'
    } > "$TEST_BACKUP_DIR/bad/files/manifest.txt"
    : > "$TEST_BACKUP_DIR/bad/files/fake.tar.zst.gpg"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$TEST_BACKUP_DIR/bad/files"
    rc=$?
    assert_status 2 "$rc" "repack rejects malformed manifest"
    assert_contains "$out" "Invalid sha256" "repack malformed manifest error message"

    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 2 "$rc" "repack rejects already repacked directory"
    assert_contains "$out" "already repacked" "already repacked error mentions manifest image"
    assert_file_exists "$new_image" "already repacked error keeps image"
    assert_no_residue "$TEST_BACKUP_DIR" "already repacked error leaves no residue"
}

test_files_repack_manifest_validation() {
    local out rc files_dir zero_sha header
    init_case t_repack_manifest_validation
    out="$T/out"
    files_dir="$TEST_BACKUP_DIR/bad-manifest/files"
    zero_sha="$(printf '%064d' 0)"
    header=$'# type\tfilename\tcreated\tsize_bytes\tsha256'
    write_files_config none never
    mkdir -p "$files_dir"

    write_manifest() {
        local enc="$1" verified="$2"
        shift 2
        printf '%s\n' "$header" > "$files_dir/manifest.txt"
        if [[ "$enc" != "-" ]]; then
            printf '# encryption\t%s\n' "$enc" >> "$files_dir/manifest.txt"
        fi
        if [[ "$verified" != "-" ]]; then
            printf '# verified\t%s\n' "$verified" >> "$files_dir/manifest.txt"
        fi
        if (($#)); then
            printf '%s\n' "$@" >> "$files_dir/manifest.txt"
        fi
    }
    check_bad_manifest() {
        local label="$1" expected="$2"
        RUN_INPUT=""
        run_cli "$out" --dry-run files repack "$files_dir"
        rc=$?
        assert_status 2 "$rc" "repack rejects $label"
        assert_contains "$out" "$expected" "repack $label error is reported"
    }

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$files_dir"
    rc=$?
    assert_status 0 "$rc" "repack accepts valid manifest in dry-run"

    printf 'bad header\n' > "$files_dir/manifest.txt"
    check_bad_manifest "manifest with bad header" "Manifest must start with the header row"

    write_manifest none true
    check_bad_manifest "manifest without entries" "Manifest contains no entries"

    : > "$files_dir/manifest.txt"
    check_bad_manifest "empty manifest" "Manifest is empty or missing header"

    write_manifest none - \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest without verification metadata" "Manifest is missing verification metadata"

    write_manifest bogus true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest with invalid encryption metadata" "Invalid encryption metadata"

    write_manifest none maybe \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest with invalid verification metadata" "Invalid verification metadata"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\tbadtime\t1\t'"$zero_sha"
    check_bad_manifest "manifest with invalid timestamp" "Invalid creation timestamp"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha" \
        $'inc\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000001\t1\t'"$zero_sha"
    check_bad_manifest "manifest with duplicate filename" "Duplicate filename"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha" \
        '# trailing comment'
    check_bad_manifest "manifest with comment after entries" "Unexpected manifest metadata after entries"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"$'\textra'
    check_bad_manifest "manifest entry with extra field" "Unexpected extra field"

    write_manifest none true \
        $'bogus\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest with invalid entry type" "Invalid manifest entry type"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha" \
        $'full\tbackup_files_2026.01.01-000001_full.tar.zst\t2026.01.01-000001\t1\t'"$zero_sha"
    check_bad_manifest "manifest with two full archives" "Manifest contains more than one full archive"

    write_manifest none true \
        $'inc\tbackup_files_2026.01.01-000000_inc.tar.zst\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest starting with incremental archive" "Manifest must start with a full archive"

    write_manifest none true \
        $'full\tbackup_files_2026.01.01-000000_full.tar.zst.gpg\t2026.01.01-000000\t1\t'"$zero_sha"
    check_bad_manifest "manifest with mode-inconsistent archive filename" "Archive filename does not match none encryption mode"
}
test_files_repack_plain() {
    local out rc mnow files_dir D full inc new_image restore gpg_marker manifest
    local list_out pty_out
    init_case t_repack_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    gpg_marker="$T/gpg-called"

    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_marker"
exit 99
EOF
    chmod +x "$T/bin/gpg"

    printf 'plain-v1\n' > "$D/plain.txt"
    printf 'second\n' > "$D/second.txt"
    printf '%s\n%s\n' "$D/plain.txt" "$D/second.txt" > "$TEST_INCLUDE"
    write_files_config none auto

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain repack setup full backup succeeds"

    printf 'plain-v2\n' > "$D/plain.txt"
    printf 'added\n' > "$D/added.txt"
    printf '%s\n%s\n%s\n' "$D/plain.txt" "$D/second.txt" "$D/added.txt" > "$TEST_INCLUDE"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain repack setup incremental backup succeeds"

    shopt -s nullglob
    local fulls=("$files_dir"/backup_files_*_full.tar.zst)
    local incs=("$files_dir"/backup_files_*_inc.tar.zst)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "plain repack setup has one full archive"
    assert_eq 1 "${#incs[@]}" "plain repack setup has one incremental archive"
    full="${fulls[0]:-}"
    inc="${incs[0]:-}"

    rm -f -- "$TEST_SUDO_AUTH"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "plain repack succeeds without GPG"
    assert_contains "$out" "Loaded manifest: 2 archive(s) (full: 1, inc: 1)" \
        "plain repack reports manifest composition"
    assert_contains "$out" "Verified plain SquashFS image" "plain repack verifies SquashFS image"
    assert_contains "$out" "Done:" "plain repack logs completion"
    assert_eq "" "$(cat "$gpg_marker" 2>/dev/null || true)" "plain repack does not invoke gpg"

    shopt -s nullglob
    local images=("$files_dir"/backup_files_*_full.squashfs.img)
    local gpg_images=("$files_dir"/backup_files_*.squashfs.luks.img)
    local keys=("$files_dir"/backup_files_*.luks-key.gpg)
    local headers=("$files_dir"/backup_files_*.luks-header)
    local old_archives=("$files_dir"/backup_files_*.tar.zst)
    shopt -u nullglob
    assert_eq 1 "${#images[@]}" "plain repack creates one SquashFS image"
    assert_eq 0 "${#gpg_images[@]}" "plain repack creates no LUKS image"
    assert_eq 0 "${#keys[@]}" "plain repack creates no key bundle"
    assert_eq 0 "${#headers[@]}" "plain repack creates no header backup"
    assert_eq 0 "${#old_archives[@]}" "plain repack removes old tar archives"
    new_image="${images[0]:-}"
    assert_file_exists "$new_image" "plain image exists"
    if [[ "$(basename -- "$new_image")" =~ ^backup_files_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_full\.squashfs\.img$ ]]; then
        pass "plain image name uses files naming"
    else
        fail "plain image name uses files naming" "got $(basename -- "$new_image")"
    fi
    assert_file_missing "$full" "plain repack removes old full archive"
    assert_file_missing "$inc" "plain repack removes old incremental archive"
    assert_file_missing "$files_dir/backup_files_${mnow}.snar" "plain repack removes .snar file"
    assert_no_residue "$TEST_BACKUP_DIR" "plain repack leaves no residue"
    assert_eq "600" "$(stat -c '%a' -- "$new_image")" "plain image permissions are 0600"

    manifest="$files_dir/manifest.txt"
    assert_eq "none" "$(manifest_encryption "$manifest")" "plain repacked manifest records encryption none"
    assert_eq "true" "$(manifest_verified "$manifest")" "plain repacked manifest records verification"
    assert_eq 1 "$(manifest_row_count "$manifest")" "plain repack manifest has one image row"
    if read_manifest_row "$manifest" 1; then
        assert_eq "image" "$ROW_TYPE" "plain manifest entry type is image"
        assert_eq "$(basename -- "$new_image")" "$ROW_FILE" "plain manifest image filename matches"
        assert_eq "$(stat -c '%s' -- "$new_image")" "$ROW_SIZE" "plain manifest image size matches"
        assert_eq "$(sha256sum -- "$new_image" | awk '{print $1}')" "$ROW_SHA" \
            "plain manifest image sha256 matches"
    else
        fail "plain repack manifest row is readable"
    fi

    list_out="$T/list.out"
    printf '%s\n' "$PASSWORD" | "$CLI" files list "$new_image" > "$list_out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain files list succeeds"
    assert_contains "$list_out" "${D#/}/plain.txt" "plain list contains archived file"
    assert_eq "" "$(cat "$gpg_marker" 2>/dev/null || true)" "plain list does not invoke gpg"

    restore="$T/plain-restore"
    printf '%s\n' "$PASSWORD" | "$CLI" files extract "$new_image" "$restore" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain files extract succeeds"
    assert_contains "$out" "Extracted image to:" "plain extract logs result"
    assert_eq "plain-v2" "$(cat "$restore/${D#/}/plain.txt" 2>/dev/null || true)" \
        "plain extract restores updated content"
    assert_eq "added" "$(cat "$restore/${D#/}/added.txt" 2>/dev/null || true)" \
        "plain extract restores added file"
    assert_eq "" "$(cat "$gpg_marker" 2>/dev/null || true)" "plain extract does not invoke gpg"

    # verify = never marks repacked image unverified without GPG.
    init_case t_repack_plain_never
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'never-plain\n' > "$D/f.txt"
    printf '%s\n' "$D/f.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain verify=never setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "plain repack with verify=never succeeds"
    manifest="$files_dir/manifest.txt"
    assert_eq "false" "$(manifest_verified "$manifest")" "plain verify=never repack marks manifest unverified"
    new_image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)"
    assert_file_exists "$new_image" "plain verify=never repack image exists"

    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 2 "$rc" "plain repack rejects already repacked directory"
    assert_contains "$out" "already repacked" "plain already repacked error is reported"

    # Plain repack also shows percentage bars for extraction in a terminal.
    init_case t_repack_plain_progress
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'plain-progress-v1\n' > "$D/progress.txt"
    printf '%s\n' "$D/progress.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain progress setup full backup succeeds"
    sleep 1
    printf 'plain-progress-inc\n' > "$D/progress-inc.txt"
    printf '%s\n%s\n' "$D/progress.txt" "$D/progress-inc.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain progress setup incremental backup succeeds"

    pty_out="$T/plain-pty-out"
    rc="$(run_in_pty "$pty_out" "" "$CLI" files repack "$files_dir")"
    assert_status 0 "$rc" "terminal: interactive PTY plain repack succeeds"
    assert_not_contains "$pty_out" "Extracting:" \
        "terminal: plain repack no longer shows per-file extraction progress"
    assert_true "terminal: plain repack shows full archive extraction progress bar" \
        grep -aqE 'Extracting full:.*\[(■|·)+\] [0-9]+%' "$pty_out"
    assert_true "terminal: plain repack shows incremental archive extraction progress bar" \
        grep -aqE 'Extracting inc:.*\[(■|·)+\] [0-9]+%' "$pty_out"
    assert_no_residue "$TEST_BACKUP_DIR" "terminal: PTY plain repack leaves no residue"
    assert_file_exists "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)" \
        "terminal: PTY plain repack creates plain SquashFS image"
}

test_files_repack_requires_private_key() {
    local out rc mnow files_dir archive pub_home
    init_case t_repack_nopriv
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    pub_home="$T/pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    printf 'locked\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    write_files_config gpg auto "gpg_home = \"$pub_home\""
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "public-only chain setup succeeds"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$archive" "public-only chain archive exists"

    write_files_config gpg never "gpg_home = \"$pub_home\""
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 2 "$rc" "repack without private key fails even with verify=never"
    assert_contains "$out" "No recipient GPG key has a usable secret key to decrypt the source archives" \
        "repack missing private key error is reported"
    assert_file_exists "$archive" "failed repack keeps source archive"
    assert_eq "" "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print -quit 2>/dev/null)" \
        "failed repack publishes no image or sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "failed repack without private key leaves no residue"

    RUN_INPUT=""
    run_cli "$out" check files
    rc=$?
    assert_status 0 "$rc" "check files passes with verify=never without private key in gpg mode"
    assert_contains "$out" "No recipient GPG key has a usable secret key: verification and encrypted image access are unavailable" \
        "check warns about missing private key with verify=never"
}
test_files_repack_failures_and_signals() {
    local out rc mnow files_dir D old_full manifest manifest_sha marker
    init_case t_repack_fail
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    echo payload > "$D/sig.txt"
    printf '%s\n' "$D/sig.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack failure setup backup succeeds"
    old_full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    manifest="$files_dir/manifest.txt"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"

    export FAKE_CRYPTSETUP_FAIL="luksFormat"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    unset FAKE_CRYPTSETUP_FAIL
    assert_status 1 "$rc" "repack fails when LUKS formatting fails"
    assert_contains "$out" "Failed to format LUKS2 container" "LUKS format failure is reported"
    assert_file_exists "$old_full" "old full archive kept after LUKS format failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after LUKS format failure"
    assert_file_missing "$files_dir/help.md" "help.md is not created after LUKS format failure"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "no SquashFS sidecar published after LUKS format failure"
    assert_no_residue "$TEST_BACKUP_DIR" "LUKS format failure cleans temporary files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "LUKS format failure leaves no mapper"

    export FAKE_CRYPTSETUP_FAIL="luksHeaderBackup"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    unset FAKE_CRYPTSETUP_FAIL
    assert_status 1 "$rc" "repack fails when header backup fails"
    assert_contains "$out" "Failed to back up LUKS2 header" "header backup failure is reported"
    assert_file_exists "$old_full" "old full archive kept after header backup failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after header backup failure"
    assert_file_missing "$files_dir/help.md" "help.md is not created after header backup failure"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "no SquashFS sidecar published after header backup failure"
    assert_no_residue "$TEST_BACKUP_DIR" "header backup failure cleans temporary files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "header backup failure leaves no mapper"

    # SIGINT during mksquashfs must remove staging and leave the chain intact.
    cat > "$T/bin/mksquashfs" <<EOF
#!/usr/bin/env bash
: > "\${FAKE_MKSQUASHFS_HANG_MARKER}"
sleep "\${FAKE_MKSQUASHFS_HANG_SECONDS:-30}"
exec "$REAL_MKSQUASHFS" "\$@"
EOF
    chmod +x "$T/bin/mksquashfs"
    rm -f -- "$TEST_SUDO_AUTH"
    marker="$T/mksq.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    export FAKE_MKSQUASHFS_HANG_MARKER="$marker"
    export FAKE_MKSQUASHFS_HANG_SECONDS=30
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" files repack "$files_dir")"
    unset FAKE_MKSQUASHFS_HANG_MARKER FAKE_MKSQUASHFS_HANG_SECONDS
    rm -f -- "$T/bin/mksquashfs"
    assert_status 130 "$rc" "SIGINT during repack SquashFS build exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during repack logs cleanup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during repack logs cleanup once"
    assert_file_exists "$old_full" "SIGINT during repack keeps old chain"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after SIGINT during repack"
    assert_file_missing "$files_dir/help.md" "help.md is not created after SIGINT during repack"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "SIGINT during repack publishes no sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "SIGINT during repack removes staging directory"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during repack leaves no mapper"

    # SIGINT during verification (mapper open) must close the mapper.
    marker="$T/verify.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    rm -f -- "$TEST_SUDO_AUTH"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_CMD="unsquashfs -s"
    export FAKE_SUDO_HANG_SECONDS=30
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" files repack "$files_dir")"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_CMD FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during repack verification exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during repack verification logs cleanup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during repack verification logs cleanup once"
    assert_contains "$out" "Verifying new LUKS2 image" \
        "repack reached verification before SIGINT"
    assert_file_exists "$old_full" "SIGINT during verification keeps old chain"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after SIGINT during verification"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "SIGINT during verification publishes no sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "SIGINT during verification cleans temporary files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during verification closes LUKS mapper"
}

test_files_image_gpg_mount_and_umount() {
    local out rc mnow files_dir D image mountpoint nonempty failed_mount
    local mounted_name image_hash_log mount_log_before
    init_case t_image_gpg_mount
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'mount-payload\n' > "$D/mount.txt"
    printf '%s\n' "$D/mount.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "gpg mount test setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "gpg mount test setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    assert_file_exists "$image" "gpg mount test image exists"

    mountpoint="$T/mnt/backup"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"

    # mount/list must not hash the whole image; full verification is explicit.
    image_hash_log="$T/image-hash.log"
    rm -f -- "$TEST_SUDO_AUTH"
    cat > "$T/bin/sha256sum" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    if [[ "\$arg" == "$image" ]]; then
        printf '%s\n' "\$*" >> "\$image_hash_log"
    fi
done
exec "$REAL_SHA256SUM" "\$@"
EOF
    chmod +x "$T/bin/sha256sum"
    : > "$image_hash_log"

    RUN_INPUT="$PASSWORD"
    run_image "$out" list "$image"
    rc=$?
    assert_status 0 "$rc" "files list on gpg image succeeds"
    assert_contains "$out" "Reading key bundle:" \
        "list mode reports key bundle reading"
    assert_not_contains "$out" "Verifying image integrity (size and SHA-256)" \
        "list mode skips full image integrity verification"
    assert_contains "$out" "${D#/}/mount.txt" "gpg image list contains archived file"
    assert_eq "" "$(cat "$image_hash_log")" "list does not hash the image"
    assert_no_mapper "$FAKE_MAPPER_DIR" "gpg image list closes LUKS mapper"

    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$mountpoint"
    rc=$?
    rm -f -- "$T/bin/sha256sum"
    assert_status 0 "$rc" "files mount mounts gpg image"
    assert_contains "$out" "Reading key bundle:" \
        "mount mode reports key bundle reading"
    assert_not_contains "$out" "Verifying image integrity (size and SHA-256)" \
        "mount mode skips full image integrity verification"
    assert_eq "" "$(cat "$image_hash_log")" "mount does not hash the image"
    assert_contains "$out" "Mounted image read-only at: $mountpoint" \
        "mount mode reports mount point"
    assert_contains "$out" "Unmount and close LUKS with:" \
        "mount mode prints unmount hint"
    assert_contains "$out" "backup-tools files umount $mountpoint" "umount hint names mount point"
    assert_contains "$FAKE_MOUNT_LOG" "-t squashfs -o ro,nosuid,nodev" \
        "mount uses read-only SquashFS options"
    assert_contains "$FAKE_MOUNT_LOG" "$mountpoint" "mount command targets mount point"
    assert_contains "$FAKE_MOUNT_LOG" "backup-image-" \
        "mount command uses deterministic mapper name"
    assert_true "mount point is kept after mounting" test -d "$mountpoint"
    mounted_name="$(find "$FAKE_MAPPER_DIR" -maxdepth 1 -name 'backup-image-*' -print -quit)"
    assert_true "mount keeps LUKS mapper open" test -n "$mounted_name"
    assert_true "mount state is recorded" test -s "$FAKE_MOUNTS_FILE"

    # An already active mount point cannot be mounted twice.
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "mount refuses an already mounted image"
    assert_contains "$out" "Failed to open LUKS2 image read-only" \
        "already mounted image reports mapper conflict"

    # Unmount closes both the filesystem and the LUKS mapper.
    : > "$FAKE_UMOUNT_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "files umount succeeds"
    assert_contains "$out" "Unmounted filesystem: $mountpoint" \
        "umount reports filesystem unmount"
    assert_contains "$out" "Closed LUKS mapper:" \
        "umount reports closing the LUKS mapper"
    assert_contains "$out" "Unmount complete: $mountpoint" \
        "umount reports overall completion"
    assert_not_contains "$out" "Unmounted image: $mountpoint" \
        "umount does not duplicate the success message"
    assert_contains "$FAKE_UMOUNT_LOG" "$mountpoint" "umount command targets mount point"
    assert_eq "" "$(cat "$FAKE_MOUNTS_FILE")" "umount removes mount state"
    assert_no_mapper "$FAKE_MAPPER_DIR" "umount closes LUKS mapper"

    # A second umount fails cleanly when nothing is mounted.
    RUN_INPUT="$PASSWORD"
    run_image "$out" umount "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "umount fails when nothing is mounted"
    assert_contains "$out" "Nothing unmounted and no LUKS mapper closed" \
        "second umount error is reported"

    # If the user unmounted manually, the mapper stays open; umount closes it.
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "second mount for manual-umount case succeeds"
    "${MOCKS}/umount" -- "$mountpoint" >/dev/null 2>&1
    rc=$?
    assert_status 0 "$rc" "manual umount simulation succeeds"
    mounted_name="$(find "$FAKE_MAPPER_DIR" -maxdepth 1 -name 'backup-image-*' -print -quit)"
    assert_true "manual umount leaves LUKS mapper open" test -n "$mounted_name"
    RUN_INPUT="$PASSWORD"
    run_image "$out" umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "umount cleans up mapper after manual umount"
    assert_contains "$out" "Failed to unmount filesystem at $mountpoint" \
        "manual umount is reported as not mounted"
    assert_contains "$out" "Mount point was not mounted; closed leftover LUKS mapper" \
        "leftover mapper cleanup is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "umount after manual umount closes mapper"

    # Non-empty mount point is rejected before mount is called.
    nonempty="$T/not-empty"
    mkdir -p "$nonempty"
    printf 'x\n' > "$nonempty/file"
    : > "$FAKE_MOUNT_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$nonempty"
    rc=$?
    assert_status 1 "$rc" "mount rejects non-empty mount point"
    assert_contains "$out" "Mount point directory is not empty" \
        "non-empty mount point error is reported"
    assert_eq "" "$(cat "$FAKE_MOUNT_LOG")" "non-empty mount point rejection does not call mount"

    # Mounting at / is refused.
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" /
    rc=$?
    assert_status 1 "$rc" "mount refuses /"
    assert_contains "$out" "Refusing to mount image at /" "mount / error message"

    # Mount failure closes the mapper and removes a created mount point.
    failed_mount="$T/mnt/failed"
    export FAKE_MOUNT_FAIL=1
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$failed_mount"
    rc=$?
    unset FAKE_MOUNT_FAIL
    assert_status 1 "$rc" "mount failure exits nonzero"
    assert_contains "$out" "Failed to mount SquashFS image" "mount failure is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "failed mount closes LUKS mapper"
    assert_file_missing "$failed_mount" "failed mount removes created mount point"
    assert_eq "" "$(cat "$FAKE_MOUNTS_FILE")" "failed mount leaves no mount state"

    # Implicit mount without a subcommand is rejected by the core CLI.
    : > "$FAKE_MOUNT_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" "$image" "$mountpoint"
    rc=$?
    assert_status 2 "$rc" "implicit mount without a subcommand is rejected"
    assert_contains "$out" "Unknown action for module 'files'" \
        "implicit mount error names the unknown action"
    assert_eq "" "$(cat "$FAKE_MOUNT_LOG")" "implicit mount does not call mount"
}

test_files_image_restore_salvage_and_header() {
    local out rc mnow files_dir D new_image new_key new_header
    local dest_ok dest_bad dest_header bundle key_hex
    local copy_dir copy_image copy_key copy_header restored_image marker
    init_case t_files_restore
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'salvage-payload\n' > "$D/salvage.txt"
    printf '%s\n' "$D/salvage.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "restore test setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "restore test setup repack succeeds"
    new_image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    new_key="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-key.gpg' -print -quit)"
    new_header="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-header' -print -quit)"
    assert_file_exists "$new_image" "restore setup image exists"

    dest_ok="$T/restore-ok"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$new_image" "$dest_ok"
    rc=$?
    assert_status 0 "$rc" "extract succeeds for intact image"
    assert_eq "salvage-payload" "$(cat "$dest_ok/${D#/}/salvage.txt" 2>/dev/null || true)" \
        "restore extracts intact image content"

    # Corrupt image data: warn and continue transparently in read-only mode.
    printf 'X' | dd of="$new_image" bs=1 seek=$((16 * 1024 * 1024)) conv=notrunc status=none
    dest_bad="$T/restore-salvage"
    : > "$FAKE_CRYPTSETUP_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$new_image" "$dest_bad"
    rc=$?
    assert_status 0 "$rc" "extract salvages image with SHA-256 mismatch"
    assert_contains "$out" "Image integrity check failed" "SHA mismatch warning is reported"
    assert_contains "$out" "SHA-256 mismatch" "SHA mismatch names checksum"
    assert_contains "$out" "Continuing in read-only salvage mode" \
        "transparent read-only salvage mode is reported"
    assert_eq "salvage-payload" "$(cat "$dest_bad/${D#/}/salvage.txt" 2>/dev/null || true)" \
        "transparent salvage extracts readable content"
    assert_true "salvage opens LUKS mapping read-only" \
        grep -Fq -- "--readonly" "$FAKE_CRYPTSETUP_LOG"
    assert_no_mapper "$FAKE_MAPPER_DIR" "salvage closes LUKS mapper"

    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$new_image" "$dest_bad"
    rc=$?
    assert_status 1 "$rc" "extract rejects non-empty destination"
    assert_contains "$out" "Destination directory is not empty" \
        "non-empty destination error message"

    # Header damage automatically falls back to the header backup.
    copy_dir="$T/header-case"
    mkdir -p "$copy_dir"
    cp -a -- "$new_image" "$new_key" "$new_header" "$copy_dir/"
    copy_image="$copy_dir/$(basename -- "$new_image")"
    copy_key="$copy_dir/$(basename -- "$new_key")"
    copy_header="$copy_dir/$(basename -- "$new_header")"
    dd if=/dev/zero of="$copy_image" bs=65536 count=1 conv=notrunc status=none
    dest_header="$T/restore-header"
    : > "$FAKE_CRYPTSETUP_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$copy_image" "$dest_header"
    rc=$?
    assert_status 0 "$rc" "extract uses header backup for damaged header"
    assert_contains "$out" "trying header backup" "restore logs header backup fallback"
    assert_eq "salvage-payload" "$(cat "$dest_header/${D#/}/salvage.txt" 2>/dev/null || true)" \
        "header-backup restore extracts content"
    assert_true "header-backup restore passes --header to cryptsetup" \
        grep -Fq -- "--header" "$FAKE_CRYPTSETUP_LOG"
    assert_no_mapper "$FAKE_MAPPER_DIR" "header-backup restore closes LUKS mapper"

    # Real header restore reproduces a working LUKS2 header.
    restored_image="$T/restored-image.img"
    cp -a -- "$copy_image" "$restored_image"
    if "$REAL_CRYPTSETUP" luksHeaderRestore --batch-mode "$restored_image" \
        --header-backup-file "$copy_header" >/dev/null 2>&1; then
        pass "cryptsetup restores LUKS2 header from sidecar backup"
    else
        fail "cryptsetup restores LUKS2 header from sidecar backup"
    fi
    bundle="$T/bundle.txt"
    gpg --quiet --decrypt "$new_key" > "$bundle"
    key_hex="$(bundle_field "$bundle" key_hex)"
    if printf '%s' "$key_hex" | "$REAL_CRYPTSETUP" open --test-passphrase \
        --key-file - "$restored_image" >/dev/null 2>&1; then
        pass "restored header unlocks with key bundle"
    else
        fail "restored header unlocks with key bundle"
    fi

    # Lost key bundle and missing private key are fatal.
    mkdir -p "$T/lost-key"
    cp -a -- "$new_image" "$T/lost-key/"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$T/lost-key/$(basename -- "$new_image")" "$T/restore-lost"
    rc=$?
    assert_status 1 "$rc" "extract fails when key bundle is missing"
    assert_contains "$out" "Key bundle not found" "missing key bundle error is reported"

    mkdir -m 700 "$T/empty-gnupg"
    RUN_INPUT="$PASSWORD"
    printf '%s\n' "$RUN_INPUT" | GNUPGHOME="$T/empty-gnupg" \
        "$CLI" files extract "$new_image" "$T/restore-nokey" > "$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "extract fails without recipient private key"
    assert_contains "$out" "Failed to decrypt key bundle" "missing private key error is reported"
    assert_file_missing "$T/restore-nokey" "failed restore creates no destination directory"

    # SIGINT while listing closes the mapper and reports signal cleanup.
    marker="$T/restore-hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    rm -f -- "$TEST_SUDO_AUTH"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_CMD="unsquashfs -ll"
    export FAKE_SUDO_HANG_SECONDS=30
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" \
        files list "$new_image")"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_CMD FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during files list exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during files list logs cleanup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during files list logs cleanup once"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during files list closes LUKS mapper"
}

test_files_image_plain_mount_and_header_errors() {
    local out rc mnow files_dir D image restore gpg_marker
    local mountpoint nonempty
    init_case t_image_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    gpg_marker="$T/gpg-called"
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_marker"
exit 99
EOF
    chmod +x "$T/bin/gpg"
    printf 'plain-mount\n' > "$D/pm.txt"
    printf '%s\n' "$D/pm.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain image setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "plain image setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)"
    assert_file_exists "$image" "plain image exists"

    mountpoint="$T/mnt/plain"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"
    RUN_INPUT="$PASSWORD"
    run_image "$out" mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain image mount succeeds"
    assert_contains "$out" "Mounted image read-only at: $mountpoint" "plain mount reports mount point"
    assert_contains "$out" "backup-tools files umount $mountpoint" "plain mount prints umount hint"
    assert_contains "$FAKE_MOUNT_LOG" "-t squashfs -o ro,nosuid,nodev" \
        "plain mount uses read-only SquashFS options"
    assert_contains "$FAKE_MOUNT_LOG" "$mountpoint" "plain mount targets mount point"
    assert_eq "" "$(cat "$FAKE_CRYPTSETUP_LOG")" "plain mount does not invoke cryptsetup"
    assert_eq "" "$(cat "$gpg_marker" 2>/dev/null || true)" "plain mount does not invoke gpg"
    assert_eq "" "$(find "$FAKE_MAPPER_DIR" -mindepth 1 -maxdepth 1 ! -name plain ! -name maps -print -quit)" \
        "plain mount creates no LUKS mapper"

    RUN_INPUT="$PASSWORD"
    run_image "$out" umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain image umount succeeds"
    assert_contains "$out" "Unmount complete: $mountpoint" "plain umount reports completion"
    assert_contains "$out" "Unmounted filesystem: $mountpoint" "plain umount reports filesystem unmount"
    assert_not_contains "$out" "Closed LUKS mapper:" "plain umount does not claim closing a mapper"
    assert_eq "" "$(cat "$FAKE_MOUNTS_FILE")" "plain umount removes mount state"

    RUN_INPUT="$PASSWORD"
    run_image "$out" mount --image="$image" --mountpoint="$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain mount with --key=value options succeeds"
    assert_contains "$out" "Mounted image read-only at: $mountpoint" \
        "plain mount with named options reports mount point"
    RUN_INPUT="$PASSWORD"
    run_image "$out" umount --mountpoint="$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain umount with --mountpoint= succeeds"
    assert_contains "$out" "Unmount complete: $mountpoint" \
        "plain umount with named option reports completion"

    RUN_INPUT="$PASSWORD"
    run_image "$out" umount "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "plain umount fails when nothing is mounted"
    assert_contains "$out" "Nothing unmounted and no LUKS mapper closed" \
        "plain second umount error is reported"

    nonempty="$T/nonempty"
    mkdir -p "$nonempty"
    printf 'x\n' > "$nonempty/x"
    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$image" "$nonempty"
    rc=$?
    assert_status 1 "$rc" "plain extract rejects non-empty destination"
    assert_contains "$out" "Destination directory is not empty" \
        "plain non-empty destination error is reported"

    RUN_INPUT="$PASSWORD"
    run_image "$out" extract "$image" /
    rc=$?
    assert_status 1 "$rc" "plain extract refuses /"
    assert_contains "$out" "Refusing to extract directly into /" \
        "plain extract / error is reported"

    # A file without a recognized image suffix is rejected.
    printf 'not an image\n' > "$T/unknown.img"
    RUN_INPUT="$PASSWORD"
    run_image "$out" list "$T/unknown.img"
    rc=$?
    assert_status 1 "$rc" "image with unknown suffix is rejected"
    assert_contains "$out" "Image name must end with .squashfs.luks.img or .squashfs.img" \
        "unknown suffix error is reported"

    # Plain list/extract never invoke gpg.
    printf '%s\n' "$PASSWORD" | "$CLI" files list "$image" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain list succeeds"
    printf '%s\n' "$PASSWORD" | "$CLI" files list --image="$image" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain list with --image= succeeds"
    assert_contains "$out" "${D#/}/pm.txt" "plain list with --image= contains archived file"
    restore="$T/plain-restore"
    printf '%s\n' "$PASSWORD" | "$CLI" files extract "$image" "$restore" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain extract succeeds"
    assert_eq "plain-mount" "$(cat "$restore/${D#/}/pm.txt" 2>/dev/null || true)" \
        "plain extract restores content"
    restore_opt="$T/plain-restore-opt"
    printf '%s\n' "$PASSWORD" | \
        "$CLI" files extract --image "$image" --destination="$restore_opt" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "plain extract with --image --destination= succeeds"
    assert_eq "plain-mount" "$(cat "$restore_opt/${D#/}/pm.txt" 2>/dev/null || true)" \
        "plain extract with named options restores content"
    assert_eq "" "$(cat "$gpg_marker" 2>/dev/null || true)" "plain list/extract do not invoke gpg"
}

test_files_dry_run_repack() {
    local out rc mnow files_dir D pub_home snapshot manifest manifest_sha
    local stub_log archive snar
    init_case t_dry_repack_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    stub_log="$T/commands.log"

    printf 'dry-v1\n' > "$D/dry.txt"
    printf '%s\n' "$D/dry.txt" > "$TEST_INCLUDE"
    write_files_config gpg never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack dry-run setup gpg full backup succeeds"
    printf 'dry-v2\n' > "$D/dry.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "repack dry-run setup gpg incremental backup succeeds"

    pub_home="$T/dry-pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    write_files_config gpg never "gpg_home = \"$pub_home\""
    snapshot="$(tree_snapshot "$TEST_BACKUP_DIR")"
    manifest="$files_dir/manifest.txt"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"

    install_invocation_stubs "$stub_log" \
        sudo gpg cryptsetup tar mksquashfs unsquashfs mount umount
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$files_dir"
    rc=$?
    assert_status 0 "$rc" "repack --dry-run succeeds in gpg mode without private key"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "repack gpg dry-run reports no changes"
    assert_contains "$out" "Target directory: $files_dir" \
        "repack gpg dry-run reports target directory"
    assert_contains "$out" "Loaded manifest: 2 archive(s) (full: 1, inc: 1)" \
        "repack gpg dry-run reports manifest composition"
    assert_contains "$out" "Encryption mode: gpg (verify = never)" \
        "repack gpg dry-run reports encryption mode"
    assert_contains "$out" "Would create LUKS2 image, GPG-encrypted key bundle and LUKS2 header backup in: $files_dir" \
        "repack gpg dry-run reports planned image and sidecars"
    assert_eq "" "$(cat "$stub_log")" "repack gpg dry-run invokes no external tools"
    assert_eq "$snapshot" "$(tree_snapshot "$TEST_BACKUP_DIR")" \
        "repack gpg dry-run leaves backup files unchanged"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "repack gpg dry-run leaves manifest unchanged"
    assert_eq 0 "$(find "$files_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' \
        -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "repack gpg dry-run creates no image or sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "repack gpg dry-run leaves no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "repack gpg dry-run creates no mapper"

    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$files_dir" extra
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects too many arguments"
    assert_contains "$out" "at most one DIRECTORY" \
        "repack dry-run argument error is reported"

    mkdir -p "$T/outside"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$T/outside"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects directory outside BACKUP_DIR"
    assert_contains "$out" "inside BACKUP_DIR" \
        "repack dry-run outside path error is reported"

    mkdir -p "$TEST_BACKUP_DIR/empty-dry/files"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$TEST_BACKUP_DIR/empty-dry/files"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects directory without manifest"
    assert_contains "$out" "Manifest not found" \
        "repack dry-run missing manifest error is reported"

    mkdir -p "$TEST_BACKUP_DIR/bad-dry/files"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tgpg'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\tfake.tar.zst.gpg\t2026.01.01-000000\t12\tnot-a-sha256\n'
    } > "$TEST_BACKUP_DIR/bad-dry/files/manifest.txt"
    : > "$TEST_BACKUP_DIR/bad-dry/files/fake.tar.zst.gpg"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$TEST_BACKUP_DIR/bad-dry/files"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects malformed manifest"
    assert_contains "$out" "Invalid sha256" \
        "repack dry-run malformed manifest error is reported"

    local zero_sha
    zero_sha="$(printf '%064d' 0)"
    mkdir -p "$TEST_BACKUP_DIR/repacked-dry/files"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tgpg'
        printf '%s\n' $'# verified\ttrue'
        printf 'image\t%s\t%s\t12\t%s\n' \
            "backup_files_2026.01.01-000000_full.squashfs.luks.img" \
            "2026.01.01-000000" "$zero_sha"
    } > "$TEST_BACKUP_DIR/repacked-dry/files/manifest.txt"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$TEST_BACKUP_DIR/repacked-dry/files"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects already-repacked manifest"
    assert_contains "$out" "already repacked" \
        "repack dry-run already-repacked error is reported"

    mkdir -p "$TEST_BACKUP_DIR/mode-dry/files"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\tfake.tar.zst\t2026.01.01-000000\t12\t%s\n' "$zero_sha"
    } > "$TEST_BACKUP_DIR/mode-dry/files/manifest.txt"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$TEST_BACKUP_DIR/mode-dry/files"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects manifest mode mismatch"
    assert_contains "$out" "Encryption mode mismatch" \
        "repack dry-run mode mismatch error is reported"

    sed -i '/^gpg_recipients = \[/,/^\]/c\gpg_recipients = ["   "]' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$files_dir"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects whitespace-only GPG recipients"
    assert_contains "$out" "No GPG recipient keys configured" \
        "repack dry-run whitespace recipient error is reported"
    assert_eq "" "$(cat "$stub_log")" "repack dry-run errors invoke no external tools"
}

test_files_dry_run_repack_plain() {
    local out rc mnow files_dir D snapshot manifest manifest_sha
    local stub_log archive snar
    init_case t_dry_repack_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    stub_log="$T/commands.log"

    printf 'dry-plain\n' > "$D/dry.txt"
    printf '%s\n' "$D/dry.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain repack dry-run setup backup succeeds"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    snar="$files_dir/backup_files_${mnow}.snar"
    manifest="$files_dir/manifest.txt"
    snapshot="$(tree_snapshot "$TEST_BACKUP_DIR")"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"

    install_invocation_stubs "$stub_log" \
        sudo gpg cryptsetup tar mksquashfs unsquashfs mount umount
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$files_dir"
    rc=$?
    assert_status 0 "$rc" "repack --dry-run succeeds in plain mode"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "repack plain dry-run reports no changes"
    assert_contains "$out" "Target directory: $files_dir" \
        "repack plain dry-run reports target directory"
    assert_contains "$out" "Loaded manifest: 1 archive(s) (full: 1, inc: 0)" \
        "repack plain dry-run reports manifest composition"
    assert_contains "$out" "Encryption mode: none (verify = never)" \
        "repack plain dry-run reports encryption mode"
    assert_contains "$out" "Would create plain SquashFS image in: $files_dir" \
        "repack plain dry-run reports planned image"
    assert_eq "" "$(cat "$stub_log")" "repack plain dry-run invokes no external tools"
    assert_eq "$snapshot" "$(tree_snapshot "$TEST_BACKUP_DIR")" \
        "repack plain dry-run leaves backup files unchanged"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "repack plain dry-run leaves manifest unchanged"
    assert_file_exists "$archive" "repack plain dry-run keeps full archive"
    assert_file_exists "$snar" "repack plain dry-run keeps .snar file"
    assert_file_missing "$files_dir/backup_files_${mnow}.squashfs.img" \
        "repack plain dry-run creates no image"
    assert_no_residue "$TEST_BACKUP_DIR" "repack plain dry-run leaves no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "repack plain dry-run creates no mapper"

    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$T/does-not-exist"
    rc=$?
    assert_status 2 "$rc" "repack --dry-run rejects missing target directory"
    assert_contains "$out" "Target directory does not exist" \
        "repack plain dry-run missing target error is reported"
    assert_eq "" "$(cat "$stub_log")" "repack plain dry-run errors invoke no external tools"
}

test_files_default_month_directory() {
    local out rc mnow files_dir old_dir D archive zero_sha
    init_case t_default_month_dir
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    old_dir="$TEST_BACKUP_DIR/2025.01/files"
    D="$T/data"
    write_files_config none never

    printf 'default-month\n' > "$D/default.txt"
    printf '%s\n' "$D/default.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "default-month setup backup succeeds"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "default-month setup archive exists"

    (
        cd "$T" || exit 1
        printf '\n' | "$CLI" --dry-run files repack
    ) > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "repack without DIRECTORY dry-run succeeds outside BACKUP_DIR"
    assert_contains "$out" "Target directory: $files_dir" \
        "repack default targets current month files directory"

    (
        cd "$T" || exit 1
        printf '\n' | "$CLI" --dry-run files verify
    ) > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "verify without DIRECTORY dry-run succeeds outside BACKUP_DIR"
    assert_contains "$out" "Verification target: $files_dir" \
        "verify default targets current month files directory"

    zero_sha="$(printf '%064d' 0)"
    mkdir -p "$old_dir"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\tbackup_files_2025.01.01-000000_full.tar.zst\t2025.01.01-000000\t1\t%s\n' "$zero_sha"
    } > "$old_dir/manifest.txt"
    RUN_INPUT=""
    run_cli "$out" --dry-run files repack "$old_dir"
    rc=$?
    assert_status 0 "$rc" "repack explicit old month dry-run succeeds"
    assert_contains "$out" "Target directory: $old_dir" \
        "repack explicit old month overrides current month default"

    init_case t_default_month_missing
    out="$T/out"
    mnow="$(date +%Y.%m)"
    write_files_config none never
    (
        cd "$T" || exit 1
        printf '\n' | "$CLI" --dry-run files repack
    ) > "$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "repack without DIRECTORY rejects missing current month directory"
    assert_contains "$out" "Target directory does not exist: $TEST_BACKUP_DIR/$mnow/files" \
        "repack default missing target error names current month directory"

    (
        cd "$T" || exit 1
        printf '\n' | "$CLI" --dry-run files verify
    ) > "$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "verify without DIRECTORY rejects missing current month directory"
    assert_contains "$out" "Target directory does not exist: $TEST_BACKUP_DIR/$mnow/files" \
        "verify default missing target error names current month directory"
}

test_files_dry_run_images() {
    local out rc mnow files_dir D pub_home snapshot manifest manifest_sha
    local stub_log image key header mountpoint dest nonempty copy_dir copy_image
    local lost_mountpoint lost_dest

    init_case t_dry_images_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    stub_log="$T/commands.log"

    printf 'image-dry\n' > "$D/dry.txt"
    printf '%s\n' "$D/dry.txt" > "$TEST_INCLUDE"
    write_files_config gpg never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "gpg image dry-run setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "gpg image dry-run setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    key="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-key.gpg' -print -quit)"
    header="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-header' -print -quit)"
    assert_file_exists "$image" "gpg image dry-run setup image exists"
    assert_file_exists "$key" "gpg image dry-run setup key bundle exists"
    assert_file_exists "$header" "gpg image dry-run setup header backup exists"

    pub_home="$T/dry-pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    write_files_config gpg never "gpg_home = \"$pub_home\""
    snapshot="$(tree_snapshot "$TEST_BACKUP_DIR")"
    manifest="$files_dir/manifest.txt"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"

    install_invocation_stubs "$stub_log" \
        sudo gpg cryptsetup tar mksquashfs unsquashfs mount umount
    mountpoint="$T/dry-mnt/backup"
    dest="$T/dry-restore"

    RUN_INPUT=""
    run_cli "$out" --dry-run files mount --image="$image" --mountpoint="$mountpoint"
    rc=$?
    assert_status 0 "$rc" "gpg mount --dry-run succeeds without private key"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "gpg mount dry-run reports no changes"
    assert_contains "$out" "Image: $image (gpg)" "gpg mount dry-run reports image and mode"
    assert_contains "$out" "Mount point: $mountpoint" "gpg mount dry-run reports mount point"
    assert_contains "$out" "Would mount image read-only at: $mountpoint" \
        "gpg mount dry-run reports planned mount"
    assert_true "gpg mount dry-run does not create mount point" test ! -e "$mountpoint"
    assert_true "gpg mount dry-run does not create mount point parent" test ! -e "$T/dry-mnt"

    RUN_INPUT=""
    run_cli "$out" --dry-run files list "$image"
    rc=$?
    assert_status 0 "$rc" "gpg list --dry-run succeeds without private key"
    assert_contains "$out" "Image: $image (gpg)" "gpg list dry-run reports image and mode"
    assert_contains "$out" "Would list contents of image: $image" \
        "gpg list dry-run reports planned listing"

    RUN_INPUT=""
    run_cli "$out" --dry-run files extract "$image" "$dest"
    rc=$?
    assert_status 0 "$rc" "gpg extract --dry-run succeeds without private key"
    assert_contains "$out" "Destination: $dest" "gpg extract dry-run reports destination"
    assert_contains "$out" "Would extract image to: $dest" \
        "gpg extract dry-run reports planned extraction"
    assert_true "gpg extract dry-run does not create destination" test ! -e "$dest"

    RUN_INPUT=""
    run_cli "$out" --dry-run files umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "gpg umount --dry-run succeeds without mounted image"
    assert_contains "$out" "Mount point: $mountpoint" "gpg umount dry-run reports mount point"
    assert_contains "$out" "Would unmount filesystem and close LUKS mapper (if any) for: $mountpoint" \
        "gpg umount dry-run reports planned unmount"

    assert_eq "" "$(cat "$stub_log")" "gpg image dry-runs invoke no external tools"
    assert_eq "$snapshot" "$(tree_snapshot "$TEST_BACKUP_DIR")" \
        "gpg image dry-runs leave backup files unchanged"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "gpg image dry-runs leave manifest unchanged"
    assert_no_residue "$TEST_BACKUP_DIR" "gpg image dry-runs leave no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "gpg image dry-runs create no mapper"

    nonempty="$T/nonempty"
    mkdir -p "$nonempty"
    printf 'x\n' > "$nonempty/file"
    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$image" "$nonempty"
    rc=$?
    assert_status 1 "$rc" "gpg mount --dry-run rejects non-empty mount point"
    assert_contains "$out" "Mount point directory is not empty" \
        "gpg mount dry-run non-empty error is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files extract "$image" "$nonempty"
    rc=$?
    assert_status 1 "$rc" "gpg extract --dry-run rejects non-empty destination"
    assert_contains "$out" "Destination directory is not empty" \
        "gpg extract dry-run non-empty error is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$image" /
    rc=$?
    assert_status 1 "$rc" "gpg mount --dry-run refuses /"
    assert_contains "$out" "Refusing to mount image at /" \
        "gpg mount dry-run / error is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files umount /
    rc=$?
    assert_status 1 "$rc" "umount --dry-run refuses /"
    assert_contains "$out" "Refusing to unmount /" "umount dry-run / error is reported"
    printf 'not an image\n' > "$T/unknown.img"
    RUN_INPUT=""
    run_cli "$out" --dry-run files list "$T/unknown.img"
    rc=$?
    assert_status 1 "$rc" "image --dry-run rejects unknown suffix"
    assert_contains "$out" "Image name must end with .squashfs.luks.img or .squashfs.img" \
        "image dry-run unknown suffix error is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$T/missing.squashfs.luks.img" "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "image --dry-run rejects missing image"
    assert_contains "$out" "Image not found or not readable" \
        "image dry-run missing image error is reported"
    copy_dir="$T/lost-key"
    mkdir -p "$copy_dir"
    cp -a -- "$image" "$copy_dir/"
    copy_image="$copy_dir/$(basename -- "$image")"
    RUN_INPUT=""
    run_cli "$out" --dry-run files list "$copy_image"
    rc=$?
    assert_status 0 "$rc" "gpg list --dry-run does not require key bundle"
    assert_contains "$out" "Would list contents of image: $copy_image" \
        "gpg list dry-run plans listing without key bundle"
    lost_mountpoint="$T/lost-key-mnt"
    lost_dest="$T/lost-key-restore"
    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$copy_image" "$lost_mountpoint"
    rc=$?
    assert_status 0 "$rc" "gpg mount --dry-run does not require key bundle"
    assert_contains "$out" "Would mount image read-only at: $lost_mountpoint" \
        "gpg mount dry-run plans mounting without key bundle"
    RUN_INPUT=""
    run_cli "$out" --dry-run files extract "$copy_image" "$lost_dest"
    rc=$?
    assert_status 0 "$rc" "gpg extract --dry-run does not require key bundle"
    assert_contains "$out" "Would extract image to: $lost_dest" \
        "gpg extract dry-run plans extraction without key bundle"
    assert_file_missing "$lost_mountpoint" "gpg mount dry-run without key bundle creates no mount point"
    assert_file_missing "$lost_dest" "gpg extract dry-run without key bundle creates no destination"
    RUN_INPUT=""
    run_cli "$out" --dry-run files list "$image" extra
    rc=$?
    assert_status 2 "$rc" "list --dry-run rejects too many arguments"
    assert_contains "$out" "requires exactly one argument" \
        "list dry-run argument error is reported"
    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$image"
    rc=$?
    assert_status 2 "$rc" "mount --dry-run rejects missing argument"
    assert_contains "$out" "requires IMAGE and MOUNTPOINT" \
        "mount dry-run missing argument error is reported"
    assert_eq "" "$(cat "$stub_log")" "gpg image dry-run errors invoke no external tools"
    assert_eq "$snapshot" "$(tree_snapshot "$TEST_BACKUP_DIR")" \
        "gpg image dry-run errors leave backup files unchanged"
    assert_file_missing "$mountpoint" "gpg image dry-run errors create no mount point"
    assert_file_missing "$dest" "gpg image dry-run errors create no destination"

    init_case t_dry_images_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    stub_log="$T/commands.log"

    printf 'plain-image-dry\n' > "$D/dry.txt"
    printf '%s\n' "$D/dry.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "plain image dry-run setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "plain image dry-run setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)"
    assert_file_exists "$image" "plain image dry-run setup image exists"
    snapshot="$(tree_snapshot "$TEST_BACKUP_DIR")"

    install_invocation_stubs "$stub_log" \
        sudo gpg cryptsetup tar mksquashfs unsquashfs mount umount
    mountpoint="$T/dry-plain-mnt"
    dest="$T/dry-plain-restore"

    RUN_INPUT=""
    run_cli "$out" --dry-run files mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain mount --dry-run succeeds"
    assert_contains "$out" "Image: $image (none)" "plain mount dry-run reports image and mode"
    assert_contains "$out" "Would mount image read-only at: $mountpoint" \
        "plain mount dry-run reports planned mount"
    RUN_INPUT=""
    run_cli "$out" --dry-run files list "$image"
    rc=$?
    assert_status 0 "$rc" "plain list --dry-run succeeds"
    assert_contains "$out" "Would list contents of image: $image" \
        "plain list dry-run reports planned listing"
    RUN_INPUT=""
    run_cli "$out" --dry-run files extract "$image" "$dest"
    rc=$?
    assert_status 0 "$rc" "plain extract --dry-run succeeds"
    assert_contains "$out" "Would extract image to: $dest" \
        "plain extract dry-run reports planned extraction"
    RUN_INPUT=""
    run_cli "$out" --dry-run files umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "plain umount --dry-run succeeds"
    assert_contains "$out" "Would unmount filesystem and close LUKS mapper (if any) for: $mountpoint" \
        "plain umount dry-run reports planned unmount"
    assert_eq "" "$(cat "$stub_log")" "plain image dry-runs invoke no external tools"
    assert_eq "$snapshot" "$(tree_snapshot "$TEST_BACKUP_DIR")" \
        "plain image dry-runs leave backup files unchanged"
    assert_no_residue "$TEST_BACKUP_DIR" "plain image dry-runs leave no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "plain image dry-runs create no mapper"
    assert_file_missing "$mountpoint" "plain mount dry-run creates no mount point"
    assert_file_missing "$dest" "plain extract dry-run creates no destination"
}

test_files_dry_run_create_without_sudo() {
    local out rc mnow files_dir nosudo_path
    init_case t_dry_create_nosudo
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    nosudo_path="$T/no-sudo-bin"
    make_nosudo_path "$nosudo_path"

    printf 'nosudo-payload\n' > "$T/data/nosudo.txt"
    printf '%s\n' "$T/data/nosudo.txt" > "$TEST_INCLUDE"
    write_files_config none auto

    PATH="$nosudo_path" "$CLI" --dry-run files create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files create dry-run succeeds without sudo on PATH"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "files create dry-run without sudo reports no changes"
    assert_contains "$out" "Backup root: $TEST_BACKUP_DIR" \
        "files create dry-run without sudo reports backup root"
    assert_true "files create dry-run without sudo does not create month directory" \
        test ! -e "$TEST_BACKUP_DIR/$mnow"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" \
        "files create dry-run without sudo creates no lock file"

    write_files_config gpg auto
    PATH="$nosudo_path" "$CLI" --dry-run files create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "gpg files create dry-run succeeds without sudo on PATH"
    assert_contains "$out" "would create full archive" \
        "gpg files create dry-run without sudo reports plan"
    assert_true "gpg files create dry-run without sudo does not create month directory" \
        test ! -e "$TEST_BACKUP_DIR/$mnow"

    write_files_config none auto
    if unshare -Ur true 2>/dev/null; then
        rc=0
        unshare -Ur env PATH="$nosudo_path" BACKUP_TOOLS_SKIP_MOUNT_CHECK=1 \
            BACKUP_TOOLS_CONFIG="$TEST_CONFIG" "$CLI" --dry-run files create \
            >"$out" 2>&1 || rc=$?
        assert_status 0 "$rc" "files create dry-run as root succeeds without sudo"
        assert_contains "$out" "Dry run: no files will be created or changed" \
            "root files create dry-run reports no changes"
        assert_true "root files create dry-run does not create month directory" \
            test ! -e "$TEST_BACKUP_DIR/$mnow"
    else
        skip "files create dry-run as root skipped: unshare unavailable"
    fi

    if [[ "$(id -u)" != "0" ]]; then
        rc=0
        PATH="$nosudo_path" "$CLI" files create >"$out" 2>&1 || rc=$?
        assert_status 2 "$rc" "files create real run without sudo exits 2"
        assert_contains "$out" "Command 'sudo' is not installed" \
            "files create missing sudo error is still reported"
        assert_true "files create without sudo creates no backup files" \
            test ! -e "$files_dir"
    else
        skip "files create real run without sudo skipped when running as root"
    fi
}
test_files_verify_tar() {
    local out rc mnow files_dir D manifest full inc snapshot
    local gpg_marker cryptsetup_marker stubs_ready tamper_dir tamper_full
    local new_size new_sha full_name inc_name pub_home awk_marker
    init_case t_verify_cli
    out="$T/out"

    "$CLI" files verify --help > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "files verify help exits 0"
    printf '%s\n' "$PASSWORD" | "$CLI" files verify one two > "$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "files verify rejects too many arguments"
    assert_contains "$out" "at most one DIRECTORY" "files verify argument usage error is reported"

    mkdir -p "$T/outside"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$T/outside"
    rc=$?
    assert_status 2 "$rc" "verify rejects directory outside BACKUP_DIR"
    assert_contains "$out" "inside BACKUP_DIR" "verify outside path error message"

    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$T/does-not-exist"
    rc=$?
    assert_status 2 "$rc" "verify rejects missing target directory"
    assert_contains "$out" "Target directory does not exist" "verify missing target error message"

    mkdir -p "$TEST_BACKUP_DIR/empty/files"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/empty/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects directory without manifest"
    assert_contains "$out" "Manifest not found" "verify missing manifest error message"

    init_case t_verify_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    manifest="$files_dir/manifest.txt"
    gpg_marker="$T/gpg-called"
    cryptsetup_marker="$T/cryptsetup-called"

    printf 'verify-v1\n' > "$D/v.txt"
    printf '%s\n' "$D/v.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify plain setup full backup succeeds"
    printf 'verify-v2\n' > "$D/v.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify plain setup incremental backup succeeds"

    full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst' -print -quit)"
    assert_file_exists "$full" "verify plain setup full archive exists"
    assert_file_exists "$inc" "verify plain setup incremental archive exists"
    full_name="${full##*/}"
    inc_name="${inc##*/}"

    rm -f -- "$T/bin/cryptsetup"
    cat > "$T/bin/cryptsetup" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$cryptsetup_marker"
exit 99
EOF
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_marker"
exit 99
EOF
    chmod +x "$T/bin/cryptsetup" "$T/bin/gpg"
    stubs_ready=1

    snapshot="$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)"
    : > "$TEST_SUDO_LOG"
    printf '' | "$CLI" --dry-run files verify "$files_dir" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "verify --dry-run succeeds"
    assert_contains "$out" "Dry run: no files will be changed" "verify dry-run reports read-only mode"
    assert_contains "$out" "Verification target: $files_dir" "verify dry-run reports target"
    assert_contains "$out" "Manifest mode: none (tar)" "verify dry-run reads manifest mode"
    assert_contains "$out" "Would verify full: $full_name" "verify dry-run plans full archive"
    assert_contains "$out" "Would verify inc: $inc_name" "verify dry-run plans incremental archive"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "verify dry-run does not invoke sudo"
    assert_file_missing "$gpg_marker" "verify dry-run does not invoke gpg"
    assert_file_missing "$cryptsetup_marker" "verify dry-run does not invoke cryptsetup"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify dry-run does not change backup files"

    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify plain tar chain succeeds even with verify=never"
    assert_contains "$out" "Manifest mode: none (tar)" "verify reports manifest tar mode"
    assert_contains "$out" "previous verification as incomplete" \
        "verify warns when manifest was recorded unverified"
    assert_contains "$out" "Verified archive: $full_name" "verify verifies full archive stream"
    assert_contains "$out" "Verified archive: $inc_name" "verify verifies incremental archive stream"
    assert_contains "$out" "Files backup verification passed: 2 manifest entries" \
        "verify reports successful plain tar chain"
    assert_contains "$out" "Verifying files backup: $files_dir" "verify logs target directory"
    assert_file_missing "$gpg_marker" "verify plain tar does not invoke gpg"
    assert_file_missing "$cryptsetup_marker" "verify plain tar does not invoke cryptsetup"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify plain tar does not modify files"
    assert_no_residue "$TEST_BACKUP_DIR" "verify plain tar leaves no staging residue"

    awk_marker="$T/awk-called"
    cat > "$T/bin/awk" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$awk_marker"
exit 99
EOF
    chmod +x "$T/bin/awk"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    rm -f -- "$T/bin/awk"
    assert_status 0 "$rc" "verify computes checksums without invoking awk"
    assert_file_missing "$awk_marker" "verify sha256 helper does not call awk"

    # The manifest mode wins over a mismatched configuration and still avoids
    # invoking GPG/cryptsetup for plain data.
    write_files_config gpg never
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify follows manifest mode despite config mismatch"
    assert_contains "$out" "Manifest encryption mode 'none' differs from configuration 'gpg'" \
        "verify warns about manifest/config mode mismatch"
    assert_contains "$out" "follows manifest metadata" "verify explains manifest mode precedence"
    assert_file_missing "$gpg_marker" "verify plain manifest with gpg config does not invoke gpg"
    assert_file_missing "$cryptsetup_marker" "verify plain manifest with gpg config does not invoke cryptsetup"

    # DIRECTORY defaults to the current month's files directory.
    write_files_config none never
    (
        cd "$T" || exit 1
        printf '%s\n' "$PASSWORD" | "$CLI" files verify
    ) > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "verify succeeds outside BACKUP_DIR without directory argument"
    assert_contains "$out" "Verifying files backup: $files_dir" \
        "verify default resolves current month directory"

    # Permission and residue warnings do not fail verification.
    chmod 755 "$files_dir"
    chmod 644 "$manifest" "$full" "$inc"
    : > "$files_dir/leftover.part"
    : > "$files_dir/.manifest.RESIDUE"
    : > "$files_dir/.tmp-leftover"
    : > "$TEST_BACKUP_DIR/.tmp-backup-tools-residue"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify succeeds with permissions and residue warnings"
    assert_contains "$out" "Overly open permissions on $files_dir" "verify warns about open directory mode"
    assert_contains "$out" "Overly open permissions on $manifest" "verify warns about open manifest mode"
    assert_contains "$out" "Overly open permissions on $full" "verify warns about open archive mode"
    assert_contains "$out" "Temporary residue found: $files_dir/leftover.part" \
        "verify warns about .part residue"
    assert_contains "$out" "Temporary residue found: $files_dir/.manifest.RESIDUE" \
        "verify warns about manifest temp residue"
    assert_contains "$out" "Temporary residue found: $TEST_BACKUP_DIR/.tmp-backup-tools-residue" \
        "verify warns about backup-root staging residue"
    rm -f -- "$files_dir/leftover.part" "$files_dir/.manifest.RESIDUE" \
        "$files_dir/.tmp-leftover" "$TEST_BACKUP_DIR/.tmp-backup-tools-residue"
    chmod 700 "$files_dir"
    chmod 600 "$manifest" "$full" "$inc"

    # Missing archive is an integrity failure, not a structural error.
    mkdir -p "$TEST_BACKUP_DIR/missing"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/missing/files"
    rm -f -- "$TEST_BACKUP_DIR/missing/files/$inc_name"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/missing/files"
    rc=$?
    assert_status 1 "$rc" "verify rejects missing archive"
    assert_contains "$out" "Archive listed in manifest does not exist or is not readable" \
        "verify missing archive error is reported"

    # Tampering with an archive whose manifest hash was updated is caught by
    # the zstd stream check.
    mkdir -p "$TEST_BACKUP_DIR/tamper"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/tamper/files"
    tamper_dir="$TEST_BACKUP_DIR/tamper/files"
    tamper_full="$tamper_dir/$full_name"
    printf 'X' | dd of="$tamper_full" bs=1 seek=0 conv=notrunc status=none
    new_size="$(stat -c '%s' -- "$tamper_full")"
    new_sha="$(sha256sum -- "$tamper_full" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$full_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="full" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects archive with corrupted zstd stream"
    assert_contains "$out" "Archive verification failed for $full_name" \
        "verify zstd stream failure is reported"
    assert_not_contains "$out" "SHA-256 mismatch" "verify zstd failure is distinct from checksum mismatch"

    # Checksum mismatch without manifest update.
    mkdir -p "$TEST_BACKUP_DIR/sha"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/sha/files"
    printf 'Y' | dd of="$TEST_BACKUP_DIR/sha/files/$inc_name" bs=1 seek=5 conv=notrunc status=none
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/sha/files"
    rc=$?
    assert_status 1 "$rc" "verify rejects archive with checksum mismatch"
    assert_contains "$out" "SHA-256 mismatch for $inc_name" "verify checksum mismatch is reported"

    # Structural manifest errors exit 2.
    mkdir -p "$TEST_BACKUP_DIR/bad-extra/files" "$TEST_BACKUP_DIR/bad-ts/files" \
        "$TEST_BACKUP_DIR/bad-mode/files" "$TEST_BACKUP_DIR/bad-meta/files" \
        "$TEST_BACKUP_DIR/bad-nometa/files" "$TEST_BACKUP_DIR/bad-dup/files" \
        "$TEST_BACKUP_DIR/bad-order/files"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\t2026.01.01-000000\t1\t%s\textra\n' \
            "$full_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-extra/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-extra/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects manifest row with extra field"
    assert_contains "$out" "Unexpected extra field" "verify extra field error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\t2026.01.01-000000\t1\t%s\n' \
            "$full_name" "$(printf '%064d' 0)"
        printf 'inc\t%s\t2026.01.01-000001\t1\t%s\n' \
            "$full_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-dup/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-dup/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects duplicate manifest filename"
    assert_contains "$out" "Duplicate filename" "verify duplicate filename error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'inc\t%s\t2026.01.01-000000\t1\t%s\n' \
            "$inc_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-order/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-order/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects manifest that does not start with full"
    assert_contains "$out" "Manifest must start with a full archive" \
        "verify manifest order error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\t2026.01.01-000000\t1\t%s\n' \
            "$full_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-nometa/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-nometa/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects manifest missing encryption metadata"
    assert_contains "$out" "Manifest is missing encryption metadata" \
        "verify missing encryption metadata error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\tbadtime\t1\t%s\n' "$full_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-ts/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-ts/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects manifest with invalid timestamp"
    assert_contains "$out" "Invalid creation timestamp" "verify timestamp error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tnone'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\t2026.01.01-000000\t1\t%s\n' \
            "${full_name%.tar.zst}.tar.zst.gpg" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-mode/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-mode/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects filename inconsistent with manifest mode"
    assert_contains "$out" "Archive filename does not match none encryption mode" \
        "verify mode filename error is reported"

    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'# encryption\tgpg'
        printf '%s\n' $'# verified\ttrue'
        printf 'full\t%s\t2026.01.01-000000\t1\t%s\n' "$full_name" "$(printf '%064d' 0)"
    } > "$TEST_BACKUP_DIR/bad-meta/files/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/bad-meta/files"
    rc=$?
    assert_status 2 "$rc" "verify rejects manifest metadata/filename mismatch"
    assert_contains "$out" "Archive filename does not match gpg encryption mode" \
        "verify gpg filename mismatch error is reported"

    # GPG tar chain verification and failure modes.
    init_case t_verify_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    manifest="$files_dir/manifest.txt"
    printf 'gpg-v1\n' > "$D/g.txt"
    printf '%s\n' "$D/g.txt" > "$TEST_INCLUDE"
    write_files_config gpg never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify gpg setup full backup succeeds"
    printf 'gpg-v2\n' > "$D/g.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify gpg setup incremental backup succeeds"
    full="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)"
    inc="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst.gpg' -print -quit)"
    full_name="${full##*/}"
    inc_name="${inc##*/}"
    snapshot="$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)"

    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify gpg tar chain succeeds"
    assert_contains "$out" "Manifest mode: gpg (tar)" "verify reports gpg tar mode"
    assert_contains "$out" "Verifying encrypted archive stream: $full_name" \
        "verify decrypts full gpg archive"
    assert_contains "$out" "Verified archive: $inc_name" "verify decrypts incremental gpg archive"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify gpg tar does not modify files"
    assert_no_residue "$TEST_BACKUP_DIR" "verify gpg tar leaves no residue"

    mkdir -p "$TEST_BACKUP_DIR/tamper"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/tamper/files"
    tamper_dir="$TEST_BACKUP_DIR/tamper/files"
    tamper_full="$tamper_dir/$inc_name"
    printf 'Z' | dd of="$tamper_full" bs=1 seek=20 conv=notrunc status=none
    new_size="$(stat -c '%s' -- "$tamper_full")"
    new_sha="$(sha256sum -- "$tamper_full" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$inc_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="inc" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects corrupted gpg archive"
    assert_contains "$out" "Archive verification failed for $inc_name" \
        "verify gpg archive failure is reported"

    pub_home="$T/pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    write_files_config gpg never "gpg_home = \"$pub_home\""
    RUN_INPUT=""
    printf '' | "$CLI" --dry-run files verify "$files_dir" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "verify dry-run does not require a private key"
    assert_contains "$out" "Manifest mode: gpg (tar)" "verify gpg dry-run reports mode"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 2 "$rc" "verify gpg without private key exits 2"
    assert_contains "$out" "No recipient GPG key has a usable secret key for verification" \
        "verify missing private key error is reported"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify missing private key does not modify files"
}
test_files_verify_images() {
    local out rc mnow files_dir D manifest image key header snapshot
    local gpg_marker cryptsetup_marker full_name image_name key_name header_name
    local tamper_dir tamper_image new_size new_sha pub_home marker
    local sha_log actual_image_sha actual_image_size fake_sha fake_size
    init_case t_verify_img_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    manifest="$files_dir/manifest.txt"
    gpg_marker="$T/gpg-called"
    cryptsetup_marker="$T/cryptsetup-called"

    printf 'plain-image-verify\n' > "$D/p.txt"
    printf '%s\n' "$D/p.txt" > "$TEST_INCLUDE"
    write_files_config none never
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify plain image setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify plain image setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)"
    assert_file_exists "$image" "verify plain image exists"
    image_name="${image##*/}"

    rm -f -- "$T/bin/cryptsetup"
    cat > "$T/bin/cryptsetup" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$cryptsetup_marker"
exit 99
EOF
    cat > "$T/bin/gpg" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$gpg_marker"
exit 99
EOF
    chmod +x "$T/bin/cryptsetup" "$T/bin/gpg"
    snapshot="$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)"

    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify repacked plain image succeeds"
    assert_contains "$out" "Manifest mode: none (image)" "verify reports plain image mode"
    assert_contains "$out" "Verified plain SquashFS image" "verify checks plain SquashFS image"
    assert_contains "$out" "Files backup verification passed: 1 manifest entries" \
        "verify reports successful plain image"
    assert_file_missing "$gpg_marker" "verify plain image does not invoke gpg"
    assert_file_missing "$cryptsetup_marker" "verify plain image does not invoke cryptsetup"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify plain image does not modify files"
    assert_no_residue "$TEST_BACKUP_DIR" "verify plain image leaves no residue"

    mkdir -p "$TEST_BACKUP_DIR/tamper"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/tamper/files"
    tamper_dir="$TEST_BACKUP_DIR/tamper/files"
    tamper_image="$tamper_dir/$image_name"
    printf 'X' | dd of="$tamper_image" bs=1 seek=0 conv=notrunc status=none
    new_size="$(stat -c '%s' -- "$tamper_image")"
    new_sha="$(sha256sum -- "$tamper_image" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$image_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="image" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects corrupted plain SquashFS image"
    assert_contains "$out" "SquashFS verification failed: $tamper_image" \
        "verify plain SquashFS failure is reported"

    mkdir -p "$TEST_BACKUP_DIR/missing"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/missing/files"
    rm -f -- "$TEST_BACKUP_DIR/missing/files/$image_name"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/missing/files"
    rc=$?
    assert_status 1 "$rc" "verify rejects missing image file"
    assert_contains "$out" "File listed in manifest does not exist or is not readable" \
        "verify missing image error is reported"

    # GPG-repacked image verification.
    init_case t_verify_img_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    manifest="$files_dir/manifest.txt"
    printf 'gpg-image-verify\n' > "$D/g.txt"
    printf '%s\n' "$D/g.txt" > "$TEST_INCLUDE"
    write_files_config gpg auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "verify gpg image setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify gpg image setup repack succeeds"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    key="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-key.gpg' -print -quit)"
    header="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*.luks-header' -print -quit)"
    image_name="${image##*/}"
    key_name="${key##*/}"
    header_name="${header##*/}"
    snapshot="$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)"

    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 0 "$rc" "verify repacked gpg image succeeds"
    assert_contains "$out" "Manifest mode: gpg (image)" "verify reports gpg image mode"
    assert_contains "$out" "Verified LUKS2 header backup: $header_name" \
        "verify checks LUKS2 header backup"
    assert_contains "$out" "Verified LUKS2 image and SquashFS filesystem: $image_name" \
        "verify opens and checks LUKS2 SquashFS image"
    assert_contains "$out" "Files backup verification passed: 3 manifest entries" \
        "verify reports successful repacked gpg image"
    assert_not_contains "$out" "Overly open permissions" "verify reports no permission warnings for valid backup"
    assert_eq "$snapshot" "$(find "$files_dir" -maxdepth 1 -printf '%f\t%m\t%s\t%T@\n' | sort)" \
        "verify gpg image does not modify files"
    assert_no_residue "$TEST_BACKUP_DIR" "verify gpg image leaves no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify gpg image closes LUKS mapper"

    # The image is hashed once and the saved digest is reused for bundle checks.
    sha_log="$T/sha-image-calls.log"
    : > "$sha_log"
    cat > "$T/bin/sha256sum" <<EOF
#!/usr/bin/env bash
last=""
for arg in "\$@"; do last="\$arg"; done
if [[ "\$last" == "$image" ]]; then
    printf '%s\n' "\$*" >> "$sha_log"
fi
exec "$REAL_SHA256SUM" "\$@"
EOF
    chmod +x "$T/bin/sha256sum"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    rm -f -- "$T/bin/sha256sum"
    assert_status 0 "$rc" "verify gpg image with sha256 tracking succeeds"
    assert_eq 1 "$(wc -l < "$sha_log")" "verify hashes LUKS image once"

    # A key bundle image digest mismatch is reported and counted once.
    mkdir -p "$TEST_BACKUP_DIR/badbundle"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badbundle/files"
    tamper_dir="$TEST_BACKUP_DIR/badbundle/files"
    gpg --quiet --decrypt "$tamper_dir/$key_name" > "$T/bundle-bad"
    actual_image_sha="$(sha256sum -- "$tamper_dir/$image_name" | awk '{print $1}')"
    if [[ "$actual_image_sha" == "$(printf '%064d' 0)" ]]; then
        fake_sha="$(printf '%064d' 1)"
    else
        fake_sha="$(printf '%064d' 0)"
    fi
    sed -i "s/^image_sha256=.*/image_sha256=$fake_sha/" "$T/bundle-bad"
    gpg --batch --yes --trust-model always --quiet \
        --encrypt --recipient "$GPG_UID" --compress-algo=none \
        --output "$tamper_dir/$key_name.new" < "$T/bundle-bad"
    mv -f -- "$tamper_dir/$key_name.new" "$tamper_dir/$key_name"
    new_size="$(stat -c '%s' -- "$tamper_dir/$key_name")"
    new_sha="$(sha256sum -- "$tamper_dir/$key_name" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$key_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="key" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f -- "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects bundle image hash mismatch"
    assert_contains "$out" \
        "Key bundle image SHA-256 does not match manifest for $image_name (bundle=$fake_sha, manifest=$actual_image_sha)" \
        "verify keeps bundle-versus-manifest diagnostic"
    assert_contains "$out" \
        "Image integrity check failed: SHA-256 mismatch (bundle=$fake_sha, actual=$actual_image_sha)" \
        "verify reports bundle image hash mismatch"
    assert_contains "$out" "Files backup verification failed: 1 error(s)" \
        "verify counts bundle image hash mismatch once"

    # A changed image with a stale manifest reports both diagnostics but one error.
    mkdir -p "$TEST_BACKUP_DIR/badimage"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badimage/files"
    tamper_dir="$TEST_BACKUP_DIR/badimage/files"
    tamper_image="$tamper_dir/$image_name"
    new_size="$(stat -c '%s' -- "$tamper_image")"
    printf 'X' | dd of="$tamper_image" bs=1 seek=$((new_size - 1)) conv=notrunc status=none
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects changed image with stale manifest"
    assert_contains "$out" "SHA-256 mismatch for $image_name (manifest=" \
        "verify reports image mismatch against manifest"
    assert_contains "$out" "Image integrity check failed: SHA-256 mismatch (bundle=" \
        "verify reports image mismatch against key bundle"
    assert_contains "$out" "Files backup verification failed: 1 error(s)" \
        "verify does not count one image hash mismatch twice"

    # A key bundle image size mismatch is reported and counted once.
    mkdir -p "$TEST_BACKUP_DIR/badsizebundle"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badsizebundle/files"
    tamper_dir="$TEST_BACKUP_DIR/badsizebundle/files"
    gpg --quiet --decrypt "$tamper_dir/$key_name" > "$T/bundle-badsize"
    actual_image_size="$(stat -c '%s' -- "$tamper_dir/$image_name")"
    if [[ "$actual_image_size" == "1" ]]; then
        fake_size=2
    else
        fake_size=1
    fi
    sed -i "s/^image_size=.*/image_size=$fake_size/" "$T/bundle-badsize"
    gpg --batch --yes --trust-model always --quiet \
        --encrypt --recipient "$GPG_UID" --compress-algo=none \
        --output "$tamper_dir/$key_name.new" < "$T/bundle-badsize"
    mv -f -- "$tamper_dir/$key_name.new" "$tamper_dir/$key_name"
    new_size="$(stat -c '%s' -- "$tamper_dir/$key_name")"
    new_sha="$(sha256sum -- "$tamper_dir/$key_name" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$key_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="key" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f -- "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects bundle image size mismatch"
    assert_contains "$out" \
        "Key bundle image size does not match manifest for $image_name (bundle=$fake_size, manifest=$actual_image_size)" \
        "verify keeps bundle size diagnostic"
    assert_contains "$out" \
        "Image integrity check failed: size mismatch (bundle=$fake_size, actual=$actual_image_size)" \
        "verify reports bundle image size mismatch"
    assert_contains "$out" "Files backup verification failed: 1 error(s)" \
        "verify counts bundle image size mismatch once"

    : > "$TEST_SUDO_LOG"
    : > "$FAKE_CRYPTSETUP_LOG"
    printf '' | "$CLI" --dry-run files verify "$files_dir" > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "verify gpg image dry-run succeeds"
    assert_contains "$out" "Dry run: no files will be changed" "verify gpg image dry-run reports read-only mode"
    assert_contains "$out" "Manifest mode: gpg (image)" "verify gpg image dry-run reports mode"
    assert_contains "$out" "Would verify image: $image_name" "verify gpg image dry-run plans image"
    assert_contains "$out" "Would verify key: $key_name" "verify gpg image dry-run plans key bundle"
    assert_contains "$out" "Would verify header: $header_name" "verify gpg image dry-run plans header"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "verify gpg image dry-run does not invoke sudo"
    assert_eq "" "$(cat "$FAKE_CRYPTSETUP_LOG")" "verify gpg image dry-run does not invoke cryptsetup"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify gpg image dry-run creates no mapper"

    # Missing header backup is an integrity failure while the image itself
    # remains verifiable.
    mkdir -p "$TEST_BACKUP_DIR/nohdr"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/nohdr/files"
    rm -f -- "$TEST_BACKUP_DIR/nohdr/files/$header_name"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$TEST_BACKUP_DIR/nohdr/files"
    rc=$?
    assert_status 1 "$rc" "verify rejects missing LUKS header backup"
    assert_contains "$out" "File listed in manifest does not exist or is not readable" \
        "verify missing header backup error is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify missing header backup closes mapper"

    # Corrupted header backup is an integrity failure; the embedded header
    # still allows the image content to be checked.
    mkdir -p "$TEST_BACKUP_DIR/badhdrfile"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badhdrfile/files"
    tamper_dir="$TEST_BACKUP_DIR/badhdrfile/files"
    printf 'corrupted header backup\n' > "$tamper_dir/$header_name"
    new_size="$(stat -c '%s' -- "$tamper_dir/$header_name")"
    new_sha="$(sha256sum -- "$tamper_dir/$header_name" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$header_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="header" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects corrupted LUKS header backup"
    assert_contains "$out" "LUKS2 header backup is invalid or unreadable" \
        "verify corrupted header backup error is reported"
    assert_contains "$out" "Verified LUKS2 image and SquashFS filesystem: $image_name" \
        "verify checks image content despite corrupted header backup"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify corrupted header backup closes mapper"

    # Corrupted key bundle is reported and prevents image opening.
    mkdir -p "$TEST_BACKUP_DIR/badkey"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badkey/files"
    tamper_dir="$TEST_BACKUP_DIR/badkey/files"
    printf 'corrupted key bundle\n' > "$tamper_dir/$key_name"
    new_size="$(stat -c '%s' -- "$tamper_dir/$key_name")"
    new_sha="$(sha256sum -- "$tamper_dir/$key_name" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$key_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="key" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects corrupted key bundle"
    assert_contains "$out" "Failed to decrypt key bundle" "verify key bundle failure is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify corrupted key bundle opens no mapper"

    # A key bundle with an invalid created timestamp is rejected even though
    # the GPG encryption itself is valid.
    mkdir -p "$TEST_BACKUP_DIR/badkeyts"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badkeyts/files"
    tamper_dir="$TEST_BACKUP_DIR/badkeyts/files"
    gpg --quiet --decrypt "$tamper_dir/$key_name" > "$T/bundle-plain"
    sed -i 's/^created=.*/created=not-a-timestamp/' "$T/bundle-plain"
    gpg --batch --yes --trust-model always --quiet \
        --encrypt --recipient "$GPG_UID" --compress-algo=none \
        --output "$tamper_dir/$key_name.new" < "$T/bundle-plain"
    mv -f -- "$tamper_dir/$key_name.new" "$tamper_dir/$key_name"
    new_size="$(stat -c '%s' -- "$tamper_dir/$key_name")"
    new_sha="$(sha256sum -- "$tamper_dir/$key_name" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$key_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="key" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects key bundle with invalid created timestamp"
    assert_contains "$out" "Invalid created timestamp in key bundle" \
        "verify key bundle timestamp error is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify malformed key bundle opens no mapper"

    # Damaged embedded LUKS header falls back to the header backup for
    # verification but still fails because the image/key mismatch is detected.
    mkdir -p "$TEST_BACKUP_DIR/badhdr"
    cp -a "$files_dir" "$TEST_BACKUP_DIR/badhdr/files"
    tamper_dir="$TEST_BACKUP_DIR/badhdr/files"
    tamper_image="$tamper_dir/$image_name"
    dd if=/dev/zero of="$tamper_image" bs=65536 count=1 conv=notrunc status=none
    new_size="$(stat -c '%s' -- "$tamper_image")"
    new_sha="$(sha256sum -- "$tamper_image" | awk '{print $1}')"
    awk -F '\t' -v OFS='\t' -v name="$image_name" -v size="$new_size" -v sha="$new_sha" \
        '$1=="image" && $2==name {$4=size; $5=sha} {print}' \
        "$tamper_dir/manifest.txt" > "$tamper_dir/manifest.txt.tmp"
    mv -f "$tamper_dir/manifest.txt.tmp" "$tamper_dir/manifest.txt"
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "verify rejects damaged embedded LUKS header"
    assert_contains "$out" "Image integrity check failed" "verify header damage reports image mismatch"
    assert_contains "$out" "Embedded LUKS2 header is damaged or invalid" \
        "verify header damage error is reported"
    assert_contains "$out" "Verified LUKS2 header backup" "verify validates damaged image via header backup"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify damaged header closes mapper"

    # Missing private key is a preflight error for encrypted images.
    pub_home="$T/pub-gnupg"
    make_public_only_home "$GPG_UID" "$pub_home"
    write_files_config gpg never "gpg_home = \"$pub_home\""
    RUN_INPUT="$PASSWORD"
    run_files "$out" verify "$files_dir"
    rc=$?
    assert_status 2 "$rc" "verify gpg image without private key exits 2"
    assert_contains "$out" "No recipient GPG key has a usable secret key for verification" \
        "verify gpg image missing private key error is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "verify missing private key creates no mapper"

    # SIGINT while checking the mapped filesystem closes the mapper.
    write_files_config gpg auto
    marker="$T/verify-hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    rm -f -- "$TEST_SUDO_AUTH"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_CMD="unsquashfs -s"
    export FAKE_SUDO_HANG_SECONDS=30
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" files verify "$files_dir")"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_CMD FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during verify exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during verify logs cleanup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during verify logs cleanup once"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during verify closes LUKS mapper"
}
write_incus_config() {
    local modules="${1:-[\"incus\"]}" on_error="${2:-continue}"
    TEST_CONFIG="$T/backup.toml"
    cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$TEST_BACKUP_DIR"
min_free_mb = 0
modules = $modules
on_error = "$on_error"

[modules.incus]
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
}

test_incus_success_and_cli() {
    local out rc mnow incus_dir f json sql
    local profiles_archive networks_archive database_archive
    local incus_total_size expected_incus_summary
    init_case t_incus_success
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    write_incus_config
    export INCUS_SOCKET="$T/custom-incus.sock"
    export FAKE_INCUS_LOG="$T/incus.log"
    export FAKE_INCUS_SOCKET_LOG="$T/incus-socket.log"
    local jq_marker="$T/jq-called"
    cat > "$T/bin/jq" <<EOF
#!/usr/bin/env bash
touch "$jq_marker"
exit 99
EOF
    chmod +x "$T/bin/jq"

    RUN_INPUT=""
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "incus-only orchestrated backup succeeds"
    assert_file_missing "$incus_dir/help.md" "help.md is not copied to incus backup directory"
    assert_contains "$out" "Incus backup completed successfully" "incus backup logs success"
    assert_contains "$out" "incus: OK - " "summary reports incus success"
    assert_not_contains "$out" "files:" "incus-only backup does not run the files module"
    assert_not_contains "$out" "Using GPG key" "incus backup does not use GPG"
    assert_not_contains "$out" "Password for sudo" "incus-only backup does not ask for sudo password"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "incus-only backup does not invoke sudo"
    assert_file_missing "$jq_marker" "incus backup does not invoke jq"
    assert_eq "" "$(find "$incus_dir" -name '*.gpg' -print -quit 2>/dev/null)" \
        "incus backup files are not encrypted"

    shopt -s nullglob
    local containers=("$incus_dir"/containers/ct-*_*.tar.gz)
    local profiles=("$incus_dir"/profiles_*.tar.zst)
    local networks=("$incus_dir"/networks_*.tar.zst)
    local databases=("$incus_dir"/database_*.tar.zst)
    shopt -u nullglob
    assert_eq 2 "${#containers[@]}" "two container exports created"
    assert_eq 1 "${#profiles[@]}" "one profiles archive created"
    assert_eq 1 "${#networks[@]}" "one networks archive created"
    assert_eq 1 "${#databases[@]}" "one database archive created"
    profiles_archive="${profiles[0]:-}"
    networks_archive="${networks[0]:-}"
    database_archive="${databases[0]:-}"
    incus_total_size="$(find "$incus_dir" -type f -printf '%s\n' | awk '{ sum += $1 } END { print sum + 0 }')"
    expected_incus_summary="$(PYTHONPATH="$SRC_DIR" python3 - "$incus_total_size" <<'PY'
import sys
from backup_tools.formatting import format_size
print(format_size(int(sys.argv[1])))
PY
)"
    assert_contains "$out" "incus: OK - 5 files, $expected_incus_summary" \
        "summary reports incus file count and size without paths"

    for f in "${containers[@]}"; do
        if [[ "$(basename -- "$f")" =~ ^ct-(one|two)_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}\.tar\.gz$ ]]; then
            pass "container export name format is $(basename -- "$f")"
        else
            fail "container export name format" "unexpected name $(basename -- "$f")"
        fi
    done
    if [[ "$(basename -- "$profiles_archive")" =~ ^profiles_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}\.tar\.zst$ ]]; then
        pass "profiles archive name format"
    else
        fail "profiles archive name format" "got $(basename -- "$profiles_archive")"
    fi
    if [[ "$(basename -- "$networks_archive")" =~ ^networks_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}\.tar\.zst$ ]]; then
        pass "networks archive name format"
    else
        fail "networks archive name format" "got $(basename -- "$networks_archive")"
    fi
    if [[ "$(basename -- "$database_archive")" =~ ^database_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}\.tar\.zst$ ]]; then
        pass "database archive name format"
    else
        fail "database archive name format" "got $(basename -- "$database_archive")"
    fi

    assert_eq "fake-export-ct-one" "$(cat "$incus_dir/containers"/ct-one_*.tar.gz)" \
        "container ct-one export content preserved"

    if tar -I zstd -tf "$profiles_archive" > "$T/profiles.list" &&
        tar -I zstd -tf "$networks_archive" > "$T/networks.list" &&
        tar -I zstd -tf "$database_archive" > "$T/db.list"; then
        pass "incus archives can be listed with tar -I zstd"
    else
        fail "incus archives can be listed with tar -I zstd"
    fi
    assert_contains "$T/profiles.list" "profiles/default.json" "profiles archive has default profile"
    assert_contains "$T/profiles.list" "profiles/custom.json" "profiles archive has custom profile"
    assert_contains "$T/networks.list" "networks/incusbr0.json" "networks archive has incusbr0"
    assert_contains "$T/networks.list" "networks/br1.json" "networks archive has br1"
    assert_contains "$T/db.list" "database/global.sql" "database archive has global.sql"
    assert_contains "$T/db.list" "database/local.sql" "database archive has local.sql"

    json="$(tar -I zstd -xOf "$profiles_archive" profiles/custom.json 2>/dev/null || true)"
    if [[ "$json" == *'"name": "custom"'* || "$json" == *'"name":"custom"'* ]]; then
        pass "profile JSON contains custom profile metadata"
    else
        fail "profile JSON contains custom profile metadata" "got: $json"
    fi
    sql="$(tar -I zstd -xOf "$database_archive" database/global.sql 2>/dev/null || true)"
    assert_eq "-- global sql dump" "$sql" "global database dump content preserved"
    sql="$(tar -I zstd -xOf "$database_archive" database/local.sql 2>/dev/null || true)"
    assert_eq "-- local sql dump" "$sql" "local database dump content preserved"

    assert_eq "$INCUS_SOCKET" "$(sort -u "$FAKE_INCUS_SOCKET_LOG")" \
        "incus CLI receives configured INCUS_SOCKET"
    assert_contains "$FAKE_INCUS_LOG" "query /1.0/profiles" "profiles API queried via incus"
    assert_contains "$FAKE_INCUS_LOG" "query /1.0/profiles/default" "profile detail queried via incus"
    assert_contains "$FAKE_INCUS_LOG" "query /1.0/networks" "networks API queried via incus"
    assert_contains "$FAKE_INCUS_LOG" "query /1.0/networks/incusbr0" "network detail queried via incus"
    assert_contains "$FAKE_INCUS_LOG" "export ct-one" "incus export called for ct-one"
    assert_contains "$FAKE_INCUS_LOG" "admin sql global .dump" "incus global database dump called"
    assert_contains "$FAKE_INCUS_LOG" "admin sql local .dump" "incus local database dump called"
    assert_no_residue "$TEST_BACKUP_DIR" "no temporary residue after incus backup"
    assert_eq "" "$(find "$incus_dir" -name '.*' -print -quit 2>/dev/null)" \
        "no hidden temporary files left in incus backup directory"

    # Check command for incus.
    RUN_INPUT=""
    run_cli "$out" check incus
    rc=$?
    assert_status 0 "$rc" "check incus succeeds with mock incus"
    assert_contains "$out" "Incus module check passed" "check shows incus check output"

    # A second create with the same timestamp rejects existing archive names.
    local first_datetime
    first_datetime="$(basename -- "$profiles_archive")"
    first_datetime="${first_datetime#profiles_}"
    first_datetime="${first_datetime%.tar.zst}"
    PYTHONPATH="$SRC_DIR" python3 - "$first_datetime" >"$out" 2>&1 </dev/null <<'PY'
import sys

from backup_tools import cli

first_datetime = sys.argv[1]
cli.now_context = lambda: (first_datetime, first_datetime[:7])
raise SystemExit(cli.main(["incus", "create"]))
PY
    rc=$?
    assert_status 1 "$rc" "second incus create rejects existing archive names"
    assert_contains "$out" "Archive already exists" "second incus create reports existing archive"

    # Explicit config validation errors for incus settings.
    cat >> "$TEST_CONFIG" <<'EOF'
unknown = 1
EOF
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 2 "$rc" "unknown incus module setting exits 2"
    assert_contains "$out" "unknown setting(s) in [modules.incus]: unknown" \
        "unknown incus module setting is named"
    write_incus_config
    sed -i 's/^zstd_level = .*/zstd_level = "high"/' "$TEST_CONFIG"
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 2 "$rc" "non-integer incus zstd_level exits 2"
    assert_contains "$out" "must be a non-negative integer" \
        "non-integer incus zstd_level error is reported"

    # Help text for incus.
    "$CLI" incus --help > "$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "incus --help exits 0"
    assert_contains "$out" "Usage: backup-tools incus create" \
        "incus help shows create usage"
    assert_contains "$out" "not encrypted in v1" "incus help documents unencrypted backups"
    assert_not_contains "$out" "backup-tools incus check" "incus help hides direct check action"
    assert_contains "$out" "backup-tools check incus" "incus help points to core check command"
    "$CLI" help incus create > "$T/incus-create-help" 2>&1
    assert_true "help incus create matches incus create --help" cmp -s "$T/incus-create-help" "$out"
    "$CLI" help incus check >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "help incus check is rejected"
    assert_contains "$out" "use 'backup-tools check incus'" \
        "help incus check points to core check"
}

test_incus_absent_and_dry_run() {
    local out rc mnow
    if [[ -n "$(env PATH="$BASE_PATH" command -v incus 2>/dev/null || true)" ]]; then
        skip "incus-absent tests skipped because incus is installed on host PATH"
        return 0
    fi

    # Single module create without incus fails and never asks for sudo.
    init_case t_incus_absent
    out="$T/out"
    write_incus_config
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 1 "$rc" "incus create fails when incus is absent"
    assert_contains "$out" "incus is not installed, but an Incus backup was requested" \
        "missing incus error for single module create"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "missing incus check happens before sudo"
    assert_lock_released "$TEST_BACKUP_DIR" "missing incus failure releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "missing incus failure leaves no residue"

    RUN_INPUT=""
    run_cli "$out" check incus
    rc=$?
    assert_status 1 "$rc" "check incus fails when incus is absent"
    assert_contains "$out" "Command 'incus' is not installed" "check reports missing incus"

    # Dry run succeeds without incus and does not create backup dirs.
    rm -rf -- "$TEST_BACKUP_DIR"
    RUN_INPUT=""
    run_cli "$out" --dry-run incus create
    rc=$?
    assert_status 0 "$rc" "incus dry-run succeeds without incus"
    assert_contains "$out" "Incus: not installed, backup would be skipped" \
        "incus dry-run reports skipped backup"
    assert_true "incus dry-run does not create BACKUP_DIR" test ! -e "$TEST_BACKUP_DIR"

    # Orchestrated with files enabled: files runs, absent incus is skipped.
    init_case t_incus_absent_orch
    out="$T/out"
    mnow="$(date +%Y.%m)"
    printf 'payload\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    write_incus_config '["files", "incus"]'
    sed -i '/^\[modules.incus\]/,$d' "$TEST_CONFIG"
    cat >> "$TEST_CONFIG" <<EOF

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "none"
verify = "never"
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "orchestrated backup succeeds when incus is absent"
    assert_contains "$out" "Incus is not installed; Incus backup skipped" \
        "combined run warns that incus is skipped"
    assert_contains "$out" "files: OK" "combined run reports files success"
    assert_contains "$out" "incus: SKIPPED (not installed)" "combined summary reports incus skipped"
    assert_file_exists "$TEST_BACKUP_DIR/$mnow/files/manifest.txt" \
        "combined run creates files backup despite absent incus"
    assert_no_residue "$TEST_BACKUP_DIR" "combined absent-incus run leaves no residue"

    # Orchestrated incus-only with absent incus is considered success/skipped.
    init_case t_incus_absent_only
    out="$T/out"
    write_incus_config
    RUN_INPUT=""
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "incus-only orchestrated run succeeds when incus is skipped"
    assert_contains "$out" "incus: SKIPPED (not installed)" "incus-only summary reports skipped"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "skipped incus run does not invoke sudo"
}

test_incus_partial_failures() {
    local out rc mnow incus_dir p_archive d_archive
    init_case t_incus_partial
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    write_incus_config
    export FAKE_INCUS_FAIL="export:ct-two profiles:custom"

    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 1 "$rc" "partial incus failure exits 1"
    assert_contains "$out" "Failed to export Incus instance: ct-two" "container export failure is logged"
    assert_contains "$out" "Failed to fetch Incus profile: custom" "profile fetch failure is logged"
    assert_contains "$out" "Incus backup completed with" "incus partial failure summary is logged"
    shopt -s nullglob
    local c_files=("$incus_dir"/containers/ct-*_*.tar.gz)
    local p_files=("$incus_dir"/profiles_*.tar.zst)
    local d_files=("$incus_dir"/database_*.tar.zst)
    shopt -u nullglob
    assert_eq 1 "${#c_files[@]}" "successful container export is kept"
    assert_eq "fake-export-ct-one" "$(cat "${c_files[0]:-/dev/null}")" \
        "kept container export belongs to ct-one"
    assert_file_missing "$incus_dir/containers/ct-two_${mnow}.tar.gz" "no placeholder for failed container"
    if find "$incus_dir/containers" -name '*ct-two*' -print -quit 2>/dev/null | grep -q .; then
        fail "no partial file for failed container export"
    else
        pass "no partial file for failed container export"
    fi
    assert_eq 1 "${#p_files[@]}" "profiles archive still created on partial failure"
    p_archive="${p_files[0]:-/dev/null}"
    if tar -I zstd -tf "$p_archive" > "$T/profiles.partial.list" 2>/dev/null; then
        pass "partial profiles archive is valid"
    else
        fail "partial profiles archive is valid"
    fi
    assert_contains "$T/profiles.partial.list" "profiles/default.json" \
        "partial profiles archive keeps successful profile"
    assert_not_contains "$T/profiles.partial.list" "profiles/custom.json" \
        "partial profiles archive excludes failed profile"
    assert_eq 1 "${#d_files[@]}" "database archive created despite other incus failures"
    d_archive="${d_files[0]:-/dev/null}"
    if tar -I zstd -tf "$d_archive" > "$T/db.partial.list" 2>/dev/null; then
        pass "database archive valid on partial failure"
    else
        fail "database archive valid on partial failure"
    fi
    assert_contains "$T/db.partial.list" "database/global.sql" "partial run database keeps global.sql"
    assert_contains "$T/db.partial.list" "database/local.sql" "partial run database keeps local.sql"
    assert_no_residue "$TEST_BACKUP_DIR" "partial incus failure removes temporary/part files"
    assert_eq "" "$(find "$incus_dir" -name '.*' -print -quit 2>/dev/null)" \
        "no hidden temporary files left after partial incus failure"

    # Combined run with on_error = continue: files still runs, exit status is 1.
    init_case t_incus_partial_combined
    out="$T/out"
    mnow="$(date +%Y.%m)"
    use_incus
    write_incus_config '["incus", "files"]' continue
    cat >> "$TEST_CONFIG" <<EOF

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "none"
verify = "never"
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    printf 'data\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    export FAKE_INCUS_FAIL="export:ct-two"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 1 "$rc" "incus failure with successful files backup exits 1"
    assert_contains "$out" "incus: FAILED (exit 1)" "combined summary reports incus failure"
    assert_contains "$out" "files: OK" "combined summary reports files success"
    local files_dir="$TEST_BACKUP_DIR/$mnow/files"
    assert_eq 1 "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print 2>/dev/null | wc -l)" \
        "files archive created despite incus failure"
    assert_file_exists "$files_dir/manifest.txt" "files manifest created despite incus failure"
    assert_no_residue "$TEST_BACKUP_DIR" "combined failed run leaves no residue"
    unset FAKE_INCUS_FAIL

    # Combined run with on_error = stop: files module is not started.
    init_case t_incus_partial_stop
    out="$T/out"
    mnow="$(date +%Y.%m)"
    use_incus
    write_incus_config '["incus", "files"]' stop
    cat >> "$TEST_CONFIG" <<EOF

[modules.files]
include_list = "$TEST_INCLUDE"
exclude_list = "$TEST_EXCLUDE"
encryption = "none"
verify = "never"
zstd_level = 1
threads = 1
EOF
    export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    printf 'data\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    export FAKE_INCUS_FAIL="export:ct-two"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    unset FAKE_INCUS_FAIL
    assert_status 1 "$rc" "incus failure with on_error=stop exits 1"
    assert_contains "$out" "incus: FAILED (exit 1)" "stop summary reports incus failure"
    assert_not_contains "$out" "files:" "on_error=stop does not run files after failure"
    assert_eq "" "$(find "$TEST_BACKUP_DIR/$mnow/files" -name 'backup_files_*' -print -quit 2>/dev/null)" \
        "on_error=stop creates no files archive"
    assert_no_residue "$TEST_BACKUP_DIR" "on_error=stop failure leaves no residue"

    # Database partial failure: keep successful dump, archive it, return error.
    init_case t_incus_db_partial
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    write_incus_config
    export FAKE_INCUS_FAIL="sql-local"
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 1 "$rc" "partial database dump failure exits 1"
    assert_contains "$out" "Failed to dump Incus local database" "local database failure is logged"
    shopt -s nullglob
    d_files=("$incus_dir"/database_*.tar.zst)
    shopt -u nullglob
    assert_eq 1 "${#d_files[@]}" "database archive created with available dump"
    d_archive="${d_files[0]:-/dev/null}"
    if tar -I zstd -tf "$d_archive" > "$T/db.partial2.list" 2>/dev/null; then
        pass "partial database archive is valid"
    else
        fail "partial database archive is valid"
    fi
    assert_contains "$T/db.partial2.list" "database/global.sql" "partial database archive keeps global.sql"
    assert_not_contains "$T/db.partial2.list" "database/local.sql" \
        "partial database archive does not contain failed local dump"
    assert_no_residue "$TEST_BACKUP_DIR" "database partial failure cleans temporary files"

    # Instance list failure: continue with profiles/networks/database.
    init_case t_incus_list_fail
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    write_incus_config
    export FAKE_INCUS_FAIL="list"
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    unset FAKE_INCUS_FAIL
    assert_status 1 "$rc" "instance list failure exits 1"
    assert_contains "$out" "Failed to get Incus instance list" "instance list failure is logged"
    assert_eq 1 "$(find "$incus_dir" -maxdepth 1 -name 'profiles_*.tar.zst' -print 2>/dev/null | wc -l)" \
        "profiles archive still created after instance list failure"
    assert_eq 1 "$(find "$incus_dir" -maxdepth 1 -name 'database_*.tar.zst' -print 2>/dev/null | wc -l)" \
        "database archive still created after instance list failure"
    assert_no_residue "$TEST_BACKUP_DIR" "instance list failure cleans temporary files"

    # Malformed JSON response is detected without jq.
    init_case t_incus_bad_json
    out="$T/out"
    use_incus
    write_incus_config
    rm -f -- "$T/bin/incus"
    cat > "$T/bin/incus" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "query" && "\${2:-}" == "/1.0/profiles" ]]; then
    printf 'not-json\n'
    exit 0
fi
exec "$MOCKS/incus" "\$@"
EOF
    chmod +x "$T/bin/incus"
    RUN_INPUT=""
    run_cli "$out" incus create
    rc=$?
    assert_status 1 "$rc" "malformed incus JSON response exits 1"
    assert_contains "$out" "Failed to parse Incus profiles list response" \
        "malformed JSON response is reported"
    assert_eq 1 "$(find "$TEST_BACKUP_DIR/$(date +%Y.%m)/incus" -maxdepth 1 -name 'database_*.tar.zst' -print 2>/dev/null | wc -l)" \
        "database archive still created after malformed profiles JSON"
    assert_no_residue "$TEST_BACKUP_DIR" "malformed JSON failure cleans temporary files"
}

test_signals_create_and_incus() {
    local out rc marker mnow
    # SIGINT during incus create.
    init_case t_signal_incus
    out="$T/out"
    marker="$T/hang.marker"
    : > "$T/input"
    use_incus
    write_incus_config
    export FAKE_INCUS_HANG_MARKER="$marker"
    export FAKE_INCUS_HANG_MATCH="export"
    export FAKE_INCUS_HANG_SECONDS=30
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" incus create)"
    unset FAKE_INCUS_HANG_MARKER FAKE_INCUS_HANG_MATCH FAKE_INCUS_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during incus backup exits 130"
    assert_contains "$out" "cleaning up" "SIGINT cleanup is logged during incus backup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during incus backup logs cleanup once"
    assert_lock_released "$TEST_BACKUP_DIR" \
        "SIGINT during incus backup releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" \
        "SIGINT during incus backup removes temporary files"

    # SIGINT during files create.
    init_case t_signal_files
    out="$T/out"
    mnow="$(date +%Y.%m)"
    marker="$T/hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    printf 'data\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_SECONDS=30
    rm -f -- "$TEST_SUDO_AUTH"
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" files create)"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during files backup exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT cleanup is logged during files backup"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during files backup logs cleanup once"
    assert_lock_released "$TEST_BACKUP_DIR" \
        "SIGINT during files backup releases lock"
    assert_file_missing "$TEST_BACKUP_DIR/$mnow/files/manifest.txt" \
        "SIGINT during files backup does not create manifest"
    assert_no_residue "$TEST_BACKUP_DIR" \
        "SIGINT during files backup removes temporary and part files"

    # A signal sent only to the CLI PID is forwarded to the Bash payload.
    init_case t_signal_files_pid
    out="$T/out"
    mnow="$(date +%Y.%m)"
    marker="$T/hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    printf 'data\n' > "$T/data/f.txt"
    printf '%s\n' "$T/data/f.txt" > "$TEST_INCLUDE"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_SECONDS=30
    export SIGINT_TO_PID=1
    rc="$(run_cli_with_sigint "$out" "$marker" "$T/input" files create)"
    unset SIGINT_TO_PID FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "PID-targeted SIGINT during files backup exits 130"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "PID-targeted SIGINT during files backup logs cleanup once"
    assert_lock_released "$TEST_BACKUP_DIR" \
        "PID-targeted SIGINT during files backup releases lock"
    assert_file_missing "$TEST_BACKUP_DIR/$mnow/files/manifest.txt" \
        "PID-targeted SIGINT during files backup does not create manifest"
    assert_no_residue "$TEST_BACKUP_DIR" \
        "PID-targeted SIGINT during files backup removes temporary and part files"
}
test_privileges_and_sudo() {
    local out rc mnow files_dir archive bad_sudo nosudo_bin
    init_case t_priv_sudo
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    printf 'privilege-payload\n' > "$T/data/priv.txt"
    printf '%s\n' "$T/data/priv.txt" > "$TEST_INCLUDE"
    write_files_config none auto

    # Dry-run must not touch sudo or ask for a password.
    : > "$TEST_SUDO_LOG"
    RUN_INPUT=""
    run_cli "$out" --dry-run files create
    rc=$?
    assert_status 0 "$rc" "privileges: dry-run succeeds without password"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "privileges: dry-run makes no sudo calls"
    assert_not_contains "$out" "Password for sudo:" "privileges: dry-run does not prompt for a password"

    # Wrong sudo password fails in the core before the module runs.
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    export FAKE_SUDO_PASSWORD="correct-password"
    RUN_INPUT="wrong-password"
    run_files_create "$out"
    rc=$?
    export FAKE_SUDO_PASSWORD="$PASSWORD"
    assert_status 2 "$rc" "privileges: wrong sudo password exits 2"
    assert_contains "$out" "Wrong sudo password" "privileges: wrong password error is reported"
    assert_eq "" "$(find "$files_dir" -name 'backup_files_*' -print -quit 2>/dev/null || true)" \
        "privileges: wrong password creates no archive"
    assert_lock_released "$TEST_BACKUP_DIR" "privileges: wrong password releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "privileges: wrong password leaves no staging residue"

    # Empty password and EOF are rejected cleanly.
    rm -f -- "$TEST_SUDO_AUTH"
    RUN_INPUT=""
    run_files_create "$out"
    rc=$?
    assert_status 2 "$rc" "privileges: empty password exits 2"
    assert_contains "$out" "Empty password is not allowed" "privileges: empty password error is reported"
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    "$CLI" files create </dev/null >"$out" 2>&1
    rc=$?
    assert_status 2 "$rc" "privileges: EOF on password prompt exits 2"
    assert_contains "$out" "Password input failed (timeout, EOF or Ctrl+D)" \
        "privileges: EOF password error is reported"

    # Non-interactive mode without cached credentials never prompts.
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" --non-interactive files create
    rc=$?
    assert_status 2 "$rc" "privileges: non-interactive without credentials exits 2"
    assert_contains "$out" "sudo requires a password, but non-interactive mode is enabled" \
        "privileges: non-interactive error is reported"
    assert_not_contains "$out" "Password for sudo:" "privileges: non-interactive mode does not prompt"
    if grep -Fq -- "--stdin" "$TEST_SUDO_LOG"; then
        fail "privileges: non-interactive mode does not validate a password"
    else
        pass "privileges: non-interactive mode does not validate a password"
    fi
    assert_eq "" "$(find "$files_dir" -name 'backup_files_*' -print -quit 2>/dev/null || true)" \
        "privileges: non-interactive failure creates no archive"

    # With cached sudo credentials non-interactive mode works without a prompt.
    : > "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT=""
    run_cli "$out" --non-interactive files create
    rc=$?
    assert_status 0 "$rc" "privileges: non-interactive with cached credentials succeeds"
    assert_not_contains "$out" "Password for sudo:" "privileges: cached credentials avoid prompting"
    assert_not_contains "$out" "[sudo] password" "privileges: module sudo never prompts"
    archive="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst' -print -quit)"
    assert_file_exists "$archive" "privileges: non-interactive cached run creates archive"
    assert_contains "$out" "files: OK" "privileges: single-module create shows summary"

    # Interactive run prompts exactly once; every module sudo call is non-interactive.
    init_case t_priv_once
    out="$T/out"
    printf 'once-payload\n' > "$T/data/once.txt"
    printf '%s\n' "$T/data/once.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "privileges: interactive create succeeds"
    assert_eq 1 "$(grep -a -Fc 'Password for sudo:' "$out" || true)" \
        "privileges: interactive create asks for sudo password exactly once"
    assert_not_contains "$out" "[sudo] password" "privileges: module does not show a second sudo prompt"
    assert_eq 1 "$(grep -c -- '--stdin --prompt= --validate' "$TEST_SUDO_LOG" || true)" \
        "privileges: core validates the sudo password exactly once"
    bad_sudo="$(grep -v -E '^(--non-interactive|--stdin) ' "$TEST_SUDO_LOG" || true)"
    assert_eq "" "$bad_sudo" "privileges: all sudo calls are core validation or non-interactive"
    assert_contains "$TEST_SUDO_LOG" "--non-interactive -- bash -c" \
        "privileges: module privileged tar runs non-interactively"
    assert_contains "$TEST_SUDO_LOG" "compgen -G" \
        "privileges: include patterns are expanded via sudo"
    assert_lock_released "$TEST_BACKUP_DIR" "privileges: successful create releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "privileges: successful create leaves no residue"

    # Missing sudo binary is reported by the core before module execution.
    if [[ "$(id -u)" != "0" ]]; then
        init_case t_priv_nosudo
        out="$T/out"
        printf 'x\n' > "$T/data/x.txt"
        printf '%s\n' "$T/data/x.txt" > "$TEST_INCLUDE"
        write_files_config none auto
        nosudo_bin="$T/no-sudo-bin"
        mkdir -p "$nosudo_bin"
        ln -s "$(command -v python3)" "$nosudo_bin/python3"
        PATH="$nosudo_bin" RUN_INPUT="$PASSWORD" "$CLI" files create >"$out" 2>&1
        rc=$?
        assert_status 2 "$rc" "privileges: missing sudo exits 2"
        assert_contains "$out" "Command 'sudo' is not installed" "privileges: missing sudo error is reported"
        assert_no_residue "$TEST_BACKUP_DIR" "privileges: missing sudo leaves no residue"
    else
        skip "privileges: missing sudo check skipped when running as root"
    fi
}

test_terminal_logging_and_progress() {
    local out rc mnow files_dir D image mksq_pty_log dd_pty_log tar_pty_log
    init_case t_terminal_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'payload\n' > "$D/plain.txt"
    printf '%s\n' "$D/plain.txt" > "$TEST_INCLUDE"

    # Non-TTY output has no colors, no progress line and no carriage returns.
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "terminal: non-TTY files create succeeds"
    assert_not_contains "$out" $'\033[' "terminal: non-TTY output has no ANSI escapes"
    assert_not_contains "$out" $'\r' "terminal: non-TTY output has no carriage returns"
    assert_not_contains "$out" "Archiving:" "terminal: non-TTY output has no progress label"

    # Interactive PTY run: colored logs, one password prompt, live tar progress.
    init_case t_terminal_pty
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    local file_abs="$D/pty-file.txt" pty_dir="$D/pty-dir"
    printf 'pty-payload\n' > "$file_abs"
    mkdir -p -- "$pty_dir"
    printf 'nested\n' > "$pty_dir/nested.txt"
    printf '%s\n%s\n%s\n' "$file_abs" "$pty_dir" "$D/missing-warn.txt" > "$TEST_INCLUDE"
    rm -f -- "$TEST_SUDO_AUTH"

    rc="$(run_in_pty "$out" "$PASSWORD" "$CLI" files create)"
    assert_status 0 "$rc" "terminal: interactive PTY files create succeeds"
    assert_not_contains "$out" "Directory is new" \
        "terminal: PTY full create does not report new-directory warnings"
    assert_eq 1 "$(grep -a -Fc 'Password for sudo:' "$out" || true)" \
        "terminal: PTY create asks for sudo password once"
    assert_not_contains "$out" "$PASSWORD" "terminal: PTY sudo prompt does not echo password"
    assert_eq 1 "$(grep -a -Fc 'Using GPG key:' "$out" || true)" \
        "terminal: PTY create resolves the GPG key once"
    assert_contains "$out" $'\033[1;32m[INFO]\033[0m' "terminal: interactive INFO log is colored green"
    assert_contains "$out" $'\033[1;33m[WARN]\033[0m' "terminal: interactive WARN log is colored yellow"
    assert_contains "$out" "Archiving:" "terminal: interactive create shows tar progress label"
    assert_contains "$out" "$file_abs" "terminal: interactive tar progress shows current filename"
    assert_contains "$out" $'\r' "terminal: interactive progress uses carriage returns"
    assert_file_exists "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.tar.zst.gpg' -print -quit)" \
        "terminal: PTY create creates encrypted archive"
    assert_no_residue "$TEST_BACKUP_DIR" "terminal: PTY create leaves no temp FIFO residue"

    # Add an incremental archive so repack shows bars for both full and inc.
    sleep 1
    printf 'pty-incremental\n' > "$D/pty-inc.txt"
    printf '%s\n' "$D/pty-inc.txt" >> "$TEST_INCLUDE"
    out="$T/pty-inc-out"
    rc="$(run_in_pty "$out" "" "$CLI" files create)"
    assert_status 0 "$rc" "terminal: interactive PTY incremental create succeeds"
    assert_contains "$out" "Creating inc files backup:" \
        "terminal: PTY incremental create creates an incremental archive"
    assert_file_exists "$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_inc.tar.zst.gpg' -print -quit)" \
        "terminal: PTY incremental archive exists"

    # Interactive repack also prompts once and shows extraction bars for both
    # archives, SquashFS build progress and LUKS2 write progress.
    out="$T/repack-out"
    mksq_pty_log="$T/mksquashfs-pty.args"
    dd_pty_log="$T/dd-pty.args"
    tar_pty_log="$T/tar-pty.args"
    cat > "$T/bin/mksquashfs" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$mksq_pty_log"
exec "$REAL_MKSQUASHFS" "\$@"
EOF
    chmod +x "$T/bin/mksquashfs"
    cat > "$T/bin/dd" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dd_pty_log"
exec "$REAL_DD" "\$@"
EOF
    chmod +x "$T/bin/dd"
    cat > "$T/bin/tar" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tar_pty_log"
exec "$REAL_TAR" "\$@"
EOF
    chmod +x "$T/bin/tar"
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    export PTY_COLS=120
    rc="$(run_in_pty "$out" "$PASSWORD" "$CLI" files repack "$files_dir")"
    unset PTY_COLS
    rm -f -- "$T/bin/mksquashfs" "$T/bin/dd" "$T/bin/tar"
    assert_status 0 "$rc" "terminal: interactive PTY repack succeeds"
    assert_eq 1 "$(grep -a -Fc 'Password for sudo:' "$out" || true)" \
        "terminal: PTY repack asks for sudo password once"
    assert_not_contains "$out" "$PASSWORD" "terminal: PTY repack does not echo password"
    assert_eq 1 "$(grep -a -Fc 'Using GPG key:' "$out" || true)" \
        "terminal: PTY repack resolves the GPG key once"
    assert_not_contains "$out" "Extracting:" \
        "terminal: interactive repack no longer shows per-file extraction progress"
    assert_true "terminal: interactive repack shows full archive extraction progress bar" \
        grep -aqE 'Extracting full:.*\[(■|·)+\] [0-9]+%' "$out"
    assert_true "terminal: interactive repack shows incremental archive extraction progress bar" \
        grep -aqE 'Extracting inc:.*\[(■|·)+\] [0-9]+%' "$out"
    assert_contains "$out" "Building SquashFS filesystem for: backup_files_" \
        "terminal: interactive repack logs SquashFS build stage"
    assert_contains "$out" "Creating LUKS2 container for: ${files_dir}/backup_files_" \
        "terminal: interactive repack logs LUKS2 container stage"
    assert_contains "$out" "Writing SquashFS into LUKS2 container..." \
        "terminal: interactive repack logs LUKS2 write stage"
    assert_true "terminal: interactive repack shows SquashFS progress bar" \
        grep -aqE 'Building SquashFS filesystem:.*\[(■|·)+\] [0-9]+%' "$out"
    assert_true "terminal: interactive repack shows LUKS2 write progress bar" \
        grep -aqE 'Writing SquashFS into LUKS2 container:.*\[(■|·)+\] [0-9]+%' "$out"
    assert_true "terminal: repack progress bars span the terminal width with a right margin" \
        python3 - "$out" 120 <<'PY'
import re
import sys

raw = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
width = int(sys.argv[2])
plain = re.sub(r"\x1b\[[0-9;]*m", "", raw)
bars = []
for line in re.split(r"[\r\n]", plain):
    line = line.replace("\x1b[2K", "")
    match = re.search(
        r"((?:Extracting (?:full|inc)|Building SquashFS filesystem|"
        r"Writing SquashFS into LUKS2 container): \[[■·]+\] [0-9]+%)",
        line,
    )
    if match:
        bars.append(match.group(1))
if not bars:
    raise SystemExit("no progress bars found")
expected = width - 3
if max(len(bar) for bar in bars) != expected:
    raise SystemExit(f"expected a {expected}-column bar, got {max(len(bar) for bar in bars)}")
if any(len(bar) > expected for bar in bars):
    raise SystemExit("progress bar exceeds the terminal width margin")
PY
    assert_contains "$mksq_pty_log" "-percentage" \
        "terminal: interactive repack requests mksquashfs percentages"
    assert_contains "$mksq_pty_log" "-quiet" \
        "terminal: interactive repack quiets mksquashfs banner"
    assert_not_contains "$mksq_pty_log" "-no-progress" \
        "terminal: interactive repack does not disable mksquashfs progress"
    assert_contains "$TEST_SUDO_LOG" "status=progress" \
        "terminal: interactive repack requests dd progress"
    assert_not_contains "$TEST_SUDO_LOG" "status=none" \
        "terminal: interactive repack does not disable dd progress"
    assert_true "terminal: interactive repack streams full archive with dd progress" \
        grep -Eq 'backup_files_[^ ]*_full\.tar\.zst\.gpg .*status=progress' "$dd_pty_log"
    assert_true "terminal: interactive repack streams incremental archive with dd progress" \
        grep -Eq 'backup_files_[^ ]*_inc\.tar\.zst\.gpg .*status=progress' "$dd_pty_log"
    assert_not_contains "$dd_pty_log" "status=none" \
        "terminal: interactive repack does not disable extraction or LUKS dd progress"
    assert_contains "$tar_pty_log" "-xpf -" \
        "terminal: interactive repack extracts archives with tar"
    assert_not_contains "$tar_pty_log" "--verbose" \
        "terminal: interactive repack does not use verbose tar extraction progress"
    assert_not_contains "$tar_pty_log" "--index-file" \
        "terminal: interactive repack does not use tar index-file progress"
    assert_contains "$out" $'\033[1;32m[INFO]\033[0m' "terminal: interactive repack INFO is colored green"
    assert_contains "$out" $'\r' "terminal: interactive repack progress uses carriage returns"
    assert_no_residue "$TEST_BACKUP_DIR" "terminal: PTY repack leaves no temp FIFO residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "terminal: PTY repack leaves no LUKS mapper"
    image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
    assert_file_exists "$image" "terminal: PTY repack creates SquashFS/LUKS image"

    # ERROR logging is red in a terminal; NO_COLOR disables colors.
    out="$T/out-error"
    rc="$(run_in_pty "$out" "" "$CLI" files create --bogus)"
    assert_status 2 "$rc" "terminal: invalid option exits 2 in terminal"
    assert_contains "$out" $'\033[1;31m[ERROR]\033[0m' "terminal: interactive ERROR log is colored red"
    out="$T/out-nocolor"
    rc="$(run_in_pty "$out" "" env NO_COLOR=1 "$CLI" files create --bogus)"
    assert_status 2 "$rc" "terminal: NO_COLOR invalid option still exits 2"
    assert_not_contains "$out" $'\033[' "terminal: NO_COLOR disables ANSI escapes in terminal"
}

test_progress_bar_terminal_width() {
    # Render one-, two-, and three-digit percentages at 100 columns, resize the
    # PTY to 60, render again without restarting progress; each bar fills the
    # remaining width with a 3-column right margin and tracks terminal resizes.
    assert_true "progress bars align to terminal width and right margin for all percentages" \
        python3 - "$SRC_DIR/modules/files/lib/common.sh" <<'PY'
import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time

common_sh = sys.argv[1]
before = [0, 5, 9, 14, 99, 100]
after = [5, 14, 100]

def render_cmds(percents):
    return "".join(
        f'progress_bar_render "Resize" {percent}; printf "\\n" >&"$LOG_STDERR_FD"; '
        for percent in percents
    )

master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
script = (
    'export BACKUP_TOOLS_MODULE_DIR=test NO_COLOR=1; '
    'source "$1"; '
    + render_cmds(before)
    + 'printf "ready\\n" >&"$LOG_STDERR_FD"; '
    'read -r _; '
    + render_cmds(after)
)
proc = subprocess.Popen(
    ["bash", "-c", script, "bash", common_sh],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    close_fds=True,
    start_new_session=True,
)
buf = bytearray()
resized = False
deadline = time.time() + 10
while True:
    if time.time() > deadline:
        proc.kill()
        break
    ready, _, _ = select.select([master], [], [], 0.1)
    if ready:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf.extend(chunk)
        if not resized and b"ready" in buf:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 60, 0, 0))
            os.write(master, b"\n")
            resized = True
    elif proc.poll() is not None:
        break
try:
    proc.wait(timeout=5)
except subprocess.TimeoutExpired:
    proc.kill()
    proc.wait()
os.close(master)
os.close(slave)
plain = re.sub(r"\x1b\[[0-9;]*m", "", buf.decode("utf-8", "replace"))
matches = list(re.finditer(r"Resize: \[([■·]+)\] ([0-9]+)%", plain))
expected = [
    (width, percent)
    for width, percents in ((100, before), (60, after))
    for percent in percents
]
if len(matches) != len(expected):
    raise SystemExit(f"expected {len(expected)} rendered bars, got {len(matches)}")
for match, (width, percent) in zip(matches, expected):
    if int(match.group(2)) != percent:
        raise SystemExit(f"expected {percent}%, got {match.group(2)}%")
    line = match.group(0)
    if len(line) != width - 3:
        raise SystemExit(
            f"{percent}% at width {width}: expected {width - 3} visible columns, got {len(line)}"
        )
    bar = match.group(1)
    percent_text = f"{percent}%"
    bar_width = width - len("Resize") - len(percent_text) - 8
    filled = percent * bar_width // 100
    expected_bar = "■" * filled + "·" * (bar_width - filled)
    if bar != expected_bar:
        raise SystemExit(
            f"{percent}% at width {width}: expected bar {expected_bar!r}, got {bar!r}"
        )
PY
}

test_summary_formatting() {
    assert_true "files summary size formatter matches Python formatting rules" \
        python3 - "$SRC_DIR/modules/files/lib/common.sh" "$SRC_DIR" <<'PY'
import subprocess
import sys

common_sh, src_dir = sys.argv[1:3]
sys.path.insert(0, src_dir)
from backup_tools.formatting import format_size

values = [0, 512, 1024, 1536, 47638024, 104857600, 6422195277, 141 * 1024 ** 2]
script = (
    'export BACKUP_TOOLS_MODULE_DIR=test; source "$1"; shift; '
    'for value in "$@"; do format_size "$value"; printf "\\n"; done'
)
proc = subprocess.run(
    ["bash", "-c", script, "bash", common_sh, *[str(value) for value in values]],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    check=False,
)
if proc.returncode != 0:
    raise SystemExit(f"bash formatter failed: {proc.stderr}")
actual = proc.stdout.splitlines()
expected = [format_size(value) for value in values]
if actual != expected:
    raise SystemExit(f"formatter mismatch: actual={actual!r} expected={expected!r}")
PY
}

test_sigint_clears_progress_before_warn() {
    local out rc mnow files_dir D
    init_case t_sigint_progress_warn
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    D="$T/data"
    printf 'sigint-progress-v1\n' > "$D/progress.txt"
    printf '%s\n' "$D/progress.txt" > "$TEST_INCLUDE"
    write_files_config none auto
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "SIGINT progress warning setup full backup succeeds"
    sleep 1
    printf 'sigint-progress-inc\n' > "$D/progress-inc.txt"
    printf '%s\n%s\n' "$D/progress.txt" "$D/progress-inc.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "SIGINT progress warning setup incremental backup succeeds"

    # Interrupt during extraction after the progress bar is visible.
    cat > "$T/bin/dd" <<'EOF'
#!/usr/bin/env bash
exec sleep 30
EOF
    chmod +x "$T/bin/dd"
    out="$T/sigint-out"
    export PTY_SIGINT_AFTER="Extracting full: ["
    rc="$(run_in_pty "$out" "" env NO_COLOR=1 "$CLI" files repack "$files_dir")"
    unset PTY_SIGINT_AFTER
    rm -f -- "$T/bin/dd"
    assert_status 130 "$rc" "SIGINT during interactive repack extraction exits 130"
    assert_true "SIGINT during interactive repack shows extraction progress before interrupt" \
        grep -aqE 'Extracting full:.*\[(■|·)+\] [0-9]+%' "$out"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during interactive repack logs cleanup"
    assert_eq 1 "$(grep -a -Fc 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "SIGINT during interactive repack logs cleanup once"
    assert_true "SIGINT warning starts on a fresh line after clearing progress" \
        python3 - "$out" <<'PY'
import re
import sys

raw = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
plain = re.sub(r"\x1b\[[0-9;]*m", "", raw)
for part in re.split(r"[\r\n]", plain):
    line = part.replace("\x1b[2K", "")
    if re.search(r"Extracting full: \[[■·]+\] [0-9]+%", line) and "Interrupted by SIGINT" in line:
        raise SystemExit("progress bar and WARN share a line")
if "Interrupted by SIGINT; cleaning up" not in plain:
    raise SystemExit("missing WARN")
PY
    assert_no_residue "$TEST_BACKUP_DIR" "SIGINT during interactive repack removes staging"
}

test_multi_module_orchestration() {
    local out rc id supports line1 line2 line3 line4 staging1 staging2
    local marker rc_sig
    init_case t_orchestration
    out="$T/out"
    mkdir -p "$T/modules"

    # Build two Python probe modules with different --full support.
    for id in alpha beta; do
        if [[ "$id" == "alpha" ]]; then supports=True; else supports=False; fi
        mkdir -p "$T/modules/$id"
        cat > "$T/modules/$id/module.py" <<PY
from __future__ import annotations

import fcntl
import os
import time
from collections.abc import Sequence
from pathlib import Path

from backup_tools.api import BackupModule, ModuleResult, ModuleUsageError, action

MODULE_ID = "$id"
SUPPORTS_FULL = $supports


def _lock_blocked(path: str) -> bool:

    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def _create(module: BackupModule, args: Sequence[str], full: bool) -> ModuleResult:

    if args:
        raise ModuleUsageError(f"{MODULE_ID} create accepts no arguments")
    ctx = module.context
    lock = "yes" if _lock_blocked(ctx.backup_dir) else "no"
    staging = str(ctx.staging_dir) if ctx.staging_dir else ""
    staging_ok = "yes" if ctx.staging_dir and ctx.staging_dir.is_dir() else "no"
    with open(os.environ["PROBE_ORDER"], "a", encoding="utf-8") as handle:
        handle.write(
            f"{MODULE_ID} action=create full={int(full)} dry={int(ctx.dry_run)} "
            f"lock={lock} staging_ok={staging_ok} staging={staging}\n"
        )
    if os.environ.get("PROBE_HANG_ID") == MODULE_ID:
        Path(os.environ["PROBE_HANG_MARKER"]).touch()
        time.sleep(30)
    if os.environ.get("PROBE_FAIL_ID") == MODULE_ID:
        code = int(os.environ.get("PROBE_FAIL_EXIT", "0") or 0)
        return ModuleResult(ok=False, summary=f"{MODULE_ID} forced failure (exit {code})", exit_code=code)
    return ModuleResult(ok=True, summary=f"{MODULE_ID} ok")


class ProbeModule(BackupModule):
    id = MODULE_ID
    version = "0.11.0"
    description = "Probe module $id"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        if args:
            raise ModuleUsageError(f"{MODULE_ID} check accepts no arguments")
        return ModuleResult(ok=True, summary=f"{MODULE_ID} check ok")

    if SUPPORTS_FULL:
        @action(lock=True)
        def create(self, args: Sequence[str], *, full: bool = False) -> ModuleResult:

            return _create(self, args, full)
    else:
        @action(lock=True)
        def create(self, args: Sequence[str]) -> ModuleResult:

            return _create(self, args, False)
PY
    done
    export BACKUP_TOOLS_MODULES_DIR="$T/modules"
    export PROBE_ORDER="$T/order.log"
    : > "$PROBE_ORDER"

    write_probe_config() {
        local modules="$1" on_error="${2:-continue}" backup_dir="${3:-$TEST_BACKUP_DIR}"
        cat > "$TEST_CONFIG" <<EOF
[general]
backup_dir = "$backup_dir"
min_free_mb = 0
modules = $modules
on_error = "$on_error"
EOF
        export BACKUP_TOOLS_CONFIG="$TEST_CONFIG"
    }
    probe_field() {
        local line="$1" key="$2"
        printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p"
    }

    # Configured order is preserved; --full reaches supporting modules only.
    write_probe_config '["alpha", "beta"]' continue
    : > "$PROBE_ORDER"
    RUN_INPUT=""
    run_create "$out" --full
    rc=$?
    assert_status 0 "$rc" "orchestration: all-success create exits 0"
    assert_eq 2 "$(wc -l < "$PROBE_ORDER")" "orchestration: both modules executed"
    line1="$(sed -n '1p' "$PROBE_ORDER")"
    line2="$(sed -n '2p' "$PROBE_ORDER")"
    assert_eq "alpha" "$(printf '%s\n' "$line1" | awk '{print $1}')" \
        "orchestration: first module matches configured order"
    assert_eq "beta" "$(printf '%s\n' "$line2" | awk '{print $1}')" \
        "orchestration: second module matches configured order"
    assert_eq "1" "$(probe_field "$line1" full)" "orchestration: --full forwarded to supporting module"
    assert_eq "0" "$(probe_field "$line2" full)" "orchestration: --full filtered for non-supporting module"
    assert_eq "0" "$(probe_field "$line1" dry)" "orchestration: real run passes dry=0"
    assert_eq "yes" "$(probe_field "$line1" lock)" "orchestration: first module sees shared lock"
    assert_eq "yes" "$(probe_field "$line2" lock)" "orchestration: second module sees shared lock"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "orchestration: no lock file is created"
    assert_eq "yes" "$(probe_field "$line1" staging_ok)" "orchestration: first module sees staging dir"
    assert_eq "yes" "$(probe_field "$line2" staging_ok)" "orchestration: second module sees staging dir"
    staging1="$(probe_field "$line1" staging)"
    staging2="$(probe_field "$line2" staging)"
    assert_eq "$staging1" "$staging2" "orchestration: modules share the same staging directory"
    if [[ -n "$staging1" && ! -e "$staging1" ]]; then
        pass "orchestration: staging directory is cleaned after run"
    else
        fail "orchestration: staging directory is cleaned after run" "staging=$staging1"
    fi
    assert_lock_released "$TEST_BACKUP_DIR" "orchestration: lock released after run"
    assert_no_residue "$TEST_BACKUP_DIR" "orchestration: succeeded run leaves no residue"
    assert_contains "$out" "alpha: OK - alpha ok" "orchestration: summary reports alpha success"
    assert_contains "$out" "beta: OK - beta ok" "orchestration: summary reports beta success"
    local alpha_summary_line beta_summary_line
    alpha_summary_line="$(grep -n 'alpha: OK' "$out" | head -1 | cut -d: -f1)"
    beta_summary_line="$(grep -n 'beta: OK' "$out" | head -1 | cut -d: -f1)"
    if [[ -n "$alpha_summary_line" && -n "$beta_summary_line" ]] &&
        ((alpha_summary_line < beta_summary_line)); then
        pass "orchestration: summary follows module order"
    else
        fail "orchestration: summary follows module order" \
            "alpha=$alpha_summary_line beta=$beta_summary_line"
    fi

    # Reversing the configured list reverses execution order.
    write_probe_config '["beta", "alpha"]' continue
    : > "$PROBE_ORDER"
    RUN_INPUT=""
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "orchestration: reversed module order succeeds"
    assert_eq "beta" "$(sed -n '1p' "$PROBE_ORDER" | awk '{print $1}')" \
        "orchestration: reversed config starts with beta"
    assert_eq "alpha" "$(sed -n '2p' "$PROBE_ORDER" | awk '{print $1}')" \
        "orchestration: reversed config continues with alpha"

    # Dry-run passes through without lock, staging directory or BACKUP_DIR creation.
    write_probe_config '["alpha", "beta"]' continue "$T/dry-backup"
    : > "$PROBE_ORDER"
    RUN_INPUT=""
    run_cli "$out" --dry-run create --full
    rc=$?
    assert_status 0 "$rc" "orchestration: dry-run succeeds"
    line1="$(sed -n '1p' "$PROBE_ORDER")"
    line2="$(sed -n '2p' "$PROBE_ORDER")"
    assert_eq "1" "$(probe_field "$line1" full)" "orchestration: dry-run forwards --full to supporting module"
    assert_eq "0" "$(probe_field "$line2" full)" "orchestration: dry-run filters --full"
    assert_eq "1" "$(probe_field "$line1" dry)" "orchestration: dry-run sets dry=1"
    assert_eq "no" "$(probe_field "$line1" lock)" "orchestration: dry-run holds no lock"
    assert_eq "no" "$(probe_field "$line1" staging_ok)" "orchestration: dry-run creates no staging dir"
    assert_true "orchestration: dry-run does not create BACKUP_DIR" test ! -e "$T/dry-backup"

    # on_error=continue runs remaining modules, exits 1 for logical failure.
    write_probe_config '["alpha", "beta"]' continue
    : > "$PROBE_ORDER"
    export PROBE_FAIL_ID=alpha
    RUN_INPUT=""
    run_create "$out"
    rc=$?
    unset PROBE_FAIL_ID
    assert_status 1 "$rc" "orchestration: on_error=continue module failure exits 1"
    assert_eq 2 "$(wc -l < "$PROBE_ORDER")" "orchestration: continue runs module after failure"
    assert_contains "$out" "alpha: FAILED" "orchestration: continue summary reports failed module"
    assert_contains "$out" "beta: OK - beta ok" "orchestration: continue summary reports later success"
    assert_lock_released "$TEST_BACKUP_DIR" "orchestration: failed continue run releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "orchestration: failed continue run cleans staging"

    # on_error=stop skips remaining modules after failure.
    write_probe_config '["alpha", "beta"]' stop
    : > "$PROBE_ORDER"
    export PROBE_FAIL_ID=alpha
    RUN_INPUT=""
    run_create "$out"
    rc=$?
    unset PROBE_FAIL_ID
    assert_status 1 "$rc" "orchestration: on_error=stop failure exits 1"
    assert_eq 1 "$(wc -l < "$PROBE_ORDER")" "orchestration: stop does not start later modules"
    assert_contains "$out" "alpha: FAILED" "orchestration: stop summary reports failure"
    assert_not_contains "$out" "beta:" "orchestration: stop summary omits unstarted module"
    assert_lock_released "$TEST_BACKUP_DIR" "orchestration: stop failure releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "orchestration: stop failure cleans staging"

    # A module exiting 2 is still a module failure (orchestrated exit 1).
    write_probe_config '["alpha", "beta"]' continue
    : > "$PROBE_ORDER"
    export PROBE_FAIL_ID=alpha PROBE_FAIL_EXIT=2
    RUN_INPUT=""
    run_create "$out"
    rc=$?
    unset PROBE_FAIL_ID PROBE_FAIL_EXIT
    assert_status 1 "$rc" "orchestration: module exit 2 maps to overall exit 1"
    assert_contains "$out" "alpha: FAILED (exit 2)" "orchestration: summary preserves module exit details"

    # --full with no supporting modules is a usage error before any module runs.
    write_probe_config '["beta"]' continue
    : > "$PROBE_ORDER"
    RUN_INPUT=""
    run_create "$out" --full
    rc=$?
    assert_status 2 "$rc" "orchestration: --full without supporting modules exits 2"
    assert_contains "$out" "Option --full is not supported by any enabled module" \
        "orchestration: unsupported --full error is reported"
    assert_eq "" "$(cat "$PROBE_ORDER")" "orchestration: unsupported --full starts no modules"
    assert_lock_released "$TEST_BACKUP_DIR" "orchestration: unsupported --full leaves BACKUP_DIR unlocked"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "orchestration: unsupported --full creates no lock file"
    assert_no_residue "$TEST_BACKUP_DIR" "orchestration: unsupported --full leaves no staging"

    # SIGINT during a module stops the orchestration and cleans up shared state.
    write_probe_config '["alpha", "beta"]' continue
    : > "$PROBE_ORDER"
    marker="$T/hang.marker"
    : > "$T/input"
    export PROBE_HANG_ID=alpha PROBE_HANG_MARKER="$marker"
    rc_sig="$(run_cli_with_sigint "$out" "$marker" "$T/input" create)"
    unset PROBE_HANG_ID PROBE_HANG_MARKER
    assert_status 130 "$rc_sig" "orchestration: SIGINT exits 130"
    assert_eq 1 "$(wc -l < "$PROBE_ORDER")" "orchestration: SIGINT does not start next module"
    assert_contains "$out" "Backup summary" "orchestration: summary is printed after SIGINT"
    assert_eq 1 "$(grep -c 'Interrupted by SIGINT; cleaning up' "$out" || true)" \
        "orchestration: SIGINT logs cleanup once"
    assert_lock_released "$TEST_BACKUP_DIR" "orchestration: SIGINT releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "orchestration: SIGINT cleans staging"

    unset BACKUP_TOOLS_MODULES_DIR PROBE_ORDER
}

test_preflight_core_errors() {
    local out rc mnow files_dir lock_pid i
    init_case t_preflight_core
    out="$T/out"
    mnow="$(date +%Y.%m)"
    files_dir="$TEST_BACKUP_DIR/$mnow/files"
    printf 'preflight\n' > "$T/data/pre.txt"
    printf '%s\n' "$T/data/pre.txt" > "$TEST_INCLUDE"
    write_files_config none auto

    # Mount check: backup on root filesystem, or findmnt reporting "/", fails early.
    cat > "$T/bin/findmnt" <<'EOF'
#!/usr/bin/env bash
printf '/\n'
EOF
    chmod +x "$T/bin/findmnt"
    export BACKUP_TOOLS_SKIP_MOUNT_CHECK=0
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 2 "$rc" "preflight: root filesystem mount is rejected"
    assert_contains "$out" "root filesystem" "preflight: root mount error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "preflight: mount check happens before sudo"
    assert_lock_released "$TEST_BACKUP_DIR" "preflight: mount failure leaves BACKUP_DIR unlocked"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "preflight: mount failure creates no lock file"
    assert_no_residue "$TEST_BACKUP_DIR" "preflight: mount failure leaves no residue"

    # Non-root mount target passes the mount check.
    cat > "$T/bin/findmnt" <<'EOF'
#!/usr/bin/env bash
printf '/mnt/backup\n'
EOF
    chmod +x "$T/bin/findmnt"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "preflight: mounted non-root target passes mount check"
    rm -f -- "$T/bin/findmnt"
    export BACKUP_TOOLS_SKIP_MOUNT_CHECK=1

    # Free space check happens before sudo and before modules.
    write_files_config none auto
    sed -i 's/^min_free_mb = .*/min_free_mb = 999999999/' "$TEST_CONFIG"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 2 "$rc" "preflight: insufficient free space exits 2"
    assert_contains "$out" "Not enough free space" "preflight: free space error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "preflight: free space check happens before sudo"
    assert_lock_released "$TEST_BACKUP_DIR" "preflight: free space failure leaves BACKUP_DIR unlocked"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "preflight: free space failure creates no lock file"
    assert_no_residue "$TEST_BACKUP_DIR" "preflight: free space failure leaves no residue"

    # Non-directory ancestor of BACKUP_DIR is rejected.
    write_files_config none auto
    sed -i "s|^backup_dir = .*|backup_dir = \"$T/data/pre.txt/sub\"|" "$TEST_CONFIG"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 2 "$rc" "preflight: invalid BACKUP_DIR ancestor exits 2"
    assert_contains "$out" "Cannot find directory for BACKUP_DIR" \
        "preflight: invalid BACKUP_DIR ancestor error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "preflight: directory check happens before sudo"

    # Non-writable BACKUP_DIR parent is rejected (when not running as root).
    if [[ "$(id -u)" != "0" ]]; then
        mkdir -p "$T/readonly-parent"
        chmod 555 "$T/readonly-parent"
        write_files_config none auto
        sed -i "s|^backup_dir = .*|backup_dir = \"$T/readonly-parent/backup\"|" "$TEST_CONFIG"
        : > "$TEST_SUDO_LOG"
        RUN_INPUT="$PASSWORD"
        run_create "$out"
        rc=$?
        chmod 755 "$T/readonly-parent"
        assert_status 2 "$rc" "preflight: non-writable BACKUP_DIR parent exits 2"
        assert_contains "$out" "No write permission for BACKUP_DIR parent" \
            "preflight: non-writable parent error is reported"
        assert_eq "" "$(cat "$TEST_SUDO_LOG")" "preflight: permission check happens before sudo"
    else
        skip "preflight: non-writable parent check skipped when running as root"
    fi

    # Module-level preflight error (non-writable month directory) is reported;
    # orchestrated create maps module failures to exit 1 and leaves no new
    # files behind, while a direct module action propagates exit code 2.
    write_files_config none auto
    if [[ "$(id -u)" != "0" ]]; then
        local before_files after_files
        mkdir -p "$files_dir"
        before_files="$(find "$files_dir" -maxdepth 1 -type f -printf '%f\n' | sort)"
        chmod 555 "$files_dir"
        RUN_INPUT="$PASSWORD"
        run_create "$out"
        rc=$?
        assert_status 1 "$rc" "preflight: non-writable month/files dir fails orchestrated create"
        assert_contains "$out" "No write permission for backup directory: $files_dir" \
            "preflight: non-writable backup directory error is reported"
        after_files="$(find "$files_dir" -maxdepth 1 -type f -printf '%f\n' | sort)"
        assert_eq "$before_files" "$after_files" \
            "preflight: non-writable directory creates no new files"
        assert_lock_released "$TEST_BACKUP_DIR" "preflight: module preflight failure releases lock"
        assert_no_residue "$TEST_BACKUP_DIR" "preflight: module preflight failure cleans staging"

        RUN_INPUT="$PASSWORD"
        run_files_create "$out"
        rc=$?
        chmod 755 "$files_dir"
        assert_status 2 "$rc" "preflight: direct files create preflight error exits 2"
        assert_contains "$out" "No write permission for backup directory: $files_dir" \
            "preflight: direct create reports non-writable backup directory"
        after_files="$(find "$files_dir" -maxdepth 1 -type f -printf '%f\n' | sort)"
        assert_eq "$before_files" "$after_files" \
            "preflight: direct non-writable run creates no new files"
        assert_lock_released "$TEST_BACKUP_DIR" "preflight: direct failure releases lock"
        assert_no_residue "$TEST_BACKUP_DIR" "preflight: direct failure cleans staging"
    else
        skip "preflight: non-writable month/files check skipped when running as root"
        skip "preflight: direct files create preflight exit check skipped when running as root"
        skip "preflight: direct non-writable run creates no new files skipped when running as root"
        skip "preflight: direct failure lock check skipped when running as root"
        skip "preflight: direct failure residue check skipped when running as root"
    fi

    # Lock conflict is detected in the core before sudo; the other lock is untouched.
    mkdir -p "$TEST_BACKUP_DIR"
    rm -f -- "$T/lock_held"
    python3 - "$TEST_BACKUP_DIR" "$T/lock_held" <<'PY' &
import fcntl
import os
import sys
import time

backup_dir, marker = sys.argv[1:3]
fd = os.open(backup_dir, os.O_RDONLY | os.O_DIRECTORY)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
with open(marker, "w", encoding="utf-8") as handle:
    handle.write("held\n")
time.sleep(20)
PY
    lock_pid=$!
    for i in {1..100}; do
        [[ -e "$T/lock_held" ]] && break
        sleep 0.05
    done
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    if flock -n "$TEST_BACKUP_DIR" true 2>/dev/null; then
        fail "preflight: failed lock attempt preserves other directory lock"
    else
        pass "preflight: failed lock attempt preserves other directory lock"
    fi
    kill "$lock_pid" 2>/dev/null || true
    wait "$lock_pid" 2>/dev/null || true
    assert_status 2 "$rc" "preflight: concurrent backup lock conflict exits 2"
    assert_contains "$out" "Another backup process is already running" "preflight: lock conflict error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "preflight: lock check happens before sudo"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "preflight: lock conflict creates no lock file"
    assert_lock_released "$TEST_BACKUP_DIR" "preflight: other directory lock releases when holder exits"
    assert_no_residue "$TEST_BACKUP_DIR" "preflight: lock conflict leaves no staging residue"

    # After the lock is free the same backup succeeds.
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "preflight: backup succeeds after lock is released"
    assert_lock_released "$TEST_BACKUP_DIR" "preflight: successful backup releases lock"
    assert_no_residue "$TEST_BACKUP_DIR" "preflight: successful backup leaves no residue"
}

test_backup_lock_directory() {
    local out rc inode_before inode_after mode_before
    init_case t_lock_directory
    out="$T/out"
    printf 'directory-lock\n' > "$T/data/lock.txt"
    printf '%s\n' "$T/data/lock.txt" > "$TEST_INCLUDE"
    write_files_config none auto

    inode_before="$(stat -c '%i' -- "$TEST_BACKUP_DIR")"
    mode_before="$(stat -c '%a' -- "$TEST_BACKUP_DIR")"

    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "directory lock: create succeeds"
    assert_lock_released "$TEST_BACKUP_DIR" "directory lock: lock released after create"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "directory lock: create creates no lock file"

    if PYTHONPATH="$SRC_DIR" python3 - "$TEST_BACKUP_DIR" <<'PY'
import fcntl
import os
import sys
from pathlib import Path

from backup_tools.errors import PreflightError
from backup_tools.preflight import BackupLock

backup_dir = sys.argv[1]
lock_path = Path(backup_dir) / ".backup.lock"
inode_before = os.stat(backup_dir).st_ino


def assert_unlocked(path: str) -> None:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    finally:
        os.close(fd)


lock = BackupLock(backup_dir)
lock.acquire()
assert lock.held
assert not lock_path.exists()
assert os.stat(backup_dir).st_ino == inode_before
try:
    assert_unlocked(backup_dir)
except BlockingIOError:
    pass
else:
    raise AssertionError("directory unexpectedly unlocked while BackupLock held")

other = BackupLock(backup_dir)
try:
    other.acquire()
except PreflightError:
    pass
else:
    raise AssertionError("second lock unexpectedly acquired")

lock.release()
assert not lock.held
assert not lock_path.exists()
assert os.stat(backup_dir).st_ino == inode_before
assert_unlocked(backup_dir)

reopened = BackupLock(backup_dir)
reopened.acquire()
assert reopened.held
reopened.release()
assert not lock_path.exists()
assert os.stat(backup_dir).st_ino == inode_before

lock_path.write_text("legacy\n", encoding="utf-8")
legacy = BackupLock(backup_dir)
legacy.acquire()
legacy.release()
assert lock_path.read_text(encoding="utf-8") == "legacy\n"
lock_path.unlink()
PY
    then
        pass "directory lock: descriptor locks BACKUP_DIR and release unlocks without artifacts"
    else
        fail "directory lock: descriptor locks BACKUP_DIR and release unlocks without artifacts"
    fi

    inode_after="$(stat -c '%i' -- "$TEST_BACKUP_DIR")"
    assert_eq "$inode_before" "$inode_after" "directory lock: directory inode unchanged"
    assert_eq "$mode_before" "$(stat -c '%a' -- "$TEST_BACKUP_DIR")" "directory lock: directory mode unchanged"
    assert_lock_released "$TEST_BACKUP_DIR" "directory lock: lock released after direct reuse"
}

test_metadata_preservation() {
    local mode out rc mnow files_dir D image restore rdir rfile rhard rlink
    local xattr_src
    for mode in gpg none; do
        init_case "t_metadata_$mode"
        out="$T/out"
        mnow="$(date +%Y.%m)"
        files_dir="$TEST_BACKUP_DIR/$mnow/files"
        D="$T/data"
        mkdir -p "$D/tree"
        rfile="$D/tree/meta.txt"
        rhard="$D/tree/meta-hard.txt"
        rlink="$D/tree/meta-link"
        printf 'metadata-v1\n' > "$rfile"
        chmod 751 "$rfile"
        chmod 750 "$D/tree"
        setfattr -n user.backup -v kept "$rfile" 2>/dev/null || true
        xattr_src="$(getfattr --only-values -n user.backup "$rfile" 2>/dev/null || true)"
        ln "$rfile" "$rhard"
        ln -s meta.txt "$rlink"
        mkfifo "$D/tree/meta.fifo"
        truncate -s 1048576 "$D/tree/sparse.bin"
        printf 'Z' | dd of="$D/tree/sparse.bin" bs=1 seek=1048575 conv=notrunc status=none
        printf '%s\n' "$D/tree" > "$TEST_INCLUDE"
        write_files_config "$mode" auto

        RUN_INPUT="$PASSWORD"
        run_create "$out"
        rc=$?
        assert_status 0 "$rc" "metadata ($mode): create succeeds"
        RUN_INPUT="$PASSWORD"
        run_repack "$out" "$files_dir"
        rc=$?
        assert_status 0 "$rc" "metadata ($mode): repack succeeds"
        if [[ "$mode" == "gpg" ]]; then
            image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.luks.img' -print -quit)"
        else
            image="$(find "$files_dir" -maxdepth 1 -name 'backup_files_*_full.squashfs.img' -print -quit)"
        fi
        assert_file_exists "$image" "metadata ($mode): image exists"

        restore="$T/metadata-restore"
        RUN_INPUT="$PASSWORD"
        run_image "$out" extract "$image" "$restore"
        rc=$?
        assert_status 0 "$rc" "metadata ($mode): extract succeeds"
        assert_file_missing "$files_dir/help.md" "metadata ($mode): repack creates no help.md in backup dir"

        rdir="$restore/${D#/}/tree"
        rfile="$rdir/meta.txt"
        rhard="$rdir/meta-hard.txt"
        rlink="$rdir/meta-link"
        assert_eq "metadata-v1" "$(cat "$rfile" 2>/dev/null || true)" \
            "metadata ($mode): file content is preserved"
        assert_eq "751" "$(stat -c '%a' -- "$rfile" 2>/dev/null || true)" \
            "metadata ($mode): file mode is preserved"
        assert_eq "750" "$(stat -c '%a' -- "$rdir" 2>/dev/null || true)" \
            "metadata ($mode): directory mode is preserved"
        assert_eq "$(id -u):$(id -g)" "$(stat -c '%u:%g' -- "$rfile" 2>/dev/null || true)" \
            "metadata ($mode): file ownership is preserved"
        assert_eq "$xattr_src" "$(getfattr --only-values -n user.backup "$rfile" 2>/dev/null || true)" \
            "metadata ($mode): file xattr is preserved"
        if [[ -f "$rfile" && -f "$rhard" ]]; then
            assert_eq "$(stat -c '%i' -- "$rfile")" "$(stat -c '%i' -- "$rhard")" \
                "metadata ($mode): hardlink shares inode"
            assert_eq "2" "$(stat -c '%h' -- "$rfile")" \
                "metadata ($mode): hardlink count is 2"
        else
            fail "metadata ($mode): restored hardlink files exist"
        fi
        assert_eq "meta.txt" "$(readlink -- "$rlink" 2>/dev/null || true)" \
            "metadata ($mode): symlink target is preserved"
        assert_true "metadata ($mode): fifo is preserved" test -p "$rdir/meta.fifo"
        assert_eq "1048576" "$(stat -c '%s' -- "$rdir/sparse.bin" 2>/dev/null || true)" \
            "metadata ($mode): sparse file size is preserved"
        assert_eq "Z" "$(tail -c 1 -- "$rdir/sparse.bin" 2>/dev/null || true)" \
            "metadata ($mode): sparse file tail content is preserved"
        assert_no_mapper "$FAKE_MAPPER_DIR" "metadata ($mode): extract leaves no LUKS mapper"
    done
}

test_packaging_docs_and_clean_tree() {
    local pkg="$REPO_DIR/packaging/arch/PKGBUILD"
    local ci="$REPO_DIR/.github/workflows/ci.yml"
    local service="$REPO_DIR/packaging/systemd/backup-tools.service"
    local timer="$REPO_DIR/packaging/systemd/backup-tools.timer"
    local doc label pattern stale old

    assert_file_exists "$pkg" "PKGBUILD exists"
    assert_file_exists "$ci" "CI workflow exists"
    assert_file_exists "$service" "systemd service exists"
    assert_file_exists "$timer" "systemd timer exists"
    assert_file_exists "$REPO_DIR/LICENSE" "LICENSE exists"

    for old in backup.conf backup_common.sh backup_image.sh \
        create_incus_backup.sh create_system_backup.sh repack_backup.sh \
        include_list.txt exclude_list.txt; do
        assert_file_missing "$SRC_DIR/$old" "old or personal source file removed: $old"
    done
    assert_file_exists "$MODULES_DIR/files/module.py" \
        "files module entry uses standardized module.py"
    assert_file_exists "$MODULES_DIR/incus/module.py" \
        "incus module entry uses standardized module.py"
    assert_file_missing "$MODULES_DIR/files/backup_tools_files.py" \
        "legacy files module entry removed"
    assert_file_missing "$MODULES_DIR/incus/backup_tools_incus.py" \
        "legacy incus module entry removed"

    assert_contains "$pkg" "pkgver=0.11.0" "PKGBUILD version is 0.11.0"
    assert_contains "$pkg" 'url="https://github.com/microcoder/backup-tools"' \
        "PKGBUILD declares the upstream URL"
    assert_contains "$pkg" \
        'source=("${pkgname}-${pkgver}.tar.gz::${url}/archive/refs/tags/v${pkgver}.tar.gz")' \
        "PKGBUILD downloads the GitHub tag archive"
    if grep -Eq "^sha256sums=\('[0-9a-f]{64}'\)$" "$pkg"; then
        pass "PKGBUILD pins the release archive SHA-256"
    else
        fail "PKGBUILD pins the release archive SHA-256"
    fi
    assert_contains "$pkg" 'local src="${srcdir}/${pkgname}-${pkgver}"' \
        "PKGBUILD packages the extracted tag archive"
    for pattern in \
        "'python'" \
        "'incus: create and export Incus backups'" \
        'backup=('"'"'etc/backup-tools/backup.toml'"'"')' \
        '${libdir}/backup_tools' \
        '${libdir}/modules/files/bin' \
        '${libdir}/modules/files/lib' \
        '${libdir}/modules/incus' \
        'for module_dir in "${src}"/src/modules/*/; do' \
        'install -m 0644 "${module_dir}"*.py' \
        '${libdir}/modules/${module_id}/' \
        '${src}/src/backup.toml' \
        '${src}/src/modules/files/bin/files' \
        'src/modules/files/lib/*.sh' \
        '${src}/packaging/systemd/backup-tools.service' \
        '${src}/packaging/systemd/backup-tools.timer' \
        '${src}/docs/help.md' \
        '${src}/docs/help.ru.md' \
        '${src}/LICENSE'; do
        assert_contains "$pkg" "$pattern" "PKGBUILD installs or declares $pattern"
    done
    for stale in '0.6.0' 'backup.conf' 'include_list.txt' 'exclude_list.txt' 'jq' \
        'module.toml' 'incus_module.py' 'modules/incus/bin' \
        'backup_tools_files.py' 'backup_tools_incus.py' \
        'backup_common.sh' 'backup_image.sh' 'create_incus_backup.sh' \
        'create_system_backup.sh' 'repack_backup.sh' 'systemctl enable' \
        'git+file://' 'startdir' "sha256sums=('SKIP')" "makedepends=('git')"; do
        assert_not_contains "$pkg" "$stale" "PKGBUILD has no stale reference: $stale"
    done

    assert_contains "$service" "ExecStart=/usr/bin/backup-tools --non-interactive create" \
        "service runs non-interactive create"
    assert_contains "$service" "Environment=NO_COLOR=1" "service disables colors"
    assert_contains "$timer" "OnCalendar=daily" "timer runs daily"
    assert_contains "$timer" "Persistent=true" "timer catches up missed runs"

    for pattern in \
        'src/modules/files/bin/files' \
        'src/modules/files/lib/*.sh' \
        'src/backup_tools' \
        'src/modules' \
        'usr/lib/backup-tools/backup_tools/api.py' \
        'usr/lib/backup-tools/backup_tools/cli.py' \
        'usr/lib/backup-tools/backup_tools/formatting.py' \
        'usr/lib/backup-tools/modules/files/module.py' \
        'usr/lib/backup-tools/modules/files/bin/files' \
        'usr/lib/backup-tools/modules/incus/module.py' \
        'usr/lib/backup-tools/modules/files/backup_tools_files.py' \
        'usr/lib/backup-tools/modules/incus/backup_tools_incus.py' \
        'etc/backup-tools/backup.toml' \
        'usr/lib/systemd/system/backup-tools.service' \
        'usr/lib/systemd/system/backup-tools.timer' \
        '__pycache__' \
        'etc/backup-tools/include_list.txt' \
        'etc/backup-tools/exclude_list.txt' \
        'modules/incus/incus_module.py'; do
        assert_contains "$ci" "$pattern" "CI references or forbids $pattern"
    done
    assert_not_contains "$ci" 'src/*.sh' "CI no longer syntax-checks old top-level scripts"
    for pattern in \
        'release:' \
        'types: [published]' \
        'github.event.repository.default_branch' \
        'RELEASE_TAG: ${{ github.event.release.tag_name }}' \
        'Build package from the release tag archive' \
        'Create SHA-256 checksum' \
        'actions/upload-artifact@v4' \
        'publish-release:' \
        'contents: write' \
        'actions/download-artifact@v4' \
        'sha256sum -c' \
        'gh release upload'; do
        assert_contains "$ci" "$pattern" "CI release packaging references $pattern"
    done

    if python3 - "$SRC_DIR/backup.toml" <<'PY'
import sys
import tomllib
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
data = tomllib.loads(text)
assert set(data) == {"general", "modules"}, sorted(data)
general = data["general"]
assert general["backup_dir"] == "/mnt/backup"
assert general["min_free_mb"] == 2048
assert general["modules"] == ["files"]
assert general["on_error"] == "continue"
files = data["modules"]["files"]
assert files["encryption"] == "gpg"
assert files["verify"] == "auto"
assert files["check_device"] is False
assert files["one_file_system"] is False
assert files["gpg_recipients"] == ["Backup Key <backup@localhost>"]
assert files["include_list"] == "/etc/backup-tools/include_list.txt"
assert files["exclude_list"] == "/etc/backup-tools/exclude_list.txt"
assert "incus" in data["modules"]
for forbidden in ("/home/", "/Users/", "vademenev"):
    assert forbidden not in text, forbidden
PY
    then
        pass "example backup.toml is valid and generic"
    else
        fail "example backup.toml is valid and generic"
    fi

    for doc in "$REPO_DIR/README.md" "$REPO_DIR/README.ru.md" "$HELP_EN" "$HELP_RU"; do
        label="${doc#"$REPO_DIR"/}"
        assert_file_exists "$doc" "$label exists"
        for pattern in \
            'backup-tools files create' \
            'backup-tools incus create' \
            'backup-tools check' \
            'backup-tools check files' \
            'backup-tools modules' \
            '--config=PATH' \
            '--key=value' \
            'backup.toml' \
            'gpg_home' \
            'encryption = "gpg"' \
            'encryption = "none"' \
            'verify = "auto"' \
            'check_device = false' \
            '--no-check-device' \
            'one_file_system = false' \
            '--one-file-system' \
            '--check-device[=true|false]' \
            '--verify=auto|always|never' \
            '--zstd-level=N' \
            '--threads=N' \
            'Check device: true|false' \
            'Verify: auto|always|never' \
            'Zstd level: <N>' \
            'Threads: <N>' \
            '--include-list=PATH' \
            '--exclude-list=PATH' \
            'BACKUP_DIR/YYYY.MM/files' \
            'flock' \
            'inode'; do
            assert_contains "$doc" "$pattern" "$label documents $pattern"
        done
        for stale in '0.6.0' 'backup.conf' '--system' '--incus' \
            'create_system_backup.sh' 'create_incus_backup.sh' \
            'repack_backup.sh' 'backup_common.sh' \
            'backup_tools_files.py' 'backup_tools_incus.py' \
            'backup-tools files check' 'backup-tools incus check' \
            '.backup.lock'; do
            assert_not_contains "$doc" "$stale" "$label has no stale reference: $stale"
        done
    done

    for doc in "$REPO_DIR/README.md" "$REPO_DIR/README.ru.md" \
        "$HELP_EN" "$HELP_RU"; do
        label="${doc#"$REPO_DIR"/}"
        assert_contains "$doc" "Excluding BACKUP_DIR from archive" \
            "$label documents BACKUP_DIR exclusion log line"
    done

    for doc in "$REPO_DIR/README.md" "$REPO_DIR/README.ru.md"; do
        label="${doc#"$REPO_DIR"/}"
        for pattern in 'module.py' 'BACKUP_TOOLS_MODULES_DIR'; do
            assert_contains "$doc" "$pattern" "$label documents developer pattern $pattern"
        done
    done

    for doc in "$HELP_EN" "$HELP_RU"; do
        label="${doc#"$REPO_DIR"/}"
        for forbidden in 'BackupModule' 'ModuleResult' 'ModuleContext' \
            'BACKUP_TOOLS_MODULES_DIR' 'module.py' 'Module contract' \
            'Кратко о контракте модуля'; do
            assert_not_contains "$doc" "$forbidden" \
                "$label omits developer detail: $forbidden"
        done
    done

    assert_file_missing "$DOCS_DIR/architecture.md" "old architecture doc renamed"
    assert_file_missing "$DOCS_DIR/architecture.ru.md" "old architecture doc renamed (RU)"

    for doc in "$REPO_DIR/docs/developer-guide.md" "$REPO_DIR/docs/developer-guide.ru.md"; do
        label="${doc#"$REPO_DIR"/}"
        assert_file_exists "$doc" "$label exists"
        for pattern in 'DirectoryModuleProvider' 'BuiltinModuleProvider' \
            'module.py' 'BACKUP_TOOLS_MODULES_DIR' 'squashfs-luks-key-v1' \
            'aes-xts-plain64' 'backup-image-' 'luksUUID' 'test-passphrase' \
            'mksquashfs -noappend' 'O_DIRECTORY' 'flock' 'realpath -m' \
            'Excluding BACKUP_DIR from archive' '--exclude-from' \
            'tri_state' '--one-file-system' 'one_file_system' \
            'One file system: true|false' '_resolve_cli_path' \
            'os.path.expanduser' 'BACKUP_TOOLS_MODULE_CFG_INCLUDE_LIST' \
            'Include list: <path>' 'Exclude list: <path>' \
            'check_device: bool | None = None' 'BACKUP_TOOLS_MODULE_CFG_*' \
            'Check device: true|false' 'Verify: <policy>' \
            'Zstd level: <N>' 'Threads: <N>'; do
            assert_contains "$doc" "$pattern" "$label documents $pattern"
        done
        for stale in 'backup_tools_files.py' 'backup_tools_incus.py' \
            'PythonDirectoryProvider' '.backup.lock'; do
            assert_not_contains "$doc" "$stale" "$label has no stale reference: $stale"
        done
    done
}

# ---------------------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------------------
test_core_cli_help_config
test_module_manifest_and_contract
test_config_discovery_and_paths
test_files_create_gpg
test_files_create_none
test_files_exclude_backup_dir
test_files_one_file_system
test_files_cli_list_overrides
test_files_cli_create_overrides
test_files_include_glob_with_tar_privileges
test_files_incremental_device_check
test_files_gpg_keys_and_verify_policies
test_files_dependency_and_gpg_checks
test_files_chain_state_and_errors
test_files_create_failure_atomic
test_files_create_atomic_rollback
test_files_repack_gpg
test_files_repack_manifest_validation
test_files_repack_plain
test_files_repack_requires_private_key
test_files_repack_failures_and_signals
test_files_image_gpg_mount_and_umount
test_files_image_restore_salvage_and_header
test_files_image_plain_mount_and_header_errors
test_files_dry_run_repack
test_files_dry_run_repack_plain
test_files_default_month_directory
test_files_dry_run_images
test_files_dry_run_create_without_sudo
test_files_verify_tar
test_files_verify_images
test_incus_success_and_cli
test_incus_absent_and_dry_run
test_incus_partial_failures
test_signals_create_and_incus
test_privileges_and_sudo
test_terminal_logging_and_progress
test_progress_bar_terminal_width
test_summary_formatting
test_sigint_clears_progress_before_warn
test_multi_module_orchestration
test_preflight_core_errors
test_backup_lock_directory
test_metadata_preservation
test_packaging_docs_and_clean_tree

printf '\n========================================\n'
printf 'Passed: %d  Failed: %d  Skipped: %d\n' "$PASS" "$FAIL" "$SKIPPED"
if ((FAIL > 0)); then
    printf 'Failed assertions:\n'
    for local_item in "${FAILED_TESTS[@]}"; do
        printf '  - %s\n' "$local_item"
    done
    exit 1
fi
exit 0
