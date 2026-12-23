"""Command-line interface for the backup-tools core."""

from __future__ import annotations

import copy
import os
import signal
import sys
import time
import traceback
from pathlib import Path
from typing import Any

from . import __version__
from .api import BackupModule, ModuleContext, ModuleResult, action_options
from .config import Config, discover_config, load_config
from .errors import (
    BackupToolsError,
    ConfigError,
    ModuleConfigError,
    ModuleError,
    ModuleInterrupted,
    ModuleLoadError,
    ModulePreconditionError,
    ModuleUsageError,
    PreflightError,
    UsageError,
)
from .log import log_error, log_info, log_warn
from .modules import ModuleRegistry
from .preflight import (
    BackupLock,
    check_mount_and_space,
    cleanup_path,
    make_staging_dir,
)
from .privileges import Privileges
from .runner import invoke_module, now_context, print_create_summary

ROOT = Path(__file__).resolve().parents[1]


def load_registry() -> ModuleRegistry:

    return ModuleRegistry.load()


def _debug_enabled() -> bool:

    value = os.environ.get("BACKUP_TOOLS_DEBUG", os.environ.get("BACKUP_DEBUG", ""))
    return value not in ("", "0", "false", "False")


def _signal_label(signum: int) -> str:

    try:
        return signal.Signals(signum).name
    except ValueError:
        return str(signum)


def _supports_full(module_cls: type[BackupModule]) -> bool:

    return any(opt.name == "full" and opt.flag for opt in action_options(module_cls, "create"))


def core_usage(registry: ModuleRegistry | None = None) -> str:

    lines = [
        "Usage: backup-tools [GLOBAL OPTIONS] COMMAND [ARGS...]",
        "",
        "Modular backup tool with a Python core and Python plugin modules.",
        "",
        "Core commands:",
        "  create [--full]",
        "      Run all modules enabled in [general].modules in configured order.",
        "  modules [info MODULE]",
        "      List installed modules or show details for one module.",
        "  check [MODULE]",
        "      Run the check action for enabled modules or for MODULE.",
        "  help [MODULE [ACTION]]",
        "      Show core help or help for a module/action.",
        "  version",
        "      Show the core version.",
        "",
        "Global options (before the command):",
        "  --config=PATH         Use PATH instead of the default configuration",
        "  --dry-run             Show planned actions without changing files",
        "  --non-interactive     Never prompt for a password; disable progress output",
        "  -h, --help            Show this help and exit",
        "  -v, --version         Show version and exit",
        "  Value options accept --key=value (preferred) or --key value.",
    ]
    if registry is not None and (registry.modules or registry.errors):
        lines.append("")
        lines.append("Installed modules:")
        for module_id in sorted(registry.modules):
            module = registry.modules[module_id]
            lines.append(
                f"  {module.id:<10} {module.version:<8} {module.description}"
            )
        lines.append('  Use "backup-tools <module> --help" for module commands.')
    lines.extend(
        [
            "",
            "Configuration search order:",
            "  1. --config=PATH",
            "  2. BACKUP_CONFIG environment variable",
            "  3. backup.toml next to the scripts (source tree)",
            "  4. /etc/backup-tools/backup.toml (installed package)",
            "",
            "Documentation:",
            "  /usr/share/doc/backup-tools/help.md (installed package, English)",
            "  /usr/share/doc/backup-tools/help.ru.md (installed package, Russian)",
            "  docs/help.md, docs/help.ru.md (source tree)",
        ]
    )
    return "\n".join(lines) + "\n"


def create_help() -> str:

    return """Usage: backup-tools [GLOBAL OPTIONS] create [--full]

Run all modules enabled in [general].modules in the configured order.

Action options:
  --full               Request a full backup from modules whose create
                       action declares a --full option

Global options (before create):
  --config=PATH         Use PATH instead of the default configuration
  --dry-run             Show planned actions without changing files
  --non-interactive     Never prompt for a password; disable progress output
  -h, --help            Show this help and exit

Configuration:
  Settings are read from --config=PATH, BACKUP_CONFIG, backup.toml next to the
  scripts, or /etc/backup-tools/backup.toml. [general].modules selects enabled
  modules and their order; [general].on_error is "continue" or "stop".
"""


