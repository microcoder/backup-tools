# backup-tools

**English** | [Русский](README.ru.md)

`backup-tools` is a modular backup tool with a Python 3.11+ standard-library
core and a Python plugin API; a module may be implemented in Python or invoke
external tools written in any language. The official modules are `files` (a
Python wrapper around the Bash implementation) for file-level backups and
`incus` (Python) for Incus exports. Monthly `files` tar chains can be repacked
into a single SquashFS image — inside a LUKS2 container with a GPG-encrypted
key bundle, or as a plain SquashFS image.

## Features

- Module-first CLI: `backup-tools files create`, `backup-tools incus create`,
  `backup-tools files repack`, and so on. `backup-tools create` runs all
  modules enabled in `[general].modules` in configured order.
- `files` module: GNU tar incremental chains, zstd compression, optional GnuPG
  encryption (`encryption = "gpg"`) or plain archives (`encryption = "none"`),
  configurable post-creation verification (`verify = "auto" | "always" |
  "never"`), and a monthly `manifest.txt`.
- Monthly repacking into either a SquashFS/LUKS2 image with a GPG-encrypted
  key bundle and LUKS2 header backup, or a plain SquashFS image.
- Read-only verification of existing monthly backups with
  `backup-tools files verify [DIRECTORY]`: manifest structure and checksums,
  archive decryption/`zstd --test`, key bundle/LUKS2/SquashFS checks, and
  permission/residue warnings.
- Read-only mounting, listing, extraction, unmounting, and salvage of damaged
  LUKS2 images.
- `incus` module: exports instances, profiles, networks, and databases without
  `jq`; unencrypted in v1. `incus` remains an optional dependency.
- Python plugin API: `BackupModule` subclasses with `@action`-decorated
  methods; action options come from keyword-only method parameters, and the
  core injects an immutable `ModuleContext` and receives a `ModuleResult`.
- Single TOML configuration file, shared lock, staging directories, per-module
  `check` action invoked by `backup-tools check`, and a systemd service/timer
  for unattended operation.
- Core asks for sudo once per privileged run; modules never prompt.
- Create runs end with a compact `Backup summary` showing elapsed time and
  human-readable binary archive sizes (`KiB`/`MiB`/`GiB`).

## Requirements

The Arch Linux package depends on `python` (3.11+), `bash`, `coreutils`,
`util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`, `findutils`,
`squashfs-tools`, and `cryptsetup`. `incus` is an optional dependency for the
`incus` module; `jq` is not required.

For `files` backups, configure a backup directory not located on the root
filesystem (that is, the backup disk is mounted), enough free space, and
include/exclude lists. Create personal lists yourself — the package does not
ship `include_list.txt` or `exclude_list.txt`.

