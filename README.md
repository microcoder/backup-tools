# backup-tools

**English** | [Русский](README.ru.md)

`backup-tools` creates encrypted system backups and Incus backups, repacks
monthly system tar chains into a single SquashFS image inside a LUKS2
container, and lets you list, mount, extract, and unmount that image without
unpacking the whole backup.

## Features

- System backups with GNU tar incremental chains, zstd compression, and GnuPG
  encryption for multiple recipients.
- Incus backups of instances, profiles, networks, and databases.
- Monthly repacking of a tar chain into a mountable SquashFS/LUKS2 image with
  key bundle and LUKS2 header backups.
- Read-only image mounting, listing, extraction, and salvage of damaged
  images.
- A single `backup-tools` CLI with `create`, `repack`, `mount`, `umount`,
  `list`, `extract`, and `help` subcommands.
- A shared lock that prevents concurrent create/repack operations while image
  access remains possible.

## Requirements

Required packages on Arch Linux are listed in `packaging/arch/PKGBUILD`:
`bash`, `coreutils`, `util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`,
`findutils`, `squashfs-tools`, and `cryptsetup`. Optional packages are `incus`
(for Incus backups) and `jq` (for processing Incus API responses).

You also need at least one GPG key configured in `BACKUP_GPG_KEYS`, a backup
target directory mounted at `BACKUP_DIR` (not on the root filesystem) with
enough free space, and `sudo` access for system backups, repacking, and image
operations.

## Installation

### Arch package

The package recipe is in `packaging/arch/PKGBUILD`. Build it from the committed
repository HEAD:

```bash
cd packaging/arch
makepkg -f
sudo pacman -U backup-tools-0.6.0-1-any.pkg.tar.zst
```

The installed package provides:

- `/usr/bin/backup-tools` — the only public command (symlink into
  `/usr/lib/backup-tools/`);
- `/usr/lib/backup-tools/` — internal scripts and shared library;
- `/etc/backup-tools/backup.conf`, `include_list.txt`, `exclude_list.txt` —
  configuration and include/exclude lists;
- `/usr/share/doc/backup-tools/help.md` and `help.ru.md` — full documentation;
- `/usr/share/licenses/backup-tools/LICENSE`.

### Running from source

No installation is required for development or testing. The project layout is:

```
src/                  CLI, internal scripts, config, include/exclude lists
docs/                 help.md (English) and help.ru.md (Russian)
tests/run_tests.sh    integration test suite
packaging/arch/       Arch PKGBUILD
```

Run commands from `src/`:

```bash
cd src
./backup-tools --version
./backup-tools create --system --dry-run
./backup-tools --help
```

The source tree `src/backup.conf` is used automatically when running from
`src/`; edit it or pass `BACKUP_CONFIG=/path/to/backup.conf`. Environment
variables override configuration file values.

## Configuration

Configuration is searched in this order:

1. `BACKUP_CONFIG` (explicit path, if set);
2. `backup.conf` next to the scripts (source tree);
3. `/etc/backup-tools/backup.conf` (installed package).

Main settings in `backup.conf`:

- `BACKUP_DIR` — backup storage root;
- `BACKUP_GPG_KEYS` — comma-separated GPG recipients;
- `INCLUDE_LIST`, `EXCLUDE_LIST` — paths to system backup include/exclude
  lists;
- `ZSTD_SYSTEM_LEVEL`, `ZSTD_INCUS_LEVEL`, `ZSTD_THREADS` — compression
  settings;
- `BACKUP_MIN_FREE_MB` — minimum free space required on the target filesystem.

`BACKUP_CONFIG_DIR` is available while `backup.conf` is read and points to the
directory containing the selected configuration, so companion files can be
referenced as `${BACKUP_CONFIG_DIR}/include_list.txt`.

## Usage

```bash
# Version and help
backup-tools --version
backup-tools --help
backup-tools help create
backup-tools help repack
backup-tools help mount

# System and Incus backups
backup-tools create                  # both parts (Incus skipped if absent)
backup-tools create --system         # system only
backup-tools create --incus          # Incus only
backup-tools create --system --full  # start a new full system chain
backup-tools create --dry-run        # show planned actions

# Repack a monthly system tar chain into SquashFS/LUKS2
backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system

# Work with an image
backup-tools list IMAGE
backup-tools mount IMAGE MOUNTPOINT
backup-tools umount MOUNTPOINT
backup-tools extract IMAGE DEST
```

`backup-tools create` without selectors runs Incus (if installed) and then the
system backup while holding the shared `BACKUP_DIR/.backup.lock`. Exit codes:
`0` success, `1` system/preparation failure, `2` system backup succeeded but
the Incus backup failed.

## Documentation

- [English help](docs/help.md)
- [Русская справка](docs/help.ru.md)

The same documentation is installed under `/usr/share/doc/backup-tools/`.

## Tests

The test suite uses temporary directories and local mocks for privileged
commands (with real GnuPG, tar, and zstd):

```bash
./tests/run_tests.sh
```

CI runs syntax checks, the test suite, and an Arch package build.

## License

MIT — see [LICENSE](LICENSE).