def modules_help() -> str:

    return """Usage: backup-tools modules [info MODULE]

List installed modules and their status, or show details for one module.

Commands:
  modules              List installed modules
  modules info MODULE  Show metadata and enabled state for MODULE

Options:
  -h, --help           Show this help and exit
"""


def check_help() -> str:

    return """Usage: backup-tools check [MODULE]

Run the "check" action for enabled modules (or for MODULE) and report failures.

Options:
  -h, --help           Show this help and exit
"""


def _print_usage(text: str) -> int:

    sys.stdout.write(text)
    sys.stdout.flush()
    return 0


def _warn_doctor_deprecated() -> None:

    log_warn("Command 'doctor' is deprecated; use 'check' instead")


def _direct_actions(module_cls: type[BackupModule]) -> tuple[str, ...]:

    return tuple(name for name in module_cls.actions if name != "check")


def _reject_direct_check(module_cls: type[BackupModule]) -> None:

    raise UsageError(
        f"Action 'check' for module '{module_cls.id}' is not available as a "
        f"direct CLI action; use 'backup-tools check {module_cls.id}'"
    )


def _require_config(explicit_config: str | None) -> Config:

    path = discover_config(ROOT, explicit_config)
    if path is None:
        raise ConfigError(
            "Config file not found (use --config=PATH, BACKUP_CONFIG, "
            "backup.toml next to the scripts, or install /etc/backup-tools/backup.toml)"
        )
    return load_config(path)


def _optional_config(explicit_config: str | None) -> Config | None:

    path = discover_config(ROOT, explicit_config)
    if path is None:
        return None
    return load_config(path)


def _help_context() -> ModuleContext:

    return ModuleContext(
        config_path=Path("-"),
        config_dir=Path.cwd(),
        backup_dir="",
        month="",
        datetime="",
    )


def _module_help(module_cls: type[BackupModule], action: str | None = None) -> str:
    # Help must work without a configuration file and without running a module
    # constructor (which may validate module_config).

    instance = object.__new__(module_cls)
    instance.context = _help_context()
    return instance.help(action)


def _has_help_flag(args: list[str]) -> bool:

    for arg in args:
        if arg == "--":
            return False
        if arg in ("-h", "--help"):
            return True
    return False


def _parse_action_options(
    module_cls: type[BackupModule], module_id: str, action: str,
    tokens: list[str]) -> tuple[list[str], dict[str, object]]:

    options = action_options(module_cls, action)
    by_name = {opt.name: opt for opt in options}
    values: dict[str, object] = {}
    args: list[str] = []
    end_options = False
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if not end_options and token == "--":
            end_options = True
            index += 1
            continue
        if not end_options and token.startswith("-") and token != "-":
            if not token.startswith("--"):
                raise ModuleUsageError(
                    f"Unknown option for {module_id} {action}: {token} "
                    f"(use 'backup-tools {module_id} {action} --help')"
                )
            raw = token[2:]
            if "=" in raw:
                name, value = raw.split("=", 1)
                has_value = True
            else:
                name, value, has_value = raw, "", False
            opt = by_name.get(name)
            if opt is None:
                if name == "full" and action == "create":
                    raise ModuleUsageError(
                        f"Option --full is not supported by module '{module_id}' "
                        f"(use 'backup-tools {module_id} create --help')"
                    )
                raise ModuleUsageError(
                    f"Unknown option for {module_id} {action}: --{name} "
                    f"(use 'backup-tools {module_id} {action} --help')"
                )
            if opt.flag:
                if has_value:
                    raise ModuleUsageError(
                        f"Option --{name} does not take a value"
                    )
                values[opt.param] = True
            else:
                if not has_value:
                    if index + 1 >= len(tokens):
                        raise ModuleUsageError(
                            f"Option --{name} requires a value"
                        )
                    index += 1
                    value = tokens[index]
                if opt.value_type is int:
                    try:
                        converted: object = int(value, 10)
                    except ValueError as exc:
                        raise ModuleUsageError(
                            f"Invalid integer value for --{name}: {value!r}"
                        ) from exc
                elif opt.value_type is Path:
                    converted = Path(value)
                else:
                    converted = value
                values[opt.param] = converted
            index += 1
            continue
        args.append(token)
        index += 1

    for opt in options:
        if opt.required and opt.param not in values:
            raise ModuleUsageError(
                f"Missing required option for {module_id} {action}: --{opt.name}"
            )
    return args, values


