# backup-tools — backup and recovery

**English** | [Русский](help.ru.md)

## Purpose and components

`backup-tools` is a project and a system package of the same name for creating
system and Incus backups in `BACKUP_DIR`, repacking system archives into a
SquashFS image inside LUKS2, and working with that image without unpacking the
entire backup.

The project contains:

- `backup-tools` — the unified CLI with the `create`, `repack`, `mount`,
  `umount`, `list`, `extract` and `help` subcommands;
- internal scripts in `src/`: `create_system_backup.sh` creates system
  archives; `create_incus_backup.sh` creates Incus backups;
  `repack_backup.sh` repacks monthly system tar archives into one SquashFS
  image inside LUKS2; `backup_image.sh` works with a SquashFS/LUKS2 image;
  `backup_common.sh` contains shared functions (not run directly);
- `backup.conf` — shared persistent settings;
- `include_list.txt`, `exclude_list.txt` — include and exclude lists for
  system backups;
- `docs/help.md` and `docs/help.ru.md` — this documentation in English and
  Russian.

### Installed package

The `backup-tools` package installs a single public command,
`/usr/bin/backup-tools` (a symlink to the script in
`/usr/lib/backup-tools/`). The helper scripts and shared library live in
`/usr/lib/backup-tools/`; they do not need to be invoked directly.

| Purpose | Path |
|---|---|
| Command | `/usr/bin/backup-tools` |
| Internal scripts and shared library | `/usr/lib/backup-tools/` |
| Configuration | `/etc/backup-tools/backup.conf` |
| Include/exclude lists | `/etc/backup-tools/include_list.txt`, `/etc/backup-tools/exclude_list.txt` |
| Full help (EN) | `/usr/share/doc/backup-tools/help.md` |
| Full help (RU) | `/usr/share/doc/backup-tools/help.ru.md` |

The command is available through `PATH`, so it can be run without a path:

```bash
backup-tools --version
backup-tools create --system --dry-run
backup-tools mount backup_system_..._full.squashfs.luks.img /mnt/backup
less /usr/share/doc/backup-tools/help.md
less /usr/share/doc/backup-tools/help.ru.md
```

### Running from source

The project sources are in the `src/` directory and the documentation is in
`docs/`. Running from source works without installation: `backup-tools`,
`backup_common.sh`, the internal scripts, `backup.conf`, `include_list.txt`
and `exclude_list.txt` are all located in `src/`.

```bash
cd /path/to/backup-tools/src
./backup-tools --version
./backup-tools create --system --dry-run
./backup-tools mount backup_system_..._full.squashfs.luks.img /mnt/backup
less ../docs/help.md
less ../docs/help.ru.md
```

The examples below use the installed command syntax. When running from source,
change to the `src/` directory and use `./backup-tools` or the full path to it.

## Requirements and access

### Packages

The scripts require standard utilities (`bash`, `coreutils`, `util-linux`,
`tar`, `zstd`, `gpg`, `sudo`), as well as:

- `findmnt` (package `util-linux`) — mount point check before a system backup;
- `jq` — processing Incus API responses;
- `squashfs-tools` (`mksquashfs`, `unsquashfs`) and `cryptsetup` — repacking
  to SquashFS/LUKS2 and working with the image;
- `incus` — creating Incus backups.

### Encryption key

By default `backup.conf` specifies the recipient
`Backup Key <backup@localhost>`. The recipient list is configured by
`BACKUP_GPG_KEYS`: comma-separated UIDs, key IDs or full fingerprints. The
public keys of all recipients are used for encryption; the private key of at
least one recipient is required for decryption and verification.

| Operation | Public keys | Private key |
|---|---|---|
| System backup (`backup-tools create --system`) | All recipients in `BACKUP_GPG_KEYS` | At least one recipient's key — to verify the created archive; without a private key set `BACKUP_SKIP_VERIFY=1` |
| Incus backup (`backup-tools create --incus`) | Not used | Not required |
| Repacking (`backup-tools repack`) | All recipients in `BACKUP_GPG_KEYS` — for new image keys | Required to decrypt the source tar archives; also to verify the new image key unless `BACKUP_SKIP_VERIFY=1` is set |
| Working with the image (`backup-tools mount/list/extract/umount`) | Not used | At least one recipient's key — to decrypt `*.luks-key.gpg` |
| Manual tar archive restore | Not used | At least one recipient's key — to decrypt the archives |

