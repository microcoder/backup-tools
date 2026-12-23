"""Public Python plugin API for backup-tools modules.

Modules subclass :class:`BackupModule`, declare class metadata, and mark
methods that should be callable from the CLI with the :func:`action`
decorator.  The core creates a fresh module instance for every action
invocation and injects an immutable :class:`ModuleContext`.
"""

from __future__ import annotations

import inspect
import re
import types
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from types import MappingProxyType
from typing import Any, ClassVar, TypeVar, Union, get_args, get_origin, get_type_hints, overload

from . import API_VERSION
from .errors import (
    ModuleConfigError,
    ModuleError,
    ModuleInterrupted,
    ModulePreconditionError,
    ModuleUsageError,
)

__all__ = [
    "API_VERSION",
    "ActionOption",
    "ActionSpec",
    "BackupModule",
    "ModuleConfigError",
    "ModuleContext",
    "ModuleError",
    "ModuleInterrupted",
    "ModulePreconditionError",
    "ModuleResult",
    "ModuleUsageError",
    "action",
    "action_options",
]

ACTION_NAME_RE = re.compile(r"^[a-z][a-z0-9-]*$")
_ACTION_ATTR = "__backup_tools_action_spec__"
_SUPPORTED_OPTION_TYPES: tuple[type[Any], ...] = (bool, str, int, Path)
_F = TypeVar("_F", bound=Callable[..., Any])


@dataclass(frozen=True)
class ActionSpec:
    """Policy metadata attached to an action method by :func:`action`."""

    name: str
    privileged: bool = False
    lock: bool = False


@dataclass(frozen=True)
class ActionOption:
    """Description of a keyword-only option of an action method."""

    name: str
    param: str
    value_type: type[Any]
    default: Any = inspect.Parameter.empty
    required: bool = False

    @property
    def flag(self) -> bool:

        return self.value_type is bool


@dataclass(frozen=True)
class ModuleContext:
    """Immutable per-invocation context built by the core."""

    config_path: Path
    config_dir: Path
    backup_dir: str
    month: str
    datetime: str
    dry_run: bool = False
    non_interactive: bool = False
    orchestrated: bool = False
    privileged: bool = False
    lock_held: bool = False
    staging_dir: Path | None = None
    module_config: Mapping[str, Any] = field(default_factory=dict)

    def __post_init__(self) -> None:
        # Keep the mapping read-only at the top level.  The core also copies
        # nested TOML values for each invocation before passing them in.

        if not isinstance(self.module_config, MappingProxyType):
            object.__setattr__(
                self,
                "module_config",
                MappingProxyType(dict(self.module_config)),
            )


@dataclass
class ModuleResult:
    """Result returned by a module action."""

    ok: bool = True
    skipped: bool = False
    summary: str = ""
    artifacts: list[str] = field(default_factory=list)
    exit_code: int = 0

    def effective_exit_code(self) -> int:

        if self.ok:
            return int(self.exit_code or 0)
        return int(self.exit_code or 1)


def _validate_action_name(name: str) -> None:

    if not isinstance(name, str) or not ACTION_NAME_RE.match(name):
        raise ValueError(
            f"Invalid action name {name!r}: expected [a-z][a-z0-9-]*"
        )


def _decorate_action(
    func: Any, explicit_name: str | None, *, privileged: bool, lock: bool) -> Any:

    if not inspect.isfunction(func):
        raise TypeError("@action can only decorate module action methods")
    if not isinstance(privileged, bool) or not isinstance(lock, bool):
        raise TypeError("action policy flags privileged and lock must be booleans")
    name = explicit_name if explicit_name is not None else func.__name__.replace("_", "-")
    _validate_action_name(name)
    if getattr(func, _ACTION_ATTR, None) is not None:
        raise ValueError(f"Method {func.__name__!r} is already decorated with @action")
    setattr(func, _ACTION_ATTR, ActionSpec(name=name, privileged=privileged, lock=lock))
    return func


@overload
def action(name: _F) -> _F: ...


@overload
def action(
    name: str | None = None, *, privileged: bool = False,
    lock: bool = False) -> Callable[[_F], _F]: ...


def action(
    name: str | Callable[..., Any] | None = None, *,
    privileged: bool = False, lock: bool = False) -> Any:
    """Mark a module method as a CLI action.

    Supports ``@action``, ``@action()``, ``@action("explicit-name")`` and
    keyword policy arguments.  Only explicitly decorated methods defined in a
    module class become actions.
    """

    if callable(name) and not isinstance(name, str):
        func = name
        return _decorate_action(func, None, privileged=privileged, lock=lock)
    if name is not None and not isinstance(name, str):
        raise TypeError("action name must be a string or None")
    if name is not None:
        _validate_action_name(name)

    def decorator(func: Any) -> Any:

        return _decorate_action(func, name, privileged=privileged, lock=lock)

    return decorator