def _parse_create_args(args: list[str]) -> bool:

    full = False
    for arg in args:
        if arg == "--full":
            full = True
            continue
        raise UsageError(
            f"Unknown argument for create: {arg} "
            "(use 'backup-tools create --help')"
        )
    return full


def _run_single_module_action(
    module_cls: type[BackupModule], action: str, args: list[str],
    options: dict[str, object], config: Config, *, dry_run: bool, non_interactive: bool) -> int:

    started = time.monotonic()
    datetime_str, month = now_context()
    if action == "create":
        check_mount_and_space(config.general.backup_dir, config.general.min_free_mb)

    lock: BackupLock | None = None
    staging_dir: Path | None = None
    privileges: Privileges | None = None
    cleanup_sudo = False
    try:
        if not dry_run and action in module_cls.lock_actions:
            lock = BackupLock(config.general.backup_dir)
            lock.acquire()
        if not dry_run and action in ("create", "repack"):
            try:
                os.makedirs(config.general.backup_dir, exist_ok=True)
            except OSError as exc:
                raise PreflightError(
                    f"Cannot create BACKUP_DIR: {config.general.backup_dir}"
                ) from exc
            staging_dir = make_staging_dir(config.general.backup_dir)

        if not dry_run and action in module_cls.privileged_actions:
            privileges = Privileges(non_interactive=non_interactive)
            privileges.prepare()
            cleanup_sudo = privileges.ready

        context = ModuleContext(
            config_path=config.path,
            config_dir=config.directory,
            backup_dir=config.general.backup_dir,
            month=month,
            datetime=datetime_str,
            dry_run=dry_run,
            non_interactive=non_interactive,
            orchestrated=False,
            privileged=bool(privileges and privileges.ready),
            lock_held=lock is not None and lock.held,
            staging_dir=staging_dir,
            module_config=copy.deepcopy(config.module_section(module_cls.id)),
        )
        outcome = invoke_module(module_cls, action, args, options, context)
        if action == "create":
            print_create_summary(
                [(module_cls.id, outcome.result)], time.monotonic() - started
            )
        return outcome.exit_code
    finally:
        if staging_dir is not None:
            cleanup_path(staging_dir, allow_sudo=cleanup_sudo)
        if privileges is not None:
            privileges.stop()
        if lock is not None:
            lock.release()


def _resolve_enabled_modules(config: Config, registry: ModuleRegistry) -> list[type[BackupModule]]:

    result: list[type] = []
    for module_id in config.general.modules:
        try:
            module_cls = registry.get(module_id)
        except BackupToolsError as exc:
            raise ConfigError(
                f"Module '{module_id}' from [general].modules is unavailable: {exc}"
            ) from exc
        if "create" not in module_cls.actions:
            raise ConfigError(
                f"Module '{module_id}' from [general].modules has no 'create' action"
            )
        result.append(module_cls)
    return result


