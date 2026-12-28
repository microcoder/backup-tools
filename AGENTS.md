# AGENTS.md

Quick-start guide for AI coding agents working on `backup-tools`. This file is
for agents only; human documentation lives in `README.md`, `README.ru.md`, and
`docs/`. Keep this file concise and current-state only (no changelog). Link to
detailed documents instead of duplicating them.

## Start here

Read the relevant human docs before changing behavior:

- [README.md](README.md) / [README.ru.md](README.ru.md) — overview, installation,
  configuration, CLI usage, tests.
- [docs/architecture.md](docs/architecture.md) — authoritative architecture
  (English): core/plugin API, configuration, privileges, encryption, packaging,
  testing.
- [docs/architecture.ru.md](docs/architecture.ru.md) — Russian version of the
  architecture document.
- [docs/coding-style.md](docs/coding-style.md) — coding conventions, PEP
  references, formatting rules, and commit-message style.
- [docs/help.md](docs/help.md) / [docs/help.ru.md](docs/help.ru.md) — full CLI,
  operational behavior, and recovery documentation (English/Russian).
- `src/backup_tools/` and `src/modules/` — implementation.

## Project overview

`backup-tools` 0.10.0 is a modular backup CLI for Linux/Arch and Incus:

- Python 3.11+ standard-library core with a Python plugin API (`backup_tools`).
- Official modules:
  - `files` — Python wrapper around a Bash payload; incremental tar/zstd
    backup chains, optional GPG encryption, SquashFS/LUKS2 repacking, and
    image operations (`mount`, `umount`, `list`, `extract`).
  - `incus` — pure Python export of Incus instances, profiles, networks, and
    databases; no `jq`; unencrypted in the current version; `incus` is an
    optional dependency.
- One Arch package `backup-tools` contains the core, official modules, generic
  config, documentation, and systemd units.

## Repository map

| Path | Purpose |
|---|---|
| `src/backup-tools` | Executable Python launcher; adds `src/` (or installed `/usr/lib/backup-tools/`) to `sys.path`. |
| `src/backup_tools/` | Python core package: `api`, `cli`, `config`, `modules`, `runner`, `preflight`, `privileges`, `log`, `errors`. |
| `src/modules/files/` | `module.py` (`FilesModule` Python wrapper) + Bash payload (`bin/files`, `lib/*.sh`). |
| `src/modules/incus/` | `module.py` (`IncusModule` implementation in Python). |
| `src/backup.toml` | Generic source-tree config; no personal paths or lists. |
| `tests/run_tests.sh` | Integration and Python API test suite (Bash). |
| `docs/` | Human docs: architecture (EN/RU), coding style (EN), full help (EN/RU). |
| `packaging/arch/PKGBUILD` | Arch package recipe; builds from the GitHub tag archive for `v$pkgver` with a pinned SHA-256 checksum. |
| `packaging/systemd/` | `backup-tools.service` and `backup-tools.timer` (not enabled by default). |
| `.github/workflows/ci.yml` | CI: syntax checks, ShellCheck (advisory), tests, Arch package build/content verification, release package asset upload. |
| `my-configs/` | Ignored local personal config/lists. Never commit, modify, or copy into tracked files. |

## Commands

Run from the repository root unless noted.

### Run from source

```bash
cd src
./backup-tools --version
./backup-tools --help
./backup-tools modules
./backup-tools check files
./backup-tools --dry-run files create
./backup-tools --config=/path/to/backup.toml --dry-run create
```

`src/backup.toml` is picked up automatically when running from source. Prefer
`--dry-run` or a temporary config for development checks; do not write real
backups unless the user asks.

### Verify changes

Full integration/API suite (requires `bash`, Python 3.11+, `tar`, `zstd`,
`gnupg`, `cryptsetup`, `squashfs-tools`; privileged commands and `incus` are
stubbed, except the root-only include-glob regression uses real passwordless
`sudo` when available and skips otherwise; uses temporary directories):

```bash
bash tests/run_tests.sh
```

Syntax checks matching CI:

```bash
bash -n src/modules/files/bin/files tests/run_tests.sh
for script in src/modules/files/lib/*.sh; do bash -n "$script"; done
python3 -m compileall -q src/backup_tools src/modules
python3 -m py_compile src/backup-tools
```

