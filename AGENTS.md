# AGENTS.md

Quick-start guide for AI coding agents working on `backup-tools`. This file is
for agents only; human documentation lives in `README.md`, `README.ru.md`, and
`docs/`. Keep this file concise and current-state only (no changelog). Update it
whenever project layout, commands, architecture, or working rules change.

## Start here

Read the relevant human docs before changing behavior:

- [README.md](README.md) / [README.ru.md](README.ru.md) — overview, installation,
  configuration, CLI usage, tests.
- [docs/architecture.md](docs/architecture.md) — authoritative architecture and
  design (Russian): core/plugin API, configuration, privileges, encryption,
  packaging, roadmap.
- [docs/help.md](docs/help.md) / [docs/help.ru.md](docs/help.ru.md) — full CLI,
  operational behavior, and recovery documentation (English/Russian).
- `src/backup_tools/` and `src/modules/` — implementation.

## Project overview

`backup-tools` 0.8.0 is a modular backup CLI for Linux/Arch and Incus:

- Python 3.11+ standard-library core with a Python plugin API (`backup_tools`).
- Official modules:
  - `files` — Python wrapper around a Bash payload; incremental tar/zstd
    backup chains, optional GPG encryption, SquashFS/LUKS2 repacking, and
    image operations (`mount`, `umount`, `list`, `extract`).
  - `incus` — pure Python export of Incus instances, profiles, networks, and
    databases; no `jq`; unencrypted in v1; `incus` is an optional dependency.
- Single TOML config, shared lock, staging directories, centralized sudo and
  privilege handling, typed `ModuleResult`/exceptions, systemd service/timer.
- Distribution target: one Arch package containing the core and both modules.
  Future split into separate `backup-tools` / `backup-tools-files` /
  `backup-tools-incus` packages is anticipated via entry points
  (`backup_tools.modules.v1`), without changing the module API.

## Repository map

| Path | Purpose |
|---|---|
| `src/backup-tools` | Executable Python launcher; adds `src/` (or installed `/usr/lib/backup-tools/`) to `sys.path`. |
| `src/backup_tools/` | Python core package: `api`, `cli`, `config`, `modules`, `runner`, `preflight`, `privileges`, `log`, `errors`. |
| `src/modules/files/` | `FilesModule` Python wrapper + Bash payload (`bin/files`, `lib/*.sh`). |
| `src/modules/incus/` | `IncusModule` implementation in Python. |
| `src/backup.toml` | Generic source-tree config; no personal paths or lists. |
| `tests/run_tests.sh` | Integration and Python API test suite (Bash). |
| `docs/` | Human docs: architecture (RU), full help (EN/RU). |
| `packaging/arch/PKGBUILD` | Arch package recipe; builds from committed repository HEAD. |
| `packaging/systemd/` | `backup-tools.service` and `backup-tools.timer` (not enabled by default). |
| `.github/workflows/ci.yml` | CI: syntax checks, ShellCheck (advisory), tests, Arch package build/content verification. |
| `my-configs/` | Ignored local personal config/lists. Never commit, modify, or copy into tracked files. |

## Commands

Run from the repository root unless noted.

### Run from source

```bash
cd src
./backup-tools --version
./backup-tools --help
./backup-tools modules
./backup-tools doctor files
./backup-tools --dry-run files create
./backup-tools --config=/path/to/backup.toml --dry-run create
```

`src/backup.toml` is picked up automatically when running from source. Prefer
`--dry-run` or a temporary config for development checks; do not write real
backups unless the user asks.

### Verify changes

Full integration/API suite (requires `bash`, Python 3.11+, `tar`, `zstd`,
`gnupg`, `cryptsetup`, `squashfs-tools`; privileged commands and `incus` are
stubbed; uses temporary directories):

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

`PKGBUILD` builds from the committed HEAD; build artifacts are gitignored. CI
also builds the package and validates its installed file list.

## Architecture essentials

- **Public module API:** `src/backup_tools/api.py` exports `BackupModule`,
  immutable `ModuleContext`, `ModuleResult`, `@action`, `ActionSpec`,
  `ActionOption`, and typed module exceptions.
- **Module class:** declares `id`, `version`, `api_version = 1`, `description`.
  Only methods explicitly decorated with `@action(...)` become actions. Action
  names match `[a-z][a-z0-9-]*`; the default is the method name with `_`
  replaced by `-`, or pass an explicit name (`FilesModule.list_images` is
  exposed as `@action("list", privileged=True)`).
