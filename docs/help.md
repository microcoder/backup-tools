# backup-tools — backup and recovery

**English** | [Русский](help.ru.md)

## Purpose and components

`backup-tools` 0.10 is a modular backup tool. A Python 3.11+ standard-library
core implements the CLI, configuration, module registry, locking, staging,
privileges, and orchestration. Functionality lives in modules that implement
the Python plugin API (`BackupModule`); a module may be written in Python or
invoke external processes or scripts written in any language.

The project includes:

- `backup-tools` — the public launcher and Python core;
- the `files` module (Python wrapper around the Bash implementation) —
  file-level system backups, monthly tar chains,
  optional GPG encryption, SquashFS/LUKS2 repacking, verification of existing
  archives and images, and image operations;
- the `incus` module (Python) — backup of Incus instances, profiles, networks,
  and databases without `jq` (unencrypted in v1);
- one TOML configuration file, `backup.toml`;
- systemd units `backup-tools.service` and `backup-tools.timer` for unattended
  runs;
- `docs/help.md` and `docs/help.ru.md` — this documentation in English and
  Russian.

### Installed package

The `backup-tools` package installs a single public command,
`/usr/bin/backup-tools` (a symlink to the launcher in
`/usr/lib/backup-tools/`).

| Purpose | Path |
|---|---|
| Command | `/usr/bin/backup-tools` |
| Launcher and core | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Modules | `/usr/lib/backup-tools/modules/files/`, `/usr/lib/backup-tools/modules/incus/` (each with `module.py`) |
| Configuration | `/etc/backup-tools/backup.toml` |
| Systemd units (not enabled by default) | `/usr/lib/systemd/system/backup-tools.service`, `/usr/lib/systemd/system/backup-tools.timer` |
| Full help (EN) | `/usr/share/doc/backup-tools/help.md` |
| Full help (RU) | `/usr/share/doc/backup-tools/help.ru.md` |

The package does not ship personal include/exclude lists. Create
`/etc/backup-tools/include_list.txt` and
`/etc/backup-tools/exclude_list.txt`, or point the configuration at your own
files.

```bash
backup-tools --version
backup-tools --help
backup-tools modules
backup-tools check
backup-tools --dry-run create
less /usr/share/doc/backup-tools/help.md
less /usr/share/doc/backup-tools/help.ru.md
```

### Running from source

The source layout is:

```
src/backup-tools             Python launcher
src/backup.toml              example/source-tree configuration
src/backup_tools/            Python core package
src/modules/files/           files module (module.py + Bash payload)
src/modules/incus/           incus module (module.py)
docs/                        help (EN/RU), architecture (EN/RU), coding-style.md
tests/run_tests.sh           integration test suite
packaging/arch/PKGBUILD      Arch Linux package recipe
packaging/systemd/           service and timer units
```

Run from `src/`:

```bash
cd /path/to/backup-tools/src
./backup-tools --version
./backup-tools --dry-run files create
./backup-tools help files create
```

The source tree `src/backup.toml` is used automatically when running from
`src/`. Use `--config=PATH` or `BACKUP_CONFIG=/path/to/backup.toml` to select
another file. The examples below use the installed command name; when running
from source, change to `src/` and use `./backup-tools`.

## Requirements and access

### Packages

Required packages: `python` (3.11 or newer), `bash`, `coreutils`,
`util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`, `findutils`,
`squashfs-tools`, and `cryptsetup`. `findmnt` from `util-linux` is used for
the mount point check.

Optional: `incus` for the `incus` module. `jq` is not required — the `incus`
module parses JSON with Python's standard library.

`files` in `encryption = "none"` mode does not use GPG or `cryptsetup` for
archives, repacking, or image operations, though `cryptsetup` remains a
package dependency for the default `gpg` mode. `files` in `gpg` mode uses
`gpg` and `cryptsetup`.

### The backup target

Before `create`, the core checks that `backup_dir` is not on the root
filesystem (the backup disk should be mounted) and that there is enough free
space according to `min_free_mb`. It also checks that the nearest existing
ancestor of `backup_dir` is a directory and is writable.

For tests or unusual setups, the mount point check can be disabled with
`BACKUP_SKIP_MOUNT_CHECK=1`. The free-space check is skipped when
`min_free_mb = 0`.

A shared lock, `BACKUP_DIR/.backup.lock`, prevents concurrent `create` and
`repack` operations across all modules. `backup-tools check`, `backup-tools
files verify`, and `backup-tools files mount/umount/list/extract` do not take
the lock and may run while backups or repacking are in progress.

## Encryption, GPG keys, and verification

GPG and encryption settings belong to the module section, not to `[general]`.
`incus` backups are unencrypted in v1. For `files`:

```toml
[modules.files]
encryption = "gpg"          # "gpg" (default) | "none"
verify = "auto"             # "auto" (default) | "always" | "never"
gpg_recipients = [
  "Backup Key <backup@example.org>",
]
# gpg_home = "/path/to/gnupg"   # optional GNUPGHOME keyring
```

`gpg_recipients` accepts UIDs, key IDs, or full fingerprints. Surrounding
whitespace is trimmed and blank entries are ignored; an empty or
whitespace-only list is an error in `gpg` mode for `create`, `repack`, and
`backup-tools check files`. The public keys of all recipients are needed for
encryption. Duplicate resolved keys are skipped with a warning. If the single
configured recipient is the built-in
placeholder `Backup Key <backup@localhost>` and the key is missing,
interactive `create` offers to generate it; other missing keys are an error.

### Modes

