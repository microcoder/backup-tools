# backup-tools 0.10 architecture

**English** | [Русский](architecture.ru.md)

This document describes the current architecture of `backup-tools` 0.10. For
CLI usage, encryption workflows, and recovery procedures see
[help.md](help.md). For coding conventions see
[coding-style.md](coding-style.md).

## 1. Overview

`backup-tools` is a modular backup CLI for Linux/Arch and Incus.

- **Core:** Python 3.11+ package `backup_tools`, standard library only. It
  implements the CLI, TOML configuration, module registry, shared lock,
  staging directories, sudo/privilege handling, signals, logging, and
  orchestration.
- **Plugin API:** modules are Python classes derived from `BackupModule` in
  `backup_tools.api`. A module can be implemented in Python or invoke an
  external process or script in any language.
- **Official modules:**
  - `files`: a Python wrapper around a Bash payload for incremental tar/zstd
    archives, optional GPG encryption, SquashFS/LUKS2 repacking, verification
    of existing archives and images, and image operations.
  - `incus`: a pure Python exporter for Incus instances, profiles, networks,
    and databases. It does not require `jq`; backups are unencrypted in this
    version; `incus` itself is an optional dependency.
- **Distribution:** one Arch package `backup-tools` containing the core and
  both official modules, a generic `backup.toml`, documentation, and systemd
  units. Personal include/exclude lists and personal configuration are never
  shipped.

The module API is designed around explicit class metadata, decorated action
methods, keyword-only action options, constructor-injected immutable context,
and typed results/exceptions. The core does not use `module.toml` manifests or
an HTTP/JSON request-response protocol between itself and modules.

## 2. CLI

Global options are parsed by the core and must appear before the command or
module:

```text
backup-tools [GLOBAL OPTIONS] COMMAND [ARGS...]
```

Global options:

- `--config=PATH` or `--config PATH` — explicit configuration file;
- `--dry-run` — plan without changing data (skips lock, staging, and sudo
  preparation; modules report intended actions);
- `--non-interactive` — never prompt for a password; disable progress output;
- `-h`, `--help` — core/module/action help;
- `-v`, `--version` — core version; `backup-tools version` is also accepted.

Core commands:

- `create [--full]` — run all modules listed in `[general].modules` in order;
- `modules [info MODULE]` — list installed modules or show metadata for one;
- `check [MODULE]` — run the `check` action for enabled modules or one module;
- `help [MODULE [ACTION]]` — show core, module, or action help;
- `version` — show the core version.

`doctor` is a hidden deprecated alias for `check` that emits a warning to
stderr. Reserved command/module names are `create`, `modules`, `check`,
`doctor`, `help`, and `version`. Module identifiers and action names match
`[a-z][a-z0-9-]*`.

### Module invocation

```text
backup-tools [GLOBAL OPTIONS] MODULE ACTION [ARGS...] [OPTIONS...]
```

- `backup-tools <module> <action>` runs one action of one module. The module
  does not need to be enabled in `[general].modules`. The module `check`
  action is invoked only by the core `backup-tools check [MODULE]` command;
  direct `backup-tools <module> check` calls and `help MODULE check` are
  rejected, and CLI module help omits `check` from direct actions.
- Action options follow the action name and are parsed from the action
  method's keyword-only parameters. Unknown options, missing required options,
  missing option values, and invalid integer values are usage errors.
- Boolean options are flags without values. Value options accept `--key=value`
  (preferred in help and documentation) and `--key value`.
- Positional arguments are collected in `args`; `--` ends option parsing.
- `--full` is supported by the `create` action only when the module's `create`
  method declares a `full` Boolean option. In `backup-tools create`, `--full`
  is forwarded only to modules that support it and is rejected if none does.

Create runs end with `Backup summary (<duration>):`; `format_duration()`
renders elapsed time as seconds, minutes, or hours (`42s`, `2m 21s`,
`1h 0m 5s`). Each module result is one line: successful results use
`module: OK - summary`, skipped results use `module: SKIPPED (reason)`, and
failures use `module: FAILED (exit N) - summary`. The bundled `files` and
`incus` modules format success summaries with `format_bytes()`/`format_size()`
using binary `KiB`/`MiB`/`GiB` units at or above 1024 bytes, adaptive
precision, and exact bytes in parentheses (plain `bytes` below 1024); their
summaries contain aggregate counts and sizes because artifact paths are already
logged per archive. The Bash `files` payload implements the same `format_size`
helper in `common.sh`.

### Exit codes and signals

- `0` — success;
- `1` — module execution failure, unexpected exception, or any module failure
  in orchestrated `backup-tools create`;
- `2` — CLI usage, configuration, preflight, lock, or module-load error before
  module work starts; direct module calls also propagate
  `ModuleUsageError`, `ModuleConfigError`, and `ModulePreconditionError` as
  `2`;
- `check` (and the deprecated `doctor` alias) returns `0` when all checks pass;
  if any check fails it returns `2` when a check returned `2`, otherwise the
  first failure code;