def _cmd_create(
    config: Config, *, full_requested: bool, dry_run: bool, non_interactive: bool) -> int:

    registry = load_registry()
    modules = _resolve_enabled_modules(config, registry)
    if full_requested and not any(_supports_full(m) for m in modules):
        raise UsageError("Option --full is not supported by any enabled module")

    started = time.monotonic()
    datetime_str, month = now_context()
    check_mount_and_space(config.general.backup_dir, config.general.min_free_mb)

    lock: BackupLock | None = None
    staging_dir: Path | None = None
    privileges: Privileges | None = None
    cleanup_sudo = False
    results: list[tuple[str, ModuleResult]] = []
    signal_code: int | None = None
    try:
        if not dry_run:
            lock = BackupLock(config.general.backup_dir)
            lock.acquire()
            staging_dir = make_staging_dir(config.general.backup_dir)

        for module_cls in modules:
            if not dry_run and "create" in module_cls.privileged_actions:
                if privileges is None:
                    privileges = Privileges(non_interactive=non_interactive)
                    privileges.prepare()
                    cleanup_sudo = privileges.ready
            context = ModuleContext(
                config_path=config.path,
                config_dir=config.directory,
                backup_dir=config.general.backup_dir,
                month=month,
                datetime=datetime_str,
                dry_run=dry_run,
                non_interactive=non_interactive,
                orchestrated=True,
                privileged=bool(privileges and privileges.ready),
                lock_held=lock is not None and lock.held,
                staging_dir=staging_dir,
                module_config=copy.deepcopy(config.module_section(module_cls.id)),
            )
            options: dict[str, object] = {}
            if _supports_full(module_cls):
                options["full"] = full_requested
            outcome = invoke_module(module_cls, "create", [], options, context)
            result = outcome.result
            results.append((module_cls.id, result))
            if isinstance(outcome.exception, ModuleInterrupted) or (
                not result.ok and result.exit_code in (129, 130, 143)
            ):
                signal_code = outcome.exit_code
                break
            if not result.ok and config.general.on_error == "stop":
                break

        print_create_summary(results, time.monotonic() - started)
        if signal_code is not None:
            return signal_code
        if any(not result.ok or result.exit_code != 0 for _, result in results):
            return 1
        return 0
    finally:
        if staging_dir is not None:
            cleanup_path(staging_dir, allow_sudo=cleanup_sudo)
        if privileges is not None:
            privileges.stop()
        if lock is not None:
            lock.release()


def _cmd_modules(args: list[str], explicit_config: str | None) -> int:

    registry = load_registry()
    errors = registry.errors_by_name()
    if "modules_dir" in errors:
        raise ModuleLoadError(errors["modules_dir"])
    if args and args[0] in ("-h", "--help"):
        return _print_usage(modules_help())
    if args and args[0] == "info":
        if len(args) != 2:
            raise UsageError("backup-tools modules info requires MODULE")
        module_id = args[1]
        if module_id in errors:
            raise ModuleLoadError(
                f"Module '{module_id}' is invalid: {errors[module_id]}"
            )
        module_cls = registry.get(module_id)
        config: Config | None = None
        try:
            config = _optional_config(explicit_config)
        except ConfigError as exc:
            log_warn(f"Cannot read configuration: {exc}")
        actions = _direct_actions(module_cls)
        privileged = [a for a in actions if a in module_cls.privileged_actions]
        locked = [a for a in actions if a in module_cls.lock_actions]
        print(f"Module: {module_cls.id}")
        print(f"Version: {module_cls.version}")
        print(f"API version: {module_cls.api_version}")
        print(f"Description: {module_cls.description}")
        print(f"Actions: {', '.join(actions)}")
        print("Privileged actions: " + (", ".join(privileged) if privileged else "-"))
        print("Lock actions: " + (", ".join(locked) if locked else "-"))
        print(f"Supports --full: {'yes' if _supports_full(module_cls) else 'no'}")
        if config is not None:
            enabled = module_cls.id in config.general.modules
            print(f"Enabled: {'yes' if enabled else 'no'}")
        return 0
    if args:
        raise UsageError(
            f"Unknown argument for modules: {args[0]} "
            "(use 'backup-tools modules --help')"
        )

    config: Config | None = None
    try:
        config = _optional_config(explicit_config)
    except ConfigError as exc:
        log_warn(f"Cannot read configuration: {exc}")
    enabled = set(config.general.modules) if config is not None else None
    print("Installed modules:")
    for module_id in sorted(registry.modules):
        module_cls = registry.modules[module_id]
        if enabled is None:
            status = "[installed]"
        else:
            status = "[enabled]" if module_id in enabled else "[disabled]"
        print(
            f"  {module_cls.id:<10} {module_cls.version:<8} "
            f"{module_cls.description}  {status}"
        )
    if registry.errors:
        print("Invalid modules:")
        for source, message in registry.errors:
            print(f"  {source}: {message}")
    return 0