A public key is not passphrase-protected. GnuPG asks for a passphrase only when
using a private key: when creating a key, decrypting archives or the image key,
and during the verification `gpg --decrypt`. Successful decryption is cached by
`gpg-agent`; the next prompt depends on the cache lifetime settings
(`default-cache-ttl` and `max-cache-ttl`). During repacking a passphrase may be
requested to decrypt the source tar archives and then again to verify the new
image key after building SquashFS if the `gpg-agent` cache expired during the
long operation.

If `BACKUP_GPG_KEYS` uses the default `Backup Key <backup@localhost>` and that
key is missing from the keyring, `backup-tools create --system` (including as
part of `backup-tools create`) offers to create it in interactive mode. For any
other `BACKUP_GPG_KEYS` value a missing key is an error.

```bash
# Find the key and show its fingerprint:
gpg --list-secret-keys --keyid-format long "Backup Key <backup@localhost>"

# Create a key manually (GnuPG will ask for a passphrase):
gpg --quick-generate-key "Backup Key <backup@localhost>" rsa4096 encr 0

# Import the second recipient's public key:
gpg --import recovery-public.asc

# Create a system backup encrypted for two recipients:
# public keys of both are required; for verification, the private key
# of at least one of them.
BACKUP_GPG_KEYS='Backup Key <backup@localhost>,Recovery Key <recovery@localhost>' \
  backup-tools create --system

# Repack the chain, encrypting the image key for two recipients.
# Decrypting the source tar archives requires the private key of at least
# one recipient, while the new image key requires the public keys of both.
# Replace BACKUP_KEY_FPR and RECOVERY_KEY_FPR with full fingerprints
# (40 hex characters) from gpg --list-keys; UIDs and key IDs also work.
BACKUP_GPG_KEYS='BACKUP_KEY_FPR,RECOVERY_KEY_FPR' \
  backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system
```

### sudo

System backups, repacking and image operations use `sudo` to read files while
preserving ownership, create SquashFS/LUKS2 containers, manage device-mapper
and mount images. The sudo password is requested once before privileged
operations begin; the script keeps it until completion and refreshes the sudo
timestamp when needed, including after long operations. The
`backup-tools mount/umount/list/extract` commands ask for the password right
after validating arguments and paths — before decrypting the key and running
the long SHA-256 verification — and report the start of image verification.

## Configuration

Persistent settings are stored in `backup.conf`. The scripts search for
configuration in this order:

1. the file specified by the `BACKUP_CONFIG` variable, if set;
2. `backup.conf` next to the scripts — when running from source;
3. `/etc/backup-tools/backup.conf` — for the installed package.

The directory of the selected `backup.conf` is available while reading the
configuration as `BACKUP_CONFIG_DIR` (when running from source it matches the
scripts directory). This allows companion lists to be stored next to the
configuration regardless of how the scripts are run; the shipped `backup.conf`
uses this mechanism:

```bash
INCLUDE_LIST="${BACKUP_CONFIG_DIR}/include_list.txt"
EXCLUDE_LIST="${BACKUP_CONFIG_DIR}/exclude_list.txt"
```

Configuration search, parameter descriptions and the use of
`BACKUP_CONFIG_DIR` are also documented in the comments in `backup.conf`
itself.

Configuration parameters:

- `BACKUP_DIR` — root of the backup storage;
- `BACKUP_GPG_KEYS` — GPG recipients (comma-separated UIDs, key IDs or
  fingerprints);
- `INCLUDE_LIST`, `EXCLUDE_LIST` — paths to the include and exclude lists;
- `ZSTD_SYSTEM_LEVEL` — zstd compression level for system archives;
- `ZSTD_INCUS_LEVEL` — zstd compression level for Incus archives;
- `ZSTD_THREADS` — number of zstd threads (`0` — automatic);
- `BACKUP_MIN_FREE_MB` — minimum free space on the backup filesystem.

Environment variables override values from `backup.conf`. An alternative
configuration file can be selected with
`BACKUP_CONFIG=/path/to/backup.conf`. If a required setting is missing from
both the configuration and the environment (or a numeric setting has an
invalid format), the script fails before doing any work.

