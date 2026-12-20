#!/usr/bin/env bash
#
# Integration tests for create_backup.sh, repack_backup.sh and backup_image.sh.
# All backup data is written to temporary directories; external commands that
# would need real privileges or services (sudo, incus, jq) are replaced
# with local stubs.  GnuPG and tar/zstd are real.
#
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
CLI="$REPO_DIR/backup-tools"
CREATE="$REPO_DIR/create_backup.sh"
CREATE_SYSTEM="$REPO_DIR/create_system_backup.sh"
CREATE_INCUS="$REPO_DIR/create_incus_backup.sh"
REPACK="$REPO_DIR/repack_backup.sh"
IMAGE_TOOL="$REPO_DIR/backup_image.sh"

GPG_UID='Backup Key <backup@localhost>'
GPG_UID_2='Recovery Key <recovery@localhost>'
PASSWORD='testpass'
BASE_PATH="$PATH"
REAL_TAR="$(type -P tar)"
REAL_GPG="$(type -P gpg)"
REAL_CRYPTSETUP="$(type -P cryptsetup)"
REAL_MKSQUASHFS="$(type -P mksquashfs)"
REAL_SHA256SUM="$(type -P sha256sum)"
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

cleanup_all() {
    if command -v gpgconf >/dev/null 2>&1; then
        GNUPGHOME="$SHARED_GNUPGHOME" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    fi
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
    printf '%s\n' "$*" >> "$FAKE_SUDO_LOG"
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

if [[ "${FAKE_SUDO_FAIL_TAR:-0}" == "1" && " ${args[*]} " == *" bash -c "* ]]; then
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

init_case() {
    local name="$1"
    T="$TEST_ROOT/$name"
    rm -rf -- "$T"
    mkdir -p "$T/bin" "$T/data" "$T/mapper/plain" "$T/mapper/maps"
    ln -s "$MOCKS/sudo" "$T/bin/sudo"
    ln -s "$MOCKS/jq" "$T/bin/jq"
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
    export BACKUP_DIR="$TEST_BACKUP_DIR"
    export INCLUDE_LIST="$TEST_INCLUDE"
    export EXCLUDE_LIST="$TEST_EXCLUDE"
    export FAKE_SUDO_LOG="$TEST_SUDO_LOG"
    export FAKE_SUDO_AUTH_FILE="$TEST_SUDO_AUTH"
    export FAKE_SUDO_PASSWORD="$PASSWORD"
    export BACKUP_SKIP_MOUNT_CHECK=1
    export BACKUP_MIN_FREE_MB=0
    export ZSTD_SYSTEM_LEVEL=1
    export ZSTD_INCUS_LEVEL=1
    export ZSTD_THREADS=1
    export FAKE_MAPPER_DIR="$T/mapper"
    export FAKE_CRYPTSETUP_LOG="$T/cryptsetup.log"
    : > "$FAKE_CRYPTSETUP_LOG"
    export FAKE_MOUNT_LOG="$T/mount.log"
    export FAKE_UMOUNT_LOG="$T/umount.log"
    export FAKE_MOUNTS_FILE="$T/mounts"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"
    unset BACKUP_CONFIG BACKUP_SKIP_VERIFY FAKE_INCUS_FAIL FAKE_INCUS_LOG \
        FAKE_INCUS_SOCKET_LOG FAKE_INCUS_HANG_MARKER FAKE_INCUS_HANG_MATCH \
        FAKE_INCUS_HANG_SECONDS FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_SECONDS \
        FAKE_SUDO_HANG_CMD FAKE_SUDO_FAIL_TAR INCUS_SOCKET BACKUP_GPG_KEYS \
        FAKE_TAR_FORCE_EXIT1 NO_COLOR BACKUP_PROGRESS \
        FAKE_CRYPTSETUP_FAIL FAKE_CRYPTSETUP_HANG_MARKER \
        FAKE_CRYPTSETUP_HANG_MATCH FAKE_CRYPTSETUP_HANG_SECONDS \
        FAKE_MOUNT_FAIL FAKE_UMOUNT_FAIL FAKE_IMAGE_VERIFY_AUTH_LOG \
        BACKUP_CONFIG_DIR BACKUP_SYSTEM_CONFIG BACKUP_REQUIRE_INCUS 2>/dev/null || true

    # Keep tests independent from the user's real backup.conf. Individual
    # tests override BACKUP_CONFIG when they need a different configuration.
    export BACKUP_CONFIG="$T/backup.conf"
    cat > "$BACKUP_CONFIG" <<EOF
BACKUP_DIR="$TEST_BACKUP_DIR"
BACKUP_GPG_KEYS="$GPG_UID"
INCLUDE_LIST="$TEST_INCLUDE"
EXCLUDE_LIST="$TEST_EXCLUDE"
ZSTD_SYSTEM_LEVEL=1
ZSTD_INCUS_LEVEL=1
ZSTD_THREADS=1
BACKUP_MIN_FREE_MB=0
EOF
    rm -f -- "$TEST_SUDO_AUTH"
}

use_incus() {
    ln -s "$MOCKS/incus" "$T/bin/incus"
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
    printf '%s\n' "$RUN_INPUT" | "$CREATE" "$@" >"$out" 2>&1
}

run_repack() {
    local out="$1"
    shift
    printf '%s\n' "$RUN_INPUT" | "$REPACK" "$@" >"$out" 2>&1
}

run_image() {
    local out="$1"
    shift
    printf '%s\n' "$RUN_INPUT" | "$IMAGE_TOOL" "$@" >"$out" 2>&1
}

run_in_pty() {
    local out="$1" input="$2"
    shift 2
    python3 - "$out" "$input" "$@" <<'PY'
import os
import pty
import select
import signal
import subprocess
import sys
import time

out_path, input_text = sys.argv[1], sys.argv[2]
argv = sys.argv[3:]
master, slave = pty.openpty()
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

run_create_with_sigint() {
    local out="$1" marker="$2" input="$3"
    shift 3
    python3 - "$CREATE" "$out" "$marker" "$input" "$@" <<'PY'
import os
import signal
import subprocess
import sys
import time

create, out_path, marker, input_path = sys.argv[1:5]
with open(input_path, "rb") as inp, open(out_path, "wb") as out:
    proc = subprocess.Popen(
        [create, *sys.argv[5:]],
        stdin=inp,
        stdout=out,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
    )
    deadline = time.time() + 10
    while not os.path.exists(marker):
        if proc.poll() is not None or time.time() > deadline:
            break
        time.sleep(0.05)
    if proc.poll() is None:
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

run_script_with_sigint() {
    local script="$1" out="$2" marker="$3" input="$4"
    shift 4
    python3 - "$script" "$out" "$marker" "$input" "$@" <<'PY'
import os
import signal
import subprocess
import sys
import time

script, out_path, marker, input_path = sys.argv[1:5]
with open(input_path, "rb") as inp, open(out_path, "wb") as out:
    proc = subprocess.Popen(
        [script, *sys.argv[5:]],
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
    gpg --quiet --decrypt "$archive" |
        zstd -dc |
        tar --listed-incremental=/dev/null --xattrs --acls -xpf - -C "$dest"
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

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
test_help_and_arguments() {
    local out rc tool
    init_case t_help
    out="$T/out"

    "$CLI" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools --help exits 0"
    assert_contains "$out" "Usage: backup-tools" "backup-tools help shows usage"
    assert_contains "$out" "create [--system] [--incus] [--full] [--dry-run]" \
        "backup-tools help documents create"
    assert_contains "$out" "repack [DIRECTORY]" "backup-tools help documents repack"
    assert_contains "$out" "mount IMAGE MOUNTPOINT" "backup-tools help documents mount"
    assert_contains "$out" "umount MOUNTPOINT" "backup-tools help documents umount"
    assert_contains "$out" "list IMAGE" "backup-tools help documents list"
    assert_contains "$out" "extract IMAGE DEST" "backup-tools help documents extract"
    assert_contains "$out" "help [COMMAND]" "backup-tools help documents help command"
    assert_contains "$out" "--version" "backup-tools help documents --version"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "backup-tools help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "backup-tools help documents installed help path"
    assert_contains "$out" "BACKUP_CONFIG_DIR" \
        "backup-tools help documents BACKUP_CONFIG_DIR"
    assert_not_contains "$out" "TOOLS_DIR" "backup-tools help does not use TOOLS_DIR"

    "$CLI" --version >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools --version exits 0"
    assert_eq "backup-tools 0.6.0" "$(cat "$out")" \
        "backup-tools --version prints project version"
    "$CLI" -v >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools -v exits 0"
    assert_eq "backup-tools 0.6.0" "$(cat "$out")" \
        "backup-tools -v prints project version"

    "$CLI" help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools help exits 0"
    "$CLI" --help >"$T/cli-help" 2>&1
    assert_true "backup-tools help matches --help" cmp -s "$out" "$T/cli-help"
    "$CLI" help create >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools help create exits 0"
    assert_contains "$out" "Usage: backup-tools create" \
        "backup-tools help create shows create usage"
    assert_contains "$out" "--system" "backup-tools help create documents --system"
    assert_contains "$out" "--incus" "backup-tools help create documents --incus"
    "$CLI" help repack >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools help repack exits 0"
    assert_contains "$out" "Usage: repack_backup.sh" \
        "backup-tools help repack shows repack usage"
    "$CLI" help mount >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools help mount exits 0"
    assert_contains "$out" "Usage: backup_image.sh" \
        "backup-tools help mount shows image usage"

    for tool in "$CREATE" "$CREATE_SYSTEM" "$CREATE_INCUS" "$REPACK" "$IMAGE_TOOL"; do
        "$tool" --version >"$out" 2>&1
        rc=$?
        assert_status 0 "$rc" "$(basename -- "$tool") --version exits 0"
        assert_contains "$out" "backup-tools) 0.6.0" \
            "$(basename -- "$tool") --version names backup-tools version"
        "$tool" -v >"$out" 2>&1
        rc=$?
        assert_status 0 "$rc" "$(basename -- "$tool") -v exits 0"
        assert_contains "$out" "0.6.0" "$(basename -- "$tool") -v prints version"
    done

    "$CREATE" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create_backup.sh --help exits 0"
    assert_contains "$out" "--dry-run" "create help documents --dry-run"
    assert_contains "$out" "--only system|incus" "create help documents --only"
    assert_contains "$out" "--full" "create help documents --full"
    assert_contains "$out" "BACKUP_GPG_KEYS" "create help documents BACKUP_GPG_KEYS"
    assert_contains "$out" "BACKUP_CONFIG" "create help documents BACKUP_CONFIG"
    assert_contains "$out" "backup.conf" "create help mentions backup.conf"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "create help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "create help documents installed help path"
    assert_contains "$out" "BACKUP_CONFIG_DIR" "create help documents BACKUP_CONFIG_DIR"
    assert_not_contains "$out" "TOOLS_DIR" "create help does not use TOOLS_DIR"
    assert_not_contains "$out" "/mnt/data1/@archive/backups" \
        "create help does not hardcode BACKUP_DIR"

    "$CREATE_SYSTEM" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create_system_backup.sh --help exits 0"
    assert_contains "$out" "Usage: create_system_backup.sh" \
        "system script help shows its own usage"
    assert_contains "$out" "--dry-run" "system help documents --dry-run"
    assert_contains "$out" "--full" "system help documents --full"
    assert_contains "$out" "BACKUP_GPG_KEYS" "system help documents BACKUP_GPG_KEYS"
    assert_contains "$out" "BACKUP_CONFIG" "system help documents BACKUP_CONFIG"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "system help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "system help documents installed help path"

    "$CREATE_INCUS" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create_incus_backup.sh --help exits 0"
    assert_contains "$out" "Usage: create_incus_backup.sh" \
        "incus script help shows its own usage"
    assert_contains "$out" "--dry-run" "incus help documents --dry-run"
    assert_contains "$out" "BACKUP_CONFIG" "incus help documents BACKUP_CONFIG"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "incus help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "incus help documents installed help path"
    assert_not_contains "$out" "BACKUP_GPG_KEYS" \
        "incus help does not suggest that GPG is required"

    assert_contains "$REPO_DIR/help.md" "create_system_backup.sh" \
        "help.md lists create_system_backup.sh"
    assert_contains "$REPO_DIR/help.md" "create_incus_backup.sh" \
        "help.md lists create_incus_backup.sh"
    assert_contains "$REPO_DIR/help.md" "backup_common.sh" \
        "help.md lists backup_common.sh"
    assert_contains "$REPO_DIR/help.md" ".luks-key.gpg" \
        "help.md documents the LUKS key bundle name"
    assert_contains "$REPO_DIR/help.md" ".luks-header" \
        "help.md documents the LUKS header backup name"
    assert_not_contains "$REPO_DIR/help.md" "squashfs.key.gpg" \
        "help.md uses the current LUKS key bundle name"
    assert_not_contains "$REPO_DIR/help.md" "squashfs.luks-header" \
        "help.md uses the current LUKS header backup name"
    assert_contains "$REPO_DIR/help.md" "backup-tools" \
        "help.md names the backup-tools project"
    assert_contains "$REPO_DIR/help.md" "/etc/backup-tools/backup.conf" \
        "help.md documents installed config path"
    assert_contains "$REPO_DIR/help.md" "/usr/share/doc/backup-tools/help.md" \
        "help.md documents installed help path"
    assert_contains "$REPO_DIR/help.md" "BACKUP_CONFIG_DIR" \
        "help.md documents BACKUP_CONFIG_DIR"
    assert_not_contains "$REPO_DIR/help.md" "TOOLS_DIR" \
        "help.md does not use TOOLS_DIR"
    assert_not_contains "$REPO_DIR/help.md" "help_image.md" \
        "help.md does not reference removed help_image.md"
    assert_contains "$REPO_DIR/help.md" "--umount" \
        "help.md documents the --umount option"
    assert_not_contains "$REPO_DIR/help.md" "--unmount" \
        "help.md does not use the old --unmount option"
    assert_contains "$REPO_DIR/help.md" "backup-tools create" \
        "help.md documents backup-tools create"
    assert_contains "$REPO_DIR/help.md" "backup-tools repack" \
        "help.md documents backup-tools repack"
    assert_contains "$REPO_DIR/help.md" "backup-tools mount" \
        "help.md documents backup-tools mount"
    assert_contains "$REPO_DIR/help.md" "backup-tools umount" \
        "help.md documents backup-tools umount"
    assert_contains "$REPO_DIR/help.md" "backup-tools list" \
        "help.md documents backup-tools list"
    assert_contains "$REPO_DIR/help.md" "backup-tools extract" \
        "help.md documents backup-tools extract"
    assert_contains "$REPO_DIR/help.md" "backup-tools --version" \
        "help.md documents backup-tools --version"
    assert_contains "$REPO_DIR/help.md" "backup-tools help" \
        "help.md documents backup-tools help"
    assert_contains "$REPO_DIR/backup.conf" "BACKUP_CONFIG_DIR" \
        "backup.conf documents BACKUP_CONFIG_DIR in comments and list paths"
    assert_contains "$REPO_DIR/backup.conf" "Configuration search order:" \
        "backup.conf documents configuration search order"
    assert_file_missing "$REPO_DIR/help_image.md" "separate image help template is removed"

    "$REPACK" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "repack_backup.sh --help exits 0"
    assert_contains "$out" "Usage: repack_backup.sh" "repack help shows usage"
    assert_contains "$out" "BACKUP_SKIP_VERIFY=1" "repack help documents verification override"
    assert_contains "$out" "BACKUP_GPG_KEYS" "repack help documents BACKUP_GPG_KEYS"
    assert_contains "$out" "BACKUP_CONFIG" "repack help documents BACKUP_CONFIG"
    assert_contains "$out" "backup.conf" "repack help mentions backup.conf"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "repack help documents installed config path"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "repack help documents installed help path"
    assert_not_contains "$out" "help_image.md" \
        "repack help does not reference removed help_image.md"
    assert_not_contains "$out" "TOOLS_DIR" "repack help does not use TOOLS_DIR"
    assert_not_contains "$out" "/mnt/data1/@archive/backups" \
        "repack help does not hardcode BACKUP_DIR"
    assert_contains "$out" ".squashfs.luks.img" "repack help mentions SquashFS/LUKS image"
    assert_contains "$out" ".luks-key.gpg" "repack help mentions key bundle"
    assert_contains "$out" ".luks-header" "repack help mentions header backup"

    "$IMAGE_TOOL" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup_image.sh --help exits 0"
    assert_contains "$out" "Usage: backup_image.sh" "image tool help shows usage"
    assert_not_contains "$out" "--force" "image tool help has no --force option"
    assert_contains "$out" "--list" "image tool help documents --list"
    assert_contains "$out" "--extract" "image tool help documents --extract"
    assert_contains "$out" "--mount" "image tool help documents --mount"
    assert_contains "$out" "--umount" "image tool help documents --umount"
    assert_not_contains "$out" "--unmount" "image tool help does not show old --unmount"
    assert_contains "$out" "read-only" "image tool help documents read-only salvage"
    assert_contains "$out" "/usr/share/doc/backup-tools/help.md" \
        "image tool help documents installed help path"
    assert_contains "$out" "--mount IMAGE MOUNTPOINT" "image tool help uses WHAT-then-WHERE order"
    assert_contains "$out" "--extract IMAGE DEST" "extract help uses WHAT-then-WHERE order"

    "$CREATE" --only >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create rejects --only without argument"
    assert_contains "$out" "requires an argument" "create explains missing --only argument"

    "$CREATE" --only bogus >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create rejects invalid --only value"
    assert_contains "$out" "Invalid value for --only" "create explains invalid --only value"

    "$CREATE" --unknown >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create rejects unknown option"

    "$REPACK" --unknown >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "repack rejects unknown option"

    "$REPACK" one two >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "repack rejects more than one directory argument"

    "$IMAGE_TOOL" --unknown >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool rejects unknown option"

    "$IMAGE_TOOL" >"$T/noargs" 2>&1
    rc=$?
    assert_status 0 "$rc" "image tool without arguments exits 0"
    "$IMAGE_TOOL" --help >"$T/helpout" 2>&1
    assert_true "image tool without arguments prints the same output as --help" \
        cmp -s "$T/noargs" "$T/helpout"
    assert_not_contains "$T/noargs" "[ERROR]" \
        "image tool without arguments does not report an error"

    "$IMAGE_TOOL" some-image.luks.img /mnt/backup >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool requires an explicit operation"
    assert_contains "$out" "No operation specified" \
        "missing operation error is reported"

    "$IMAGE_TOOL" --mount >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --mount requires image and mount point"

    "$IMAGE_TOOL" --mount "$T/image.luks.img" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --mount requires mount point"

    "$IMAGE_TOOL" --list one two >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --list rejects extra argument"

    "$IMAGE_TOOL" --extract >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --extract requires image and destination"

    "$IMAGE_TOOL" --extract "$T/extract-only" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --extract requires destination"

    "$IMAGE_TOOL" --umount >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --umount requires mount point"
    assert_contains "$out" "--umount requires exactly one MOUNTPOINT" \
        "--umount error uses the renamed option"

    "$IMAGE_TOOL" --unmount >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool --unmount compatibility alias is accepted"
    assert_contains "$out" "--umount requires exactly one MOUNTPOINT" \
        "--unmount alias maps to --umount"

    "$IMAGE_TOOL" --list --extract "$T/image.luks.img" "$T/extract-conflict" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool rejects conflicting modes"

    "$IMAGE_TOOL" --list --force "$T/image.luks.img" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "image tool rejects removed --force option"

    "$CLI" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools without command fails"
    assert_contains "$out" "No command specified" \
        "backup-tools missing command error is reported"

    "$CLI" bogus >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools rejects unknown command"
    assert_contains "$out" "Unknown command: bogus" \
        "backup-tools unknown command error names command"

    "$CLI" help bogus >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools help rejects unknown command"
    assert_contains "$out" "Unknown command: bogus" \
        "backup-tools help unknown command error names command"

    "$CLI" help create extra >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools help rejects extra argument"

    "$CLI" create --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools create --help exits 0"
    assert_contains "$out" "Usage: backup-tools create" \
        "backup-tools create --help shows create usage"

    "$CLI" create --incus --full >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools create rejects --incus --full"
    assert_contains "$out" "--full cannot be combined with --incus" \
        "backup-tools create explains --incus --full conflict"

    "$CLI" create --system --incus --full --dry-run >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools create rejects --full with --incus and --system"
    assert_contains "$out" "--full cannot be combined with --incus" \
        "backup-tools create explains mixed --full conflict"

    "$CLI" create --bogus >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools create rejects unknown argument"
    assert_contains "$out" "Unknown argument for create: --bogus" \
        "backup-tools create unknown argument error is reported"

    "$CLI" repack one two >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools repack rejects extra directory"
    assert_contains "$out" "accepts at most one DIRECTORY" \
        "backup-tools repack extra argument error is reported"

    "$CLI" mount --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "backup-tools mount --help exits 0"
    assert_contains "$out" "Usage: backup_image.sh" \
        "backup-tools mount --help shows image usage"

    "$CLI" mount >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools mount requires arguments"
    assert_contains "$out" "backup-tools mount requires IMAGE and MOUNTPOINT" \
        "backup-tools mount error reports required arguments"

    "$CLI" mount "$T/image.luks.img" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools mount rejects missing mount point"

    "$CLI" umount >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools umount requires argument"
    assert_contains "$out" "backup-tools umount requires MOUNTPOINT" \
        "backup-tools umount error reports required argument"

    "$CLI" list >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools list requires argument"
    assert_contains "$out" "backup-tools list requires IMAGE" \
        "backup-tools list error reports required argument"

    "$CLI" extract "$T/image.luks.img" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "backup-tools extract requires destination"
    assert_contains "$out" "backup-tools extract requires IMAGE and DEST" \
        "backup-tools extract error reports required arguments"
}

test_standalone_scripts_and_shared_lock() {
    local out rc mnow system_dir incus_dir image D lock_pid i
    init_case t_standalone_system
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo standalone > "$D/standalone.txt"
    printf '%s\n' "$D/standalone.txt" > "$TEST_INCLUDE"

    printf '%s\n' "$PASSWORD" | "$CREATE_SYSTEM" >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create_system_backup.sh runs standalone"
    assert_contains "$out" "System: OK" "standalone system summary reports success"
    assert_file_exists "$system_dir/manifest.txt" "standalone system backup writes manifest"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" \
        "standalone system backup removes the common lock"

    init_case t_standalone_incus
    out="$T/out"
    use_incus
    "$CREATE_INCUS" >"$out" 2>&1 </dev/null
    rc=$?
    assert_status 0 "$rc" "create_incus_backup.sh runs standalone"
    assert_contains "$out" "Incus:  OK" "standalone incus summary reports success"
    assert_not_contains "$out" "Using GPG key" "standalone incus backup does not use GPG"
    assert_eq "" "$(find "$TEST_BACKUP_DIR" -name '*.gpg' -print -quit 2>/dev/null)" \
        "standalone incus backup writes no encrypted files"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" \
        "standalone incus backup removes the common lock"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    assert_no_residue "$incus_dir" "standalone incus backup leaves no temporary residue"

    # System, Incus and repack all take the same common lock.  backup_image.sh
    # deliberately does not take it and must stay usable while it is held.
    init_case t_shared_lock
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo locked > "$D/locked.txt"
    printf '%s\n' "$D/locked.txt" > "$TEST_INCLUDE"
    use_incus

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "shared-lock setup system backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    assert_status 0 "$rc" "shared-lock setup repack succeeds"
    image="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    assert_file_exists "$image" "shared-lock setup image exists"

    mkdir -p "$TEST_BACKUP_DIR"
    (
        exec 9>"$TEST_BACKUP_DIR/.backup.lock"
        flock -n 9 || exit 9
        : > "$T/lock_held"
        sleep 10
    ) &
    lock_pid=$!
    for i in {1..50}; do
        [[ -e "$T/lock_held" ]] && break
        sleep 0.1
    done

    : > "$TEST_SUDO_LOG"
    printf '%s\n' "$PASSWORD" | "$CREATE_SYSTEM" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "system backup rejects the shared lock"
    assert_contains "$out" "Another backup process is already running" \
        "system shared-lock error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "system shared-lock check happens before sudo"

    : > "$TEST_SUDO_LOG"
    "$CREATE_INCUS" >"$out" 2>&1 </dev/null
    rc=$?
    assert_status 1 "$rc" "incus backup rejects the shared lock"
    assert_contains "$out" "Another backup process is already running" \
        "incus shared-lock error is reported"

    : > "$TEST_SUDO_LOG"
    printf '%s\n' "$PASSWORD" | "$REPACK" "$system_dir" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "repack rejects the shared lock"
    assert_contains "$out" "Another backup process is already running" \
        "repack shared-lock error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "repack shared-lock check happens before sudo"
    assert_file_exists "$image" "repack lock failure keeps the existing image"

    RUN_INPUT="$PASSWORD"
    run_image "$out" --list "$image"
    rc=$?
    assert_status 0 "$rc" "image tool ignores the backup lock"
    assert_contains "$out" "${D#/}/locked.txt" "image tool works while the backup lock is held"
    assert_no_mapper "$FAKE_MAPPER_DIR" "image tool lock-free run closes its mapper"

    kill "$lock_pid" 2>/dev/null || true
    wait "$lock_pid" 2>/dev/null || true
}

test_config_and_script_location() {
    local out rc mnow conf env_backup
    init_case t_config
    out="$T/out"
    mnow="$(date +%Y.%m)"
    conf="$T/custom-backup.conf"
    env_backup="$T/env-backup"

    assert_file_exists "$REPO_DIR/backup.conf" "shared backup.conf exists next to scripts"
    printf 'keep\n' > "$T/data/file.txt"
    printf '%s\n' "$T/data/file.txt" > "$TEST_INCLUDE"

    cat > "$conf" <<EOF
BACKUP_DIR="$T/config-backup"
BACKUP_GPG_KEYS="$GPG_UID"
INCLUDE_LIST="$TEST_INCLUDE"
EXCLUDE_LIST="$TEST_EXCLUDE"
ZSTD_SYSTEM_LEVEL=1
ZSTD_INCUS_LEVEL=1
ZSTD_THREADS=1
BACKUP_MIN_FREE_MB=0
EOF

    printf '%s\n' "$PASSWORD" | env \
        -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST -u ZSTD_SYSTEM_LEVEL \
        -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS -u BACKUP_MIN_FREE_MB \
        -u BACKUP_GPG_KEYS \
        BACKUP_CONFIG="$conf" \
        "$CREATE" --only system >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create uses settings from BACKUP_CONFIG"
    assert_file_exists "$T/config-backup/$mnow/system/manifest.txt" \
        "config BACKUP_DIR is used for backup root"
    assert_file_missing "$T/config-backup/$mnow/system/help.md" \
        "help.md is not copied into backup directory"
    assert_file_missing "$T/config-backup/$mnow/system/help.txt" \
        "old help.txt name is not created"
    assert_file_missing "$T/config-backup/$mnow/system/repack_backup.sh" \
        "repack_backup.sh is not copied into backup directory"
    assert_file_missing "$T/config-backup/$mnow/system/restore_backup.sh" \
        "restore_backup.sh is not copied into backup directory"
    assert_file_missing "$T/config-backup/$mnow/system/backup_image.sh" \
        "backup_image.sh is not copied into backup directory"
    assert_no_residue "$T/config-backup" "config-driven backup leaves no residue"

    env BACKUP_CONFIG="$conf" BACKUP_DIR="$env_backup" \
        "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "dry-run with environment override succeeds"
    assert_contains "$out" "Backup root: $env_backup" \
        "environment BACKUP_DIR overrides backup.conf"
    assert_true "dry-run does not create overridden BACKUP_DIR" test ! -e "$env_backup"

    env BACKUP_CONFIG="$T/missing.conf" "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create fails when config file is missing"
    assert_contains "$out" "Config file not found" "missing config error is reported"

    grep -v '^BACKUP_DIR=' "$conf" > "$T/no-dir.conf"
    env -u BACKUP_DIR BACKUP_CONFIG="$T/no-dir.conf" \
        "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create fails when required BACKUP_DIR is missing"
    assert_contains "$out" "Required setting 'BACKUP_DIR' is missing" \
        "missing BACKUP_DIR error names the setting"

    grep -v '^BACKUP_GPG_KEYS=' "$conf" > "$T/no-gpg.conf"
    env -u BACKUP_GPG_KEYS BACKUP_CONFIG="$T/no-gpg.conf" \
        "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create fails when required BACKUP_GPG_KEYS is missing"
    assert_contains "$out" "Required setting 'BACKUP_GPG_KEYS' is missing" \
        "missing BACKUP_GPG_KEYS error names the setting"

    grep -v '^INCLUDE_LIST=' "$conf" > "$T/no-include.conf"
    env -u INCLUDE_LIST BACKUP_CONFIG="$T/no-include.conf" \
        "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create fails when required INCLUDE_LIST is missing"
    assert_contains "$out" "Required setting 'INCLUDE_LIST' is missing" \
        "missing INCLUDE_LIST error names the setting"

    sed 's/^ZSTD_SYSTEM_LEVEL=.*/ZSTD_SYSTEM_LEVEL=abc/' "$conf" > "$T/bad-level.conf"
    env -u ZSTD_SYSTEM_LEVEL BACKUP_CONFIG="$T/bad-level.conf" \
        "$CREATE" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "create rejects non-numeric ZSTD_SYSTEM_LEVEL"
    assert_contains "$out" "Setting 'ZSTD_SYSTEM_LEVEL' must be a non-negative integer" \
        "invalid numeric setting error is reported"

    env -u BACKUP_GPG_KEYS BACKUP_CONFIG="$T/no-gpg.conf" \
        "$REPACK" "$T" >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "repack fails when required BACKUP_GPG_KEYS is missing"
    assert_contains "$out" "Required setting 'BACKUP_GPG_KEYS' is missing" \
        "repack missing BACKUP_GPG_KEYS error names the setting"

    env BACKUP_CONFIG="$T/missing.conf" "$CREATE" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "create --help works without config file"

    env BACKUP_CONFIG="$T/missing.conf" "$REPACK" --help >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "repack --help works without config file"
}

test_config_search_and_package_layout() {
    local out rc name
    local src_dir pkg_lib pkg_bin sys_conf sys_dir src_conf explicit_conf
    local no_cfg_dir
    init_case t_config_search
    out="$T/out"
    sys_dir="$T/etc/backup-tools"
    src_dir="$T/src"
    pkg_lib="$T/pkg/usr/lib/backup-tools"
    pkg_bin="$T/pkg/usr/bin"
    no_cfg_dir="$T/no-config"
    mkdir -p "$sys_dir" "$src_dir" "$pkg_lib" "$pkg_bin" "$no_cfg_dir"

    # Simulate the installed package: real scripts in /usr/lib/backup-tools
    # and command symlinks in /usr/bin.
    cp -- "$REPO_DIR"/backup_common.sh "$REPO_DIR"/backup-tools \
        "$REPO_DIR"/create_backup.sh "$REPO_DIR"/create_system_backup.sh \
        "$REPO_DIR"/create_incus_backup.sh "$REPO_DIR"/repack_backup.sh \
        "$REPO_DIR"/backup_image.sh "$pkg_lib/"
    chmod +x -- "$pkg_lib"/*.sh "$pkg_lib/backup-tools"
    for name in backup-tools create_backup.sh create_system_backup.sh \
        create_incus_backup.sh repack_backup.sh backup_image.sh; do
        ln -s -- "../lib/backup-tools/$name" "$pkg_bin/$name"
    done

    : > "$sys_dir/include_list.txt"
    : > "$sys_dir/exclude_list.txt"
    sys_conf="$sys_dir/backup.conf"
    cat > "$sys_conf" <<EOF
BACKUP_DIR="$T/package-backup"
BACKUP_GPG_KEYS="$GPG_UID"
INCLUDE_LIST="\${BACKUP_CONFIG_DIR}/include_list.txt"
EXCLUDE_LIST="\${BACKUP_CONFIG_DIR}/exclude_list.txt"
ZSTD_SYSTEM_LEVEL=1
ZSTD_INCUS_LEVEL=1
ZSTD_THREADS=1
BACKUP_MIN_FREE_MB=0
EOF

    env -u BACKUP_CONFIG -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST \
        -u ZSTD_SYSTEM_LEVEL -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS \
        -u BACKUP_MIN_FREE_MB -u BACKUP_GPG_KEYS \
        BACKUP_SYSTEM_CONFIG="$sys_conf" \
        "$pkg_bin/create_backup.sh" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "installed-layout symlink finds system config"
    assert_contains "$out" "Backup root: $T/package-backup" \
        "installed-layout uses /etc/backup-tools config fallback"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "installed-layout dry-run works"

    env -u BACKUP_CONFIG -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST \
        -u ZSTD_SYSTEM_LEVEL -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS \
        -u BACKUP_MIN_FREE_MB -u BACKUP_GPG_KEYS \
        BACKUP_SYSTEM_CONFIG="$sys_conf" \
        "$pkg_bin/backup-tools" create --system --dry-run >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "installed-layout backup-tools symlink finds system config"
    assert_contains "$out" "Backup root: $T/package-backup" \
        "installed-layout backup-tools uses /etc/backup-tools config fallback"
    assert_contains "$out" "Dry run: no files will be created or changed" \
        "installed-layout backup-tools dry-run works"

    # Source layout: backup.conf next to the scripts takes precedence over the
    # system config path.
    cp -- "$REPO_DIR"/backup_common.sh "$REPO_DIR"/create_backup.sh \
        "$REPO_DIR"/create_system_backup.sh "$src_dir/"
    chmod +x -- "$src_dir"/*.sh
    : > "$T/src-include.txt"
    : > "$T/src-exclude.txt"
    src_conf="$src_dir/backup.conf"
    cat > "$src_conf" <<EOF
BACKUP_DIR="$T/src-backup"
BACKUP_GPG_KEYS="$GPG_UID"
INCLUDE_LIST="$T/src-include.txt"
EXCLUDE_LIST="$T/src-exclude.txt"
ZSTD_SYSTEM_LEVEL=1
ZSTD_INCUS_LEVEL=1
ZSTD_THREADS=1
BACKUP_MIN_FREE_MB=0
EOF
    env -u BACKUP_CONFIG -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST \
        -u ZSTD_SYSTEM_LEVEL -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS \
        -u BACKUP_MIN_FREE_MB -u BACKUP_GPG_KEYS \
        BACKUP_SYSTEM_CONFIG="$sys_conf" \
        "$src_dir/create_backup.sh" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "source-tree config next to scripts is used"
    assert_contains "$out" "Backup root: $T/src-backup" \
        "config next to scripts takes precedence over system config"

    # Explicit BACKUP_CONFIG takes precedence over both default locations.
    explicit_conf="$T/explicit.conf"
    cat > "$explicit_conf" <<EOF
BACKUP_DIR="$T/explicit-backup"
BACKUP_GPG_KEYS="$GPG_UID"
INCLUDE_LIST="$T/src-include.txt"
EXCLUDE_LIST="$T/src-exclude.txt"
ZSTD_SYSTEM_LEVEL=1
ZSTD_INCUS_LEVEL=1
ZSTD_THREADS=1
BACKUP_MIN_FREE_MB=0
EOF
    env -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST \
        -u ZSTD_SYSTEM_LEVEL -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS \
        -u BACKUP_MIN_FREE_MB -u BACKUP_GPG_KEYS \
        BACKUP_CONFIG="$explicit_conf" BACKUP_SYSTEM_CONFIG="$sys_conf" \
        "$src_dir/create_backup.sh" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 0 "$rc" "explicit BACKUP_CONFIG is used"
    assert_contains "$out" "Backup root: $T/explicit-backup" \
        "explicit BACKUP_CONFIG takes precedence over other configs"

    # No config anywhere: fail with a message mentioning both default paths.
    cp -- "$REPO_DIR"/backup_common.sh "$REPO_DIR"/backup-tools \
        "$REPO_DIR"/create_backup.sh "$REPO_DIR"/create_system_backup.sh \
        "$no_cfg_dir/"
    chmod +x -- "$no_cfg_dir"/*.sh
    env -u BACKUP_CONFIG -u BACKUP_DIR -u INCLUDE_LIST -u EXCLUDE_LIST \
        -u ZSTD_SYSTEM_LEVEL -u ZSTD_INCUS_LEVEL -u ZSTD_THREADS \
        -u BACKUP_MIN_FREE_MB -u BACKUP_GPG_KEYS \
        BACKUP_SYSTEM_CONFIG="$T/missing-system.conf" \
        "$no_cfg_dir/create_backup.sh" --dry-run --only system >"$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "missing config in all locations fails"
    assert_contains "$out" "Config file not found" \
        "missing config error is reported for all locations"
    assert_contains "$out" "/etc/backup-tools/backup.conf" \
        "missing config error mentions installed config path"
}

test_dry_run() {
    local out rc mnow snar
    init_case t_dryrun
    out="$T/out"

    mkdir -m 700 "$T/empty-gnupg"
    export GNUPGHOME="$T/empty-gnupg"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"

    RUN_INPUT=""
    run_create "$out" --dry-run --only system
    rc=$?
    assert_status 0 "$rc" "dry-run succeeds with missing GPG key"
    assert_contains "$out" "Dry run: no files will be created or changed" "dry-run reports no changes"
    assert_contains "$out" "would create full archive" "dry-run plans full archive when no .snar"
    assert_contains "$out" "GPG key not found" "dry-run warns about missing GPG key"
    assert_true "dry-run does not create BACKUP_DIR" test ! -e "$TEST_BACKUP_DIR"
    if GNUPGHOME="$T/empty-gnupg" gpg --batch --with-colons --list-secret-keys 2>/dev/null |
        grep -q '^sec:'; then
        fail "dry-run does not create a GPG key"
    else
        pass "dry-run does not create a GPG key"
    fi

    mnow="$(date +%Y.%m)"
    mkdir -p "$TEST_BACKUP_DIR/$mnow/system"
    snar="$TEST_BACKUP_DIR/$mnow/system/backup_system_${mnow}.snar"
    : > "$snar"
    : > "$TEST_BACKUP_DIR/$mnow/system/manifest.txt"

    RUN_INPUT=""
    run_create "$out" --dry-run --only system
    rc=$?
    assert_status 0 "$rc" "dry-run succeeds with existing incremental chain"
    assert_contains "$out" "_inc.tar.zst.gpg" "dry-run plans incremental archive when .snar exists"
    assert_true "dry-run leaves .snar untouched" test ! -s "$snar"
    assert_eq "" "$(find "$TEST_BACKUP_DIR/$mnow/system" -maxdepth 1 -name 'backup_system_*.tar.zst.gpg' -print)" \
        "dry-run does not create archives"

    RUN_INPUT=""
    run_create "$out" --dry-run --full --only system
    rc=$?
    assert_status 0 "$rc" "dry-run --full succeeds"
    assert_contains "$out" "_full.tar.zst.gpg" "dry-run --full plans full archive"

    export GNUPGHOME="$T/empty-gnupg"
    export INCLUDE_LIST="$T/missing-include"
    export EXCLUDE_LIST="$T/missing-exclude"
    RUN_INPUT=""
    run_create "$out" --dry-run --only incus
    rc=$?
    assert_status 0 "$rc" "dry-run --only incus does not require system include lists"
    assert_contains "$out" "Incus: not installed" "dry-run --only incus reports missing Incus"
}

test_unified_cli_dispatch() {
    local out rc mnow system_dir D image restore mountpoint
    init_case t_cli_dispatch
    use_incus
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    printf 'cli-payload\n' > "$D/cli.txt"
    printf '%s\n' "$D/cli.txt" > "$TEST_INCLUDE"

    RUN_INPUT=""
    run_cli "$out" create --incus --dry-run
    rc=$?
    assert_status 0 "$rc" "backup-tools create --incus --dry-run succeeds"
    assert_contains "$out" "Incus: would create separate archives" \
        "backup-tools create --incus dispatches to Incus backup"
    assert_not_contains "$out" "System: would create" \
        "backup-tools create --incus does not dispatch to system backup"

    RUN_INPUT=""
    run_cli "$out" create --dry-run
    rc=$?
    assert_status 0 "$rc" "backup-tools create --dry-run succeeds"
    assert_contains "$out" "Incus: would create separate archives" \
        "backup-tools create without selectors includes Incus"
    assert_contains "$out" "System: would create" \
        "backup-tools create without selectors includes system"

    RUN_INPUT="$PASSWORD"
    run_cli "$out" create --system
    rc=$?
    assert_status 0 "$rc" "backup-tools create --system succeeds"
    assert_file_exists "$system_dir/manifest.txt" \
        "backup-tools create --system creates manifest"
    assert_file_missing "$system_dir/help.md" \
        "backup-tools create --system does not copy help.md"

    RUN_INPUT="$PASSWORD"
    run_cli "$out" repack "$system_dir"
    rc=$?
    assert_status 0 "$rc" "backup-tools repack succeeds"
    image="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    assert_file_exists "$image" "backup-tools repack creates image"

    RUN_INPUT="$PASSWORD"
    run_cli "$out" list "$image"
    rc=$?
    assert_status 0 "$rc" "backup-tools list succeeds"
    assert_contains "$out" "${D#/}/cli.txt" "backup-tools list shows archived file"
    assert_no_mapper "$FAKE_MAPPER_DIR" "backup-tools list closes LUKS mapper"

    restore="$T/cli-restore"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" extract "$image" "$restore"
    rc=$?
    assert_status 0 "$rc" "backup-tools extract succeeds"
    assert_eq "cli-payload" "$(cat "$restore/${D#/}/cli.txt" 2>/dev/null || true)" \
        "backup-tools extract restores file content"

    mountpoint="$T/mnt/cli"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"
    RUN_INPUT="$PASSWORD"
    run_cli "$out" mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "backup-tools mount succeeds"
    assert_contains "$FAKE_MOUNT_LOG" "$mountpoint" "backup-tools mount targets mount point"
    assert_true "backup-tools mount keeps LUKS mapper open" \
        test -n "$(find "$FAKE_MAPPER_DIR" -maxdepth 1 -name 'backup-image-*' -print -quit)"

    RUN_INPUT="$PASSWORD"
    run_cli "$out" umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "backup-tools umount succeeds"
    assert_contains "$FAKE_UMOUNT_LOG" "$mountpoint" "backup-tools umount targets mount point"
    assert_no_mapper "$FAKE_MAPPER_DIR" "backup-tools umount closes LUKS mapper"
}

test_preflight_before_password() {
    local out rc mnow
    init_case t_preflight
    out="$T/out"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"

    export INCLUDE_LIST="$T/nope"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "missing include list fails"
    assert_contains "$out" "Include list not found" "missing include list error message"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "missing include list checked before sudo"
    export INCLUDE_LIST="$TEST_INCLUDE"

    mkdir -m 700 "$T/empty-gnupg"
    export GNUPGHOME="$T/empty-gnupg"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "missing GPG key fails non-interactively"
    assert_contains "$out" "GPG key" "missing GPG key error mentions GPG"
    assert_not_contains "$out" "Password for sudo" "missing GPG key fails before sudo password prompt"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "missing GPG key checked before sudo"
    export GNUPGHOME="$SHARED_GNUPGHOME"

    export FAKE_SUDO_PASSWORD="correct-password"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="wrong-password"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "wrong sudo password fails"
    assert_contains "$out" "Wrong sudo password" "wrong sudo password message"
    assert_true "no backup files created after wrong password" test ! -d "$TEST_BACKUP_DIR/$(date +%Y.%m)"
    export FAKE_SUDO_PASSWORD="$PASSWORD"

    cat > "$T/bin/findmnt" <<'EOF'
#!/usr/bin/env bash
printf '/\n'
EOF
    chmod +x "$T/bin/findmnt"
    export BACKUP_SKIP_MOUNT_CHECK=0
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "root filesystem mount is rejected"
    assert_contains "$out" "root filesystem" "mount check error message"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "mount check happens before sudo"
    rm -f -- "$T/bin/findmnt"
    export BACKUP_SKIP_MOUNT_CHECK=1

    export BACKUP_MIN_FREE_MB=999999999
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "insufficient free space fails"
    assert_contains "$out" "Not enough free space" "free space error message"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "free space check happens before sudo"
    export BACKUP_MIN_FREE_MB=0

    mkdir -p "$TEST_BACKUP_DIR"
    (
        exec 9>"$TEST_BACKUP_DIR/.backup.lock"
        flock -n 9 || exit 9
        touch "$T/lock_held"
        sleep 10
    ) &
    local lock_pid=$!
    local i
    for i in {1..50}; do
        [[ -e "$T/lock_held" ]] && break
        sleep 0.1
    done
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    kill "$lock_pid" 2>/dev/null || true
    wait "$lock_pid" 2>/dev/null || true
    assert_status 1 "$rc" "second concurrent backup is rejected"
    assert_contains "$out" "Another backup process is already running" "lock error message"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "lock check happens before sudo"

    mnow="$(date +%Y.%m)"
    mkdir -p "$TEST_BACKUP_DIR/$mnow/system"
    : > "$TEST_BACKUP_DIR/$mnow/system/backup_system_${mnow}.snar"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "existing .snar without manifest is rejected"
    assert_contains "$out" "Manifest is missing for existing incremental chain" \
        "missing manifest error suggests --full"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "manifest chain check happens before sudo"
    rm -f -- "$TEST_BACKUP_DIR/$mnow/system/backup_system_${mnow}.snar"

    if [[ "$(id -u)" != "0" ]]; then
        chmod 555 "$TEST_BACKUP_DIR/$mnow/system"
        : > "$TEST_SUDO_LOG"
        RUN_INPUT="$PASSWORD"
        run_create "$out" --only system
        rc=$?
        chmod 755 "$TEST_BACKUP_DIR/$mnow/system"
        assert_status 1 "$rc" "non-writable month directory is rejected"
        assert_eq "" "$(cat "$TEST_SUDO_LOG")" "writability check happens before sudo"
    else
        skip "non-writable directory check skipped when running as root"
    fi
}

test_system_full_inc_full() {
    local out rc mnow system_dir D restore old_full old_inc new_full
    local snar snar_sha_before
    init_case t_system
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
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
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "first system backup succeeds"
    assert_contains "$out" "Creating full system backup" "first run creates full archive"
    assert_contains "$out" "Include path not found, skipping: $D/not-there.txt" \
        "missing literal include is reported as warning"
    assert_contains "$out" "Include pattern matched nothing, skipping: $D/nomatch/*.missing" \
        "unmatched wildcard include is reported as warning"
    assert_contains "$out" "System: OK" "system summary reports success"
    assert_not_contains "$out" "[sudo] password" "system backup does not show a repeated sudo prompt"
    assert_contains "$TEST_SUDO_LOG" "--prompt=" "sudo calls suppress password prompts"
    assert_not_contains "$out" $'\033[' "non-interactive system log has no ANSI colors"
    assert_not_contains "$out" $'\r' "non-interactive system log has no progress updates"

    shopt -s nullglob
    local fulls=("$system_dir"/backup_system_*_full.tar.zst.gpg)
    local incs=("$system_dir"/backup_system_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "one full archive created"
    assert_eq 0 "${#incs[@]}" "no incremental archive on first run"
    old_full="${fulls[0]:-}"
    assert_file_exists "$old_full" "full archive file exists"
    if [[ "$(basename -- "$old_full")" =~ ^backup_system_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_full\.tar\.zst\.gpg$ ]]; then
        pass "full archive name uses DATETIME with seconds"
    else
        fail "full archive name uses DATETIME with seconds" "got $(basename -- "$old_full")"
    fi

    snar="$system_dir/backup_system_${mnow}.snar"
    assert_file_exists "$snar" ".snar file created"
    assert_file_missing "$system_dir/help.md" "help.md is not copied to system backup directory"
    assert_file_missing "$system_dir/help.txt" "old help.txt name is not copied"
    assert_file_missing "$system_dir/repack_backup.sh" "repack_backup.sh is not copied to system backup directory"
    assert_file_missing "$system_dir/restore_backup.sh" "restore_backup.sh is not copied to system backup directory"
    assert_file_missing "$system_dir/backup_image.sh" "backup_image.sh is not copied to system backup directory"

    local manifest="$system_dir/manifest.txt"
    assert_file_exists "$manifest" "manifest.txt created"
    assert_eq $'# type\tfilename\tcreated\tsize_bytes\tsha256' "$(head -n1 "$manifest")" \
        "manifest has TSV header comment"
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
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" "lock file removed after first backup"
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
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "second system backup succeeds"
    assert_contains "$out" "Creating inc system backup" "second run creates incremental archive"

    shopt -s nullglob
    fulls=("$system_dir"/backup_system_*_full.tar.zst.gpg)
    incs=("$system_dir"/backup_system_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "still one full archive after incremental run"
    assert_eq 1 "${#incs[@]}" "one incremental archive created"
    old_inc="${incs[0]:-}"
    if [[ "$(basename -- "$old_inc")" =~ ^backup_system_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_inc\.tar\.zst\.gpg$ ]]; then
        pass "incremental archive name uses DATETIME with seconds"
    else
        fail "incremental archive name uses DATETIME with seconds" "got $(basename -- "$old_inc")"
    fi
    assert_file_missing "$system_dir/help.md" "help.md is still not copied on incremental run"
    assert_file_missing "$system_dir/repack_backup.sh" "repack_backup.sh is still not copied on incremental run"
    assert_file_missing "$system_dir/restore_backup.sh" "restore_backup.sh is still not copied on incremental run"
    assert_file_missing "$system_dir/backup_image.sh" "backup_image.sh is still not copied on incremental run"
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

    # Apply full + incremental to verify incremental semantics.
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
    run_create "$out" --full --only system
    rc=$?
    assert_status 0 "$rc" "forced full backup succeeds"
    assert_contains "$out" "Creating full system backup" "forced --full creates full archive"
    shopt -s nullglob
    fulls=("$system_dir"/backup_system_*_full.tar.zst.gpg)
    incs=("$system_dir"/backup_system_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 2 "${#fulls[@]}" "old full archive is kept after --full"
    assert_eq 1 "${#incs[@]}" "old incremental archive is kept after --full"
    new_full=""
    local f
    for f in "${fulls[@]}"; do
        if [[ "$f" != "$old_full" ]]; then
            new_full="$f"
        fi
    done
    assert_file_exists "$new_full" "new forced full archive exists"
    assert_eq 1 "$(manifest_row_count "$manifest")" "manifest active chain resets to one full entry"
    if read_manifest_row "$manifest" 1; then
        assert_eq "full" "$ROW_TYPE" "manifest after --full starts with full"
        assert_eq "$(basename -- "$new_full")" "$ROW_FILE" "manifest after --full references new full archive"
        assert_eq "$(stat -c '%s' -- "$new_full")" "$ROW_SIZE" "manifest after --full has new size"
        assert_eq "$(sha256sum -- "$new_full" | awk '{print $1}')" "$ROW_SHA" \
            "manifest after --full has new sha256"
    else
        fail "manifest after --full first row is readable"
    fi
    assert_no_residue "$TEST_BACKUP_DIR" "no temporary residue after forced full backup"
}

test_system_failure_atomic_and_tar_warning() {
    local out rc mnow system_dir
    init_case t_atomic
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    echo "payload" > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"

    export FAKE_SUDO_FAIL_TAR=1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    unset FAKE_SUDO_FAIL_TAR
    assert_status 1 "$rc" "failed system pipeline exits non-zero"
    assert_contains "$out" "System: FAILED" "summary reports failed system backup"
    assert_contains "$out" "tar/sudo failed with status 2" "tar failure status is reported"
    assert_file_missing "$system_dir/manifest.txt" "manifest not updated on failed backup"
    assert_file_missing "$system_dir/backup_system_${mnow}.snar" ".snar not updated on failed backup"
    assert_eq "" "$(find "$system_dir" -maxdepth 1 -name 'backup_system_*.tar.zst.gpg' -print 2>/dev/null)" \
        "no archive left behind on failed backup"
    assert_no_residue "$TEST_BACKUP_DIR" "failed backup cleans partial and temporary files"

    # Simulate tar exit 1 (warning): script must treat it as success.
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
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    unset FAKE_TAR_FORCE_EXIT1
    rm -f -- "$T/bin/tar"
    assert_status 0 "$rc" "tar warning exit code 1 does not abort backup"
    assert_contains "$out" "tar reported warnings" "tar warning is logged"
    assert_eq 1 "$(manifest_row_count "$system_dir/manifest.txt")" "manifest updated after tar warning"
    assert_file_exists "$system_dir/backup_system_${mnow}.snar" ".snar updated after tar warning"
}

test_incus_success_after_failure() {
    local out rc mnow incus_dir
    local profiles_archive networks_archive database_archive
    init_case t_incus_success
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    export INCUS_SOCKET="$T/custom-incus.sock"
    export FAKE_INCUS_LOG="$T/incus.log"
    export FAKE_INCUS_SOCKET_LOG="$T/incus-socket.log"
    export INCLUDE_LIST="$T/no-such-include"
    export EXCLUDE_LIST="$T/no-such-exclude"

    RUN_INPUT=""
    run_create "$out" --only incus
    rc=$?
    assert_status 0 "$rc" "incus-only backup succeeds"
    assert_file_missing "$incus_dir/help.md" "help.md is not copied to incus backup directory"
    assert_contains "$out" "Incus backup completed successfully" "incus backup logs success"
    assert_contains "$out" "Incus:  OK" "summary reports incus success"
    assert_contains "$out" "System: skipped (--only)" "summary reports system skipped"
    assert_not_contains "$out" "Using GPG key" "incus backup does not use GPG"
    assert_not_contains "$out" "Password for sudo" "incus-only backup does not ask for sudo password"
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

    local f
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

    local json
    json="$(tar -I zstd -xOf "$profiles_archive" profiles/custom.json 2>/dev/null || true)"
    assert_contains "$T/profiles.list" "profiles/custom.json" "profile JSON extracted from archive path"
    if [[ "$json" == *'"name": "custom"'* || "$json" == *'"name":"custom"'* ]]; then
        pass "profile JSON contains custom profile metadata"
    else
        fail "profile JSON contains custom profile metadata" "got: $json"
    fi
    local sql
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
    assert_no_residue "$incus_dir" "no temporary residue in incus backup directory"
    assert_eq "" "$(find "$incus_dir" -name '.*' -print -quit 2>/dev/null)" \
        "no hidden temporary files left in incus backup directory"
}

test_incus_absent() {
    local out rc
    if [[ -n "$(env PATH="$BASE_PATH" command -v incus 2>/dev/null || true)" ]]; then
        skip "incus-absent tests skipped because incus is installed on host PATH"
        return 0
    fi
    init_case t_incus_absent
    out="$T/out"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only incus
    rc=$?
    assert_status 1 "$rc" "--only incus fails when incus is absent"
    assert_contains "$out" "incus is not installed, but --only incus was requested" \
        "missing incus error for --only incus"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "missing incus check happens before sudo"

    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "system backup succeeds without incus installed"
    assert_contains "$out" "System: OK" "system backup summary success without incus"

    init_case t_incus_absent_both
    out="$T/out"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 0 "$rc" "combined backup succeeds when incus is absent"
    assert_contains "$out" "Incus is not installed; Incus backup skipped" \
        "combined backup warns that incus is skipped"
    assert_contains "$out" "System: OK" "combined backup still creates system backup"
}

test_incus_partial_failures() {
    local out rc mnow incus_dir p_archive d_archive
    init_case t_incus_partial
    out="$T/out"
    mnow="$(date +%Y.%m)"
    incus_dir="$TEST_BACKUP_DIR/$mnow/incus"
    use_incus
    export INCLUDE_LIST="$T/no-include"
    export EXCLUDE_LIST="$T/no-exclude"
    export FAKE_INCUS_FAIL="export:ct-two profiles:custom"

    RUN_INPUT=""
    run_create "$out" --only incus
    rc=$?
    assert_status 1 "$rc" "partial incus failure with --only incus exits 1"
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
    assert_no_residue "$incus_dir" "partial incus failure removes temporary/part files"
    assert_eq "" "$(find "$incus_dir" -name '.*' -print -quit 2>/dev/null)" \
        "no hidden temporary files left after partial incus failure"

    # Combined run: incus failure must not stop system backup; exit status is 2.
    export BACKUP_DIR="$T/backup2"
    export INCLUDE_LIST="$TEST_INCLUDE"
    export EXCLUDE_LIST="$TEST_EXCLUDE"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"
    : > "$TEST_EXCLUDE"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out"
    rc=$?
    assert_status 2 "$rc" "incus failure with successful system backup exits 2"
    assert_contains "$out" "Incus backup failed; continuing with system backup" \
        "combined run logs that incus failure continues to system"
    assert_contains "$out" "Incus:  FAILED" "combined summary reports incus failure"
    assert_contains "$out" "System: OK" "combined summary reports system success"
    local sys2="$T/backup2/$mnow/system"
    assert_eq 1 "$(find "$sys2" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print 2>/dev/null | wc -l)" \
        "system archive created despite incus failure"
    assert_file_exists "$sys2/manifest.txt" "system manifest created despite incus failure"
    assert_no_residue "$T/backup2" "combined run leaves no temporary residue"

    # Database partial failure: keep successful dump, archive it, return error.
    export BACKUP_DIR="$T/backup3"
    export FAKE_INCUS_FAIL="sql-local"
    export INCLUDE_LIST="$T/no-include"
    export EXCLUDE_LIST="$T/no-exclude"
    RUN_INPUT=""
    run_create "$out" --only incus
    rc=$?
    assert_status 1 "$rc" "partial database dump failure exits 1"
    assert_contains "$out" "Failed to dump Incus local database" "local database failure is logged"
    shopt -s nullglob
    d_files=("$BACKUP_DIR/$mnow/incus"/database_*.tar.zst)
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
    assert_no_residue "$BACKUP_DIR/$mnow/incus" "database partial failure cleans temporary files"

    # Instance list failure: continue with profiles/networks/database.
    export BACKUP_DIR="$T/backup4"
    export FAKE_INCUS_FAIL="list"
    RUN_INPUT=""
    run_create "$out" --only incus
    rc=$?
    assert_status 1 "$rc" "instance list failure exits 1"
    assert_contains "$out" "Failed to get Incus instance list" "instance list failure is logged"
    assert_eq 1 "$(find "$BACKUP_DIR/$mnow/incus" -maxdepth 1 -name 'profiles_*.tar.zst' -print 2>/dev/null | wc -l)" \
        "profiles archive still created after instance list failure"
    assert_eq 1 "$(find "$BACKUP_DIR/$mnow/incus" -maxdepth 1 -name 'database_*.tar.zst' -print 2>/dev/null | wc -l)" \
        "database archive still created after instance list failure"
    assert_no_residue "$BACKUP_DIR/$mnow/incus" "instance list failure cleans temporary files"
}

test_signal_cleanup() {
    local out rc marker mnow
    init_case t_signal_incus
    out="$T/out"
    marker="$T/hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    use_incus
    export INCLUDE_LIST="$T/no-include"
    export EXCLUDE_LIST="$T/no-exclude"
    export FAKE_INCUS_HANG_MARKER="$marker"
    export FAKE_INCUS_HANG_MATCH="export"

    rc="$(run_create_with_sigint "$out" "$marker" "$T/input" --only incus)"
    assert_status 130 "$rc" "SIGINT during incus backup exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT trap is logged during incus backup"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" \
        "SIGINT during incus backup removes lock file"
    assert_no_residue "$TEST_BACKUP_DIR" \
        "SIGINT during incus backup removes temporary files"

    init_case t_signal_system
    out="$T/out"
    marker="$T/hang.marker"
    mnow="$(date +%Y.%m)"
    printf '%s\n' "$PASSWORD" > "$T/input"
    echo data > "$T/data/f"
    printf '%s\n' "$T/data/f" > "$TEST_INCLUDE"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_SECONDS=30

    rc="$(run_create_with_sigint "$out" "$marker" "$T/input" --only system)"
    assert_status 130 "$rc" "SIGINT during system backup exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT trap is logged during system backup"
    assert_file_missing "$TEST_BACKUP_DIR/.backup.lock" \
        "SIGINT during system backup removes lock file"
    assert_file_missing "$TEST_BACKUP_DIR/$mnow/system/manifest.txt" \
        "SIGINT during system backup does not create manifest"
    assert_no_residue "$TEST_BACKUP_DIR" \
        "SIGINT during system backup removes temporary and part files"
}

test_terminal_logging_and_progress() {
    local out rc mnow system_dir D file_abs

    # Plain non-TTY run stays free of colors and progress line.
    init_case t_terminal_plain
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo payload > "$D/plain.txt"
    printf '%s\n' "$D/plain.txt" > "$TEST_INCLUDE"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "non-terminal backup succeeds"
    assert_not_contains "$out" $'\033[' "non-terminal output contains no ANSI escapes"
    assert_not_contains "$out" $'\r' "non-terminal output contains no carriage returns"
    assert_not_contains "$out" "Archiving:" "non-terminal output contains no progress line"

    # Interactive run: colored INFO/WARN and a live current-file tar line.
    init_case t_terminal_pty
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    file_abs="$D/pty-file.txt"
    echo payload > "$file_abs"
    printf '%s\n%s\n' "$file_abs" "$D/missing-warn.txt" > "$TEST_INCLUDE"

    rc="$(run_in_pty "$out" "$PASSWORD" "$CREATE" --only system)"
    assert_status 0 "$rc" "pty backup succeeds"
    assert_eq 1 "$(grep -a -Fc 'Password for sudo:' "$out" || true)" \
        "pty backup asks for the sudo password exactly once"
    assert_eq 1 "$(grep -a -Fc 'Using GPG key:' "$out" || true)" \
        "pty backup resolves the GPG key exactly once"
    assert_contains "$out" $'\033[1;32m[INFO]\033[0m' "interactive INFO log is colored green"
    assert_contains "$out" $'\033[1;33m[WARN]\033[0m' "interactive WARN log is colored yellow"
    assert_contains "$out" "Archiving:" "interactive tar progress label is shown"
    assert_contains "$out" "$file_abs" "interactive tar progress shows current filename"
    assert_contains "$out" $'\r' "interactive progress updates use carriage returns"
    assert_true "pty backup creates archive" test -f "$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
    assert_no_residue "$TEST_BACKUP_DIR" "pty backup leaves no temporary progress FIFO"

    sleep 1
    out="$T/repack-out"
    rc="$(run_in_pty "$out" "$PASSWORD" "$REPACK" "$system_dir")"
    assert_status 0 "$rc" "pty repack succeeds"
    assert_eq 1 "$(grep -a -Fc 'Password for sudo:' "$out" || true)" \
        "pty repack asks for the sudo password exactly once"
    assert_eq 1 "$(grep -a -Fc 'Using GPG key:' "$out" || true)" \
        "pty repack resolves the GPG key exactly once"
    assert_contains "$out" "Extracting:" "interactive repack shows extraction progress"
    assert_contains "$out" "Building SquashFS image:" "interactive repack shows SquashFS build log"
    assert_contains "$out" $'\033[1;32m[INFO]\033[0m' "interactive repack INFO log is colored green"
    assert_contains "$out" $'\r' "interactive repack progress uses carriage returns"
    assert_no_residue "$TEST_BACKUP_DIR" "pty repack leaves no temporary progress FIFO"
    assert_no_mapper "$FAKE_MAPPER_DIR" "pty repack leaves no LUKS mapper"
    assert_true "pty repack creates SquashFS/LUKS image" \
        test -f "$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"

    # ERROR logging is red in a terminal, and NO_COLOR disables all colors.
    out="$T/out-error"
    rc="$(run_in_pty "$out" "" "$CREATE" --bad-option)"
    assert_status 1 "$rc" "invalid option exits in terminal"
    assert_contains "$out" $'\033[1;31m[ERROR]\033[0m' "interactive ERROR log is colored red"

    out="$T/out-nocolor"
    rc="$(run_in_pty "$out" "" env NO_COLOR=1 "$CREATE" --bad-option)"
    assert_status 1 "$rc" "NO_COLOR invalid option still exits"
    assert_not_contains "$out" $'\033[' "NO_COLOR disables ANSI escapes in terminal"
}

test_repack_chain() {
    local out rc mnow system_dir D full inc new_image new_key new_header restore
    local manifest bundle key_hex luks_uuid tamper_dir tamper_inc badcrypt_dir badcrypt_full
    local badcrypt_sha badcrypt_manifest mksquashfs_log extract_staging
    init_case t_repack
    mksquashfs_log="$T/mksquashfs.args"
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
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
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "repack setup full backup succeeds"

    printf 'keep-v2\n' > "$D/keep.txt"
    rm -f -- "$D/tree/remove-me.txt"
    printf 'new-file\n' > "$D/tree/new.txt"
    printf 'w3\n' > "$D/wild/w3.dat"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "repack setup incremental backup succeeds"

    shopt -s nullglob
    local fulls=("$system_dir"/backup_system_*_full.tar.zst.gpg)
    local incs=("$system_dir"/backup_system_*_inc.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#fulls[@]}" "repack setup has one full archive"
    assert_eq 1 "${#incs[@]}" "repack setup has one incremental archive"
    full="${fulls[0]:-}"
    inc="${incs[0]:-}"

    # Manifest verification failure must not modify anything.
    mkdir -p "$TEST_BACKUP_DIR/tamper"
    cp -a "$system_dir" "$TEST_BACKUP_DIR/tamper/system"
    tamper_dir="$TEST_BACKUP_DIR/tamper/system"
    tamper_inc="$(find "$tamper_dir" -maxdepth 1 -name 'backup_system_*_inc.tar.zst.gpg' -print -quit)"
    printf 'X' | dd of="$tamper_inc" bs=1 seek=10 conv=notrunc status=none
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$tamper_dir"
    rc=$?
    assert_status 1 "$rc" "repack rejects archive with tampered contents"
    assert_contains "$out" "SHA-256 mismatch" "repack tamper error mentions SHA-256 mismatch"
    assert_true "sudo authentication is established before manifest verification" \
        grep -Fq -- "--validate" "$TEST_SUDO_LOG"
    assert_eq 2 "$(find "$tamper_dir" -maxdepth 1 -name 'backup_system_*.tar.zst.gpg' -print | wc -l)" \
        "tampered chain files remain intact"
    assert_no_residue "$TEST_BACKUP_DIR" "failed tampered repack leaves no staging directory"

    # Failure during extraction (after staging and password validation) must
    # clean up the staging directory and leave the old chain intact.
    mkdir -p "$TEST_BACKUP_DIR/badcrypt"
    cp -a "$system_dir" "$TEST_BACKUP_DIR/badcrypt/system"
    badcrypt_dir="$TEST_BACKUP_DIR/badcrypt/system"
    badcrypt_full="$(find "$badcrypt_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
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
    assert_eq 2 "$(find "$badcrypt_dir" -maxdepth 1 -name 'backup_system_*.tar.zst.gpg' -print | wc -l)" \
        "failed extraction leaves old chain archives intact"
    assert_no_residue "$TEST_BACKUP_DIR" "failed extraction removes staging directory"
    assert_no_mapper "$FAKE_MAPPER_DIR" "failed extraction leaves no mapper"

    # Wrong password must fail before staging and leave the chain untouched.
    : > "$TEST_SUDO_LOG"
    export FAKE_SUDO_PASSWORD="correct-password"
    RUN_INPUT="wrong-password"
    run_repack "$out" "$system_dir"
    rc=$?
    export FAKE_SUDO_PASSWORD="$PASSWORD"
    assert_status 1 "$rc" "repack rejects wrong sudo password"
    assert_contains "$out" "Wrong sudo password" "repack wrong password message"
    assert_not_contains "$out" "Verifying " "repack requests sudo before manifest verification"
    assert_file_exists "$full" "old full archive kept after wrong repack password"
    assert_file_exists "$inc" "old incremental archive kept after wrong repack password"
    assert_no_residue "$TEST_BACKUP_DIR" "wrong repack password leaves no staging directory"

    # Simulate the sudo timestamp expiring while mksquashfs runs: the next
    # privileged command must refresh it using the stored password.  Also
    # record the SquashFS staging filename to check that it has no doubled
    # .squashfs suffix.
    cat > "$T/bin/mksquashfs" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$mksquashfs_log"
rm -f -- "\${FAKE_SUDO_AUTH_FILE:-}"
exec "$REAL_MKSQUASHFS" "\$@"
EOF
    chmod +x "$T/bin/mksquashfs"

    # Repack must not copy or update documentation in backup directories, but
    # must preserve legacy help.md files left by older versions.
    printf 'legacy help\n' > "$system_dir/help.md"

    # Successful repack from the system directory without an explicit path.
    rm -f -- "$TEST_SUDO_AUTH"
    : > "$TEST_SUDO_LOG"
    (
        cd "$system_dir" || exit 1
        printf '%s\n' "$PASSWORD" | "$REPACK"
    ) >"$out" 2>&1
    rc=$?
    rm -f -- "$T/bin/mksquashfs"
    assert_status 0 "$rc" "repack succeeds from cwd without directory argument"
    assert_true "repack refreshes sudo after long mksquashfs" \
        test -e "$TEST_SUDO_AUTH"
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
    assert_contains "$out" "Building SquashFS image:" "repack logs SquashFS build"
    assert_contains "$out" "Removing extracted files to free space:" \
        "repack removes the extracted tree after SquashFS creation"
    assert_contains "$out" "Removing SquashFS staging file to free space:" \
        "repack removes the SquashFS staging file after LUKS creation"
    assert_contains "$out" "Verified LUKS2 image and SquashFS filesystem" \
        "repack verifies LUKS2 image and filesystem"
    assert_contains "$out" "Done:" "repack logs completion"
    local mksq_line rm_extract_line luks_format_line rm_sqfs_line header_line
    mksq_line="$(grep -n 'mksquashfs ' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
    rm_extract_line="$(grep -n 'rm -rf -- .*\.tmp-repack-.*/extract' "$TEST_SUDO_LOG" | head -1 | cut -d: -f1)"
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
    local images=("$system_dir"/backup_system_*_full.squashfs.luks.img)
    local keys=("$system_dir"/backup_system_*.luks-key.gpg)
    local headers=("$system_dir"/backup_system_*.luks-header)
    local old_archives=("$system_dir"/backup_system_*.tar.zst.gpg)
    shopt -u nullglob
    assert_eq 1 "${#images[@]}" "repack creates exactly one SquashFS/LUKS image"
    assert_eq 1 "${#keys[@]}" "repack creates exactly one key bundle"
    assert_eq 1 "${#headers[@]}" "repack creates exactly one header backup"
    assert_eq 0 "${#old_archives[@]}" "repack removes all old tar chain archives"
    new_image="${images[0]:-}"
    new_key="${keys[0]:-}"
    new_header="${headers[0]:-}"
    if [[ "$new_image" != "$full" && -f "$new_image" && "$(basename -- "$new_image")" =~ ^backup_system_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}_full\.squashfs\.luks\.img$ ]]; then
        pass "repack creates a new image name"
    else
        fail "repack creates a new image name" "new_image=$new_image"
    fi
    local sidecar_base
    sidecar_base="$(basename -- "$new_image")"
    sidecar_base="${sidecar_base%_full.squashfs.luks.img}"
    assert_eq "${sidecar_base}.luks-key.gpg" "$(basename -- "$new_key")" \
        "key bundle name matches image sidecar naming"
    assert_eq "${sidecar_base}.luks-header" "$(basename -- "$new_header")" \
        "header backup name matches image sidecar naming"
    if [[ "$sidecar_base" =~ ^backup_system_[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9]{6}$ ]]; then
        pass "key and header timestamps match the image timestamp"
    else
        fail "key and header timestamps match the image timestamp" "base=$sidecar_base"
    fi
    assert_file_missing "$full" "repack removes old full archive"
    assert_file_missing "$inc" "repack removes old incremental archive"
    assert_file_missing "$system_dir/backup_system_${mnow}.snar" "repack removes .snar file"
    assert_no_residue "$TEST_BACKUP_DIR" "repack leaves no staging directory or temp files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "repack leaves no LUKS mapper"

    assert_eq "600" "$(stat -c '%a' -- "$new_image")" "image permissions are 0600"
    assert_eq "600" "$(stat -c '%a' -- "$new_key")" "key bundle permissions are 0600"
    assert_eq "600" "$(stat -c '%a' -- "$new_header")" "header backup permissions are 0600"
    assert_eq "LUKS" "$(head -c 4 -- "$new_header")" "header backup starts with LUKS magic"

    manifest="$system_dir/manifest.txt"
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
    assert_eq "legacy help" "$(cat -- "$system_dir/help.md" 2>/dev/null || true)" \
        "repack preserves legacy help.md in the system backup directory"
    assert_not_contains "$out" "Installed image help" \
        "repack does not install image help into backup directory"
    assert_file_missing "$system_dir/repack_backup.sh" "repack script is not copied into backup directory"
    assert_file_missing "$system_dir/restore_backup.sh" "restore script is not copied into backup directory"
    assert_file_missing "$system_dir/backup_image.sh" "backup_image.sh is not copied into backup directory"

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
    local keyslot_count
    keyslot_count="$("$REAL_CRYPTSETUP" luksDump "$new_image" 2>/dev/null | awk '
        /^Keyslots:/ { in_slots = 1; next }
        /^Tokens:/ { in_slots = 0 }
        in_slots && /^  [0-9]+:/ { count++ }
        END { print count + 0 }
    ')"
    assert_eq 1 "$keyslot_count" "LUKS2 image has exactly one keyslot"
    if grep -R -F -q -- "$key_hex" "$system_dir"; then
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
    run_image "$out" --list "$new_image"
    rc=$?
    assert_status 0 "$rc" "backup_image.sh --list succeeds"
    assert_contains "$out" "${D#/}/keep.txt" "image list contains archived file"
    assert_no_mapper "$FAKE_MAPPER_DIR" "image --list closes LUKS mapper"

    restore="$T/repacked-restore"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --extract "$new_image" "$restore"
    rc=$?
    assert_status 0 "$rc" "backup_image.sh extracts the image"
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
    assert_status 1 "$rc" "repack rejects directory outside BACKUP_DIR"
    assert_contains "$out" "inside BACKUP_DIR" "repack outside path error message"

    mkdir -p "$TEST_BACKUP_DIR/empty/system"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$TEST_BACKUP_DIR/empty/system"
    rc=$?
    assert_status 1 "$rc" "repack rejects directory without manifest"
    assert_contains "$out" "Manifest not found" "repack missing manifest error message"

    mkdir -p "$TEST_BACKUP_DIR/bad/system"
    {
        printf '%s\n' $'# type\tfilename\tcreated\tsize_bytes\tsha256'
        printf '%s\n' $'full\tfake.tar.zst.gpg\t2026.01.01-000000\t12\tnot-a-sha256'
    } > "$TEST_BACKUP_DIR/bad/system/manifest.txt"
    : > "$TEST_BACKUP_DIR/bad/system/fake.tar.zst.gpg"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$TEST_BACKUP_DIR/bad/system"
    rc=$?
    assert_status 1 "$rc" "repack rejects malformed manifest"
    assert_contains "$out" "Invalid sha256" "repack malformed manifest error message"

    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    assert_status 1 "$rc" "repack rejects already repacked directory"
    assert_contains "$out" "already repacked" "already repacked error mentions manifest image"
    assert_file_exists "$new_image" "already repacked error keeps image"
    assert_no_residue "$TEST_BACKUP_DIR" "already repacked error leaves no residue"
}

test_system_verification_failure_cleanup() {
    local out rc mnow system_dir D
    local old_full manifest snar old_full_sha manifest_sha snar_sha
    init_case t_verify_fail
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo "v1" > "$D/verify.txt"
    printf '%s\n' "$D/verify.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "verification-failure setup backup succeeds"
    old_full="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
    manifest="$system_dir/manifest.txt"
    snar="$system_dir/backup_system_${mnow}.snar"
    old_full_sha="$(sha256sum -- "$old_full" | awk '{print $1}')"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"
    snar_sha="$(sha256sum -- "$snar" | awk '{print $1}')"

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

    echo "v2" > "$D/verify.txt"
    sleep 1
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "verification failure fails the system backup"
    assert_contains "$out" "public key decryption failed: Timeout" \
        "verification failure reports GnuPG error"
    assert_contains "$out" "Archive verification failed (gpg=2" \
        "verification failure reports pipeline status"
    assert_contains "$out" "partial archive removed; snapshot and manifest unchanged" \
        "verification failure explains cleanup"
    assert_contains "$out" "System: FAILED" "verification failure is reported in summary"
    assert_eq 1 "$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print | wc -l)" \
        "old full archive remains after verification failure"
    assert_eq 0 "$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_inc.tar.zst.gpg' -print | wc -l)" \
        "failed incremental archive is removed"
    assert_eq "$old_full_sha" "$(sha256sum -- "$old_full" | awk '{print $1}')" \
        "old full archive content is unchanged after verification failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest is unchanged after verification failure"
    assert_eq "$snar_sha" "$(sha256sum -- "$snar" | awk '{print $1}')" \
        "snapshot file is unchanged after verification failure"
    assert_no_residue "$TEST_BACKUP_DIR" "verification failure cleans partial and temporary files"
}

test_tar_stderr_capture_with_progress() {
    local out rc mnow system_dir D
    init_case t_tar_stderr
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo payload > "$D/tar-warning.txt"
    printf '%s\n' "$D/tar-warning.txt" > "$TEST_INCLUDE"

    cat > "$T/bin/tar" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" --create "* ]]; then
    printf 'simulated tar stderr warning\\n' >&2
fi
exec "$REAL_TAR" "\$@"
EOF
    chmod +x "$T/bin/tar"

    rc="$(run_in_pty "$out" "$PASSWORD" "$CREATE" --only system)"
    assert_status 0 "$rc" "backup with tar stderr warning succeeds"
    assert_contains "$out" "simulated tar stderr warning" \
        "tar stderr is printed after progress run"
    assert_not_contains "$out" "Permission denied" \
        "tar stderr log is readable by the unprivileged user"
    assert_contains "$out" "Archiving:" "progress is shown while capturing tar stderr"
    assert_no_residue "$TEST_BACKUP_DIR" "no tar stderr or progress residue remains"
}

test_multi_recipient_gpg() {
    local out rc mnow system_dir D fpr1 fpr2 pub_uid pub_home fpr3
    local archive out_repack new_archive
    local pub_backup_dir pub_system_dir pub_archive
    init_case t_multi_gpg
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo payload > "$D/multi.txt"
    printf '%s\n' "$D/multi.txt" > "$TEST_INCLUDE"

    if ! gpg --batch --passphrase '' \
        --quick-generate-key "$GPG_UID_2" rsa2048 encr 0 >/dev/null 2>&1; then
        fail "multi-recipient test generates second GPG key"
        return 0
    fi
    fpr1="$(gpg_primary_fpr "$GPG_UID")"
    fpr2="$(gpg_primary_fpr "$GPG_UID_2")"
    if [[ -z "$fpr1" || -z "$fpr2" ]]; then
        fail "multi-recipient test resolves both GPG fingerprints"
        return 0
    fi

    export BACKUP_GPG_KEYS="$GPG_UID,No Such Key <missing@localhost>"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 1 "$rc" "multi-recipient backup rejects missing recipient"
    assert_contains "$out" "No Such Key <missing@localhost>" \
        "missing recipient is named in the error"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "missing recipient is checked before sudo"
    assert_no_residue "$TEST_BACKUP_DIR" "missing recipient leaves no temporary files"

    export BACKUP_GPG_KEYS="$GPG_UID, $GPG_UID_2"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "multi-recipient system backup succeeds"
    assert_eq 2 "$(grep -c 'Using GPG key:' "$out" || true)" \
        "both GPG recipients are resolved"
    assert_contains "$out" "$GPG_UID_2" "second GPG recipient is logged"
    archive="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$archive" "multi-recipient archive exists"

    import_secret_key "$fpr1" "$T/home-key1"
    import_secret_key "$fpr2" "$T/home-key2"
    if decrypt_archive_in_home "$archive" "$T/home-key1" "$T/list-key1"; then
        pass "multi-recipient archive decrypts with first private key only"
    else
        fail "multi-recipient archive decrypts with first private key only"
    fi
    assert_contains "$T/list-key1" "${D#/}/multi.txt" \
        "first key decrypts the archived file"
    if decrypt_archive_in_home "$archive" "$T/home-key2" "$T/list-key2"; then
        pass "multi-recipient archive decrypts with second private key only"
    else
        fail "multi-recipient archive decrypts with second private key only"
    fi
    assert_contains "$T/list-key2" "${D#/}/multi.txt" \
        "second key decrypts the archived file"
    assert_no_residue "$TEST_BACKUP_DIR" "multi-recipient backup leaves no temporary residue"

    sleep 1
    out_repack="$T/repack-out"
    RUN_INPUT="$PASSWORD"
    run_repack "$out_repack" "$system_dir"
    rc=$?
    assert_status 0 "$rc" "multi-recipient repack succeeds"
    assert_eq 2 "$(grep -c 'Using GPG key:' "$out_repack" || true)" \
        "repack resolves both GPG recipients"
    new_archive="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    local new_key
    new_key="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*.luks-key.gpg' -print -quit)"
    assert_file_exists "$new_archive" "repacked multi-recipient image exists"
    assert_file_exists "$new_key" "repacked multi-recipient key bundle exists"
    if decrypt_bundle_in_home "$new_key" "$T/home-key1" "$T/repack-bundle-key1"; then
        pass "repacked key bundle decrypts with first private key only"
    else
        fail "repacked key bundle decrypts with first private key only"
    fi
    if decrypt_bundle_in_home "$new_key" "$T/home-key2" "$T/repack-bundle-key2"; then
        pass "repacked key bundle decrypts with second private key only"
    else
        fail "repacked key bundle decrypts with second private key only"
    fi
    assert_true "both recipients receive the same key bundle" \
        cmp -s "$T/repack-bundle-key1" "$T/repack-bundle-key2"
    assert_eq "$(basename -- "$new_archive")" "$(bundle_field "$T/repack-bundle-key1" image)" \
        "repacked key bundle names the image"
    local key_hex_value
    key_hex_value="$(bundle_field "$T/repack-bundle-key1" key_hex)"
    if [[ "$key_hex_value" =~ ^[0-9a-f]{64}$ ]]; then
        pass "repacked key bundle carries the 256-bit key"
    else
        fail "repacked key bundle carries the 256-bit key"
    fi
    assert_no_residue "$TEST_BACKUP_DIR" "multi-recipient repack leaves no residue"

    # A public-only recipient is enough for encryption on the backup host;
    # verification uses the available private key of another recipient.
    pub_uid='Public Recipient <public@localhost>'
    pub_home="$T/pub-gnupg"
    mkdir -p "$pub_home"
    chmod 700 "$pub_home"
    if ! GNUPGHOME="$pub_home" gpg --batch --passphrase '' \
        --quick-generate-key "$pub_uid" rsa2048 encr 0 >/dev/null 2>&1; then
        fail "multi-recipient test generates public-only key"
        return 0
    fi
    GNUPGHOME="$pub_home" gpg --batch --export "$pub_uid" > "$T/public.asc"
    gpg --batch --import "$T/public.asc" >/dev/null 2>&1
    fpr3="$(GNUPGHOME="$pub_home" gpg --batch --with-colons --list-keys "$pub_uid" 2>/dev/null |
        awk -F: '$1=="fpr" { print $10; exit }')"
    [[ -n "$fpr3" ]] || fail "public-only key fingerprint resolved"

    pub_backup_dir="$T/backup-public"
    export BACKUP_DIR="$pub_backup_dir"
    export BACKUP_GPG_KEYS="$fpr1,$pub_uid"
    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "backup with public-only second recipient succeeds"
    pub_system_dir="$pub_backup_dir/$mnow/system"
    pub_archive="$(find "$pub_system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
    assert_file_exists "$pub_archive" "public-only recipient archive exists"
    if decrypt_archive_in_home "$pub_archive" "$pub_home" "$T/list-public"; then
        pass "archive decrypts with public-only recipient's private key"
    else
        fail "archive decrypts with public-only recipient's private key"
    fi
    assert_contains "$T/list-public" "${D#/}/multi.txt" \
        "public-only recipient key decrypts archived file"

    # Repack verification requires a secret recipient key unless skipped.
    export BACKUP_GPG_KEYS="$pub_uid"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_repack "$out_repack" "$pub_system_dir"
    rc=$?
    assert_status 1 "$rc" "public-only repack without private key is rejected"
    assert_contains "$out_repack" "No recipient GPG key has a usable secret key" \
        "public-only repack error suggests BACKUP_SKIP_VERIFY=1"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "public-only repack check happens before sudo"
    assert_file_exists "$pub_archive" "failed public-only repack keeps old chain"
    assert_no_residue "$pub_backup_dir" "failed public-only repack leaves no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "failed public-only repack leaves no mapper"

    export BACKUP_SKIP_VERIFY=1
    RUN_INPUT="$PASSWORD"
    run_repack "$out_repack" "$pub_system_dir"
    rc=$?
    unset BACKUP_SKIP_VERIFY
    assert_status 0 "$rc" "public-only repack succeeds with BACKUP_SKIP_VERIFY=1"
    assert_contains "$out_repack" "Skipping key bundle decrypt and LUKS mount verification" \
        "public-only repack reports skipped verification"
    local pub_image pub_key
    pub_image="$(find "$pub_system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    pub_key="$(find "$pub_system_dir" -maxdepth 1 -name 'backup_system_*.luks-key.gpg' -print -quit)"
    assert_file_exists "$pub_image" "public-only repacked image exists"
    assert_file_exists "$pub_key" "public-only repacked key bundle exists"
    if decrypt_bundle_in_home "$pub_key" "$pub_home" "$T/bundle-public"; then
        pass "public-only key bundle decrypts with recipient private key"
    else
        fail "public-only key bundle decrypts with recipient private key"
    fi
    assert_eq "$(basename -- "$pub_image")" "$(bundle_field "$T/bundle-public" image)" \
        "public-only key bundle names the image"
    RUN_INPUT="$PASSWORD"
    printf '%s\n' "$RUN_INPUT" | GNUPGHOME="$pub_home" "$IMAGE_TOOL" --list "$pub_image" > "$out_repack" 2>&1
    rc=$?
    assert_status 0 "$rc" "public-only image lists with recipient private key"
    assert_contains "$out_repack" "${D#/}/multi.txt" \
        "public-only image list shows archived file"
    GNUPGHOME="$pub_home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    assert_no_residue "$pub_backup_dir" "public-only recipient backup leaves no residue"
    assert_no_mapper "$FAKE_MAPPER_DIR" "public-only restore leaves no mapper"
}

test_repack_failure_and_signal_cleanup() {
    local out rc mnow system_dir D old_full manifest manifest_sha marker
    init_case t_repack_fail
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    echo payload > "$D/sig.txt"
    printf '%s\n' "$D/sig.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "repack failure setup backup succeeds"
    old_full="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.tar.zst.gpg' -print -quit)"
    manifest="$system_dir/manifest.txt"
    manifest_sha="$(sha256sum -- "$manifest" | awk '{print $1}')"

    export FAKE_CRYPTSETUP_FAIL="luksFormat"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    unset FAKE_CRYPTSETUP_FAIL
    assert_status 1 "$rc" "repack fails when LUKS formatting fails"
    assert_contains "$out" "Failed to format LUKS2 container" "LUKS format failure is reported"
    assert_file_exists "$old_full" "old full archive kept after LUKS format failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after LUKS format failure"
    assert_file_missing "$system_dir/help.md" "help.md is not created after LUKS format failure"
    assert_eq 0 "$(find "$system_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "no SquashFS sidecar published after LUKS format failure"
    assert_no_residue "$TEST_BACKUP_DIR" "LUKS format failure cleans temporary files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "LUKS format failure leaves no mapper"

    export FAKE_CRYPTSETUP_FAIL="luksHeaderBackup"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    unset FAKE_CRYPTSETUP_FAIL
    assert_status 1 "$rc" "repack fails when header backup fails"
    assert_contains "$out" "Failed to back up LUKS2 header" "header backup failure is reported"
    assert_file_exists "$old_full" "old full archive kept after header backup failure"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after header backup failure"
    assert_file_missing "$system_dir/help.md" "help.md is not created after header backup failure"
    assert_eq 0 "$(find "$system_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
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
    marker="$T/mksq.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    export FAKE_MKSQUASHFS_HANG_MARKER="$marker"
    export FAKE_MKSQUASHFS_HANG_SECONDS=30
    rc="$(run_script_with_sigint "$REPACK" "$out" "$marker" "$T/input" "$system_dir")"
    unset FAKE_MKSQUASHFS_HANG_MARKER FAKE_MKSQUASHFS_HANG_SECONDS
    rm -f -- "$T/bin/mksquashfs"
    assert_status 130 "$rc" "SIGINT during repack SquashFS build exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during repack logs cleanup"
    assert_file_exists "$old_full" "SIGINT during repack keeps old chain"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after SIGINT during repack"
    assert_file_missing "$system_dir/help.md" "help.md is not created after SIGINT during repack"
    assert_eq 0 "$(find "$system_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "SIGINT during repack publishes no sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "SIGINT during repack removes staging directory"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during repack leaves no mapper"

    # SIGINT during verification (mapper open) must close the mapper.
    marker="$T/verify.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_CMD="unsquashfs -s"
    export FAKE_SUDO_HANG_SECONDS=30
    rc="$(run_script_with_sigint "$REPACK" "$out" "$marker" "$T/input" "$system_dir")"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_CMD FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during repack verification exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during repack verification logs cleanup"
    assert_contains "$out" "Verifying new LUKS2 image" \
        "repack reached verification before SIGINT"
    assert_file_exists "$old_full" "SIGINT during verification keeps old chain"
    assert_eq "$manifest_sha" "$(sha256sum -- "$manifest" | awk '{print $1}')" \
        "manifest unchanged after SIGINT during verification"
    assert_eq 0 "$(find "$system_dir" -maxdepth 1 \( -name '*.squashfs.luks.img' -o -name '*.luks-key.gpg' -o -name '*.luks-header' \) -print | wc -l)" \
        "SIGINT during verification publishes no sidecars"
    assert_no_residue "$TEST_BACKUP_DIR" "SIGINT during verification cleans temporary files"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during verification closes LUKS mapper"
}

test_image_mount_and_unmount() {
    local out rc mnow system_dir D image mountpoint nonempty failed_mount
    local mounted_name verify_auth_log
    init_case t_image_mount
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    printf 'mount-payload\n' > "$D/mount.txt"
    printf '%s\n' "$D/mount.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "mount test setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    assert_status 0 "$rc" "mount test setup repack succeeds"
    image="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    assert_file_exists "$image" "mount test image exists"

    mountpoint="$T/mnt/backup"
    : > "$FAKE_MOUNT_LOG"
    : > "$FAKE_UMOUNT_LOG"
    : > "$FAKE_MOUNTS_FILE"

    # Record whether sudo was already validated when the image SHA-256 starts.
    verify_auth_log="$T/verify-auth.log"
    rm -f -- "$TEST_SUDO_AUTH"
    cat > "$T/bin/sha256sum" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"$image"* && -n "\${FAKE_IMAGE_VERIFY_AUTH_LOG:-}" ]]; then
    if [[ -n "\${FAKE_SUDO_AUTH_FILE:-}" && -e "\$FAKE_SUDO_AUTH_FILE" ]]; then
        echo auth-present >> "\$FAKE_IMAGE_VERIFY_AUTH_LOG"
    else
        echo auth-missing >> "\$FAKE_IMAGE_VERIFY_AUTH_LOG"
    fi
