"""Python wrapper for the backup-tools ``files`` module.

The public module API lives here; the existing Bash implementation remains an
internal payload invoked through ``subprocess``.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from collections.abc import Mapping, Sequence
from pathlib import Path
from typing import Any

from backup_tools.api import (
    BackupModule,
    ModuleConfigError,
    ModuleContext,
    ModuleError,
    ModuleInterrupted,
    ModuleResult,
    ModuleUsageError,
    action,
)

MODULE_DIR = Path(__file__).resolve().parent
BIN_FILE = MODULE_DIR / "bin" / "files"
ALLOWED_CONFIG_KEYS = {
    "encryption",
    "verify",
    "include_list",
    "exclude_list",
    "check_device",
    "zstd_level",
    "threads",
    "gpg_recipients",
    "gpg_home",
}


def _display(value: object) -> str:

    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def validate_files_config(section: Mapping[str, Any]) -> dict[str, Any]:

    config = dict(section)
    unknown = sorted(set(config) - ALLOWED_CONFIG_KEYS)
    if unknown:
        raise ModuleConfigError(f"Unknown setting 'modules.files.{unknown[0]}'")

    encryption = config.get("encryption", "gpg")
    if not isinstance(encryption, str) or encryption not in ("gpg", "none"):
        raise ModuleConfigError(
            "Setting 'modules.files.encryption' must be 'gpg' or 'none' "
            f"(got '{_display(encryption)}')"
        )

    verify = config.get("verify", "auto")
    if not isinstance(verify, str) or verify not in ("auto", "always", "never"):
        raise ModuleConfigError(
            "Setting 'modules.files.verify' must be 'auto', 'always' or 'never' "
            f"(got '{_display(verify)}')"
        )

    if "check_device" in config and not isinstance(config["check_device"], bool):
        raise ModuleConfigError(
            "Setting 'modules.files.check_device' must be a boolean "
            f"(got '{_display(config['check_device'])}')"
        )

    for key in ("include_list", "exclude_list"):
        if key in config and not isinstance(config[key], str):
            raise ModuleConfigError(
                f"Setting 'modules.files.{key}' must be a string "
                f"(got '{_display(config[key])}')"
            )

    for key in ("zstd_level", "threads"):
        if key in config:
            value = config[key]
            if type(value) is not int or value < 0:
                raise ModuleConfigError(
                    f"Setting 'modules.files.{key}' must be a non-negative integer "
                    f"(got '{_display(value)}')"
                )

    if "gpg_recipients" in config:
        recipients = config["gpg_recipients"]
        if not isinstance(recipients, list) or not all(
            isinstance(item, str) for item in recipients
        ):
            raise ModuleConfigError(
                "Setting 'modules.files.gpg_recipients' must be a list of strings"
            )

    if "gpg_home" in config and not isinstance(config["gpg_home"], str):
        raise ModuleConfigError(
            "Setting 'modules.files.gpg_home' must be a string "
            f"(got '{_display(config['gpg_home'])}')"
        )
    return config


def _flatten_config_value(value: Any) -> str:

    if isinstance(value, list):
        return "\n".join(str(item) for item in value)
    return _display(value)


class FilesModule(BackupModule):
    id = "files"
    version = "0.10.0"
    description = "File-level system backup"

    def __init__(self, context: ModuleContext) -> None:

        super().__init__(context)
        self._files_config = validate_files_config(context.module_config)

    def _payload_env(self, response_path: Path, *, full: bool) -> dict[str, str]:

        env = os.environ.copy()
        for key in list(env):
            if key.startswith("BACKUP_TOOLS_MODULE_CFG_"):
                del env[key]
        ctx = self.context
        env["BACKUP_TOOLS_MODULE_DIR"] = str(MODULE_DIR)
        env["BACKUP_TOOLS_CONFIG_DIR"] = str(ctx.config_dir)
        env["BACKUP_TOOLS_BACKUP_DIR"] = ctx.backup_dir
        env["BACKUP_TOOLS_DATETIME"] = ctx.datetime
        env["BACKUP_TOOLS_MONTH"] = ctx.month
        env["BACKUP_TOOLS_DRY_RUN"] = "1" if ctx.dry_run else "0"
        env["BACKUP_TOOLS_FULL"] = "1" if full else "0"
        env["BACKUP_TOOLS_NON_INTERACTIVE"] = "1" if ctx.non_interactive else "0"
        env["BACKUP_TOOLS_ORCHESTRATED"] = "1" if ctx.orchestrated else "0"
        env["BACKUP_TOOLS_PRIVILEGED"] = "1" if ctx.privileged else "0"
        env["BACKUP_TOOLS_LOCK_HELD"] = "1" if ctx.lock_held else "0"
        env["BACKUP_TOOLS_STAGING_DIR"] = str(ctx.staging_dir) if ctx.staging_dir else ""
        env["BACKUP_TOOLS_RESPONSE"] = str(response_path)
        for key, value in self._files_config.items():
            env[f"BACKUP_TOOLS_MODULE_CFG_{key.upper()}"] = _flatten_config_value(value)
        return env

    @staticmethod
    def _read_response(path: Path) -> dict[str, Any] | None:

        try:
            raw = path.read_text(encoding="utf-8")
        except OSError:
            return None
        if not raw.strip():
            return None
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise ModuleError(f"Invalid response from files module: {exc}") from exc
        if not isinstance(data, dict):
            raise ModuleError("Invalid response from files module: expected a JSON object")
        return data

    def _run_bash(
        self, action: str, args: Sequence[str], *, full: bool = False) -> ModuleResult:

        fd, response_name = tempfile.mkstemp(prefix="backup-tools-files-response-")
        os.close(fd)
        response_path = Path(response_name)
        try:
            env = self._payload_env(response_path, full=full)
            command = ["bash", str(BIN_FILE), action, *args]
            try:
                proc = subprocess.Popen(command, env=env)
            except OSError as exc:
                raise ModuleError(f"Cannot execute files module: {exc}") from exc
            interrupted: ModuleInterrupted | None = None
            try:
                returncode = proc.wait()
            except ModuleInterrupted as exc:
                interrupted = exc
                if proc.poll() is None:
                    try:
                        os.kill(proc.pid, exc.signum)
                    except OSError:
                        pass
                while True:
                    try:
                        returncode = proc.wait()
                        break
                    except ModuleInterrupted:
                        continue
            except BaseException:
                if proc.poll() is None:
                    try:
                        proc.terminate()
                    except OSError:
                        pass
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                raise
            if interrupted is not None:
                if returncode == 128 + interrupted.signum:
                    # The Bash payload already logged the signal warning and
                    # completed its cleanup; do not let the core repeat it.
                    return ModuleResult(
                        ok=False,
                        summary="interrupted",
                        exit_code=returncode,
                    )
                raise interrupted
            response = self._read_response(response_path)
        finally:
            try:
                response_path.unlink()
            except OSError:
                pass

        if response is not None:
            reported_ok = bool(response.get("ok", False))
            ok = reported_ok and returncode == 0
            summary = response.get("summary", "")
            if not isinstance(summary, str):
                summary = str(summary)
            artifacts_raw = response.get("artifacts", [])
            artifacts = (
                [str(item) for item in artifacts_raw]
                if isinstance(artifacts_raw, list)
                else []
            )
            skipped = bool(response.get("skipped", False)) and ok
            if returncode == 0:
                exit_code = 0 if ok else 1
            else:
                exit_code = returncode if returncode > 0 else 1
            return ModuleResult(
                ok=ok,
                skipped=skipped,
                summary=summary,
                artifacts=artifacts,
                exit_code=exit_code,
            )

        if returncode == 0:
            return ModuleResult(ok=True)
        if returncode in (129, 130, 143):
            return ModuleResult(
                ok=False,
                summary="interrupted",
                exit_code=returncode,
            )
        if returncode == 2:
            return ModuleResult(ok=False, exit_code=2)
        return ModuleResult(ok=False, exit_code=returncode if returncode > 0 else 1)

    def help(self, action: str | None = None) -> str:

        if action is not None and action not in self.actions:
            raise ModuleUsageError(
                f"Unknown action for module '{self.id}': {action}"
            )
        try:
            command = ["bash", str(BIN_FILE), "help"]
            if action is not None:
                command.append(action)
            env = os.environ.copy()
            env["BACKUP_TOOLS_MODULE_DIR"] = str(MODULE_DIR)
            result = subprocess.run(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                env=env,
                check=False,
            )
            if result.returncode == 0 and result.stdout:
                return result.stdout
        except OSError:
            pass
        return super().help(action)

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        if args:
            raise ModuleUsageError("files check accepts no arguments")
        return self._run_bash("check", [])

    @action(privileged=True, lock=True)
    def create(self, args: Sequence[str], *, full: bool = False) -> ModuleResult:

        if args:
            raise ModuleUsageError(
                "files create does not accept positional arguments "
                "(use 'backup-tools files create --help')"
            )
        return self._run_bash("create", [], full=full)

    @action(privileged=True, lock=True)
    def repack(self, args: Sequence[str]) -> ModuleResult:

        positional = list(args)
        if len(positional) > 1:
            raise ModuleUsageError("files repack accepts at most one DIRECTORY")
        return self._run_bash("repack", positional)

    @action(privileged=True)
    def verify(self, args: Sequence[str]) -> ModuleResult:

        positional = list(args)
        if len(positional) > 1:
            raise ModuleUsageError("files verify accepts at most one DIRECTORY")
        return self._run_bash("verify", positional)

    @staticmethod
    def _single_argument(
        action: str, args: Sequence[str], option: str | None,
        option_name: str, placeholder: str) -> list[str]:

        positional = list(args)
        if option is not None:
            if positional:
                raise ModuleUsageError(
                    f"files {action} accepts either {placeholder} or "
                    f"--{option_name}, not both"
                )
            return [option]
        if len(positional) != 1:
            raise ModuleUsageError(
                f"files {action} requires exactly one argument: {placeholder}"
            )
        return positional

    @staticmethod
    def _two_arguments(
        action: str, args: Sequence[str], first: str | None, second: str | None,
        first_name: str, second_name: str, placeholders: str) -> list[str]:

        positional = list(args)
        if first is not None or second is not None:
            if positional or first is None or second is None:
                raise ModuleUsageError(
                    f"files {action} requires {placeholders} "
                    f"(use positional arguments or --{first_name} and "
                    f"--{second_name})"
                )
            return [first, second]
        if len(positional) != 2:
            raise ModuleUsageError(
                f"files {action} requires {placeholders}"
            )
        return positional

    @action(privileged=True)
    def mount(
        self, args: Sequence[str], *, image: str | None = None,
        mountpoint: str | None = None) -> ModuleResult:

        payload_args = self._two_arguments(
            "mount", args, image, mountpoint,
            "image", "mountpoint", "IMAGE and MOUNTPOINT",
        )
        return self._run_bash("mount", payload_args)

    @action(privileged=True)
    def umount(self, args: Sequence[str], *, mountpoint: str | None = None) -> ModuleResult:

        payload_args = self._single_argument(
            "umount", args, mountpoint, "mountpoint", "MOUNTPOINT"
        )
        return self._run_bash("umount", payload_args)

    @action("list", privileged=True)
    def list_images(self, args: Sequence[str], *, image: str | None = None) -> ModuleResult:

        payload_args = self._single_argument("list", args, image, "image", "IMAGE")
        return self._run_bash("list", payload_args)

    @action(privileged=True)
    def extract(
        self, args: Sequence[str], *, image: str | None = None,
        destination: str | None = None) -> ModuleResult:

        payload_args = self._two_arguments(
            "extract", args, image, destination,
            "image", "destination", "IMAGE and DEST",
        )
        return self._run_bash("extract", payload_args)