In `encryption = "gpg"` mode, at least one GPG recipient is required in
`[modules.files].gpg_recipients` (entries are trimmed; blank or whitespace-only
entries do not count). Public keys are sufficient to create archives; a private
key of at least one recipient is needed for verification
by decryption, repacking, and image operations (see [Encryption and
verification](#encryption-and-verification)). In `encryption = "none"` mode no
GPG keys are needed. `sudo` access is required for file backups, repacking,
verification, and image operations unless the tool runs as root or `--dry-run`
is used (dry-runs never require `sudo`).

## Installation

### Arch Linux package

The package recipe is in `packaging/arch/PKGBUILD`. It downloads the GitHub
source archive for tag `v$pkgver` and verifies its pinned SHA-256 checksum:

```bash
cd packaging/arch
makepkg -f
sudo pacman -U backup-tools-0.11.0-1-any.pkg.tar.zst
```

When preparing a release, push the `vX.Y.Z` tag, update `sha256sums` in
`PKGBUILD` for that tag archive, and commit it to `main`. CI builds the package
for a published GitHub Release from the default branch and uploads the
`.pkg.tar.zst` and its `.sha256` checksum as release assets.

The installed package provides:

| Purpose | Path |
|---|---|
| Public command | `/usr/bin/backup-tools` (symlink to the launcher) |
| Core and launcher | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Modules | `/usr/lib/backup-tools/modules/files/`, `/usr/lib/backup-tools/modules/incus/` (each with `module.py`) |
| Configuration | `/etc/backup-tools/backup.toml` |
| Systemd units (not enabled by default) | `/usr/lib/systemd/system/backup-tools.service`, `backup-tools.timer` |
| Documentation | `/usr/share/doc/backup-tools/help.md`, `help.ru.md` |
| License | `/usr/share/licenses/backup-tools/LICENSE` |

On package installation, create `/etc/backup-tools/include_list.txt` and
`/etc/backup-tools/exclude_list.txt` for your system, or point
`[modules.files].include_list` / `exclude_list` at other files. The package
ships only a generic `backup.toml` without personal paths or lists.

### Running from source

No installation is required for development or testing. Layout:

```
src/backup-tools             Python launcher
src/backup.toml              source-tree configuration
src/backup_tools/            Python core package
src/modules/files/           files module (module.py + Bash payload)
src/modules/incus/           incus module (module.py)
docs/                        help (EN/RU), developer guide (EN/RU), coding-style.md
tests/run_tests.sh           integration test suite
packaging/arch/              Arch PKGBUILD
packaging/systemd/           backup-tools.service, backup-tools.timer
```

Run commands from `src/`:

```bash
cd src
./backup-tools --version
./backup-tools --dry-run files create
./backup-tools --help
./backup-tools modules
./backup-tools check files
```

`src/backup.toml` is used automatically when running from source. Edit it or
pass another file with `--config=PATH` or `BACKUP_TOOLS_CONFIG=/path/to/backup.toml`.
Relative paths in the configuration resolve against the directory containing
the configuration file.

### Module layout and discovery

Every module lives in its own directory with one standardized entry file named
`module.py` (for example, `src/modules/files/module.py` and
`src/modules/incus/module.py`). The core scans immediate subdirectories of the
bundled modules root dynamically; it keeps no list of module names or filenames.
The module ID comes from `BackupModule.id`, not from the directory or file name.
For local development, set `BACKUP_TOOLS_MODULES_DIR` to a root with the same
`<module-dir>/module.py` layout and run `./backup-tools modules`. See
[docs/developer-guide.md](docs/developer-guide.md#33-registry-and-module-loading)
for the API contract and discovery algorithm.

## Configuration

Configuration is a single TOML file searched in this order:

1. `--config=PATH`;
2. `BACKUP_TOOLS_CONFIG` environment variable;
3. `backup.toml` next to the scripts (source tree);
4. `/etc/backup-tools/backup.toml` (installed package; tests may override the
   system path with `BACKUP_TOOLS_SYSTEM_CONFIG`).

Example:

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
one_file_system = false
encryption = "gpg"          # "gpg" | "none"
verify = "auto"             # "auto" | "always" | "never"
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

`[general]` keys:

- `backup_dir` — root of backup storage; must not be on the root filesystem;
- `min_free_mb` — minimum free space required before a backup (default 1024);
- `modules` — enabled modules and their execution order (default `["files"]`);
- `on_error` — `"continue"` (default) runs remaining modules after a failure;
  `"stop"` stops at the first failed module. A failed module makes
  `backup-tools create` exit 1.

`[modules.files].check_device` defaults to `false` and adds `--no-check-device`
to incremental tar creation, so device-number changes (for example, Btrfs
subvolume `st_dev` changes after a reboot) do not cause false full dumps. Set
`check_device = true` to restore GNU tar's `--check-device`. Incremental tar
still relies on paths, inodes, and timestamps: a recreated directory that
reuses an inode while files keep old mtimes can be missed in either mode, and
`check_device = true` re-dumps a subtree when the filesystem/subvolume device
changes.

`files create` always excludes the resolved real path of `BACKUP_DIR` from tar
archives, even if the include list covers the backup disk or `/`, and logs
`Excluding BACKUP_DIR from archive: <path>` (including in `--dry-run`). User
exclude-list wildcard matching is unchanged. See
[docs/help.md](docs/help.md#files-backup).

`[modules.files].one_file_system` defaults to `false`. Setting it to `true`
passes `--one-file-system` to GNU tar for full and incremental archives, so tar
does not cross into other filesystems (for example a separate `/home` or the
disk holding `BACKUP_DIR`) unless those paths are included as separate entries.
Direct `backup-tools files create` accepts
`--one-file-system[=true|false]` to override the setting for one run (bare form
means `true`, and both `--key=value` and `--key value` forms work);
`backup-tools create` does not accept this option. `--dry-run` validates and
reports the effective value.

Direct `backup-tools files create --include-list=PATH` and
`--exclude-list=PATH` override the configured include/exclude lists for one
run. Relative CLI paths resolve from the current working directory and `~` is
expanded; either list can be overridden independently, and configured paths
for overridden lists need not exist. The effective include list must exist, be
readable, and be non-empty; an empty exclude list is allowed. Missing,
unreadable, or empty include files fail with exit 2 before tar starts.
`--dry-run` validates and reports the effective list paths.

Direct `backup-tools files create` also overrides `[modules.files]` for one run
with `--check-device[=true|false]`, `--verify=auto|always|never`,
`--zstd-level=N`, and `--threads=N` (both `--key=value` and `--key value`
forms; bare `--check-device` means `true` and is an ordinary valued Boolean
option, not a `--no-*` flag). `--check-device=false` passes `--no-check-device`
to tar and `true` passes `--check-device`; `--verify` controls post-create
verification and its `always` private-key preflight; `--zstd-level` and
`--threads` (`0` = automatic) control zstd. Invalid CLI values exit 2 before
tar, while invalid configuration is still rejected even when overridden.
`--dry-run` validates and reports `Check device: true|false`,
`Verify: auto|always|never`, `Zstd level: <N>`, and `Threads: <N>`. `backup-tools
create` does not accept these options. See
[docs/help.md](docs/help.md#files-backup).

Unknown sections or keys are rejected. `create`, `modules`, `check`, `help`,
and `version` are core commands, not ordinary modules, and are reserved module
names.

## Usage

```bash
# Version and help
backup-tools --version
backup-tools --help
backup-tools help files
backup-tools help files create
backup-tools files create --help

# Core commands
backup-tools --config=/path/to/backup.toml --dry-run create
backup-tools modules
backup-tools modules info files
backup-tools check
backup-tools check files

# Run all enabled modules in configured order
backup-tools create
backup-tools create --full
backup-tools --dry-run create --full
backup-tools --non-interactive create

# Run one module directly (module exit codes are preserved)
backup-tools files create [--full] [--one-file-system[=true|false]]
                          [--check-device[=true|false]]
                          [--verify=auto|always|never]
                          [--zstd-level=N] [--threads=N]
                          [--include-list=PATH] [--exclude-list=PATH]
backup-tools --dry-run files create [--full] [--one-file-system[=true|false]]
                                    [--check-device[=true|false]]
                                    [--verify=auto|always|never]
                                    [--zstd-level=N] [--threads=N]
                                    [--include-list=PATH] [--exclude-list=PATH]
backup-tools incus create
backup-tools --dry-run incus create

# Repack a monthly files chain into an image
backup-tools files repack [DIRECTORY]
backup-tools --dry-run files repack [DIRECTORY]

# Verify an existing monthly files directory without modifying it
backup-tools files verify [DIRECTORY]
backup-tools --dry-run files verify [DIRECTORY]

# Work with an image
backup-tools files list IMAGE
backup-tools files mount IMAGE MOUNTPOINT
backup-tools files umount MOUNTPOINT
backup-tools files extract IMAGE DEST
backup-tools --dry-run files list IMAGE
backup-tools --dry-run files mount IMAGE MOUNTPOINT
backup-tools --dry-run files umount MOUNTPOINT
backup-tools --dry-run files extract IMAGE DEST
```

Global options (`--config=PATH`, `--dry-run`, `--non-interactive`) are given
before the module/command; action options such as `--full` follow the action.
Value options accept `--key=value` (preferred) or `--key value`. Image actions
accept positional arguments or named options:
`backup-tools files mount --image=IMAGE --mountpoint=MOUNTPOINT`,
`files umount --mountpoint=MOUNTPOINT`, `files list --image=IMAGE`, and
`files extract --image=IMAGE --destination=DEST`.

With `DIRECTORY` omitted, `backup-tools files repack` and
`backup-tools files verify` target the current month's
`BACKUP_DIR/YYYY.MM/files` directory, matching `files create`; pass an explicit
path for an older month.

`--dry-run` skips the shared lock, staging directory, and sudo preparation.
`files` dry-runs validate arguments/configuration and print planned actions
without changing backup files: `create` does not require `sudo`; `repack`
validates the directory and manifest structure without requiring a private GPG
key or invoking `sudo`, `gpg`, `cryptsetup`, `tar`, `mksquashfs`, or
`unsquashfs`; image actions validate image paths and destinations without
requiring the key bundle or a private key, mounting, decrypting, extracting, or
creating directories. `verify --dry-run` reports planned checks without `sudo`,
GPG, or `cryptsetup`. See the English help for exact plans and exit codes.

`backup-tools create` runs the modules listed in `[general].modules` in order
while holding a shared `flock` lock on the `BACKUP_DIR` directory and a staging
directory. `--full` is forwarded only to modules whose `create` action
declares a `full` option (`files`) and is rejected if no enabled module
supports it. If `incus` is installed but not enabled, it can be run explicitly
with `backup-tools incus create`. Module `check` actions are invoked only
through the core command `backup-tools check [MODULE]`; direct module CLI calls
such as `files check` are rejected.

Exit codes:

- `0` — success;
- `1` — a module failed during execution, or `backup-tools create` had any
  module failure (including a module precondition/usage/config error);
- `2` — configuration, argument, precondition, lock, or module-load error
  before module work starts; a direct module action also propagates
  `ModuleUsageError`, `ModuleConfigError`, and `ModulePreconditionError` as
  exit 2;
- `backup-tools check` exits 0 when all checks pass; if any check fails it
  exits 2 when a failed check returned 2, otherwise with the first failure
  code; signal exit codes take precedence.

Signals (`SIGHUP`/`SIGINT`/`SIGTERM`) propagate as `129`/`130`/`143`.
`backup-tools check` and `backup-tools files verify/mount/umount/list/extract`
do not take the shared lock and may run concurrently with backup creation or
repacking.

## Encryption and verification

Settings live in `[modules.files]`. `incus` backups are unencrypted in v1.

| Mode | Tar archives | Repacked image | Repack/verify/mount/list/extract |
|---|---|---|---|
| `encryption = "gpg"` | `.tar.zst.gpg`, encrypted for all `gpg_recipients` | `*_full.squashfs.luks.img` + `*.luks-key.gpg` + `*.luks-header` | Need private key of at least one recipient; no GPG keys needed to create archives if verification is skipped |
| `encryption = "none"` | plain `.tar.zst` | plain `*_full.squashfs.img` | No GPG, LUKS2, or key bundle |

`verify` controls verification of created archives and images:

- `auto` (default): in `gpg` mode, verify when a private recipient key is
  available; otherwise skip verification with a warning and record
  `# verified	false` in the manifest. In `none` mode, always verify.
- `always`: require a private recipient key in `gpg` mode and perform full
  verification; fail preflight if no private key is available.
- `never`: skip post-creation verification and record `# verified	false`.
  In `gpg` mode, `repack` still requires a private recipient key because it
  must decrypt the source tar archives.

`gpg_home` selects an optional GNUPGHOME directory containing the keyring for
verification, decryption, repacking, and image access. Relative paths resolve
against the configuration directory. In systemd service mode, set `gpg_home`
if private keys do not live in root's default keyring.

The explicit `backup-tools files verify [DIRECTORY]` command validates an
existing monthly directory without modifying it, follows the encryption mode
recorded in `manifest.txt` regardless of `verify` settings, and reports overly
open permissions or temporary leftovers as warnings. In `gpg` mode it needs a
private key and uses `gpg`/`cryptsetup`; plain mode never invokes them. See
[docs/help.md](docs/help.md#verifying-existing-backups) for all checks and exit
codes.

The encryption mode is fixed for a monthly chain/image: changing it requires a
new chain (use `--full`) or a new month. Plain mode provides no encryption or
integrity protection beyond the filesystem/disk where `BACKUP_DIR` lives. See
[docs/help.md](docs/help.md) for details and manual recovery commands.

## Directory layout

```
BACKUP_DIR/
  YYYY.MM/
    files/
      manifest.txt
      backup_files_YYYY.MM.snar
      backup_files_<date-time>_full.tar.zst[.gpg]
      backup_files_<date-time>_inc.tar.zst[.gpg]
      backup_files_<date-time>_full.squashfs.luks.img   # gpg mode after repack
      backup_files_<date-time>.luks-key.gpg             # gpg mode after repack
      backup_files_<date-time>.luks-header              # gpg mode after repack
      backup_files_<date-time>_full.squashfs.img        # none mode after repack
    incus/
      containers/<name>_<date-time>.tar.gz
      profiles_<date-time>.tar.zst
      networks_<date-time>.tar.zst
      database_<date-time>.tar.zst
```

`manifest.txt` starts with comment rows `# encryption` and `# verified`,
followed by archive rows (`full`, `inc`) or image rows (`image`, and in `gpg`
mode `key` and `header`). `repack` and `verify` share the same structural
manifest validation. After successful repacking the source tar archives
and `.snar` are deleted; on failure the old chain and manifest stay intact.
Failed `files create` publication removes the new archive and restores the
previous snapshot and manifest (or removes them for a new chain).

## Privileges and service mode

In manual mode the core prompts for the sudo password once before a privileged
module action and keeps the sudo timestamp fresh in the background. Modules
use non-interactive `sudo` and never prompt. `--dry-run` skips sudo preparation
and requires no sudo for any module action. `--non-interactive` disables
password prompts and progress output; it requires passwordless sudo or
running as root (not relevant to dry-runs). Progress lines are shown only in a
TTY; `NO_COLOR=1` disables colors.

For unattended backups, install and enable the provided systemd timer (root
runs the service, so no sudo password is needed):

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now backup-tools.timer
systemctl status backup-tools.timer
journalctl -u backup-tools.service
```

The service runs `backup-tools --non-interactive create` with
`NO_COLOR=1`. It is not enabled automatically on package installation.
Automatic `NOPASSWD` sudoers configuration is never performed.

## Documentation

- [English help](docs/help.md)
- [Русская справка](docs/help.ru.md)
- [Developer guide (English)](docs/developer-guide.md)
- [Руководство разработчика (русский)](docs/developer-guide.ru.md)
- [Coding style (English)](docs/coding-style.md)

The same help files are installed under `/usr/share/doc/backup-tools/`.

## Tests

The integration suite uses temporary directories, local tempfile/mock
configurations, and real GnuPG, tar, zstd, cryptsetup, and squashfs-tools;
privileged commands (`sudo`, `mount`, `umount`) and `incus` are stubbed,
except the root-only include-glob regression uses real passwordless `sudo` when
available and skips otherwise:

```bash
bash tests/run_tests.sh
```

CI checks Bash/Python syntax, runs the test suite, builds the Arch package,
and verifies the package contents.

## License

MIT — see [LICENSE](LICENSE).