def _resolve_option_type(func: Callable[..., Any], param: inspect.Parameter) -> type[Any]:

    try:
        hints: dict[str, Any] = get_type_hints(func)
    except Exception:
        hints = {}
    annotation: Any = hints.get(param.name, param.annotation)
    if annotation is inspect.Parameter.empty:
        raise TypeError(
            f"Action option {param.name!r} must have a type annotation "
            "(bool, str, int or pathlib.Path)"
        )
    if isinstance(annotation, str):
        resolved: Any = {
            "bool": bool,
            "str": str,
            "int": int,
            "Path": Path,
            "pathlib.Path": Path,
        }.get(annotation.strip())
        annotation = resolved if resolved is not None else annotation
    if get_origin(annotation) in (Union, types.UnionType):
        args = [arg for arg in get_args(annotation) if arg is not type(None)]
        if len(args) == 1 and len(get_args(annotation)) == 2:
            annotation = args[0]
    if annotation not in _SUPPORTED_OPTION_TYPES:
        raise TypeError(
            f"Unsupported type annotation for action option {param.name!r}: "
            f"{annotation!r} (supported: bool, str, int, pathlib.Path)"
        )
    return annotation


def _inspect_action_method(
    cls: type[Any], attr_name: str,
    func: Callable[..., Any]) -> tuple[inspect.Signature, list[ActionOption]]:

    signature = inspect.signature(func)
    params = list(signature.parameters.values())
    if not params:
        raise TypeError(
            f"Action method {cls.__name__}.{attr_name} must accept self and args"
        )
    first = params[0]
    if first.kind not in (
        inspect.Parameter.POSITIONAL_ONLY,
        inspect.Parameter.POSITIONAL_OR_KEYWORD,
    ):
        raise TypeError(
            f"Action method {cls.__name__}.{attr_name} must be an instance method"
        )

    positional: list[inspect.Parameter] = []
    options: list[ActionOption] = []
    for param in params[1:]:
        if param.kind is inspect.Parameter.VAR_KEYWORD:
            raise TypeError(
                f"Action method {cls.__name__}.{attr_name} must not accept **kwargs"
            )
        if param.kind is inspect.Parameter.VAR_POSITIONAL:
            raise TypeError(
                f"Action method {cls.__name__}.{attr_name} must use a single args parameter"
            )
        if param.kind in (
            inspect.Parameter.POSITIONAL_ONLY,
            inspect.Parameter.POSITIONAL_OR_KEYWORD,
        ):
            positional.append(param)
            continue
        # Keyword-only parameter: an action option.
        value_type = _resolve_option_type(func, param)
        required = param.default is inspect.Parameter.empty
        default = param.default
        if not required and default is not None:
            if value_type is bool and not isinstance(default, bool):
                raise TypeError(
                    f"Default for option {param.name!r} must be bool or None"
                )
            if value_type is str and not isinstance(default, str):
                raise TypeError(
                    f"Default for option {param.name!r} must be str or None"
                )
            if value_type is int and type(default) is not int:
                raise TypeError(
                    f"Default for option {param.name!r} must be int or None"
                )
            if value_type is Path and not isinstance(default, Path):
                raise TypeError(
                    f"Default for option {param.name!r} must be pathlib.Path or None"
                )
        options.append(
            ActionOption(
                name=param.name.replace("_", "-"),
                param=param.name,
                value_type=value_type,
                default=default,
                required=required,
            )
        )

    if len(positional) != 1:
        raise TypeError(
            f"Action method {cls.__name__}.{attr_name} must accept exactly one "
            "positional 'args' parameter"
        )
    return signature, options