Before a system backup, `backup-tools create --system` (including as part of
`backup-tools create`) checks that `BACKUP_DIR` is not on the root filesystem
(that is, the backup disk is mounted) and that there is enough free space. For
tests or unusual setups the mount point check can be disabled with
`BACKUP_SKIP_MOUNT_CHECK=1`.

## Directory layout

Data is stored in monthly subdirectories:

```
BACKUP_DIR/
  YYYY.MM/
    system/
      manifest.txt
      backup_system_YYYY.MM.snar
      backup_system_<date-time>_full.tar.zst.gpg
      backup_system_<date-time>_inc.tar.zst.gpg
      backup_system_<date-time>_full.squashfs.luks.img
      backup_system_<date-time>.luks-key.gpg
      backup_system_<date-time>.luks-header
    incus/
      containers/<name>_<date-time>.tar.gz
      profiles_<date-time>.tar.zst
      networks_<date-time>.tar.zst
      database_<date-time>.tar.zst
```

In the `system` directory, the monthly tar chain is represented by
`*_full.tar.zst.gpg`, `*_inc.tar.zst.gpg` and `.snar` files. After repacking,
these are replaced by `*.squashfs.luks.img`, `*.luks-key.gpg` and
`*.luks-header`. The key and header share the timestamp of the image but do not
include `_full` in their names.

Help files are not copied into backup directories: they are part of the
`backup-tools` package (`/usr/share/doc/backup-tools/help.md` and
`help.ru.md`) and are updated with it. Old backup directories may still contain
`help.md` files created by earlier versions; the scripts neither modify nor
delete them.

## Unified backup-tools CLI

`backup-tools` is a thin dispatcher over the same scripts. It provides a single
interface with subcommands:

| Command | Action |
|---|---|
| `backup-tools create [--system] [--incus] [--full] [--dry-run]` | Create a system backup and/or an Incus backup |
| `backup-tools repack [DIRECTORY]` | Repack a monthly tar chain into SquashFS/LUKS2 |
| `backup-tools mount IMAGE MOUNTPOINT` | Mount the image read-only |
| `backup-tools umount MOUNTPOINT` | Unmount and close LUKS2 |
| `backup-tools list IMAGE` | List files in the image |
| `backup-tools extract IMAGE DEST` | Extract the image into an empty directory |
| `backup-tools help [COMMAND]` | Show brief help for the CLI or a subcommand |

```bash
# Project version:
backup-tools --version
backup-tools -v

# Help:
backup-tools --help
backup-tools help
backup-tools help create

# Creating backups:
backup-tools create --system
backup-tools create --incus
backup-tools create --system --incus
backup-tools create --system --full
backup-tools create --dry-run

# Repacking and image operations:
backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system
backup-tools mount "$IMG" /mnt/backup
backup-tools umount /mnt/backup
backup-tools list "$IMG"
backup-tools extract "$IMG" /mnt/restore
```

Without `--system` and `--incus`, the `create` command processes both available
parts. The `--system` and `--incus` flags select only the requested part.
`--full` applies to the system backup and cannot be combined with `--incus`:
`--incus --full` fails. The helper scripts (`create_system_backup.sh`,
`create_incus_backup.sh`, `repack_backup.sh`, `backup_image.sh`) are internal
implementation in `/usr/lib/backup-tools/`; only `backup-tools` is installed in
`/usr/bin/`. Only `backup-tools -v` / `backup-tools --version` prints the
project version (`0.6.0`).

`backup-tools` does not change locking or security rules: it runs the same
scripts with the same dependencies, configuration and shared lock.

## Creating backups

```bash
backup-tools create --help

# Create a system backup and an Incus backup:
backup-tools create

# Create only a system backup:
backup-tools create --system

# Start a new full system chain in the current month:
backup-tools create --system --full

# Create only an Incus backup:
backup-tools create --incus

# Show planned actions without changing files:
backup-tools create --dry-run
backup-tools create --system --dry-run
backup-tools create --incus --dry-run
```