def _cmd_check(
    args: list[str], config: Config, *, dry_run: bool, non_interactive: bool) -> int:

    if len(args) > 1:
        raise UsageError("backup-tools check accepts at most one MODULE")
    registry = load_registry()
    if args:
        module_ids = [args[0]]
    else:
        module_ids = list(config.general.modules)

    modules: list[type[BackupModule]] = []
    errors = registry.errors_by_name()
    for module_id in module_ids:
        if module_id in errors:
            raise ModuleLoadError(
                f"Module '{module_id}' is invalid: {errors[module_id]}"
            )
        try:
            modules.append(registry.get(module_id))
        except BackupToolsError as exc:
            raise ConfigError(f"Module '{module_id}' is unavailable: {exc}") from exc

    datetime_str, month = now_context()
    results: list[tuple[str, ModuleResult]] = []
    signal_code: int | None = None
    for module_cls in modules:
        log_info(f"Checking module: {module_cls.id}")
        if "check" not in module_cls.actions:
            log_error(
                f"Module '{module_cls.id}' does not provide a 'check' action"
            )
            results.append(
                (
                    module_cls.id,
                    ModuleResult(
                        ok=False,
                        summary="check action is not implemented",
                        exit_code=1,
                    ),
                )
            )
            continue
        context = ModuleContext(
            config_path=config.path,
            config_dir=config.directory,
            backup_dir=config.general.backup_dir,
            month=month,
            datetime=datetime_str,
            dry_run=dry_run,
            non_interactive=non_interactive,
            orchestrated=False,
            privileged=False,
            lock_held=False,
            staging_dir=None,
            module_config=copy.deepcopy(config.module_section(module_cls.id)),
        )
        outcome = invoke_module(module_cls, "check", [], {}, context)
        results.append((module_cls.id, outcome.result))
        if isinstance(outcome.exception, ModuleInterrupted) or (
            not outcome.result.ok and outcome.result.exit_code in (129, 130, 143)
        ):
            signal_code = outcome.exit_code
            break

    log_info("Check summary:")
    failure_codes: list[int] = []
    for module_id, result in results:
        if result.ok:
            detail = f" - {result.summary}" if result.summary else ""
            log_info(f"  {module_id}: OK{detail}")
        else:
            detail = f" - {result.summary}" if result.summary else ""
            code = result.exit_code or 1
            failure_codes.append(code)
            log_error(f"  {module_id}: FAILED (exit {code}){detail}")
    if signal_code is not None:
        return signal_code
    if not failure_codes:
        return 0
    if 2 in failure_codes:
        return 2
    return failure_codes[0]


def _cmd_help(args: list[str], registry: ModuleRegistry) -> int:

    if not args:
        return _print_usage(core_usage(registry))
    if len(args) > 2:
        raise UsageError("backup-tools help accepts at most MODULE [ACTION]")
    target = args[0]
    if target in ("-h", "--help", "help"):
        return _print_usage(core_usage(registry))
    if target == "create":
        return _print_usage(create_help())
    if target == "modules":
        return _print_usage(modules_help())
    if target in ("check", "doctor"):
        if target == "doctor":
            _warn_doctor_deprecated()
        return _print_usage(check_help())
    if target == "version":
        print(f"backup-tools {__version__}")
        return 0
    errors = registry.errors_by_name()
    if target in errors:
        raise ModuleLoadError(f"Module '{target}' is invalid: {errors[target]}")
    module_cls = registry.modules.get(target)
    if module_cls is None:
        raise UsageError(f"Unknown command: {target} (use --help)")
    action = args[1] if len(args) == 2 else None
    if action == "check" and action in module_cls.actions:
        _reject_direct_check(module_cls)
    if action is not None and action not in module_cls.actions:
        raise UsageError(
            f"Unknown action for module '{module_cls.id}': {action} "
            f"(use 'backup-tools {module_cls.id} --help')"
        )
    return _print_usage(_module_help(module_cls, action))


def _parse_leading(argv: list[str]) -> tuple[str | None, bool, bool, str, list[str]]:

    explicit_config: str | None = None
    dry_run = False
    non_interactive = False
    index = 0
    while index < len(argv):
        arg = argv[index]
        if not arg.startswith("-") or arg == "-":
            break
        if arg in ("-h", "--help"):
            return explicit_config, dry_run, non_interactive, "__help__", []
        if arg in ("-v", "--version"):
            return explicit_config, dry_run, non_interactive, "__version__", []
        if arg == "--config":
            if index + 1 >= len(argv):
                raise UsageError("Option --config requires PATH")
            explicit_config = argv[index + 1]
            index += 2
            continue
        if arg.startswith("--config="):
            explicit_config = arg.split("=", 1)[1]
            if not explicit_config:
                raise UsageError("Option --config requires PATH")
            index += 1
            continue
        if arg == "--dry-run":
            dry_run = True
            index += 1
            continue
        if arg == "--non-interactive":
            non_interactive = True
            index += 1
            continue
        raise UsageError(f"Unknown option: {arg}")
    if index >= len(argv):
        raise UsageError("No command specified (use --help)")
    return (
        explicit_config,
        dry_run,
        non_interactive,
        argv[index],
        argv[index + 1 :],
    )