Optional ShellCheck check (CI runs it with `--severity=error` and
`continue-on-error: true`):

```bash
shellcheck --severity=error \
  src/modules/files/bin/files src/modules/files/lib/*.sh tests/run_tests.sh
```

### Build the Arch package

```bash
cd packaging/arch
makepkg -f
```

`PKGBUILD` downloads the GitHub tag archive for `v$pkgver` with a pinned
SHA-256 checksum; after pushing a new tag, update `sha256sums` on `main` for
that archive. Build artifacts are gitignored. CI builds the package and
validates its installed file list; for a published GitHub Release it also
uploads the `.pkg.tar.zst` and `.sha256` as release assets.

## Architecture

Architecture details, module API contracts, configuration, privileges,
encryption, packaging, and test architecture are documented in
[docs/architecture.md](docs/architecture.md) (English) and
[docs/architecture.ru.md](docs/architecture.ru.md) (Russian). Read the relevant
section before changing those areas, and update both language versions when
architecture changes. Do not duplicate architecture details in `AGENTS.md`.

## Coding style

Follow [docs/coding-style.md](docs/coding-style.md) for Python, Bash/shell,
error-handling, subprocess, documentation, and commit-message conventions. Do
not duplicate those rules here.

## Working rules

### Tracking proposals and tasks

- Product proposals, backlog ideas, and implementation tasks are tracked in
  GitHub Issues (`microcoder/backup-tools`), not in repository files; do not
  add a proposals document. Use issue types `Task`, `Bug`, and `Feature`.
  Final behavior is documented in `docs/help*.md` and
  `docs/architecture*.md`.
- Always create a GitHub issue in `microcoder/backup-tools` before starting any
  change—whether requested by the user or initiated by the agent from the
  request—so every change is tracked. This includes documentation and
  style-only changes. Reference the implementing commit(s) and documentation in
  the issue and close it as completed when done.

### Git and environment

- **Commit messages must be in English**, concise and descriptive, in plain
  imperative form (`Add ...`, `Fix ...`). Do not use prefixes such as
  `feat:`/`fix:` unless the project explicitly adopts them.
- After **every local commit**, explicitly remind the user to push from the
  host machine. The agent works inside an Incus container without OpenSSH/SSH
  keys; the user pushes from `~/projects/bash/backup` on the host with
  `git push`. Do not claim a commit is published until push is confirmed.
- Git remote `origin` is SSH: `git@github.com:microcoder/backup-tools.git`;
  branch `main` tracks `origin/main`. Do not switch back to HTTPS/tokens unless
  the user explicitly asks.
- Do not force-push or rewrite history without explicit user approval.
- Never commit or expose secrets, tokens, private keys, personal
  `include_list.txt` / `exclude_list.txt`, or anything under `my-configs/`.
  Review `git status` and the staged diff before committing.
- Keep docs synchronized with behavior: update `README.md`, `README.ru.md`,
  `docs/help.md`, `docs/help.ru.md`, `docs/architecture.md`,
  `docs/architecture.ru.md`, and `docs/coding-style.md` as applicable. Keep
  `AGENTS.md` current-state only; update its links/workflow when they change.

### Verification and compatibility

- For code/behavior changes, follow [docs/coding-style.md](docs/coding-style.md)
  and run syntax checks plus the full `bash tests/run_tests.sh` before
  committing. Add or update tests in `tests/run_tests.sh` for CLI, API, config,
  and behavior changes; do not weaken existing assertions. Docs-only changes
  need at least `git diff --check` and a careful link/format review.
- Core must remain Python 3.11+ standard library only. Adding a new external
  command or runtime dependency requires updates to `packaging/arch/PKGBUILD`,
  README requirements, CI dependencies, and `files`/`incus` `check` actions.
- Pin version strings consistently when bumping the project version:
  `src/backup_tools/__init__.py`, both module classes, `packaging/arch/PKGBUILD`
  (including the tag archive SHA-256 after the tag exists),
  `tests/run_tests.sh` (`PROJECT_VERSION` and test fixtures), README/help docs,
  and architecture references.
- Keep both CLI option forms working (`--key=value` preferred in help/docs,
  `--key value` accepted) and exercise both in tests when relevant.
- Source code comments and docstrings are in English. Human docs have English
  and Russian counterparts as noted above; `docs/coding-style.md` is English.
