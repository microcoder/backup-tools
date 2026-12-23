"""Python module registry and built-in module provider."""

from __future__ import annotations

import importlib.util
import inspect
import os
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType

from . import API_VERSION
from .api import ACTION_NAME_RE, BackupModule
from .config import MODULE_ID_RE, RESERVED_MODULE_IDS
from .errors import ModuleLoadError

MODULES_ROOT = Path(__file__).resolve().parents[1] / "modules"


@dataclass(frozen=True)
class LoadedModule:
    cls: type[BackupModule]
    source: str


class ModuleProvider:
    """Source of module classes for :class:`ModuleRegistry`."""

    def load(self) -> tuple[list[LoadedModule], list[tuple[str, str]]]:
        raise NotImplementedError


def _import_python_file(path: Path, module_name: str) -> ModuleType:

    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot create import spec for {path}")
    module = importlib.util.module_from_spec(spec)
    previous = sys.modules.get(module_name)
    sys.modules[module_name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        if previous is None:
            sys.modules.pop(module_name, None)
        else:
            sys.modules[module_name] = previous
        raise
    return module


def _module_classes(module: ModuleType) -> list[type[BackupModule]]:

    result: list[type[BackupModule]] = []
    for value in vars(module).values():
        if (
            isinstance(value, type)
            and issubclass(value, BackupModule)
            and value is not BackupModule
            and value.__module__ == module.__name__
        ):
            result.append(value)
    return result


class BuiltinModuleProvider(ModuleProvider):
    """Provider for the official modules bundled with the system package."""

    BUILTINS = (
        ("files", MODULES_ROOT / "files" / "backup_tools_files.py", "backup_tools_files"),
        ("incus", MODULES_ROOT / "incus" / "backup_tools_incus.py", "backup_tools_incus"),
    )

    def __init__(self, modules_root: Path | None = None) -> None:

        if modules_root is not None:
            root = modules_root
            self._builtins = (
                ("files", root / "files" / "backup_tools_files.py", "backup_tools_files"),
                ("incus", root / "incus" / "backup_tools_incus.py", "backup_tools_incus"),
            )
        else:
            self._builtins = self.BUILTINS

    def load(self) -> tuple[list[LoadedModule], list[tuple[str, str]]]:

        loaded: list[LoadedModule] = []
        errors: list[tuple[str, str]] = []
        for expected_id, path, module_name in self._builtins:
            if not path.is_file():
                errors.append((expected_id, f"module implementation not found: {path}"))
                continue
            try:
                module = _import_python_file(path, module_name)
            except Exception as exc:
                errors.append((expected_id, f"cannot load module: {exc}"))
                continue
            classes = _module_classes(module)
            if not classes:
                errors.append((expected_id, "no BackupModule subclass found"))
                continue
            for cls in classes:
                loaded.append(LoadedModule(cls=cls, source=expected_id))
        return loaded, errors


class PythonDirectoryProvider(ModuleProvider):
    """Development/test provider loading ``*.py`` plugin files from a directory."""

    def __init__(self, directory: Path) -> None:

        self.directory: Path = directory

    def load(self) -> tuple[list[LoadedModule], list[tuple[str, str]]]:

        loaded: list[LoadedModule] = []
        errors: list[tuple[str, str]] = []
        if not self.directory.is_dir():
            errors.append(
                ("modules_dir", f"Modules directory not found: {self.directory}")
            )
            return loaded, errors
        for path in sorted(self.directory.glob("*.py")):
            if path.name.startswith("_"):
                continue
            source = path.stem
            module_name = f"_backup_tools_plugin_{source}"
            try:
                module = _import_python_file(path, module_name)
            except Exception as exc:
                errors.append((source, f"cannot load module: {exc}"))
                continue
            classes = _module_classes(module)
            if not classes:
                errors.append((source, "no BackupModule subclass found"))
                continue
            for cls in classes:
                loaded.append(LoadedModule(cls=cls, source=source))
        return loaded, errors


def _default_providers(modules_dir: Path | None = None) -> list[ModuleProvider]:

    if modules_dir is not None:
        return [PythonDirectoryProvider(modules_dir)]
    env_dir = os.environ.get("BACKUP_TOOLS_MODULES_DIR")
    if env_dir:
        return [PythonDirectoryProvider(Path(env_dir))]
    return [BuiltinModuleProvider()]


def validate_module_class(cls: object) -> type[BackupModule]:
    """Validate one module class and return it as a typed class."""

    if not inspect.isclass(cls) or not issubclass(cls, BackupModule):
        raise ModuleLoadError("object is not a BackupModule subclass")

    module_id = getattr(cls, "id", None)
    if not isinstance(module_id, str) or not MODULE_ID_RE.match(module_id):
        raise ModuleLoadError("module id is missing or invalid")
    if module_id in RESERVED_MODULE_IDS:
        raise ModuleLoadError(f"module id '{module_id}' is reserved")

    api_version = getattr(cls, "api_version", None)
    if type(api_version) is not int:
        raise ModuleLoadError("module api_version must be an integer")
    if api_version != API_VERSION:
        raise ModuleLoadError(
            f"unsupported module API version {api_version} (core supports {API_VERSION})"
        )

    version = getattr(cls, "version", None)
    if not isinstance(version, str) or not version.strip():
        raise ModuleLoadError("module version must be a non-empty string")

    description = getattr(cls, "description", "")
    if not isinstance(description, str):
        raise ModuleLoadError("module description must be a string")

    actions = getattr(cls, "actions", None)
    if not isinstance(actions, tuple) or not actions:
        raise ModuleLoadError("module must define at least one @action method")
    handlers = getattr(cls, "_action_handlers", {})
    for action_name in actions:
        if not isinstance(action_name, str) or not ACTION_NAME_RE.match(action_name):
            raise ModuleLoadError(f"invalid action name: {action_name!r}")
        attr = handlers.get(action_name)
        if not isinstance(attr, str) or not callable(getattr(cls, attr, None)):
            raise ModuleLoadError(
                f"action '{action_name}' has no method implementation"
            )
    return cls


class ModuleRegistry:
    """Registry of validated BackupModule classes."""

    def __init__(self, providers: Sequence[ModuleProvider]) -> None:

        self.providers: list[ModuleProvider] = list(providers)
        self.modules: dict[str, type[BackupModule]] = {}
        self.errors: list[tuple[str, str]] = []

    @classmethod
    def load(
        cls, modules_dir: Path | str | None = None, *,
        providers: Sequence[ModuleProvider] | None = None) -> "ModuleRegistry":

        if providers is None:
            providers = _default_providers(
                Path(modules_dir) if modules_dir is not None else None
            )
        registry = cls(providers)
        registry.refresh()
        return registry

    def refresh(self) -> None:

        self.modules = {}
        self.errors = []
        for provider in self.providers:
            loaded, provider_errors = provider.load()
            self.errors.extend(provider_errors)
            for item in loaded:
                try:
                    module_cls = validate_module_class(item.cls)
                except ModuleLoadError as exc:
                    self.errors.append((item.source, str(exc)))
                    continue
                module_id = module_cls.id
                if module_id in self.modules:
                    self.errors.append(
                        (item.source, f"duplicate module id '{module_id}'")
                    )
                    continue
                self.modules[module_id] = module_cls

    def errors_by_name(self) -> dict[str, str]:

        result: dict[str, str] = {}
        for source, message in self.errors:
            result.setdefault(source, message)
        return result

    def get(self, module_id: str) -> type[BackupModule]:

        errors = self.errors_by_name()
        if module_id in errors:
            raise ModuleLoadError(errors[module_id])
        module_cls = self.modules.get(module_id)
        if module_cls is None:
            raise ModuleLoadError(f"Unknown module: {module_id}")
        return module_cls