- **Action methods:** signature `(self, args: Sequence[str], *, option: ...)
  -> ModuleResult`. `args` receives positional CLI arguments; keyword-only
  parameters declare options. Supported option types: `bool` (flag), `str`,
  `int`, `Path`; a default makes an option optional. `**kwargs` is forbidden;
  unknown options are usage errors. Value options accept `--key=value`
  (preferred in help/docs) and `--key value`.
- **Lifecycle:** core creates a fresh module instance per action call, injects
  `ModuleContext`, and calls `run(action, args, **options)`, which dispatches
  to the action method. Constructors only store context and validate
  `module_config` (`ModuleConfigError`); no heavy work or side effects.
- **Core responsibilities:** CLI parsing/help/version, TOML loading/validation,
  module registry and API-version checks, shared lock (`BACKUP_DIR/.backup.lock`),
  staging, centralized sudo, signals, orchestration, logging, and exit codes.
  Modules must not prompt for sudo, acquire the lock, or manage staging.
- **Errors/exit codes:** `ModuleUsageError`, `ModuleConfigError`,
  `ModulePreconditionError` -> 2; `ModuleError` -> 1;
  `ModuleInterrupted(signum)` -> `128 + signum`. Direct module calls preserve
  these codes; orchestrated `backup-tools create` returns 1 if any module fails
  (`on_error = "continue" | "stop"`). CLI/config/preflight/lock/load errors
  before module work return 2. Signals: 129/130/143.
- **Configuration:** single TOML file searched as `--config=PATH`,
  `BACKUP_CONFIG`, `src/backup.toml` (source tree), then
  `/etc/backup-tools/backup.toml` (override for tests with
  `BACKUP_SYSTEM_CONFIG`). `[general]` keys: `backup_dir`, `min_free_mb`,
  `modules`, `on_error`. Unknown keys and reserved module IDs are rejected.
  Relative paths in `[modules.<id>]` resolve against the config directory.
- **Encryption/verification (`files`):** `encryption = "gpg" | "none"`,
  `verify = "auto" | "always" | "never"`. GPG mode uses encrypted tar archives
  and a SquashFS image in LUKS2 with a GPG-encrypted key bundle and LUKS2 header
  backup; plain mode uses `.tar.zst` and plain SquashFS. Mode is fixed per
  monthly chain/image. See `docs/architecture.md` section 6 and `docs/help.md`.
- **Registry:** v1 uses a built-in provider for the official modules.
  `BACKUP_TOOLS_MODULES_DIR` switches to a Python directory provider for
  development/tests. There is no `module.toml` or request/response JSON contract
  in the core; the `files` Python wrapper talks to its Bash payload via its own
  private env/response-file protocol.
- **Packaging layout:** `/usr/bin/backup-tools` symlink to
  `/usr/lib/backup-tools/backup-tools`; core package in
  `/usr/lib/backup-tools/backup_tools/`; modules in
  `/usr/lib/backup-tools/modules/`; config in `/etc/backup-tools/backup.toml`;
  docs under `/usr/share/doc/backup-tools/`.

For full details always read [docs/architecture.md](docs/architecture.md).

## Working rules

### Git and environment

- **Commit messages must be in English**, concise and descriptive.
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
  `docs/help.md`, `docs/help.ru.md`, and `docs/architecture.md` as applicable.
  Update this `AGENTS.md` whenever layout, commands, architecture, verification,
  or conventions change; record current state, not history.

### Verification and compatibility

- For code/behavior changes, run syntax checks and the full
  `bash tests/run_tests.sh` before committing. Add or update tests in
  `tests/run_tests.sh` for CLI, API, config, and behavior changes; do not weaken
  existing assertions. Docs-only changes need at least `git diff --check` and a
  careful link/format review.
- Core must remain Python 3.11+ standard library only. Adding a new external
  command or runtime dependency requires updates to `packaging/arch/PKGBUILD`,
  README requirements, CI dependencies, and `files`/`incus` `check` actions.
- Pin version strings consistently when bumping the project version:
  `src/backup_tools/__init__.py`, both module classes, `packaging/arch/PKGBUILD`,
  `tests/run_tests.sh` (`PROJECT_VERSION` and test fixtures), README/help docs,
  and architecture references.
- Keep both CLI option forms working (`--key=value` preferred in help/docs,
  `--key value` accepted) and exercise both in tests when relevant.
- Source code comments and docstrings are in English. Human docs have English
  and Russian counterparts as noted above.

### Coding style

Detailed project coding-style rules are being finalized and will live in
`docs/coding-style.md`, with a summary referenced here. Until then, follow the
style of the surrounding code and the architecture rules above.