def _main(argv: list[str]) -> int:

    explicit_config, dry_run, non_interactive, command, rest = _parse_leading(argv)
    registry = load_registry()

    if command == "__help__":
        return _print_usage(core_usage(registry))
    if command in ("__version__", "version"):
        if rest and command == "version":
            raise UsageError("backup-tools version accepts no arguments")
        print(f"backup-tools {__version__}")
        return 0
    if command == "help":
        return _cmd_help(rest, registry)
    if command == "modules":
        return _cmd_modules(rest, explicit_config)
    if command in ("check", "doctor"):
        if command == "doctor":
            _warn_doctor_deprecated()
        if _has_help_flag(rest):
            return _print_usage(check_help())
        config = _require_config(explicit_config)
        return _cmd_check(
            rest,
            config,
            dry_run=dry_run,
            non_interactive=non_interactive,
        )
    if command == "create":
        if _has_help_flag(rest):
            return _print_usage(create_help())
        full = _parse_create_args(rest)
        config = _require_config(explicit_config)
        return _cmd_create(
            config,
            full_requested=full,
            dry_run=dry_run,
            non_interactive=non_interactive,
        )

    errors = registry.errors_by_name()
    if command in errors:
        raise ModuleLoadError(f"Module '{command}' is invalid: {errors[command]}")
    module_cls = registry.modules.get(command)
    if module_cls is None:
        raise UsageError(f"Unknown command: {command} (use --help)")
    if not rest or rest[0] in ("-h", "--help"):
        return _print_usage(_module_help(module_cls))
    if rest[0] == "help":
        if len(rest) > 2:
            raise UsageError(
                f"backup-tools help {module_cls.id} accepts at most one ACTION"
            )
        action = rest[1] if len(rest) == 2 else None
        if action == "check" and action in module_cls.actions:
            _reject_direct_check(module_cls)
        if action is not None and action not in module_cls.actions:
            raise UsageError(
                f"Unknown action for module '{module_cls.id}': {action} "
                f"(use 'backup-tools {module_cls.id} --help')"
            )
        return _print_usage(_module_help(module_cls, action))
    action = rest[0]
    action_args = rest[1:]
    if action not in module_cls.actions:
        raise UsageError(
            f"Unknown action for module '{module_cls.id}': {action} "
            f"(use 'backup-tools {module_cls.id} --help')"
        )
    if action == "check":
        _reject_direct_check(module_cls)
    if _has_help_flag(action_args):
        return _print_usage(_module_help(module_cls, action))
    args, options = _parse_action_options(
        module_cls, module_cls.id, action, action_args
    )
    config = _require_config(explicit_config)
    return _run_single_module_action(
        module_cls,
        action,
        args,
        options,
        config,
        dry_run=dry_run,
        non_interactive=non_interactive,
    )


def main(argv: list[str] | None = None) -> int:

    args = list(sys.argv[1:] if argv is None else argv)
    try:
        return _main(args)
    except ModuleInterrupted as exc:
        log_warn(f"Interrupted by {_signal_label(exc.signum)}; cleaning up...")
        return exc.exit_code
    except (
        ConfigError,
        PreflightError,
        ModuleLoadError,
        ModuleUsageError,
        ModuleConfigError,
        ModulePreconditionError,
        UsageError,
    ) as exc:
        log_error(str(exc))
        return 2
    except ModuleError as exc:
        log_error(str(exc))
        return 1
    except BackupToolsError as exc:
        log_error(str(exc))
        return 2
    except KeyboardInterrupt:
        log_warn("Interrupted by SIGINT; cleaning up...")
        return 130
    except BrokenPipeError:
        return 0
    except Exception as exc:
        log_error(f"Unexpected core error: {type(exc).__name__}: {exc}")
        if _debug_enabled():
            traceback.print_exc()
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