Without `--system` and `--incus`, `backup-tools create` runs both parts: first
the Incus backup (if `incus` is installed), then the system backup. `--system`
selects only the system backup, `--incus` selects only Incus (without sudo and
GPG). `--full` applies to the system backup and cannot be combined with
`--incus`.

If `incus` is not installed, a combined run skips the Incus part with a warning
and still performs the system backup; with `--incus`, a missing `incus` is an
error. An Incus failure in a combined run does not abort the system backup.
Exit codes for `backup-tools create`: `0` — success; `1` — system backup failure
(or Incus failure with `--incus`, or a preparation error); `2` — the system
backup succeeded, but the Incus backup failed.

All create and repack operations use the same lock,
`BACKUP_DIR/.backup.lock`. System backups, Incus backups and repacking cannot
run simultaneously; a second process fails before doing any work. In a real
combined run, `backup-tools create` holds this lock for the entire run.
`backup-tools mount/umount/list/extract` do not take the lock and can run
concurrently with backup creation or repacking.

### System backup

The first run in a month creates a full archive
`backup_system_<date-time>_full.tar.zst.gpg`. Subsequent runs create incremental
archives `backup_system_<date-time>_inc.tar.zst.gpg` relative to the state in
the `backup_system_YYYY.MM.snar` file. With `--full`, a new full archive is
created and a new chain begins; existing archives are kept.

System contents are read through `tar` while preserving ownership, permissions,
xattrs and POSIX ACLs. The stream is compressed with `zstd` and encrypted with
GnuPG for all recipients in `BACKUP_GPG_KEYS`. Archive names and metadata are
recorded in `manifest.txt`:

```
# type	filename	created	size_bytes	sha256
full	backup_system_..._full.tar.zst.gpg	...	...	...
inc	backup_system_..._inc.tar.zst.gpg	...	...	...
```

After creation the archive is verified by decrypting it and running
`zstd --test`. This verification requires the private key of at least one
recipient on the machine. If only public keys are available, set
`BACKUP_SKIP_VERIFY=1`: the archive is still created and encrypted, but it is
not decrypted and verified right after creation. Archive and `manifest.txt`
permissions are `0600`.

### Incus backup

An Incus backup is created in `YYYY.MM/incus/` without encryption, GPG or
sudo. It contains:

- `containers/<name>_<date-time>.tar.gz` — export of a container or virtual
  machine;
- `profiles_<date-time>.tar.zst` — JSON profiles (`profiles/*.json`);
- `networks_<date-time>.tar.zst` — JSON networks (`networks/*.json`);
- `database_<date-time>.tar.zst` — SQL dumps `database/global.sql` and
  `database/local.sql`.

If `incus` is not installed, a combined `backup-tools create` run skips this
part with a warning. When running `backup-tools create --incus`, a missing
`incus` is an error.

## Monthly archive repacking

Repacking is performed when no new increments are needed for the month.
Repacking monthly full and incremental archives produces one SquashFS image
inside LUKS2 and then deletes the source tar archives and `.snar`.

Repacking requires:

- the private GPG key of at least one recipient that can decrypt the source
  tar archives; repacking is impossible without it;
- public keys of all recipients in `BACKUP_GPG_KEYS` — to encrypt the new image
  key;
- `sudo`, `mksquashfs`, `unsquashfs`, `cryptsetup` and access to
  device-mapper;
- the month's `system` directory inside `BACKUP_DIR`.

Repacking is started with `backup-tools repack` from the month's `system`
directory or from any directory by passing that directory as an argument:

```bash
backup-tools help repack

# From the month's system directory (DIRECTORY defaults to the current one):
cd /mnt/data1/@archive/backups/YYYY.MM/system
backup-tools repack

# From any directory with an explicit path:
backup-tools repack /mnt/data1/@archive/backups/YYYY.MM/system
```

When running from source, use the path to the command in the `src/` directory,
for example `/path/to/backup-tools/src/backup-tools`.

`backup-tools repack` does not search for archives by mask: it reads
`manifest.txt` in the given directory, verifies the sizes and SHA-256 of the
listed `full`/`inc` archives, and takes the same shared lock
`BACKUP_DIR/.backup.lock` as the backup creation scripts. It then:

1. extracts the full archive and all increments into a temporary directory
   inside `BACKUP_DIR` (the live filesystem is not modified);