class BackupModule:
    """Base class for backup-tools modules."""

    id: ClassVar[str]
    version: ClassVar[str]
    api_version: ClassVar[int] = API_VERSION
    description: ClassVar[str] = ""

    actions: ClassVar[tuple[str, ...]] = ()
    privileged_actions: ClassVar[frozenset[str]] = frozenset()
    lock_actions: ClassVar[frozenset[str]] = frozenset()

    _action_handlers: ClassVar[dict[str, str]] = {}
    _action_specs: ClassVar[dict[str, ActionSpec]] = {}
    _action_options: ClassVar[dict[str, tuple[ActionOption, ...]]] = {}

    def __init_subclass__(cls, **kwargs: Any) -> None:

        super().__init_subclass__(**kwargs)
        handlers: dict[str, str] = {}
        specs: dict[str, ActionSpec] = {}
        options: dict[str, tuple[ActionOption, ...]] = {}

        # Only methods defined directly in this class are scanned.  Inherited
        # actions are deliberately not copied into a subclass.
        for attr_name, value in cls.__dict__.items():
            spec = getattr(value, _ACTION_ATTR, None)
            if spec is None:
                continue
            if not isinstance(spec, ActionSpec):
                raise TypeError(f"Invalid @action metadata on {cls.__name__}.{attr_name}")
            if spec.name in handlers:
                raise ValueError(
                    f"Duplicate action name {spec.name!r} in module {cls.__name__}"
                )
            _, action_opts = _inspect_action_method(cls, attr_name, value)
            handlers[spec.name] = attr_name
            specs[spec.name] = spec
            options[spec.name] = tuple(action_opts)

        cls.actions = tuple(handlers.keys())
        cls.privileged_actions = frozenset(
            name for name, spec in specs.items() if spec.privileged
        )
        cls.lock_actions = frozenset(
            name for name, spec in specs.items() if spec.lock
        )
        cls._action_handlers = handlers
        cls._action_specs = specs
        cls._action_options = options

    def __init__(self, context: ModuleContext) -> None:

        self.context: ModuleContext = context

    def run(self, action: str, args: Sequence[str], **options: object) -> ModuleResult:
        """Dispatch to the decorated action method, validating options."""

        handler_name = type(self)._action_handlers.get(action)
        if handler_name is None:
            raise ModuleUsageError(
                f"Unknown action for module '{self.id}': {action}"
            )
        action_options_for_call = type(self)._action_options.get(action, ())
        allowed = {opt.param: opt for opt in action_options_for_call}
        unknown = sorted(set(options) - set(allowed))
        if unknown:
            rendered = ", ".join("--" + name.replace("_", "-") for name in unknown)
            raise ModuleUsageError(
                f"Unknown option(s) for {self.id} {action}: {rendered}"
            )
        missing = [
            opt for opt in action_options_for_call
            if opt.required and opt.param not in options
        ]
        if missing:
            names = ", ".join("--" + opt.name for opt in missing)
            raise ModuleUsageError(
                f"Missing required option(s) for {self.id} {action}: {names}"
            )
        try:
            arg_list = list(args)
        except TypeError as exc:
            raise ModuleUsageError(
                f"Arguments for {self.id} {action} must be a sequence of strings"
            ) from exc
        handler = getattr(self, handler_name)
        return handler(arg_list, **options)

    def help(self, action: str | None = None) -> str:
        """Return generated help text for the module or one action."""

        if action is not None and action not in self.actions:
            raise ModuleUsageError(
                f"Unknown action for module '{self.id}': {action}"
            )
        if action is not None:
            usage = (
                f"Usage: backup-tools check {self.id}"
                if action == "check"
                else f"Usage: backup-tools {self.id} {action} [OPTIONS] [ARGS...]"
            )
            lines = [usage]
            handler_name = type(self)._action_handlers.get(action)
            doc = inspect.getdoc(getattr(self, handler_name)) if handler_name else None
            if doc:
                lines.extend(["", doc])
            opts = type(self)._action_options.get(action, ())
            if opts:
                lines.extend(["", "Options:"])
                for opt in opts:
                    if opt.flag:
                        suffix = "" if not opt.required else " (required)"
                        lines.append(f"  --{opt.name}{suffix}")
                    else:
                        label = {
                            bool: "BOOL",
                            str: "VALUE",
                            int: "INTEGER",
                            Path: "PATH",
                        }.get(opt.value_type, "VALUE")
                        suffix = " (required)" if opt.required else (
                            f" (default: {opt.default})" if opt.default is not None else ""
                        )
                        lines.append(f"  --{opt.name}={label}{suffix}")
                lines.append("  -h, --help            Show this help and exit")
            return "\n".join(lines) + "\n"

        lines = [f"Usage: backup-tools {self.id} ACTION [ARGS...]", ""]
        if self.description:
            lines.extend([self.description, ""])
        lines.append("Actions:")
        visible_actions = [name for name in self.actions if name != "check"]
        width = max([len(name) for name in visible_actions] + [10])
        for name in visible_actions:
            opts = type(self)._action_options.get(name, ())
            opt_names = "".join(
                f" [--{opt.name}]" if opt.flag else f" [--{opt.name}=VALUE]"
                for opt in opts
            )
            lines.append(f"  {name:<{width}} {self.id} action{opt_names}")
        lines.append("")
        lines.append(
            f'Use "backup-tools {self.id} ACTION --help" for action help.'
        )
        return "\n".join(lines) + "\n"


def action_options(
    module_cls: type[BackupModule], action_name: str) -> tuple[ActionOption, ...]:
    """Return declared keyword-only options for an action."""

    return tuple(module_cls._action_options.get(action_name, ()))
