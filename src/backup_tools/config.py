"""TOML configuration loading and validation."""

from __future__ import annotations

import os
import re
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .errors import ConfigError

RESERVED_MODULE_IDS = frozenset({"create", "modules", "check", "doctor", "help", "version"})
MODULE_ID_RE = re.compile(r"^[a-z][a-z0-9-]*$")


@dataclass
class GeneralConfig:
    backup_dir: str
    min_free_mb: int = 1024
    modules: list[str] = field(default_factory=lambda: ["files"])
    on_error: str = "continue"


@dataclass
class Config:
    path: Path
    directory: Path
    general: GeneralConfig
    modules: dict[str, dict[str, Any]] = field(default_factory=dict)

    def module_section(self, module_id: str) -> dict[str, Any]:

        return self.modules.get(module_id, {})


def config_file_candidates(root: Path, explicit: str | None = None) -> list[tuple[str, Path]]:
    """Return ordered (source, path) config candidates."""

    candidates: list[tuple[str, Path]] = []
    if explicit:
        candidates.append(("--config", Path(explicit).expanduser()))
    env_config = os.environ.get("BACKUP_CONFIG")
    if env_config:
        candidates.append(("BACKUP_CONFIG", Path(env_config).expanduser()))
    candidates.append(("source", root / "backup.toml"))
    system_config = os.environ.get("BACKUP_SYSTEM_CONFIG") or "/etc/backup-tools/backup.toml"
    candidates.append(("system", Path(system_config)))
    return candidates


def discover_config(root: Path, explicit: str | None = None) -> Path | None:
    """Find the active configuration file.

    ``--config`` and ``BACKUP_CONFIG`` are explicit and must exist.  The source
    and system locations are probed in order.
    """

    candidates = config_file_candidates(root, explicit)
    for source, path in candidates:
        if source in ("--config", "BACKUP_CONFIG"):
            if not path.is_file():
                raise ConfigError(f"Config file not found: {path}")
            return path
        if path.is_file():
            return path
    return None


def _require_table(value: Any, name: str) -> dict[str, Any]:

    if not isinstance(value, dict):
        raise ConfigError(f"'{name}' must be a TOML table")
    return value


def _validate_int(value: Any, name: str, *, minimum: int = 0) -> int:

    if type(value) is not int or value < minimum:
        raise ConfigError(f"'{name}' must be an integer >= {minimum} (got {value!r})")
    return value


def load_config(path: Path) -> Config:

    try:
        raw = path.read_bytes()
    except OSError as exc:
        raise ConfigError(f"Config file is not readable: {path}: {exc.strerror or exc}") from exc
    try:
        data = tomllib.loads(raw.decode("utf-8"))
    except UnicodeDecodeError as exc:
        raise ConfigError(f"Config file is not valid UTF-8: {path}") from exc
    except tomllib.TOMLDecodeError as exc:
        raise ConfigError(f"Invalid TOML in {path}: {exc}") from exc

    allowed_top = {"general", "modules"}
    unknown_top = sorted(set(data) - allowed_top)
    if unknown_top:
        raise ConfigError(f"Unknown top-level configuration key(s): {', '.join(unknown_top)}")

    if "general" not in data:
        raise ConfigError("Missing [general] section in configuration")
    general_raw = _require_table(data["general"], "general")

    allowed_general = {"backup_dir", "min_free_mb", "modules", "on_error"}
    unknown_general = sorted(set(general_raw) - allowed_general)
    if unknown_general:
        raise ConfigError(
            "Unknown key(s) in [general]: " + ", ".join(unknown_general)
        )

    if "backup_dir" not in general_raw:
        raise ConfigError("Required setting 'general.backup_dir' is missing")
    backup_dir_raw = general_raw["backup_dir"]
    if not isinstance(backup_dir_raw, str) or not backup_dir_raw.strip():
        raise ConfigError("'general.backup_dir' must be a non-empty string")
    directory = path.resolve().parent
    expanded = os.path.expanduser(backup_dir_raw)
    if not os.path.isabs(expanded):
        expanded = os.path.join(str(directory), expanded)
    backup_dir = os.path.normpath(expanded)

    min_free_mb = _validate_int(general_raw.get("min_free_mb", 1024), "general.min_free_mb")

    modules_raw = general_raw.get("modules", ["files"])
    if not isinstance(modules_raw, list) or not all(isinstance(m, str) for m in modules_raw):
        raise ConfigError("'general.modules' must be a list of module identifiers")
    modules: list[str] = []
    for module_id in modules_raw:
        if not MODULE_ID_RE.match(module_id):
            raise ConfigError(f"Invalid module identifier in general.modules: {module_id!r}")
        if module_id in RESERVED_MODULE_IDS:
            raise ConfigError(f"Reserved name cannot be used as a module identifier: {module_id!r}")
        if module_id in modules:
            raise ConfigError(f"Duplicate module in general.modules: {module_id!r}")
        modules.append(module_id)

    on_error = general_raw.get("on_error", "continue")
    if on_error not in ("continue", "stop"):
        raise ConfigError("'general.on_error' must be 'continue' or 'stop'")

    modules_table = data.get("modules", {})
    modules_table = _require_table(modules_table, "modules")
    module_sections: dict[str, dict[str, Any]] = {}
    for module_id, section in modules_table.items():
        if not isinstance(module_id, str) or not MODULE_ID_RE.match(module_id):
            raise ConfigError(f"Invalid module section name: {module_id!r}")
        if module_id in RESERVED_MODULE_IDS:
            raise ConfigError(f"Reserved name cannot be used as module: {module_id!r}")
        module_sections[module_id] = _require_table(section, f"modules.{module_id}")

    return Config(
        path=path,
        directory=directory,
        general=GeneralConfig(
            backup_dir=backup_dir,
            min_free_mb=min_free_mb,
            modules=modules,
            on_error=on_error,
        ),
        modules=module_sections,
    )