fi
exec "$REAL_SHA256SUM" "\$@"
EOF
    chmod +x "$T/bin/sha256sum"
    : > "$verify_auth_log"
    export FAKE_IMAGE_VERIFY_AUTH_LOG="$verify_auth_log"

    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" "$mountpoint"
    rc=$?
    unset FAKE_IMAGE_VERIFY_AUTH_LOG
    rm -f -- "$T/bin/sha256sum"
    assert_status 0 "$rc" "backup_image.sh --mount mounts image"
    assert_eq "auth-present" "$(cat "$verify_auth_log" 2>/dev/null)" \
        "sudo password is validated before image integrity verification"
    assert_contains "$out" "Reading key bundle:" \
        "mount mode reports key bundle reading"
    assert_contains "$out" "Verifying image integrity (size and SHA-256): $image" \
        "mount mode reports image verification progress"
    assert_contains "$out" "Mounted image read-only at: $mountpoint" \
        "mount mode reports mount point"
    assert_contains "$out" "Unmount and close LUKS with:" \
        "mount mode prints unmount hint"
    assert_contains "$out" "--umount $mountpoint" "umount hint names mount point"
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
    run_image "$out" --mount "$image" "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "mount refuses an already mounted image"
    assert_contains "$out" "Failed to open LUKS2 image read-only" \
        "already mounted image reports mapper conflict"

    # Unmount closes both the filesystem and the LUKS mapper.
    : > "$FAKE_UMOUNT_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "backup_image.sh --umount succeeds"
    assert_contains "$out" "Unmounted filesystem: $mountpoint" \
        "--umount reports filesystem unmount"
    assert_contains "$out" "Closed LUKS mapper:" \
        "--umount reports closing the LUKS mapper"
    assert_contains "$out" "Unmount complete: $mountpoint" \
        "--umount reports overall completion"
    assert_not_contains "$out" "Unmounted image: $mountpoint" \
        "--umount does not duplicate the success message"
    assert_contains "$FAKE_UMOUNT_LOG" "$mountpoint" "umount command targets mount point"
    assert_eq "" "$(cat "$FAKE_MOUNTS_FILE")" "umount removes mount state"
    assert_no_mapper "$FAKE_MAPPER_DIR" "--umount closes LUKS mapper"

    # A second umount fails cleanly when nothing is mounted.
    RUN_INPUT="$PASSWORD"
    run_image "$out" --umount "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "--umount fails when nothing is mounted"
    assert_contains "$out" "Nothing unmounted and no LUKS mapper closed" \
        "second umount error is reported"

    # If the user unmounted manually, the mapper stays open; --umount closes it.
    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "second mount for manual-umount case succeeds"
    "${MOCKS}/umount" -- "$mountpoint" >/dev/null 2>&1
    rc=$?
    assert_status 0 "$rc" "manual umount simulation succeeds"
    mounted_name="$(find "$FAKE_MAPPER_DIR" -maxdepth 1 -name 'backup-image-*' -print -quit)"
    assert_true "manual umount leaves LUKS mapper open" test -n "$mounted_name"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --umount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "--umount cleans up mapper after manual umount"
    assert_contains "$out" "Failed to unmount filesystem at $mountpoint" \
        "manual umount is reported as not mounted"
    assert_contains "$out" "Mount point was not mounted; closed leftover LUKS mapper" \
        "leftover mapper cleanup is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "--umount after manual umount closes mapper"

    # Hidden compatibility alias --unmount still maps to --umount.
    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "mount for --unmount alias test succeeds"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --unmount "$mountpoint"
    rc=$?
    assert_status 0 "$rc" "--unmount compatibility alias unmounts image"
    assert_contains "$out" "Unmounted filesystem: $mountpoint" \
        "--unmount alias reports filesystem unmount"
    assert_no_mapper "$FAKE_MAPPER_DIR" "--unmount alias closes LUKS mapper"

    # Non-empty mount point is rejected before the sudo password prompt.
    nonempty="$T/not-empty"
    mkdir -p "$nonempty"
    printf 'x\n' > "$nonempty/file"
    : > "$TEST_SUDO_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" "$nonempty"
    rc=$?
    assert_status 1 "$rc" "mount rejects non-empty mount point"
    assert_contains "$out" "Mount point directory is not empty" \
        "non-empty mount point error is reported"
    assert_eq "" "$(cat "$TEST_SUDO_LOG")" "mount point check happens before sudo"

    # Mounting at / is refused.
    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" /
    rc=$?
    assert_status 1 "$rc" "mount refuses /"
    assert_contains "$out" "Refusing to mount image at /" "mount / error message"

    # Mount failure closes the mapper and removes a created mount point.
    failed_mount="$T/mnt/failed"
    export FAKE_MOUNT_FAIL=1
    RUN_INPUT="$PASSWORD"
    run_image "$out" --mount "$image" "$failed_mount"
    rc=$?
    unset FAKE_MOUNT_FAIL
    assert_status 1 "$rc" "mount failure exits nonzero"
    assert_contains "$out" "Failed to mount SquashFS image" "mount failure is reported"
    assert_no_mapper "$FAKE_MAPPER_DIR" "failed mount closes LUKS mapper"
    assert_file_missing "$failed_mount" "failed mount removes created mount point"
    assert_eq "" "$(cat "$FAKE_MOUNTS_FILE")" "failed mount leaves no mount state"

    # Implicit mount without --mount is rejected.
    : > "$FAKE_MOUNT_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" "$image" "$mountpoint"
    rc=$?
    assert_status 1 "$rc" "implicit mount without --mount is rejected"
    assert_contains "$out" "No operation specified" \
        "implicit mount error says operation is required"
    assert_eq "" "$(cat "$FAKE_MOUNT_LOG")" "implicit mount does not call mount"
}