| | `encryption = "gpg"` | `encryption = "none"` |
|---|---|---|
| Tar archives | `backup_files_<date-time>_full.tar.zst.gpg`, `..._inc.tar.zst.gpg` | `backup_files_<date-time>_full.tar.zst`, `..._inc.tar.zst` |
| Repacked image | `backup_files_<date-time>_full.squashfs.luks.img` plus `backup_files_<date-time>.luks-key.gpg` and `.luks-header` | `backup_files_<date-time>_full.squashfs.img` |
| Create archives | Public keys of all recipients; private key of at least one for verification unless skipped | No GPG keys |
| Repack | Private key of at least one recipient required to decrypt source archives; public keys of all recipients for the new key bundle | No GPG keys |
| Verify/mount/list/extract/umount | Private key of at least one recipient to decrypt archives/key bundle | No GPG keys or LUKS2 |
| Verification | Decryption + `zstd --test`; key bundle decrypt, LUKS2 UUID/header checks, read-only open, SquashFS checks | `zstd --test`, SHA-256, SquashFS checks |

In `none` mode there is no encryption or LUKS2 container: data is protected
only by the filesystem and disk holding `BACKUP_DIR`. Do not use `none` for
untrusted storage.

The encryption mode is recorded in `manifest.txt`. A configuration mismatch
against an existing monthly chain or image is rejected; change mode by
starting a new full chain (`--full`) or using a new month.

### Verification policies

`verify` controls post-creation verification for `files`:

- `auto` (default) — in `gpg` mode, if a private key of at least one recipient
  is available, decrypt and verify the archive/image and record
  `# verified	true`. If no private key is available, skip verification with a
  warning and record `# verified	false`; archive creation still succeeds
  because only public keys are needed to encrypt. In `none` mode, verification
  always runs without GPG and records `true`.
- `always` — require a private recipient key in `gpg` mode and perform full
  verification. Without a private key, `create` fails preflight with exit 2
  and `backup-tools check files` reports an error.
- `never` — skip verification after creation and record `# verified	false`.
  In `gpg` mode `verify = "never"` does **not** remove the requirement for a
  private key during `repack`: repacking must decrypt the source tar archives
  regardless of whether the new image is verified.

`files repack` accepts the same `verify` values. In `gpg` mode the source
archives are always decrypted with a private key; with `verify = "never"` the
new key bundle decryption/mount verification is skipped (the LUKS key is still
tested against the image). In `none` mode `verify = "never"` skips the
SquashFS verification step.