- signals map to `128 + signal`: `SIGHUP` → `129`, `SIGINT` → `130`,
  `SIGTERM` → `143`. Signal exit codes take precedence.

`files verify` and `files mount/umount/list/extract` do not take the shared
backup lock and may run concurrently with backup creation or repacking.

## 3. Core and module API

### 3.1 Core responsibilities

The core package `src/backup_tools/` owns:

- CLI argument parsing, help text, and version output (`cli.py`);
- configuration discovery, TOML parsing, and validation (`config.py`);
- module discovery, API-version checks, and registry (`modules.py`);
- public module API and action metadata (`api.py`);
- preflight checks, the shared lock, staging directories, and cleanup
  (`preflight.py`);
- centralized sudo handling and password input (`privileges.py`);
- in-process action invocation, signal translation, and orchestration
  (`runner.py`);
- summary and duration formatting (`formatting.py`);
- logging and error types (`log.py`, `errors.py`).

Core modules do not contain backup-specific logic. The core does not know
whether a module is implemented in Python or calls external commands.

### 3.2 Public module API

`src/backup_tools/api.py` exports:

- `API_VERSION = 1` — supported module API version;
- `ActionSpec` — immutable action policy (`name`, `privileged`, `lock`);
- `ActionOption` — parsed keyword-only option metadata (`name`, `param`,
  `value_type`, `default`, `required`, `flag`);
- `ModuleContext` — immutable per-invocation context;
- `ModuleResult` — action result;
- `BackupModule` — module base class;
- `action` — decorator declaring an action method;
- `action_options` — returns declared options for one action;
- module exception classes: `ModuleUsageError`, `ModuleConfigError`,
  `ModulePreconditionError`, `ModuleError`, `ModuleInterrupted`.

#### Module metadata

A module class declares:

```python
class FilesModule(BackupModule):

    id = "files"
    version = "0.10.0"
    api_version = 1
    description = "File-level system backup"
```

`api_version` is inherited from `BackupModule` and defaults to `API_VERSION`.
The registry validates the identifier, reserved names, API version, non-empty
version string, description type, and non-empty set of actions.

#### Actions

Only methods explicitly decorated with `@action(...)` become CLI actions.
Methods defined only in base classes are not copied into subclasses. A module
method can be decorated in any of these forms:

```python
@action
@action()
@action("list", privileged=True)
@action(privileged=True, lock=True)
```

- The default action name is the method name with `_` replaced by `-`.
- Explicit action names must match `[a-z][a-z0-9-]*`.
- Duplicate action names in one class are rejected when the class is created.
- `privileged=True` marks an action that needs sudo credentials.
- `lock=True` marks an action that takes the shared backup lock.
- `actions`, `privileged_actions`, and `lock_actions` are computed
  automatically from decorators.

An action method has the contract:

```python
@action(privileged=True, lock=True)
def create(
    self, args: Sequence[str], *, full: bool = False) -> ModuleResult:
    """Create a backup."""

    ...
```

- `self` is the module instance; the context is available as
  `self.context`.
- `args: Sequence[str]` receives positional CLI arguments.
- Keyword-only parameters after `*` declare action options. Supported option
  types are `bool` (flag), `str`, `int`, and `pathlib.Path`; `X | None` unions
  with `None` resolve to `X`. A parameter with no default is required; a
  default makes the option optional. Boolean defaults must be `bool` or `None`;
  `str`, `int`, and `Path` defaults must match their type or be `None`.
- Exactly one positional parameter (`args`) is required. `*varargs` and
  `**kwargs` are rejected; all options must be explicit.
- Action methods return a `ModuleResult`.

`BackupModule.__init_subclass__` collects decorated methods and builds handler,
metadata, and option maps. `BackupModule.run(action, args, **options)` validates
unknown/missing options and dispatches to the method. The core invokes only
`run()` and does not inspect module implementation details.

#### Context and result

`ModuleContext` is a frozen dataclass with:

- `config_path`, `config_dir`, `backup_dir`, `month`, `datetime`;
- `dry_run`, `non_interactive`, `orchestrated`, `privileged`, `lock_held`;
- `staging_dir: Path | None`;
- `module_config: Mapping[str, Any]` — the module's
  `[modules.<id>]` TOML section, passed as a read-only mapping; the core
  deep-copies nested data for each invocation.

`ModuleResult` has:

- `ok: bool = True`;
- `skipped: bool = False`;
- `summary: str = ""`;
- `artifacts: list[str]`;
- `exit_code: int = 0`.

`effective_exit_code()` returns `exit_code` (normalized to `1` when `not ok`
and the code is `0`). The core normalizes a failed result with `exit_code = 0`
to `1` at the invocation boundary.

