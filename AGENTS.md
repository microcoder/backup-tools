# AGENTS.md

Quick-start guide for AI coding agents working on `backup-tools`. Link to
detailed documentation instead of duplicating it.

## Start here

Read the relevant documentation before changing behavior:

- [README.md](README.md) / [README.ru.md](README.ru.md) — overview,
  installation, configuration, CLI usage, and tests.
- [docs/architecture.md](docs/architecture.md) /
  [docs/architecture.ru.md](docs/architecture.ru.md) — architecture,
  core/plugin API, configuration, privileges, encryption, packaging, testing.
- [docs/help.md](docs/help.md) / [docs/help.ru.md](docs/help.ru.md) — CLI,
  operational behavior, and recovery documentation.
- [docs/coding-style.md](docs/coding-style.md) — coding conventions, PEP
  references, formatting rules, and commit-message style.

## Repository map

| Path | Purpose |
|---|---|
| `src/backup-tools` | Python launcher. |
| `src/backup_tools/` | Python core package. |
| `src/modules/files/` | `files` module: Python wrapper + Bash payload. |
| `src/modules/incus/` | `incus` module implemented in Python. |
| `src/backup.toml` | Generic source-tree config; no personal paths or lists. |
| `tests/run_tests.sh` | Integration and Python API test suite (Bash). |
| `docs/` | Human docs: architecture and help (EN/RU), coding style (EN). |
| `packaging/arch/PKGBUILD` | Arch package recipe. |
| `packaging/systemd/` | systemd service and timer units. |
| `.github/workflows/ci.yml` | CI workflow. |
| `my-configs/` | Ignored local personal config and lists. |

## Commands

Run from the repository root unless noted.

### Run from source

```bash
cd src
./backup-tools --version
./backup-tools --help
./backup-tools --dry-run files create
./backup-tools check files
```

`src/backup.toml` is picked up automatically when running from source. Prefer
`--dry-run` or a temporary config for development checks; do not write real
backups unless the user asks.

### Verify changes

Full integration/API suite (uses temporary directories; see README Tests):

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

- For code/behavior changes, run syntax checks plus the full
  `bash tests/run_tests.sh` before committing. Add or update tests in
  `tests/run_tests.sh` for CLI, API, config, and behavior changes; do not weaken
  existing assertions.
- For docs-only changes, run `git diff --check` and review links and formatting.

### Build the Arch package

```bash
cd packaging/arch
makepkg -f
```

Release checksum and CI asset publishing details: see README and architecture.

## Working rules

### GitHub issues

- Product proposals, backlog ideas, and implementation tasks are tracked in
  GitHub Issues (`microcoder/backup-tools`), not in repository files; do not
  add a proposals document. Use issue types `Task`, `Bug`, and `Feature`.
- Always create a GitHub issue in `microcoder/backup-tools` before starting any
  change—whether requested by the user or initiated by the agent from the
  request—including documentation and style-only changes. Reference the
  implementing commit(s) and documentation in the issue and close it as
  completed when done.

### Git and environment

- Commit messages: follow [docs/coding-style.md](docs/coding-style.md).
- After **every local commit**, explicitly remind the user to push from the
  host machine. The agent works inside an Incus container without OpenSSH/SSH
  keys; the user pushes from `~/projects/bash/backup` with `git push`. Do not
  claim a commit is published until push is confirmed.
- Git remote `origin` is SSH: `git@github.com:microcoder/backup-tools.git`;
  branch `main` tracks `origin/main`. Do not switch back to HTTPS/tokens unless
  the user explicitly asks.
- Do not force-push or rewrite history without explicit user approval.
- Never log, commit, or expose secrets, tokens, private keys, personal
  `include_list.txt` / `exclude_list.txt`, or anything under `my-configs/`.
  Review `git status` and the staged diff before committing.
- Keep docs synchronized with behavior: update affected files among
  `README.md`/`README.ru.md`, `docs/help.md`/`docs/help.ru.md`,
  `docs/architecture.md`/`docs/architecture.ru.md`, and
  `docs/coding-style.md`. Keep this file concise and current-state only; update
  its links/workflow when they change.

### Compatibility

- Core and official modules use Python 3.11+ standard library only (see
  `docs/coding-style.md`). Adding a new external command or runtime dependency
  requires updates to `packaging/arch/PKGBUILD`, README requirements, CI
  dependencies, and `files`/`incus` `check` actions.
- Pin version strings consistently when bumping the project version:
  `src/backup_tools/__init__.py`, both module classes, `packaging/arch/PKGBUILD`
  (including the tag archive SHA-256 after the tag exists),
  `tests/run_tests.sh` (`PROJECT_VERSION` and test fixtures), README/help docs,
  and architecture references.
- Keep both CLI option forms working (`--key=value` preferred in help/docs,
  `--key value` accepted) and exercise both in tests when relevant.