test_restore_salvage_and_header() {
    local out rc mnow system_dir D new_image new_key new_header
    local dest_ok dest_force dest_header dest_bad bundle key_hex
    local copy_dir copy_image copy_key copy_header restored_image
    init_case t_restore_force
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    printf 'salvage-payload\n' > "$D/salvage.txt"
    printf '%s\n' "$D/salvage.txt" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "restore test setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    assert_status 0 "$rc" "restore test setup repack succeeds"
    new_image="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    new_key="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*.luks-key.gpg' -print -quit)"
    new_header="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*.luks-header' -print -quit)"
    assert_file_exists "$new_image" "restore setup image exists"

    dest_ok="$T/restore-ok"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --extract "$new_image" "$dest_ok"
    rc=$?
    assert_status 0 "$rc" "extract succeeds for intact image"
    assert_eq "salvage-payload" "$(cat "$dest_ok/${D#/}/salvage.txt" 2>/dev/null || true)" \
        "restore extracts intact image content"

    # Corrupt image data: warn and continue transparently in read-only mode.
    printf 'X' | dd of="$new_image" bs=1 seek=$((16 * 1024 * 1024)) conv=notrunc status=none
    dest_bad="$T/restore-salvage"
    : > "$FAKE_CRYPTSETUP_LOG"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --extract "$new_image" "$dest_bad"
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
    run_image "$out" --extract "$new_image" "$dest_bad"
    rc=$?
    assert_status 1 "$rc" "extract rejects non-empty destination"
    assert_contains "$out" "Destination directory is not empty" \
        "non-empty destination error message"

    # Header damage automatically falls back to the unencrypted header backup.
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
    run_image "$out" --extract "$copy_image" "$dest_header"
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
    run_image "$out" --extract "$T/lost-key/$(basename -- "$new_image")" "$T/restore-lost"
    rc=$?
    assert_status 1 "$rc" "extract fails when key bundle is missing"
    assert_contains "$out" "Key bundle not found" "missing key bundle error is reported"

    mkdir -m 700 "$T/empty-gnupg"
    RUN_INPUT="$PASSWORD"
    printf '%s\n' "$RUN_INPUT" | GNUPGHOME="$T/empty-gnupg" \
        "$IMAGE_TOOL" --extract "$new_image" "$T/restore-nokey" > "$out" 2>&1
    rc=$?
    assert_status 1 "$rc" "extract fails without recipient private key"
    assert_contains "$out" "Failed to decrypt key bundle" "missing private key error is reported"
    assert_file_missing "$T/restore-nokey" "failed restore creates no destination directory"

    # SIGINT while listing closes the mapper and reports signal cleanup.
    local marker
    marker="$T/restore-hang.marker"
    printf '%s\n' "$PASSWORD" > "$T/input"
    export FAKE_SUDO_HANG_MARKER="$marker"
    export FAKE_SUDO_HANG_CMD="unsquashfs -ll"
    export FAKE_SUDO_HANG_SECONDS=30
    rc="$(run_script_with_sigint "$IMAGE_TOOL" "$out" "$marker" "$T/input" \
        --list "$new_image")"
    unset FAKE_SUDO_HANG_MARKER FAKE_SUDO_HANG_CMD FAKE_SUDO_HANG_SECONDS
    assert_status 130 "$rc" "SIGINT during restore --list exits 130"
    assert_contains "$out" "Interrupted by SIGINT; cleaning up" \
        "SIGINT during restore --list logs cleanup"
    assert_no_mapper "$FAKE_MAPPER_DIR" "SIGINT during restore --list closes LUKS mapper"
}

test_metadata_preservation() {
    local out rc mnow system_dir D restore file hard link
    init_case t_metadata
    out="$T/out"
    mnow="$(date +%Y.%m)"
    system_dir="$TEST_BACKUP_DIR/$mnow/system"
    D="$T/data"
    mkdir -p "$D/tree"
    file="$D/tree/meta.txt"
    hard="$D/tree/meta-hard.txt"
    link="$D/tree/meta-link"
    printf 'metadata-v1\n' > "$file"
    chmod 751 "$file"
    chmod 750 "$D/tree"
    setfattr -n user.backup -v kept "$file" 2>/dev/null || true
    ln "$file" "$hard"
    ln -s meta.txt "$link"
    mkfifo "$D/tree/meta.fifo"
    truncate -s 1048576 "$D/tree/sparse.bin"
    printf 'Z' | dd of="$D/tree/sparse.bin" bs=1 seek=1048575 conv=notrunc status=none
    printf '%s\n' "$D/tree" > "$TEST_INCLUDE"

    RUN_INPUT="$PASSWORD"
    run_create "$out" --only system
    rc=$?
    assert_status 0 "$rc" "metadata setup backup succeeds"
    RUN_INPUT="$PASSWORD"
    run_repack "$out" "$system_dir"
    rc=$?
    assert_status 0 "$rc" "metadata setup repack succeeds"
    assert_file_missing "$system_dir/help.md" \
        "repack does not create help.md in backup directory"
    local image
    image="$(find "$system_dir" -maxdepth 1 -name 'backup_system_*_full.squashfs.luks.img' -print -quit)"
    restore="$T/metadata-restore"
    RUN_INPUT="$PASSWORD"
    run_image "$out" --extract "$image" "$restore"
    rc=$?
    assert_status 0 "$rc" "metadata extract succeeds"

    local rdir="$restore/${D#/}/tree"
    local rfile="$rdir/meta.txt"
    local rhard="$rdir/meta-hard.txt"
    local rlink="$rdir/meta-link"
    assert_eq "metadata-v1" "$(cat "$rfile" 2>/dev/null || true)" "restored metadata file content matches"
    assert_eq "751" "$(stat -c '%a' -- "$rfile" 2>/dev/null || true)" "restored file mode is preserved"
    assert_eq "750" "$(stat -c '%a' -- "$rdir" 2>/dev/null || true)" "restored directory mode is preserved"
    assert_eq "$(id -u):$(id -g)" "$(stat -c '%u:%g' -- "$rfile" 2>/dev/null || true)" \
        "restored file ownership is preserved"
    assert_eq "kept" "$(getfattr --only-values -n user.backup "$rfile" 2>/dev/null || true)" \
        "restored file xattr is preserved"
    if [[ -f "$rfile" && -f "$rhard" ]]; then
        assert_eq "$(stat -c '%i' -- "$rfile")" "$(stat -c '%i' -- "$rhard")" \
            "restored hardlink shares inode"
        assert_eq "2" "$(stat -c '%h' -- "$rfile")" "restored hardlink count is 2"
    else
        fail "restored hardlink files exist"
    fi
    assert_eq "meta.txt" "$(readlink -- "$rlink" 2>/dev/null || true)" "restored symlink target is preserved"
    assert_true "restored fifo is preserved" test -p "$rdir/meta.fifo"
    assert_eq "1048576" "$(stat -c '%s' -- "$rdir/sparse.bin" 2>/dev/null || true)" \
        "restored sparse file size is preserved"
    assert_eq "Z" "$(tail -c 1 -- "$rdir/sparse.bin" 2>/dev/null || true)" \
        "restored sparse file tail content is preserved"
    assert_no_mapper "$FAKE_MAPPER_DIR" "metadata restore closes LUKS mapper"
}

# ---------------------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------------------
test_help_and_arguments
test_standalone_scripts_and_shared_lock
test_config_and_script_location
test_config_search_and_package_layout
test_dry_run
test_unified_cli_dispatch
test_preflight_before_password
test_system_full_inc_full
test_system_failure_atomic_and_tar_warning
test_incus_success_after_failure
test_incus_absent
test_incus_partial_failures
test_signal_cleanup
test_terminal_logging_and_progress
test_repack_chain
test_system_verification_failure_cleanup
test_tar_stderr_capture_with_progress
test_multi_recipient_gpg
test_repack_failure_and_signal_cleanup
test_image_mount_and_unmount
test_restore_salvage_and_header
test_metadata_preservation

printf '\n========================================\n'
printf 'Passed: %d  Failed: %d  Skipped: %d\n' "$PASS" "$FAIL" "$SKIPPED"
if ((FAIL > 0)); then
    printf 'Failed assertions:\n'
    local_item=""
    for local_item in "${FAILED_TESTS[@]}"; do
        printf '  - %s\n' "$local_item"
    done
    exit 1
fi
exit 0