`BackupModule.help(action=None)` generates basic help from metadata,
docstrings, and declared options. A module may override `help()` to provide
custom text (for example, `FilesModule` delegates to the Bash payload's help).
Action help describes only the requested action; module help lists actions.

#### Lifecycle

The core creates a fresh module instance for every action invocation:
`module_cls(context)`. The constructor stores the context and may validate
`module_config` (raising `ModuleConfigError`); it performs no heavy work or
side effects. The core then calls `instance.run(action, args, **options)`.
Reusing one instance with a different context is not supported.

`ModuleContext.orchestrated` is `True` only for `backup-tools create`;
`backup-tools create` passes `full` only to modules whose `create` action
declares it.

### 3.3 Registry and module loading

Every module lives in its own directory and exposes one standardized entry
file, `module.py`. The bundled modules root is `src/modules/` in the source
tree and `/usr/lib/backup-tools/modules/` in the installed package:

```text
modules/
  files/
    module.py
    bin/files
    lib/*.sh
  incus/
    module.py
```

`ModuleRegistry.load()` chooses providers in this order:

1. an explicit `modules_dir` argument (internal/test API) or the
   `BACKUP_TOOLS_MODULES_DIR` environment variable creates a
   `DirectoryModuleProvider` for that root;
2. otherwise `BuiltinModuleProvider` uses `DirectoryModuleProvider` on the
   bundled `MODULES_ROOT`.

`DirectoryModuleProvider.load()` scans immediate subdirectories in sorted name
order, skipping names that start with `.` or `_`. Each directory must contain
`module.py`; a missing entry is recorded as an error. The entry is imported
dynamically under a unique internal Python module name, and every
`BackupModule` subclass defined in it is collected. The directory name is used
only as a diagnostic source label. Module IDs come from the class `id`
metadata, so the core does not map filenames or directory names to module IDs
and contains no list of official modules.

`ModuleRegistry.refresh()` validates every collected class through
`validate_module_class()` (module ID format and reserved names, API version,
version string, description, and non-empty valid actions) and rejects
duplicate module IDs. Provider and validation errors are collected by source
label and reported by `modules`, `modules info`, `check`, or the CLI instead of
silently ignoring broken modules. The `ModuleProvider` interface is the
extension point for alternative module sources; the current implementations
are `DirectoryModuleProvider` and its `BuiltinModuleProvider` wrapper.

### 3.4 Invocation modes and orchestration

There are three main modes:

1. **Direct module action** —
   `backup-tools [GLOBAL OPTIONS] MODULE ACTION [ARGS...] [OPTIONS...]`.
   The core resolves the module, parses action options, loads configuration,
   runs preflight where required, prepares lock/staging/sudo according to the
   action flags, constructs `ModuleContext`, and invokes the action in-process.
2. **Orchestrated `create`** — `backup-tools [GLOBAL OPTIONS] create [--full]`.
   The core resolves all IDs in `[general].modules` in order, checks that each
   exists and has a `create` action, acquires the shared lock and staging
   directory once, prepares sudo on demand for privileged `create` actions, and
   invokes each module with `orchestrated=True`. `on_error = "continue"`
   continues after failures; `stop` stops at the first failed module. Any
   non-signal module failure makes the overall command exit `1`.
3. **`check`** — loads configuration, resolves enabled modules or the named
   module, and invokes the `check` action without sudo or lock. Missing
   `check` actions are reported as failures. `doctor` is a hidden deprecated
   alias for `check` that emits a warning to stderr. The module `check` action
   remains part of the plugin API and is invoked only through this core
   command; direct CLI invocation and module CLI help for `check` are
   rejected, and `modules info` omits it from listed direct actions. `modules`
   only reads registry metadata and optional configuration status; it does not
   invoke actions.

### 3.5 Errors and isolation

Expected module errors are represented by API exceptions:

| Exception | Meaning | Direct action exit |
|---|---|---|
| `ModuleUsageError` | invalid action arguments/options | `2` |
| `ModuleConfigError` | invalid `[modules.<id>]` configuration | `2` |
| `ModulePreconditionError` | required precondition not met | `2` |
| `ModuleError` | execution failure | `1` |
| `ModuleInterrupted(signum)` | interrupted by signal | `128 + signum` |

Unexpected exceptions are logged with the exception type/message; a traceback
is printed when `BACKUP_TOOLS_DEBUG` or `BACKUP_DEBUG` is set to a value other
than empty, `0`, or `false`/`False`. In orchestrated `create`, non-signal
module failures are converted to overall exit code `1`; signal exit codes are
preserved. Modules execute in-process with the core. The core handles signal
installation/restoration and cleanup at the invocation boundary.

### 3.6 Interruption contract

#### Simplified model

At the OS level, `Ctrl+C` delivers `SIGINT` to the CLI process. Python's signal
handler turns it into an ordinary exception, so it unwinds normal module code
the same way as any other Python exception. A minimal model of the mechanism
is:

```python
import signal
import time

from backup_tools.api import ModuleInterrupted, ModuleResult

def signal_handler(signum: int, _frame: object) -> None:
    raise ModuleInterrupted(signum)

signal.signal(signal.SIGINT, signal_handler)

def module_action() -> ModuleResult:
    try:
        while True:
            time.sleep(0.5)   # normal work; SIGINT interrupts it
    finally:
        release_resource()    # always runs

def invoke_module() -> ModuleResult:   # simplified core boundary
    try:
        return module_action()
    except ModuleInterrupted as exc:
        return ModuleResult(
            ok=False, summary="interrupted", exit_code=128 + exc.signum
        )
```

The `except` is at the core boundary, not inside the work loop: if a module
catches `ModuleInterrupted` and continues, the CLI never receives the signal
result. The module only cleans up in `finally` and lets the exception
propagate. The real `_SignalGuard` registers the same kind of handler for
`SIGHUP`, `SIGINT`, and `SIGTERM` and restores previous handlers; see the full
implementation below.

The core owns interruption logging. `invoke_module()` wraps every action in
`_SignalGuard`, which installs handlers for `SIGHUP`, `SIGINT`, and `SIGTERM`.
On a signal the handler only raises `ModuleInterrupted(signum)`; the warning
`Interrupted by SIG<NAME>; cleaning up...` is logged once at the invocation
boundary after the module has finished cleanup. Deferring the warning until
after cleanup keeps transient terminal state such as a module progress line
from sharing a line with the warning. When the exception reaches the
invocation boundary, `invoke_module()` logs the warning once and converts it
to `ModuleResult(ok=False, summary="interrupted", exit_code=128 + signum)`.

Modules never emit the interruption warning themselves. They only clean up and
let `ModuleInterrupted` propagate. A returned `ModuleResult` with exit code
`129`, `130`, or `143` is treated as a signal result too; `invoke_module()`
logs the same warning once.

Signal delivery uses normal POSIX semantics: the terminal driver sends `SIGINT`
for `Ctrl+C` (or `SIGTERM`/`SIGHUP` from another source) to processes, not to
Python callbacks. The CLI process is in the terminal's foreground process
group, so Python's runtime receives the signal and invokes the handler
installed by `_SignalGuard`; that handler raises `ModuleInterrupted(signum)`
like an ordinary Python exception. The kernel does not forward signals from a
child Bash process to its parent Python process. For a subprocess module, the
wrapper starts the payload in a separate process group and explicitly forwards
the signal to that group, then waits for payload cleanup before letting
`ModuleInterrupted` propagate. `invoke_module()` logs the warning only after
that cleanup completes.

#### Python modules

A Python action must let `ModuleInterrupted` propagate out of the action and
perform cleanup in `finally` or a context manager:

```python
@action(lock=True)
def create(self, args: Sequence[str]) -> ModuleResult:
    resource = acquire_resource()
    try:
        do_work()
    finally:
        release_resource(resource)
    return ModuleResult(ok=True)
```

Cleanup normally belongs in `finally` or a context manager. If a module needs
to run extra code only when interrupted (for example, to record diagnostics),
it may catch `ModuleInterrupted`, do that work, and re-raise the same exception:

```python
@action(lock=True)
def create(self, args: Sequence[str]) -> ModuleResult:
    try:
        return do_work()
    except ModuleInterrupted as exc:
        record_interrupted(exc.signum)
        raise
    finally:
        release_resource()
```

Always re-raise with a bare `raise` (or re-raise the same `ModuleInterrupted`)
so the core still produces exit code `128 + signum`. Do not log an interruption
warning yourself, and do not swallow the exception or return a normal
`ModuleResult` from the handler: the CLI would lose the signal result. Avoid a
broad `except Exception` around interruptible work because `ModuleInterrupted`
derives from `BackupToolsError`/`Exception`; if general error handling is
needed, put `except ModuleInterrupted: raise` before `except Exception:`.

#### External subprocess / Bash modules

A subprocess payload and its Python wrapper have two simple responsibilities:

1. The payload installs cleanup traps for `INT`, `TERM`, and `HUP` before long
   work begins. The signal handler ignores repeated signals, clears transient
   terminal state, and exits with `128 + signal`; the `EXIT` trap runs cleanup
   and preserves that status. The payload does not log the warning.
2. The Python wrapper starts the payload in its own process group
   (`process_group=0`), forwards the signal to the whole group if the child is
   still running, waits for the child to finish cleanup (ignoring repeated
   `ModuleInterrupted` while waiting), and re-raises the original
   `ModuleInterrupted`. Signalling the group reaches helper processes such as
   `sudo` and `tar`, not just the shell. No exit-code comparison or result
   fabrication is needed: after the wrapper lets the exception propagate, the
   core logs the warning and produces the `128 + signal` result.

The bundled `files` implementation is the reference example (its Bash helpers
come from `common.sh`):

```bash
handle_signal() {
    local rc="$1"
    trap '' INT TERM HUP
    clear_progress_line
    exit "$rc"
}

cleanup_example() {
    local rc=$?
    trap - EXIT INT TERM HUP
    # remove temporary files, close mappers, etc.
    exit "$rc"
}

install_cleanup_traps cleanup_example
```

`install_cleanup_traps` installs the `EXIT` cleanup trap and the `INT`/`TERM`/
`HUP` handlers (`130`/`143`/`129`). The matching side in
`FilesModule._run_bash()` is:

```python
proc = subprocess.Popen(command, env=env, process_group=0)
try:
    returncode = proc.wait()
except ModuleInterrupted as exc:
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, exc.signum)
        except OSError:
            pass
    while True:
        try:
            proc.wait()
            break
        except ModuleInterrupted:
            continue
    raise
```

A signal result preserves exit code `128 + signum` (`129`, `130`, or `143`):
direct actions return that code, orchestrated `create` stops before the next
module and prints the summary, and `check` preserves the signal code. Core
cleanup (`finally` blocks for staging, lock, and sudo state) still runs.

```mermaid
sequenceDiagram
    participant T as Signal
    participant C as Core / _SignalGuard
    participant M as Module
    participant P as Bash payload

    T->>C: SIGINT/SIGTERM/SIGHUP
    C->>M: raise ModuleInterrupted(signum)
    alt Python module
        M->>M: finally / with cleanup
    else Bash subprocess module
        opt child still running
            M->>P: forward same signal
        end
        P->>P: handler clears terminal state, exits 128 + signal
        P->>P: EXIT trap cleanup, keep status
        M->>P: wait for cleanup
    end
    M-->>C: ModuleInterrupted propagates
    C->>C: log WARN once after cleanup
    C-->>C: result exit_code 128 + signum
```

Because the Bash payload runs in its own process group, terminal `Ctrl+C`
reaches the core first; the wrapper then forwards the signal to the payload
group, including its child processes. If the payload is signalled directly
without the core receiving a signal, it still cleans up and exits with
`128 + signal`, and the core logs the warning once when the signal result is
returned.

### 3.7 Official modules

#### `files`

`src/modules/files/module.py` defines `FilesModule`, which
validates its `[modules.files]` section and invokes the Bash entry point
`src/modules/files/bin/files` with a private environment and response-file
protocol. The Bash payload sources helpers from `src/modules/files/lib/`:

- `common.sh` — shared helpers, configuration, logging, formatting,
  GPG/tar/zstd utilities, and the shared manifest parser/writer;
- `check.sh` — dependency, list, GPG, and keyring checks;
- `create.sh` — full/incremental monthly tar/zstd/GPG archives and manifest;
- `repack.sh` — validation and SquashFS/LUKS2 repacking;
- `verify.sh` — read-only verification of existing manifests, archives, and
  images;
- `image.sh` — `mount`, `umount`, `list`, `extract` for repacked images.

`repack` and `verify` use the same manifest parser and validator, including
header/metadata order, row types and order, filenames, timestamps, duplicate
filenames, and mode-specific naming; `repack` writes image manifests through
the shared manifest writer helpers. Dependency checks share the
`require_commands` helper with `cmd:package` specs, recipient normalization
and resolved-fingerprint deduplication are shared by `check` and
`resolve_gpg_keys`, and `repack` evaluates private recipient key availability
once per run. CLI argument parsing, signal/cleanup traps, GPG recipient
arguments, LUKS mapper cleanup, and mapped SquashFS checks are shared helpers
in `common.sh`; repeated tar creation and extraction pipelines are wrapped in
action-local helpers. On interruption, the core logs the signal warning once,
the Bash payload runs its cleanup trap and exits with `128 + signal`, and
`FilesModule` waits for that cleanup before re-raising `ModuleInterrupted`.

Allowed `[modules.files]` keys: `encryption` (`"gpg"` default or `"none"`),
`verify` (`"auto"` default, `"always"`, `"never"`), `include_list`,
`exclude_list`, `check_device` (boolean, default `false`), `zstd_level`,
`threads`, `gpg_recipients`, and `gpg_home`. Unknown keys and invalid types are
rejected by `validate_files_config()`.

`create.sh` passes `--no-check-device` to GNU tar when `check_device = false`
(`--check-device` when `true`), avoiding false full dumps when `st_dev` changes
across reboots (for example Btrfs subvolumes). Incremental runs enable
`--warning=rename-directory` and `--warning=new-directory`; full runs disable
them (`--warning=no-rename-directory`, `--warning=no-new-directory`) so
`--verbose` progress output does not report every directory as new. Directory
warnings remain non-fatal. Include-list literals and glob patterns are checked
and expanded in a privileged `bash -c` helper before tar starts, so matching
uses tar's privileges and entries inside root-only directories are not skipped;
skipped-entry warnings are returned to the module logger. See
[help.md](help.md#files-backup) for the incremental-tar limitations.

Actions:

- `check` (no privileged/lock flags);
- `create` (`privileged=True`, `lock=True`, option `full`);
- `repack` (`privileged=True`, `lock=True`, optional `DIRECTORY`, defaults to
  `BACKUP_DIR/YYYY.MM/files` for the current month);
- `verify` (`privileged=True`, optional `DIRECTORY`, defaults to
  `BACKUP_DIR/YYYY.MM/files` for the current month; no lock or staging);
- `mount` (`privileged=True`, image + mountpoint or named options);
- `umount` (`privileged=True`, mountpoint or `--mountpoint=`);
- `list` (`privileged=True`, image or `--image=`; implemented by
  `list_images` with `@action("list", privileged=True)`);
- `extract` (`privileged=True`, image + destination or named options).

The `files` mutating, verification, and image actions honor `--dry-run`.
`create` validates configuration and include/exclude setup and reports the
planned archive without requiring `sudo` or creating staging, while still
resolving configured public GPG keys. `repack` validates arguments, target
placement, and manifest structure without requiring a private key or checking
archive presence/size/SHA-256, and invokes no `sudo`, `gpg`, `cryptsetup`, `tar`,
`mksquashfs`, or `unsquashfs`. `mount`, `umount`, `list`, and `extract` validate
arguments and image paths (plus destinations for `mount`/`extract`) and report
the plan without a key bundle or private key, with no `sudo`, `mount`, `umount`,
`gpg`, `cryptsetup`, or `unsquashfs` calls and no mount point, destination, or
mapper creation. `verify` reports the planned checks without `sudo`, GPG, or
`cryptsetup`. Dry-runs take no lock, create no staging directory, and change no
files.

The Python wrapper passes context values (backup directory, month, datetime,
dry-run/non-interactive/orchestrated/privileged/lock-held flags, staging
directory) and module configuration to the Bash payload using
`BACKUP_TOOLS_*` environment variables. The Bash payload writes a JSON
response used by the wrapper to construct `ModuleResult`. These environment
variables and the response file are private to the wrapper/payload pair, not
part of the core module API.

#### `incus`

`src/modules/incus/module.py` defines `IncusModule` and the
`IncusBackup` helper. It requires the optional `incus` command plus `tar` and
`zstd`; it does not require `jq`. `[modules.incus]` accepts only `zstd_level`
(default `10`) and `threads` (default `0`, meaning automatic), both non-negative
integers.

Actions:

- `check` — verifies `incus`, `tar`, and `zstd` availability and configuration;
- `create` (`lock=True`, no sudo requirement) — exports:
  - instances via `incus list` and `incus export --instance-only` to
    `containers/<name>_<datetime>.tar.gz`;
  - profiles and networks via the Incus query API/CLI, stored as JSON and
    packed into `profiles_<datetime>.tar.zst` and
    `networks_<datetime>.tar.zst`;
  - global and local databases via `incus admin sql ... .dump`, packed into
    `database_<datetime>.tar.zst`.

If `incus` is not installed, `create` fails in direct invocation; in
orchestrated `backup-tools create` it returns a skipped successful result.
Incus backups are unencrypted in this version.

## 4. Configuration

Configuration is one TOML file. Discovery order:

1. `--config=PATH` (or `--config PATH`) — explicit path;
2. `BACKUP_CONFIG` environment variable — explicit path;
3. `backup.toml` next to the launcher/source tree (`src/backup.toml`);
4. `/etc/backup-tools/backup.toml` — installed package path.

For tests, `BACKUP_SYSTEM_CONFIG` overrides the system configuration path.
Explicit paths must exist; source and system paths are probed in order. Missing
configuration for commands that need it is a configuration error (exit `2`).

Top-level sections are `[general]` and `[modules]`. Unknown top-level keys,
unknown `[general]` keys, unknown module sections for a module, invalid types,
duplicate module IDs, reserved IDs, and invalid `on_error` values are rejected.

`[general]` keys:

- `backup_dir` — required non-empty string; relative paths resolve against the
  directory containing the configuration file;
- `min_free_mb` — minimum free space on the backup filesystem before a backup
  (default `1024`, non-negative integer);
- `modules` — enabled modules in execution order (default `["files"]`, list of
  valid non-reserved module IDs);
- `on_error` — `"continue"` (default) or `"stop"`.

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
encryption = "gpg"
verify = "auto"
gpg_recipients = ["Backup Key <backup@example.org>"]
zstd_level = 19
threads = 0

[modules.incus]
zstd_level = 10
threads = 0
```

Each module receives only its own `[modules.<id>]` mapping and validates its
keys/types in its constructor. Relative paths inside a module section resolve
against the configuration directory. The package ships a generic
`src/backup.toml` without personal paths or lists.

## 5. Privileges, lock, staging, and service mode

### Privileges

- In manual mode, the core prepares sudo once per invocation that has a
  privileged action:
  - as root, sudo is not prepared;
  - if passwordless sudo already validates, it is used;
  - with `--non-interactive`, a password prompt is an error;
  - otherwise the core reads the sudo password from the terminal with echo
    disabled (30-second input timeout), validates it via
    `sudo --stdin --validate`, and starts a background refresher thread that
    runs `sudo --non-interactive --validate` every 60 seconds while the module
    runs.
- Modules never prompt for a password and use non-interactive sudo (or direct
  execution when already root).
- `--dry-run` bypasses sudo preparation entirely; the `files` payload also skips
  its `sudo` dependency check in dry-run mode.
- `ModuleContext.privileged` and `lock_held` tell modules which resources the
  core prepared.
- Automatic `NOPASSWD` sudoers configuration is never performed.

### Shared lock and staging

- `BACKUP_DIR/.backup.lock` is acquired with a non-blocking exclusive `flock`.
  A second backup or locked action fails before module work. The lock file is
  unlinked on release.
- Staging directories are created under `BACKUP_DIR` as `.tmp-backup-tools-*`
  with mode `0700`. They are used for monthly staging and cleaned up in
  `finally`; cleanup may fall back to sudo after privileged work.
- Mutating actions declare `lock=True`; verification and image operations
  (`files verify`, `files mount/umount/list/extract`) do not take the lock.
  Direct module actions create staging for `create`/`repack` only; `verify`
  creates no staging and does not write to backup directories. Orchestrated
  `create` creates lock and staging once for the whole run.
- `repack` and `create` use staging and atomic publication patterns in the
  Bash payload to avoid leaving partial final artifacts.

### Logs and progress

- INFO logs go to stdout; WARN/ERROR logs go to stderr.
- Log colors are used only on a TTY and are disabled by `NO_COLOR=1`.
- Progress lines are shown only when stdout/stderr are terminals and
  `--non-interactive` is not active.
- `files repack` renders percentage bars for archive extraction (`dd
  status=progress` before `gpg`/`zstd`), for `mksquashfs` (`-quiet
  -percentage`), and for `dd` into LUKS2 (`status=progress`); non-interactive
  runs use `dd status=none`, `-no-progress`, and `status=none`, with no
  carriage returns in logs. Bars stretch to the current terminal width with a
  3-column right margin after the percentage, use non-ligature square glyphs
  (`■` filled, `·` empty) that fit inside the brackets to stay aligned in
  terminals with programming ligatures, and re-read the size for every update;
  repack extraction does not use per-file `tar --verbose`/`--index-file`
  progress.
- `--non-interactive` (and `BACKUP_PROGRESS=0`) disables password prompts and
  progress output.
- `files` module dry-run reports planned work and changes nothing.

### Systemd units

`packaging/systemd/backup-tools.service` and `backup-tools.timer` are installed
by the package but not enabled by default:

- service: `Type=oneshot`,
  `ExecStart=/usr/bin/backup-tools --non-interactive create`,
  `Environment=NO_COLOR=1`, `Nice=10`, best-effort I/O scheduling, no timeout;
- timer: daily (`OnCalendar=daily`), `RandomizedDelaySec=1h`,
  `Persistent=true`.

In service mode root runs the service, so no sudo password is needed. If
private GPG keys are not in root's default keyring, configure
`[modules.files].gpg_home`.

## 6. Backup data, encryption, and verification

### Directory layout

```text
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

`files` chains are monthly: `.snar` tracks incremental state, `manifest.txt`
starts with `# encryption` and `# verified` metadata rows, and lists archive
or image rows with filename, creation time, size, and SHA-256. After successful
repacking, source tar archives and `.snar` are deleted; on failure the existing
chain and manifest remain intact. If a `files create` manifest update or
snapshot publication fails after the archive or snapshot was published, the
new archive is removed and the previous `.snar` and `manifest.txt` are restored
(or removed for a new chain). Incus backups are stored separately under
`YYYY.MM/incus/`.

### `files` encryption modes

Settings live in `[modules.files]`:

| Mode | Tar archives | Repacked image | Repack/verify/mount/list/extract |
|---|---|---|---|
| `encryption = "gpg"` | `.tar.zst.gpg`, encrypted for all `gpg_recipients` | `*_full.squashfs.luks.img` + `*.luks-key.gpg` + `*.luks-header` | Require private key of at least one recipient; archives can be created with public keys only if verification is skipped |
| `encryption = "none"` | plain `.tar.zst` | plain `*_full.squashfs.img` | No GPG, LUKS2, or key bundle |

The encryption mode is fixed for a monthly chain/image; switching requires a
new chain (`--full`) or a new month. Plain mode provides no encryption or
integrity protection beyond the filesystem/disk holding `BACKUP_DIR`.

### `verify` policies

- `auto` (default): in `gpg` mode, verify when a private recipient key is
  available; otherwise skip verification with a warning and record
  `# verified false` in the manifest. In `none` mode, always verify.
- `always`: require a private recipient key in `gpg` mode and perform full
  verification; fail preflight if no private key is available.
- `never`: skip post-creation verification and record `# verified false`. In
  `gpg` mode, `repack` still requires a private recipient key because it must
  decrypt the source tar archives.

The explicit `backup-tools files verify [DIRECTORY]` action is independent of
these policies. It is read-only, takes no lock or staging, ignores
`verify = "never"`, and derives plain/encrypted mode and expected artifacts
from `manifest.txt` rather than the configured `encryption`. It validates
manifest structure (missing manifests and structural errors exit `2`) and each
listed file's presence, size, and SHA-256; tar streams are checked with
`zstd --test` and, in `gpg` mode, GPG decryption. Plain images use
`unsquashfs -s`/`-ll`; `gpg` images validate the key bundle, reuse the image
size/SHA-256 computed for the manifest check, report manifest and bundle
mismatch diagnostics without double-counting a field mismatch, validate the
LUKS2 UUID and header backup, open read-only, and verify SquashFS. Plain
mode never invokes `gpg` or `cryptsetup`. Overly open permissions and
temporary leftovers are
warnings. In `gpg` mode a usable private key is a preflight requirement;
integrity/decryption failures exit `1`, while `--dry-run` reports the plan
without sudo, GPG, or `cryptsetup` calls.

`gpg_home` selects an optional `GNUPGHOME` directory for verification,
decryption, repacking, and image access. Public keys are sufficient to create
archives; a private key of at least one recipient is needed for verification
by decryption, repacking, and encrypted image operations. `mount`, `list`, and
`extract` of an encrypted LUKS image require the matching private key and
`cryptsetup`; plain images require neither GPG keys nor LUKS2 tools. `mount`
and `list` skip the full-image size/SHA-256 check so they open without hashing
the whole image; they rely on LUKS2 open and SquashFS mount/list errors, and
`files verify` remains the full integrity check. `extract` keeps the pre-open
image check and read-only salvage warnings.

## 7. Packaging and source layout

### Source layout

```text
src/backup-tools             executable Python launcher
src/backup.toml              generic source-tree configuration
src/backup_tools/            Python core package (backup_tools)
src/modules/files/           module.py (FilesModule) + Bash payload
                             (bin/files, lib/*.sh)
src/modules/incus/           module.py (IncusModule, Python)
docs/                        help, architecture, coding style
tests/run_tests.sh           integration and Python API test suite
packaging/arch/PKGBUILD      Arch package recipe
packaging/systemd/           backup-tools.service, backup-tools.timer
```

The source-tree launcher adds its own directory to `sys.path`, so
`src/backup-tools` and the installed `/usr/lib/backup-tools/backup-tools` use
the same core package layout (`backup_tools` next to the launcher, modules under
`modules/`).

### Installed package layout

| Purpose | Path |
|---|---|
| Public command | `/usr/bin/backup-tools` (symlink to the launcher) |
| Launcher and core | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Modules | `/usr/lib/backup-tools/modules/files/module.py`, `/usr/lib/backup-tools/modules/incus/module.py` (plus `files` payload) |
| Configuration | `/etc/backup-tools/backup.toml` |
| Systemd units (not enabled) | `/usr/lib/systemd/system/backup-tools.service`, `backup-tools.timer` |
| Help documentation | `/usr/share/doc/backup-tools/help.md`, `help.ru.md` |
| License | `/usr/share/licenses/backup-tools/LICENSE` |

`packaging/arch/PKGBUILD` declares the public GitHub repository with `url=` and
downloads the source archive for tag `v$pkgver` with a pinned SHA-256 checksum.
It extracts the archive to `${srcdir}/${pkgname}-${pkgver}` and installs the
launcher, all core Python files, module directories and their `module.py`
entries and payloads, generic configuration, systemd units, help files, and
license. Python is a runtime dependency; `incus` is an optional dependency.
Core and module code use only the Python standard library.

Runtime external tools depend on the module:

- `files` (`gpg` mode): `bash`, `coreutils`, `util-linux`, `tar`, `zstd`,
  `gnupg`, `sudo`, `gawk`, `findutils`, `squashfs-tools`, `cryptsetup`;
- `files` (`none` mode): same without GPG/cryptsetup for plain workflows, as
  reported by `backup-tools check files`;
- `incus`: `incus`, `tar`, `zstd`.

### CI

`.github/workflows/ci.yml` runs on pushes, pull requests, and published
GitHub Releases:

- Bash syntax checks (`bash -n`) for launcher payload scripts and test suite;
- Python syntax checks (`compileall` for core/modules, `py_compile` for the
  launcher);
- ShellCheck (`--severity=error`, advisory with `continue-on-error: true`);
- full integration test suite (`bash tests/run_tests.sh`);
- Arch package build in `archlinux:latest` from the tag archive and verification
  of required package paths and forbidden legacy/personal files;
- on a published release, verification that the release tag matches `pkgver`,
  creation of a `.sha256` checksum, and upload of the `.pkg.tar.zst` and
  `.sha256` as GitHub Release assets from a job with `contents: write`.

## 8. Testing

`tests/run_tests.sh` is a self-contained Bash integration/API suite. It uses
temporary directories for backup data and configuration, real `tar`, `zstd`,
GnuPG, `cryptsetup`, and `squashfs-tools`, and local stubs for privileged
commands (`sudo`, `mount`, `umount`) and `incus`; the root-only include-glob
regression uses real passwordless `sudo` when available (or root) and skips
otherwise. It exercises CLI parsing,
module API validation, plugin loading, config validation, lock/staging
behavior, `files` encryption/verification (including explicit `files verify`),
repacking/image operations, `incus` export behavior, packaging expectations,
and documentation/help regressions.