The explicit `backup-tools files verify [DIRECTORY]` command is independent of
the post-creation `verify` policy: it always runs, including when
`verify = "never"`, and follows the encryption mode recorded in `manifest.txt`
rather than the configured `encryption` value (see
[Verifying existing backups](#verifying-existing-backups)).

`backup-tools check files` runs the module's `check` action and verifies
dependencies, include/exclude lists, configured recipients, and the keyring.
Dependency checks cover the commands actually used by the module, and
recipients use the same whitespace normalization and duplicate handling as
`create` and `repack`. With `verify = "never"` in `gpg` mode it passes without
a private key and warns that verification and encrypted image access are
unavailable. With `verify = "always"` a missing private key is an error.

### Private-key keyring

GPG works with a keyring, not a single key file. Use `gpg_home` (a GNUPGHOME
directory) to select the keyring used by `files`. It is the primary setting
for private keys in v1; relative paths resolve against the configuration
directory. If `gpg_home` is unset, GnuPG's default keyring for the current user
is used (for the systemd service, root's keyring).

A public key is not passphrase-protected. GnuPG asks for a passphrase only when
using a private key (decryption or verification). `gpg-agent` caches a
successful passphrase according to its cache settings. During repacking a
passphrase may be needed to decrypt the source archives and again to verify the
new key bundle if the agent cache expires.

```bash
# Show keys and fingerprints:
gpg --list-secret-keys --keyid-format long "Backup Key <backup@example.org>"

# Create a key manually (GnuPG asks for a passphrase):
gpg --quick-generate-key "Backup Key <backup@example.org>" rsa4096 encr 0

# Import another recipient's public key:
gpg --import recovery-public.asc
```

## sudo, non-interactive mode, and systemd

### Manual mode

For privileged module actions (`files create`, `repack`, `verify`, `mount`,
`umount`, `list`, `extract`), the core obtains sudo credentials once before
invoking the module in normal (non-dry-run) mode. It first tries passwordless
`sudo`; otherwise it prompts once for the sudo password and validates it. A
background refresher keeps the sudo timestamp fresh while the module runs.
Modules call non-interactive sudo (`sudo --non-interactive`) and never prompt
for a password themselves. The password prompt appears before module-level
argument/path validation. With `--dry-run`, the core skips sudo preparation and
asks for no password for all module actions, including `files create`; the
`files` payload also does not require `sudo` on `PATH` in that mode.

If the whole tool runs as root, sudo is not required. Progress lines are shown
only when stderr is a TTY and interactive mode is active. `NO_COLOR=1`
disables ANSI colors.

### Non-interactive mode

`backup-tools --non-interactive COMMAND` (a global option placed before the
command) never prompts for a password and disables progress lines. If
sudo credentials are not cached and passwordless sudo is unavailable, the core
fails before running modules with exit 2 and the message `sudo requires a
password, but non-interactive mode is enabled`. Dry-run never requests sudo.

### Automatic service mode

The package provides a systemd unit and timer, disabled by default. The
service runs as root:

```ini
ExecStart=/usr/bin/backup-tools --non-interactive create
Environment=NO_COLOR=1
```

Enable the timer manually:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now backup-tools.timer
systemctl status backup-tools.timer
journalctl -u backup-tools.service
```

The timer runs daily with a randomized delay and `Persistent=true`. Because
the service runs as root, no sudo password or `NOPASSWD` configuration is
needed. Automatic `NOPASSWD` sudoers configuration is never performed. If
private GPG keys are not in root's default keyring, configure `gpg_home` in
`[modules.files]`.

## Configuration

Persistent settings live in one TOML file. Search order:

1. `--config=PATH`;
2. `BACKUP_CONFIG` environment variable;
3. `backup.toml` next to the scripts (source tree);
4. `/etc/backup-tools/backup.toml` (installed package).

Explicit `--config` and `BACKUP_CONFIG` paths must exist. For tests or
alternate installations, `BACKUP_SYSTEM_CONFIG` overrides only the system path
in step 4.

Relative paths in `[general]` and in module sections resolve against the
directory containing the active configuration file. Unknown top-level keys,
`[general]` keys, invalid types, reserved module names, duplicate module IDs,
and invalid `on_error` values are rejected before any module runs. Module
configuration sections are passed to the module, which also rejects unknown
keys.

Example `backup.toml`:

```toml
[general]
backup_dir = "/mnt/backup"
min_free_mb = 2048
modules = ["files"]
on_error = "continue"

[modules.files]
include_list = "/etc/backup-tools/include_list.txt"
exclude_list = "/etc/backup-tools/exclude_list.txt"
check_device = false
encryption = "gpg"
verify = "auto"
gpg_recipients = [
  "Backup Key <backup@example.org>",
]
# gpg_home = "/etc/backup-tools/gnupg"
zstd_level = 19
threads = 0

[modules.incus]
zstd_level = 10
threads = 0
```

`[general]`:

- `backup_dir` (required) — root of backup storage;
- `min_free_mb` (default `1024`) — minimum free space in MiB on the backup
  filesystem before `create`;
- `modules` (default `["files"]`) — enabled modules and their execution order;
- `on_error` (`"continue"` default, or `"stop"`) — what `backup-tools create`
  does after a module failure.

`[modules.files]`:

- `include_list` — include list path (default `include_list.txt`, resolved
  relative to the configuration directory);
- `exclude_list` — exclude list path (default `exclude_list.txt`);
- `check_device` — boolean (default `false`); `false` adds
  `--no-check-device` to incremental tar creation, `true` restores GNU tar's
  `--check-device`;
- `encryption` — `"gpg"` (default) or `"none"`;
- `verify` — `"auto"` (default), `"always"`, or `"never"`;
- `gpg_recipients` — list of recipients (required in `gpg` mode);
- `gpg_home` — optional GNUPGHOME directory;
- `zstd_level` — non-negative integer (default `19`);
- `threads` — non-negative integer, `0` = automatic (default `0`).

`[modules.incus]`:

- `zstd_level` — non-negative integer (default `10`);
- `threads` — non-negative integer, `0` = automatic (default `0`).

Include/exclude list format: one path or shell glob per line; blank lines and
lines starting with `#` are ignored. Include literals and patterns are checked
and expanded with the same privileges as tar (through `sudo` unless running as
root), so entries in root-only directories are included. Literal paths that do
not exist and patterns matching nothing are skipped with a warning. If no
include entries remain, the backup fails. Exclude patterns are passed to GNU
tar's `--exclude-from`.

## Command-line interface

The module is the first-level command:

```bash
backup-tools [GLOBAL OPTIONS] COMMAND [ARGS...]
```

Global options (before the command): `--config=PATH`, `--dry-run`,
`--non-interactive`, `-h/--help`, `-v/--version`. Action options follow the
action name and are derived from the action method signature. Value options
accept `--key=value` (preferred) or `--key value`; boolean flags take no
value.

Core commands (built into the core, not modules):

| Command | Action |
|---|---|
| `backup-tools create [--full]` | Run enabled modules from `[general].modules` in order |
| `backup-tools modules [info MODULE]` | List installed modules or show metadata and enabled state for one module |
| `backup-tools check [MODULE]` | Run the module's `check` action for enabled modules or one module |
| `backup-tools help [MODULE [ACTION]]` | Show core, module, or action help |
| `backup-tools version`, `--version`, `-v` | Show the core version (`0.10.0`) |

`backup-tools doctor` is a hidden deprecated alias for `backup-tools check`; it
prints a warning to stderr. Module `check` actions are invoked only through
the core command `backup-tools check [MODULE]`: direct module invocation and
help for `check` are rejected, and module help/`modules info` omit it from
listed actions.

Module commands:

```bash
backup-tools files create [--full]
backup-tools --dry-run files create [--full]
backup-tools files repack [DIRECTORY]
backup-tools --dry-run files repack [DIRECTORY]
backup-tools files verify [DIRECTORY]
backup-tools --dry-run files verify [DIRECTORY]
backup-tools files mount IMAGE MOUNTPOINT
backup-tools files umount MOUNTPOINT
backup-tools files list IMAGE
backup-tools files extract IMAGE DEST
backup-tools files extract --image=IMAGE --destination=DEST
backup-tools --dry-run files mount --image=IMAGE --mountpoint=MOUNTPOINT
backup-tools --dry-run files umount --mountpoint=MOUNTPOINT
backup-tools --dry-run files list --image=IMAGE
backup-tools --dry-run files extract --image=IMAGE --destination=DEST

backup-tools incus create
backup-tools --dry-run incus create
```

`backup-tools help MODULE ACTION`, `backup-tools MODULE help ACTION`, and
`backup-tools MODULE ACTION --help` show help for that action only; module
help lists all actions, and core help lists core commands.

`--dry-run` is a global option and must precede the module/command; `--full`
is an action option of `create`. A dry run skips the shared lock, staging
directory, and sudo preparation, and module actions report planned work without
modifying backup files. `create --dry-run` does not require `sudo`; GPG-mode
`repack` dry-runs do not require a private key, and image dry-runs do not
require the key bundle or a private key.

`backup-tools create` runs the modules listed in `[general].modules` in
configured order while holding the shared lock and one shared staging
directory. `--full` is passed only to modules whose `create` action declares a
`full` option (`files`); if no enabled module supports it, the command exits 2
before running anything. If `incus` is installed but not enabled, run it
explicitly with `backup-tools incus create`.

`backup-tools <module> create` runs only that module. Global options are
passed in the immutable `ModuleContext`; action options are parsed from the
action signature and passed as keyword arguments. For single-module actions,
the module's exit code is propagated directly (`1` for execution failure, `2`
for usage/config/precondition errors). For orchestrated `backup-tools create`,
any module failure (including a module precondition/usage/config error) results
in overall exit 1, and `on_error` controls whether later modules still run.
Signal interrupts during a module stop the run and propagate `129` (`SIGHUP`),
`130` (`SIGINT`), or `143` (`SIGTERM`).

Create runs finish with a `Backup summary` whose elapsed time uses compact
hour/minute/second components (`42s`, `2m 21s`, `1h 0m 5s`; fractional seconds
are truncated). Successful module lines have the form `module: OK - details`.
Artifact names and paths remain in the per-archive module logs; the `files`
and `incus` summaries report only aggregate counts and sizes. Sizes at or above
1024 bytes use binary units (`KiB`, `MiB`, `GiB`) with exact bytes in
parentheses and adaptive precision: two decimals below 10, one decimal from 10
to 99, and no decimals from 100; smaller values are shown as plain `bytes`.
For example:

```text
Backup summary (10m 2s):
  files: OK - 1 file, 45.4 MiB (47638024 bytes)
  incus: OK - 6 files, 5.98 GiB (6422195277 bytes)
```

Exit codes:

- `0` — success;
- `1` — one or more module failures during execution, or any module failure in
  orchestrated `backup-tools create`;
- `2` — configuration/argument/precondition/lock/module-load error before
  module execution, or a direct module action raising `ModuleUsageError`,
  `ModuleConfigError`, or `ModulePreconditionError`;
- `backup-tools check` exits 0 when all checks pass; if any check fails it
  exits 2 when a failed check returned 2, otherwise with the first failure
  code; signal exit codes take precedence.

`backup-tools help MODULE BADACTION` and `backup-tools MODULE help BADACTION`
validate the action in the core and exit 2 for unknown actions.

### Module contract summary

#### Module layout and discovery

Every module is a directory with one standardized entry file named
`module.py`:

```text
modules/
  files/
    module.py
    bin/files
    lib/*.sh
  incus/
    module.py
```

The core scans immediate subdirectories of the modules root dynamically and
loads each `module.py`; it does not keep a list of module names or filenames.
The bundled root is `src/modules/` in the source tree and
`/usr/lib/backup-tools/modules/` in the installed package. The module ID is
read from the class metadata `id`, not from the directory or file name; the
directory name is only used as a source label in diagnostics. A directory
without `module.py`, a broken import, a missing `BackupModule` subclass,
invalid metadata, or a duplicate module ID is reported as an invalid module.

For local development, set `BACKUP_TOOLS_MODULES_DIR` to a directory using the
same `<module-dir>/module.py` layout; it replaces the bundled modules root and
`backup-tools modules` lists the discovered modules.

Modules use the Python plugin API from `backup_tools.api`. A module is a
`BackupModule` subclass with class metadata `id`, `version`, `api_version = 1`,
and `description`. Only methods decorated with `@action` and defined directly
in the module class are actions; the default action name is the method name
with `_` replaced by `-` (an explicit name is possible with
`@action("name")`). `@action(privileged=True, lock=True)` sets per-action
policy, and `actions`, `privileged_actions`, and `lock_actions` are computed
automatically. Module IDs match `[a-z][a-z0-9-]*`; `create`, `modules`,
`check`, `doctor`, `help`, and `version` are reserved (`doctor` remains
reserved while the deprecated alias exists).

An action method has the shape `(self, args, *, option: type = default)`.
`args` receives positional arguments; keyword-only parameters are action
options of type `bool`, `str`, `int`, or `pathlib.Path` (optional `T | None`
is allowed). A missing default makes the option required, and `**kwargs` is
forbidden. The core parses CLI options from this signature; unknown, missing,
or invalid options exit 2. For example:

```python
class ExampleModule(BackupModule):
    id = "example"
    version = "0.10.0"
    description = "Example module"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:
        return ModuleResult(ok=True, summary="ok")

    @action(privileged=True, lock=True)
    def create(self, args: Sequence[str], *, full: bool = False) -> ModuleResult:
        if args:
            raise ModuleUsageError("create takes no positional arguments")
        return ModuleResult(ok=True, summary="created")
```

The core creates a fresh module instance for every invocation with an
immutable `ModuleContext` (`config_path`, `config_dir`, `backup_dir`, `month`,
`datetime`, `dry_run`, `non_interactive`, `orchestrated`, `privileged`,
`lock_held`, `staging_dir`, and read-only `module_config`) and calls the
concrete base method `run(action, args, **options)`. The action returns a
`ModuleResult` with `ok`, `skipped`, `summary`, `artifacts`, and `exit_code`.
The optional `help(action=None)` method customizes generated help.

The registry loads modules dynamically from `<module-dir>/module.py` entries
as described above; package entry points for future split distribution are
deferred. The core does not read TOML manifests or exchange request/response
JSON with modules; a module decides internally whether to use Python or spawn
an external process (for example, the `files` wrapper invokes its Bash
payload).

Errors use typed exceptions: `ModuleUsageError`, `ModuleConfigError`, and
`ModulePreconditionError` map to exit 2 in single-module calls,
`ModulePreconditionError` maps to exit 1 in orchestrated `create`,
`ModuleError` maps to exit 1, and `ModuleInterrupted(signum)` maps to
`128 + signum`. The core catches expected exceptions without a traceback; an
unexpected module exception is reported clearly with exit 1 (set
`BACKUP_TOOLS_DEBUG=1` for the traceback).

## Creating backups

```bash
backup-tools create --help
backup-tools create                      # enabled modules, in configured order
backup-tools create --full               # start a new full files chain
backup-tools --dry-run create            # show planned actions
backup-tools files create --full         # files module directly
backup-tools --dry-run files create
backup-tools incus create
backup-tools --dry-run incus create      # incus module directly
```

Dry-run performs no writes, creates no lock or staging directory, does not
request sudo, and sets `context.dry_run = True` for modules.

### files backup

The first `files create` in a month creates a full archive
`backup_files_<date-time>_full.tar.zst.gpg` (or `.tar.zst` in `none` mode).
Subsequent runs create incremental archives
`backup_files_<date-time>_inc.tar.zst.gpg` relative to
`backup_files_YYYY.MM.snar`. `--full` starts a new full chain (replacing the
snapshot and manifest chain) while keeping existing archives. The `files`
directory is `BACKUP_DIR/YYYY.MM/files/`.

`check_device = false` (default) adds `--no-check-device` to GNU tar:
directories are matched by path and inode without checking `st_dev`, avoiding
false full subtree dumps when a reboot changes a device number (for example,
Btrfs subvolumes can get different anonymous `st_dev` values). Set
`check_device = true` to restore GNU tar's `--check-device`. Incremental runs
also enable `--warning=rename-directory` and `--warning=new-directory` so
renamed and new directories appear in the log as non-fatal warnings; full runs
explicitly disable them with `--warning=no-rename-directory` and
`--warning=no-new-directory` because GNU tar's `--verbose` progress output
would otherwise report every directory as new.

Limitation of incremental tar: it relies on paths, inodes, and timestamps, not
file contents. For example, if a directory is deleted and recreated (or a path
is replaced by another filesystem/subvolume) and reuses an inode while its
files keep old mtimes, tar may treat them as unchanged and omit them. With
`check_device = false`, replacing a path with another filesystem/subvolume is
not detected by device number; `check_device = true` restores that check and
re-dumps the subtree when `st_dev` changes. Reusing an inode on the same
filesystem can still be missed in either mode.

Contents are read via GNU tar with sudo, preserving ownership, permissions,
xattrs, POSIX ACLs, sparse files, hardlinks, symlinks, and FIFOs. Tar warnings
for changed/disappearing files cause a warning but do not fail the backup; real
tar failure, zstd failure, or GPG failure removes the partial archive and
leaves the snapshot and manifest unchanged. Archive publication is atomic via
a `.part` file; the manifest is replaced atomically. If publication or manifest
update fails after the archive or snapshot has been published, the new archive
is removed and the previous snapshot and manifest are restored (or removed for
a new chain), leaving a consistent previous state.

Manifest layout before repacking:

```
# type	filename	created	size_bytes	sha256
# encryption	gpg
# verified	true
full	backup_files_2026.01.15-120000_full.tar.zst.gpg	2026.01.15-120000	12345	<sha256>
inc	backup_files_2026.01.16-120000_inc.tar.zst.gpg	2026.01.16-120000	2345	<sha256>
```

Archive and manifest permissions are `0600`. The `# verified` row records
whether post-creation verification actually succeeded (`true` or `false`).
Verification policies are described above: in `gpg` mode `auto` without a
private key logs a warning and records `false`; `never` logs
`Skipping files archive verification (verify = never)` and records `false`.
In `none` mode, `zstd --test` verifies the archive and records `true` unless
`verify = "never"`.

Changing `encryption` while an existing chain/manifest for the month is present
fails preflight with a mode-mismatch error; use `--full` to start a new chain
or a new month.

### Incus backup

Incus backups are stored in `BACKUP_DIR/YYYY.MM/incus/` without encryption,
GPG, sudo, or `jq`:

- `containers/<name>_<date-time>.tar.gz` — `incus export <name> ... --instance-only`;
- `profiles_<date-time>.tar.zst` — JSON profiles fetched via the Incus API;
- `networks_<date-time>.tar.zst` — JSON networks;
- `database_<date-time>.tar.zst` — SQL dumps `database/global.sql` and
  `database/local.sql`.

The module processes instances, profiles, networks, and databases, records
partial failures, and exits 1 if any item failed; successful archives are kept.
If `incus` is missing and the module runs in orchestrated `backup-tools
create`, it logs a warning, reports skipped, and exits 0. Running
`backup-tools incus create` directly when `incus` is missing is an error
(exit 1). `--dry-run` reports whether incus is installed and where archives
would be written without creating files.

## Monthly archive repacking

Repacking replaces the monthly tar chain described by `manifest.txt` with a
single mountable image. It is started with `backup-tools files repack`; when
`DIRECTORY` is omitted it uses the current month's files directory
(`BACKUP_DIR/YYYY.MM/files`, matching `files create`), otherwise it takes one
explicit directory. `DIRECTORY` must exist, be writable, and be inside
`BACKUP_DIR` (`BACKUP_DIR` itself must exist and be writable). Pass an explicit
path to repack the source chain of an older month.

```bash
backup-tools files repack --help

# Repack the current month's chain (DIRECTORY defaults to BACKUP_DIR/YYYY.MM/files):
backup-tools files repack

# Repack an older month explicitly:
backup-tools files repack /mnt/backup/2026.01/files

# Validate and show the plan only (current month or explicit):
backup-tools --dry-run files repack
backup-tools --dry-run files repack /mnt/backup/2026.01/files
```

`files repack` does not search by wildcard. It reads `manifest.txt`, rejects
manifests missing or with invalid `# encryption`/`# verified` metadata,
mismatched encryption modes, and already-repacked manifests, and checks the
recorded size and SHA-256 of every `full`/`inc` archive. Manifest validation is
shared with `files verify`: it validates metadata order,
row order/types/fields/filenames, timestamps, duplicate filenames, one initial
`full` archive, filename/mode consistency, and rejects comments after entries.
The first row must be `full` and there must be exactly one full archive.

`backup-tools --dry-run files repack [DIRECTORY]` validates arguments,
configuration, the target directory and its placement under `BACKUP_DIR`, and
manifest structure (including metadata, row order/types/fields/filenames,
timestamps, duplicates, mismatched encryption metadata, and already-repacked
manifests). It prints the target directory, manifest composition, encryption
mode, and planned image, then exits `0` without creating a lock, staging
directory, or files. It does not check archive
existence, size, or SHA-256, does not require a private GPG key, and invokes
neither `sudo`, `gpg`, `cryptsetup`, `tar`, `mksquashfs`, nor `unsquashfs`.
Argument, configuration, target-directory, missing-manifest, and structural
manifest errors exit `2`.

Requirements:

- in `gpg` mode: public keys of all configured recipients (for the new key
  bundle) and a private key of at least one recipient (to decrypt source
  archives, even with `verify = "never"`); `gpg`, `cryptsetup`;
- in both modes: `mksquashfs`, `unsquashfs`, `sudo` (when not root), tar,
  zstd, and access to device-mapper for `gpg` mode;
- the shared lock `BACKUP_DIR/.backup.lock`.

Repacking:

1. Extracts the full archive and all increments in manifest order into a
   temporary directory inside `BACKUP_DIR` (the live filesystem is not
   modified). On an interactive terminal each compressed archive is streamed
   through `dd status=progress` before `gpg`/`zstd` to show a byte-based
   extraction bar; non-interactive runs use `dd status=none` and emit no
   progress.
2. Builds and verifies SquashFS with
   `mksquashfs -noappend -comp xz -b 1M -Xdict-size 100% -Xbcj x86 -xattrs`
   plus `-quiet -percentage` in an interactive terminal or `-no-progress`
   otherwise.
3. In `gpg` mode: creates a LUKS2 container (`aes-xts-plain64`, 512-bit key,
   argon2id) with one random 256-bit key and one keyslot, copies SquashFS into
   it (`dd status=progress` in an interactive terminal, `status=none`
   otherwise), backs up the LUKS2 header (`*.luks-header`, mode `0600`), and
   encrypts the key bundle (`*.luks-key.gpg`, mode `0600`) for all recipients.
4. Writes the key bundle with fields `format=squashfs-luks-key-v1`, `created`,
   `image`, `image_size`, `image_sha256`, `luks_uuid`, `key_hex`.
5. Verifies the new image according to `verify` (see above).
6. Publishes image/key/header via temporary `.part` files and atomically
   replaces `manifest.txt`.
7. Deletes the source tar archives and `.snar` files only after successful
   verification and manifest commit.

Repack logs identify the stages as `Extracting full: <archive> -> <directory>`,
`Extracting inc: <archive> -> <directory>`, `Building SquashFS filesystem for:
<target image>`, `Creating LUKS2 container for: <target image>`, and
`Writing SquashFS into LUKS2 container...`. On an interactive terminal archive
extraction, SquashFS build, and LUKS2 write also show bars such as
`Extracting full: [■■■■······] 42%`, `Extracting inc: [■■■■······] 42%`,
`Building SquashFS filesystem: [■■■■······] 42%`, and
`Writing SquashFS into LUKS2 container: [■■■■······] 42%`. Extraction progress
is based on bytes read from the compressed archive (`dd status=progress` before
`gpg`/`zstd`); per-file `tar --verbose`/`--index-file` extraction progress is
not used. Progress bars stretch across the terminal width, leaving a
3-column right margin after the percentage, and are recomputed from the
current terminal size on every update. Bars use non-ligature glyphs (`■`
filled, `·` empty) that fit inside the brackets, so terminal fonts with
programming ligatures do not distort their alignment. Progress bars are
disabled by `--non-interactive`, `BACKUP_PROGRESS=0`, or redirected output,
and never add carriage returns to logs.

If any step before publication fails, temporary files, published partial
files, LUKS mappings, and the staging directory are cleaned up; the source
archives and `manifest.txt` stay intact. Deleting extracted files and the
intermediate SquashFS immediately after use reduces peak disk usage, but free
space must still cover the sum of source archives, extracted tree, SquashFS,
and (in `gpg` mode) the LUKS2 image at overlapping stages. After successful
repacking, `.snar` is removed, so the month's incremental chain does not
continue; a later `files create` in the same month starts a new full chain and
replaces `manifest.txt`.

**Losing `*.luks-key.gpg` means losing the LUKS2 image**: a `.luks-header`
backup does not replace the key. Keep the image, key bundle, header backup, and
manifest together and replicate them to separate storage.

Plain mode (`encryption = "none"`) produces a single
`backup_files_<date-time>_full.squashfs.img` without LUKS2, key bundle, or
header; verification uses SquashFS checks (`unsquashfs -s`, `-ll`) and SHA-256
in the manifest.

Manifest after repacking (`gpg` mode):

```
# type	filename	created	size_bytes	sha256
# encryption	gpg
# verified	true
image	backup_files_2026.01.31-120000_full.squashfs.luks.img	2026.01.31-120000	123456	<sha256>
key	backup_files_2026.01.31-120000.luks-key.gpg	2026.01.31-120000	456	<sha256>
header	backup_files_2026.01.31-120000.luks-header	2026.01.31-120000	12345	<sha256>
```

In `none` mode the manifest contains only the `image` row for
`backup_files_<date-time>_full.squashfs.img` with `# encryption	none`.

## Verifying existing backups

`backup-tools files verify [DIRECTORY]` checks an existing monthly `files`
directory without modifying it. `DIRECTORY` defaults to the current month's
`BACKUP_DIR/YYYY.MM/files`, must exist and be readable, and must be inside
`BACKUP_DIR`. It is a privileged module action (the core obtains sudo once when
not root, unless `--dry-run`), takes no shared lock, creates no staging
directory, and writes nothing to the backup directory. In `gpg` mode a usable
private key for decrypting the encrypted data must be available in the
configured keyring (`gpg_home` or the default keyring), and `gpg` and
`cryptsetup` are used. Plain mode never invokes `gpg` or `cryptsetup`.

The encryption mode and expected files come from `manifest.txt`, not from the
configured `encryption` value. `verify = "never"` in `[modules.files]` only
disables post-creation verification and does not skip this explicit command. If
the manifest mode differs from configured `encryption`, verification warns and
follows the manifest. The command validates the manifest header and metadata
(`# encryption`, `# verified`), metadata order, row order/types/fields/filenames,
timestamps, duplicate filenames, one initial `full` archive for tar chains, and
sidecar names for repacked images (`image`, `key`, `header` in `gpg` mode; one
`image` in `none` mode). Missing manifests and structural manifest errors exit
`2`.

```bash
backup-tools files verify --help

# Verify the current month's chain (DIRECTORY defaults to BACKUP_DIR/YYYY.MM/files):
backup-tools files verify

# Verify another month explicitly, or only show the plan:
backup-tools files verify /mnt/backup/2026.01/files
backup-tools --dry-run files verify
backup-tools --dry-run files verify /mnt/backup/2026.01/files
```

For every manifest row, `verify` checks that the file exists, is readable, has
the recorded size, and matches the recorded SHA-256.

- Tar chains: in `gpg` mode the archive stream is decrypted with GnuPG and
  checked with `zstd --test`; in `none` mode only `zstd --test` runs.
- Plain repacked image: `unsquashfs -s` and `unsquashfs -ll` validate the
  SquashFS image.
- `gpg` repacked image: the key bundle is decrypted and validated (all seven
  fields, `format`, `created`, image name, size/SHA-256/UUID/key formats);
  the image size/SHA-256 computed for the manifest check is reused for bundle
  integrity checking, and both manifest and bundle diagnostics are reported
  without counting one field mismatch twice; the embedded or backup LUKS2 UUID
  is compared strictly; the header backup is checked with `luksUUID` and
  `cryptsetup open --test-passphrase`; the image is opened read-only using the
  embedded header or, if damaged, the header backup, and validated with
  `unsquashfs -s` and `-ll`. LUKS mappers are closed on success, failure, or
  interruption.

`verify` is strict rather than a salvage tool: size/SHA-256 mismatches, invalid
or unusable key bundles/header backups, decryption or SquashFS failures, and
failed read-only LUKS2 opens are reported as errors and exit `1`. A damaged
embedded header fails verification even when the header backup can still open
the image. Warnings are reported for overly open permissions (expected mode
`0700` for `DIRECTORY` and `0600` for manifest/files), temporary leftovers
(`*.part`, `.tmp-*`, `.manifest.*` in `DIRECTORY` or `BACKUP_DIR`), a manifest
whose `# verified` value is not `true`, and mode mismatch with the
configuration.

`--dry-run` (a global option before `files`) validates the target and manifest
structure, prints the planned checks, exits `0`, does not request sudo, does not
require a private GPG key, and invokes neither GPG nor `cryptsetup`. It creates
no lock, staging, or LUKS mapper. Target, configuration, usage, missing-manifest,
and structural manifest problems exit `2`; actual verification, integrity, or
decryption failures exit `1`.

## Working with a SquashFS image

Images are identified by filename suffix:

- `*.squashfs.luks.img` — encrypted LUKS2 image; requires matching
  `*.luks-key.gpg` (and `.luks-header` for recovery) next to it. The key and
  header share the timestamp of the image but omit `_full`:
  `backup_files_<ts>.luks-key.gpg`, `backup_files_<ts>.luks-header`.
- `*.squashfs.img` — plain SquashFS image; no GPG or LUKS2.

These commands do not take the shared lock. `mount`, `list`, `extract`, and
`umount` are privileged module actions for `files` in both encryption modes,
so the core asks for sudo once before module validation (even for plain
images). For `gpg` images, the LUKS key bundle must be decryptable with a
private recipient key in the configured keyring (`gpg_home` or default GPG
keyring).

```bash
IMG=backup_files_2026.01.31-120000_full.squashfs.luks.img

backup-tools files help mount

# List contents without mounting or extracting:
backup-tools files list "$IMG"

# Mount read-only (mount point must be absent or an empty directory):
backup-tools files mount "$IMG" /mnt/backup

# ...work with files in /mnt/backup...
# Unmount filesystem and close the LUKS mapper:
backup-tools files umount /mnt/backup

# Extract fully into an absent or empty directory (not /):
backup-tools files extract "$IMG" /mnt/restore

# Preview any image action without mounting or extracting:
backup-tools --dry-run files mount "$IMG" /mnt/backup
backup-tools --dry-run files umount /mnt/backup
backup-tools --dry-run files list "$IMG"
backup-tools --dry-run files extract "$IMG" /mnt/restore
```

`--dry-run` (a global option before `files`) validates action arguments, the
image path/existence and suffix, and for `mount`/`extract` the destination (or
mount point) rules, then prints the image mode and planned action. It exits
`0` without requiring the key bundle or a private GPG key and without invoking
`sudo`, `mount`, `umount`, `cryptsetup`, `gpg`, or `unsquashfs`, creating mount
points or destinations, or changing files. `umount --dry-run` works without a
mounted image. Usage and configuration errors exit `2`; existing image-path and
destination validation errors (missing/unreadable image, unknown suffix,
non-empty destination, refusing `/`) exit `1`.

For `gpg` images, `mount/list/extract`:

1. Read and validate `*.luks-key.gpg` (all seven fields, `format`, image name,
   size/sha format, UUID format, key format).
2. `mount` and `list` skip the full-image size/SHA-256 verification so they
   open quickly; problems are reported by LUKS2 open, mount, or SquashFS list
   errors. Run `backup-tools files verify` when full integrity verification is
   needed. `extract` still verifies image size and SHA-256 against the bundle,
   logging the start of this check; if size or SHA-256 differs, it logs
   warnings and continues in read-only salvage mode.
3. Check the embedded LUKS2 header/UUID. UUID mismatch logs a warning and
   continues salvage; if the embedded header cannot be read and the
   `.luks-header` backup exists, use the header backup.
4. Open LUKS2 read-only via `cryptsetup open --readonly` (mapper
   `backup-image-...` for mount or a unique `backup-image-<pid>-...` for
   list/extract) and mount with `ro,nosuid,nodev` / list with
   `unsquashfs -ll` / extract with `unsquashfs`.

The image is never modified. For a damaged image, copy it first (`cp -a` /
`ddrescue`) before further recovery attempts. Mapper cleanup runs on
success, failure, or interruption. `umount MOUNTPOINT` unmounts the filesystem,
then closes the mapper derived from the mount point path (`backup-image-<hash>`).
If the filesystem was unmounted manually, `files umount` still closes a
leftover mapper if present.

For plain `*.squashfs.img`, `list`, `mount`, `extract`, and `umount` work
without GPG/cryptsetup; mount uses `mount -t squashfs -o ro,nosuid,nodev`.
Extraction with `unsquashfs` preserves owners, permissions, xattrs, hardlinks,
symlinks, FIFOs, and sparse file sizes; SquashFS does not support POSIX ACLs,
so ACLs from tar are not preserved by repacking.

Manual `gpg` image opening:

```bash
img=backup_files_2026.01.31-120000_full.squashfs.luks.img
base="${img%_full.squashfs.luks.img}"

# Decrypt key bundle (needs recipient private key):
key_hex="$(gpg --decrypt "${base}.luks-key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Open read-only (add --header "${base}.luks-header" for damaged header):
printf '%s' "$key_hex" | sudo cryptsetup open --readonly --key-file - "$img" backup-image

# Mount read-only:
sudo mount -t squashfs -o ro,nosuid,nodev /dev/mapper/backup-image /mnt/backup

# List or extract (umask 000 preserves file permissions):
sudo unsquashfs -ll /dev/mapper/backup-image
sudo sh -c 'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
  '_' /mnt/restore /dev/mapper/backup-image

# Unmount and close:
sudo umount /mnt/backup
sudo cryptsetup close backup-image
unset key_hex
```

Restoring a LUKS2 header backup (do it on a copy of the image):

```bash
cp -a "$img" image.repaired
sudo cryptsetup luksHeaderRestore image.repaired \
  --header-backup-file "${base}.luks-header"
```

Manual plain image access:

```bash
img=backup_files_2026.01.31-120000_full.squashfs.img
unsquashfs -ll "$img"
unsquashfs -d /mnt/restore "$img"
```

## Restoring from tar archives

Before repacking, `files` tar archives live in `BACKUP_DIR/YYYY.MM/files/`.
The order of increments is the order of rows in `manifest.txt`. In `gpg` mode
decrypt with the private key of any recipient; in `none` mode omit the `gpg`
step and use the plain files.

### Full restore

`gpg` mode:

```bash
gpg --decrypt backup_files_..._full.tar.zst.gpg \
  | zstd -dc \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

`none` mode:

```bash
zstd -dc backup_files_..._full.tar.zst \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

Replace `/mnt/restore` with `/` to restore directly into the system root.
`--listed-incremental=/dev/null` is required to apply increments correctly
(including deletions) and is also valid for a full archive.

### Applying incremental archives

Apply increments **one by one, from oldest to newest**, into the same
directory. `gpg` mode:

```bash
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  echo "==> $f"
  gpg --decrypt "$f" \
    | zstd -dc \
    | sudo tar --numeric-owner --same-owner --xattrs --acls \
        --listed-incremental=/dev/null -xpf - -C /mnt/restore || exit 1
done < <(awk -F '\t' '$1=="inc" {print $2}' manifest.txt)
```

`none` mode:

```bash
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  echo "==> $f"
  zstd -dc "$f" \
    | sudo tar --numeric-owner --same-owner --xattrs --acls \
        --listed-incremental=/dev/null -xpf - -C /mnt/restore || exit 1
done < <(awk -F '\t' '$1=="full" || $1=="inc" {print $2}' manifest.txt)
```

The order of rows in `manifest.txt` matches application order. If there are no
increments, extracting the full archive alone is sufficient.

### Inspecting and decrypting archives

```bash
# Decrypt and inspect an encrypted archive:
gpg --decrypt backup_files_..._full.tar.zst.gpg > archive.tar.zst
file archive.tar.zst
tar -I zstd -tvf archive.tar.zst | less
zstd -t archive.tar.zst

# Plain archive:
tar -I zstd -tvf backup_files_..._full.tar.zst
tar -I zstd -xvf backup_files_..._full.tar.zst -C /mnt/restore
```

## Restoring Incus backups

Incus archives are not encrypted:

```bash
tar -I zstd -tvf profiles_...tar.zst
tar -I zstd -xf profiles_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf networks_...tar.zst
tar -I zstd -xf networks_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf database_...tar.zst
tar -I zstd -xf database_...tar.zst -C /tmp/incus-restore

incus import containers/<name>_<date-time>.tar.gz <new-name>
```

## Maintenance and verification

```bash
# List modules and enabled state:
backup-tools modules
backup-tools modules info files

# Check enabled modules or one module (local, no sudo required):
backup-tools check
backup-tools check files
backup-tools check incus

# Verify an existing files backup directory without modifying it:
backup-tools files verify /mnt/backup/2026.01/files
backup-tools --dry-run files verify /mnt/backup/2026.01/files
```

`backup-tools check` runs each module's `check` action and prints a summary; it
exits 0 if all checks pass, 2 if any failed check returned 2, otherwise with
the first failure code (signal exit codes take precedence). Module `check`
actions are not available as direct module CLI actions; use
`backup-tools check MODULE`, which checks one module even if it is not enabled.
The `files` module's `check` action verifies required commands, include/exclude
lists, encryption settings, recipient keys, and the optional `gpg_home`
directory. The `incus` module's `check` action verifies `incus`, `tar`, and
`zstd`. `backup-tools doctor` is a hidden deprecated alias for
`backup-tools check` and prints a warning to stderr.

`backup-tools files verify` validates existing backup data against
`manifest.txt` (see [Verifying existing backups](#verifying-existing-backups));
it is separate from the local environment check performed by `backup-tools check
files`.

## License

MIT — see `LICENSE` in the repository or
`/usr/share/licenses/backup-tools/LICENSE` in the installed package.