2. builds and verifies SquashFS
   (`mksquashfs -comp xz -b 1M -Xdict-size 100% -Xbcj x86`), then immediately
   deletes the extracted files without waiting for final cleanup;
3. creates a LUKS2 container with one random 256-bit key and one keyslot,
   copies SquashFS into it, and immediately removes the intermediate SquashFS
   file from the temporary directory to avoid using disk space twice;
4. saves a LUKS2 header backup (`*.luks-header`, mode `0600`);
5. writes the key and metadata to `*.luks-key.gpg`, encrypted for all
   recipients in `BACKUP_GPG_KEYS`;
6. verifies the new image and updates `manifest.txt`;
7. deletes the source tar archives and `.snar` only after successful
   verification.

Intermediate data still requires free space. At real-world sizes a full tar is
about 15 GB and a month's increments are about 20 GB in total (source archives
about 35 GB). While SquashFS is being built, the source archives, the extracted
tree and SquashFS are on disk at the same time; during LUKS2 creation the source
archives, SquashFS and the LUKS2 image coexist. Deleting the extracted tree and
intermediate SquashFS right after use reduces the peak, but free space on
`BACKUP_DIR` must be planned in advance for the sum of these volumes.

The image key is stored in `*.luks-key.gpg` with the fields: format
(`squashfs-luks-key-v1`), creation time, image name/size/SHA-256, LUKS UUID and
`key_hex` (256-bit key). The image can be opened with the private key of any
recipient for whom this file was encrypted. **Losing `*.luks-key.gpg` means
losing the image**: a LUKS2 header backup does not replace the key. The image,
key, header and `manifest.txt` must be kept together and replicated to separate
storage.

By default, after creation the new image key decryption, mounting the image
through LUKS and reading SquashFS are verified. If device-mapper verification is
unavailable, set `BACKUP_SKIP_VERIFY=1`: decryption of `*.luks-key.gpg` and
SquashFS verification through LUKS are skipped, but the key is still checked
against the image header and the source tar archives are still decrypted with
the private key.

After successful repacking, `.snar` is deleted, so the tar increment chain for
that month does not continue. Running `backup-tools create --system` again in
the same month directory creates a new full chain and replaces `manifest.txt`;
run repacking after increments are finished. If an error occurs before the new
image is published, the source tar archives and `manifest.txt` remain unchanged,
and temporary files and LUKS mappings are removed.

## Working with a SquashFS/LUKS2 image

After repacking, `YYYY.MM/system/` contains `*.squashfs.luks.img`,
`*.luks-key.gpg`, `*.luks-header` and `manifest.txt`. Full project
documentation is in `/usr/share/doc/backup-tools/help.md` and
`/usr/share/doc/backup-tools/help.ru.md` (in the source tree:
`docs/help.md` and `docs/help.ru.md`).

Working with the image requires the private GPG key of at least one recipient.
`backup-tools mount/umount/list/extract` do not take the shared lock and can
run concurrently with backup creation or repacking.

Quick reference:

```bash
IMG=backup_system_YYYY.MM.DD-HHMMSS_full.squashfs.luks.img

# Show help for all modes:
backup-tools help mount

# List files in the image (without mounting or extracting):
backup-tools list "$IMG"

# Mount the image read-only:
backup-tools mount "$IMG" /mnt/backup

# ...work with files in /mnt/backup...
# Unmount and close the LUKS device:
backup-tools umount /mnt/backup

# Fully extract into an absent or empty directory:
backup-tools extract "$IMG" /mnt/restore
```

The mode is selected by the subcommand (`mount`, `extract`, `list`, `umount`).
Argument order is always the same: first `IMAGE` (what to process), then
`MOUNTPOINT`/`DEST` (where to put it). The mount point and extraction directory
must be absent or empty.

Image opening order: first the script asks for the `sudo` password, reads
`*.luks-key.gpg`, verifies the image size and SHA-256 (logging the start of
verification), then runs `cryptsetup open --readonly` (creating
`/dev/mapper/backup-image-...`), and only then mounts SquashFS at the mount
point with `ro,nosuid,nodev`. While the image is mounted, the LUKS2 device stays
open. `backup-tools umount MOUNTPOINT` performs the operations in reverse order:
`umount`, then `cryptsetup close`. If you unmount manually with `umount`, the
LUKS device stays open; the `backup-tools` umount command still finds and closes
the corresponding mapper (the mapper name is derived from the mount point path),
or you can close it manually with `sudo cryptsetup close <mapper>`.

`backup-tools list IMAGE` only lists image contents (`unsquashfs -ll`) and
extracts nothing. `backup-tools extract IMAGE DEST` fully extracts SquashFS via
`unsquashfs` into `DEST` and automatically closes the LUKS device after success
or failure. Extraction preserves ownership, permissions, xattrs, hardlinks,
symlinks and FIFOs; SquashFS does not support POSIX ACLs, so ACLs from the tar
archives are not preserved by repacking.

`backup-tools mount/list/extract` verify the image size and SHA-256 against the
decrypted `*.luks-key.gpg` before opening LUKS2 and report the start of this
verification. If the SHA-256, size or LUKS UUID do not match, or if the LUKS2
header is damaged, the script logs a warning and continues in emergency
read-only mode (using `*.luks-header` when necessary) to try to salvage
surviving files. The image is never modified. It is best to copy a damaged image
first (`cp -a` / `ddrescue`) so surviving data is not lost.

Manual opening and mounting (for example, without `backup-tools`):

```bash
img=backup_system_..._full.squashfs.luks.img
base="${img%_full.squashfs.luks.img}"
# Decrypting the image key requires the recipient's private GPG key:
key_hex="$(gpg --decrypt "${base}.luks-key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Open read-only (add --header "${base}.luks-header" for a damaged header):
printf '%s' "$key_hex" | sudo cryptsetup open --readonly --key-file - "$img" backup-image

# Mount read-only:
sudo mount -t squashfs -o ro,nosuid,nodev /dev/mapper/backup-image /mnt/backup

# List or extract (umask 000 preserves exact file permissions):
sudo unsquashfs -ll /dev/mapper/backup-image
sudo sh -c 'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
  sh /mnt/restore /dev/mapper/backup-image

# Unmount and close:
sudo umount /mnt/backup
sudo cryptsetup close backup-image
unset key_hex
```

Restoring a LUKS2 header from the backup (perform on a copy of the image):

```bash
cp -a "$img" image.repaired
sudo cryptsetup luksHeaderRestore image.repaired \
  --header-backup-file "${base}.luks-header"
```

## Restoring from tar archives

System tar archives (`*_full.tar.zst.gpg` and `*_inc.tar.zst.gpg`) are decrypted
with the private key of any recipient. They reside in `YYYY.MM/system/` before
repacking; the order of applying increments is defined by the rows of
`manifest.txt`.

### Full restore

```bash
gpg --decrypt backup_system_..._full.tar.zst.gpg \
  | zstd -dc \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

To restore directly into the system root, replace `/mnt/restore` with `/`. The
`--listed-incremental=/dev/null` flag is required to apply incremental archives
correctly (including deleted files); it is also valid for a full archive.

### Applying incremental archives

Increments are applied **one by one, from oldest to newest**, into the same
directory:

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

The order of files in `manifest.txt` matches the application order. If there
are no increments, extracting `*_full.tar.zst.gpg` alone is sufficient.

### Decrypting an archive to a file

```bash
gpg --decrypt backup_system_..._full.tar.zst.gpg > archive.tar.zst
tar -I zstd -tvf archive.tar.zst | less
```

### Additional tar and zstd operations

```bash
# Verify zstd stream integrity:
zstd -t archive.tar.zst

# List or extract a regular tar.zst:
tar -I zstd -tvf archive.tar.zst
tar -I zstd -xvf archive.tar.zst -C /mnt/restore

# Split the archive into 3800 MB parts:
split -d -b 3800M ./archive.tar.zst archive.tar.zst.
```

## Restoring Incus backups

Incus archives are not encrypted and are unpacked with regular `tar`/`zstd`:

```bash
tar -I zstd -tvf profiles_...tar.zst
tar -I zstd -xf profiles_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf networks_...tar.zst
tar -I zstd -xf networks_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf database_...tar.zst
tar -I zstd -xf database_...tar.zst -C /tmp/incus-restore

incus import containers/<name>_<date-time>.tar.gz <new-name>
```
