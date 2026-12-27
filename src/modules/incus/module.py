"""Python implementation of the backup-tools ``incus`` module.

The module exports Incus instances, profiles, networks and database dumps.
It does not require ``jq`` and in v1 it does not encrypt its output.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Sequence
from datetime import datetime
from pathlib import Path
from typing import Any

from backup_tools.api import (
    BackupModule,
    ModuleConfigError,
    ModuleContext,
    ModuleError,
    ModuleResult,
    ModuleUsageError,
    action,
)
from backup_tools.log import log_error, log_info, log_warn

ALLOWED_CONFIG_KEYS = {"zstd_level", "threads"}
DEFAULT_ZSTD_LEVEL = 10
DEFAULT_THREADS = 0


def parse_module_config(section: dict[str, Any]) -> tuple[int, int]:

    if not isinstance(section, dict):
        raise ModuleConfigError("module configuration must be a TOML table")
    unknown = sorted(set(section) - ALLOWED_CONFIG_KEYS)
    if unknown:
        raise ModuleConfigError(
            "unknown setting(s) in [modules.incus]: " + ", ".join(unknown)
        )

    def _uint(key: str, default: int) -> int:

        value = section.get(key, default)
        if type(value) is not int or value < 0:
            raise ModuleConfigError(
                f"Setting 'modules.incus.{key}' must be a non-negative integer (got {value!r})"
            )
        return value

    return _uint("zstd_level", DEFAULT_ZSTD_LEVEL), _uint("threads", DEFAULT_THREADS)


def check_command(command: str, package: str) -> bool:

    if shutil.which(command) is not None:
        return True
    log_error(
        f"Command '{command}' is not installed. Please install package: sudo pacman -S {package}"
    )
    return False


def run_capture(
    args: Sequence[str], *, stdout: Any = subprocess.PIPE, text: bool = True,
    stderr: Any = subprocess.PIPE) -> subprocess.CompletedProcess[Any] | None:

    try:
        return subprocess.run(
            list(args),
            stdin=subprocess.DEVNULL,
            stdout=stdout,
            stderr=stderr,
            text=text,
            check=False,
        )
    except FileNotFoundError:
        return None
    except OSError as exc:
        log_error(f"Cannot execute {args[0]}: {exc}")
        return None


def decode_error(result: subprocess.CompletedProcess[Any] | None) -> str:

    if result is None:
        return ""
    stderr = getattr(result, "stderr", "")
    if isinstance(stderr, bytes):
        return stderr.decode("utf-8", errors="replace").strip()
    return str(stderr or "").strip()


def _read_error_file(path: Path) -> str:

    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return ""


def sync_file(path: Path) -> None:

    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


class IncusBackup:
    def __init__(
        self, backup_dir: Path, staging_dir: Path | None, zstd_level: int,
        threads: int, datetime_str: str, month: str) -> None:

        self.zstd_level: int = zstd_level
        self.threads: int = threads
        self.datetime: str = datetime_str
        self.month: str = month
        self.backup_dir: Path = Path(backup_dir)
        self.staging_dir: Path | None = staging_dir
        self.incus_dir: Path = self.backup_dir / month / "incus"
        self.containers_dir: Path = self.incus_dir / "containers"
        self.work_dir: Path | None = None
        self.own_work_dir: bool = False
        self.failures: int = 0
        self.files_created: int = 0
        self.bytes_created: int = 0
        self.artifacts: list[str] = []
        self.partial_files: list[Path] = []

    # -- setup and cleanup -------------------------------------------------
    def prepare(self) -> None:

        self.containers_dir.mkdir(parents=True, exist_ok=True)
        staging = self.staging_dir
        if staging is not None and staging.is_dir():
            self.work_dir = staging / f"incus-{os.getpid()}"
            self.own_work_dir = False
        else:
            self.work_dir = Path(
                tempfile.mkdtemp(prefix=".tmp-incus-", dir=self.incus_dir)
            )
            self.own_work_dir = True
        self.work_dir.mkdir(parents=True, exist_ok=True)
        for name in ("containers", "profiles", "networks", "database"):
            (self.work_dir / name).mkdir(parents=True, exist_ok=True)

    def cleanup(self) -> None:

        for part in self.partial_files:
            try:
                part.unlink()
            except OSError:
                pass
        self.partial_files.clear()
        if self.work_dir is not None:
            shutil.rmtree(self.work_dir, ignore_errors=True)
            self.work_dir = None

    # -- helpers -----------------------------------------------------------
    def _record_archive(self, final: Path) -> None:

        try:
            size = final.stat().st_size
        except OSError:
            size = 0
        self.files_created += 1
        self.bytes_created += size
        self.artifacts.append(str(final))
        log_info(f"Created Incus archive: {final}")

    def create_archive_from_dir(self, subdir: str, final: Path) -> bool:

        assert self.work_dir is not None
        if final.exists():
            log_error(f"Archive already exists: {final}")
            return False

        part = self.incus_dir / f".{final.name}.part"
        tar_err_path = self.work_dir / f".{subdir}.tar.stderr"
        zstd_err_path = self.work_dir / f".{subdir}.zstd.stderr"
        self.partial_files.append(part)
        tar_proc: subprocess.Popen[bytes] | None = None
        zstd_proc: subprocess.Popen[bytes] | None = None
        try:
            try:
                out_handle = open(part, "wb")
            except OSError as exc:
                log_error(f"Failed to create archive: {final}: {exc}")
                return False
            try:
                try:
                    tar_err_handle = open(tar_err_path, "wb")
                except OSError as exc:
                    log_error(f"Failed to create archive log: {tar_err_path}: {exc}")
                    return False
                try:
                    try:
                        tar_proc = subprocess.Popen(
                            [
                                "tar",
                                "-C",
                                str(self.work_dir),
                                "--xattrs",
                                "--acls",
                                "-cf",
                                "-",
                                subdir,
                            ],
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE,
                            stderr=tar_err_handle,
                        )
                    except OSError as exc:
                        log_error(f"Failed to start tar for {final}: {exc}")
                        return False
                    assert tar_proc.stdout is not None
                    try:
                        zstd_err_handle = open(zstd_err_path, "wb")
                    except OSError as exc:
                        tar_proc.kill()
                        tar_proc.wait()
                        log_error(f"Failed to create archive log: {zstd_err_path}: {exc}")
                        return False
                    try:
                        try:
                            zstd_proc = subprocess.Popen(
                                [
                                    "zstd",
                                    f"--threads={self.threads}",
                                    f"-{self.zstd_level}",
                                ],
                                stdin=tar_proc.stdout,
                                stdout=out_handle,
                                stderr=zstd_err_handle,
                            )
                        except OSError as exc:
                            tar_proc.kill()
                            tar_proc.wait()
                            log_error(f"Failed to start zstd for {final}: {exc}")
                            return False
                    finally:
                        zstd_err_handle.close()
                    tar_proc.stdout.close()
                    try:
                        zstd_rc = zstd_proc.wait()
                        tar_rc = tar_proc.wait()
                    except BaseException:
                        for proc in (zstd_proc, tar_proc):
                            if proc is not None and proc.poll() is None:
                                proc.kill()
                        if zstd_proc is not None:
                            zstd_proc.wait()
                        if tar_proc is not None:
                            tar_proc.wait()
                        raise
                finally:
                    tar_err_handle.close()
            finally:
                out_handle.flush()
                try:
                    os.fsync(out_handle.fileno())
                except OSError:
                    pass
                out_handle.close()

            tar_err = _read_error_file(tar_err_path)
            zstd_err = _read_error_file(zstd_err_path)
            if tar_rc != 0 or zstd_rc != 0:
                for message in (tar_err, zstd_err):
                    if message:
                        sys.stderr.write(message)
                log_error(f"Failed to create archive: {final}")
                return False

            result = run_capture(["zstd", "--test", "--quiet", str(part)], text=False)
            if result is None or result.returncode != 0:
                error_text = decode_error(result)
                if error_text:
                    sys.stderr.write(error_text + "\n")
                log_error(f"Archive verification failed: {final}")
                return False

            if final.exists():
                log_error(f"Archive already exists: {final}")
                return False
            os.replace(part, final)
            self.partial_files.remove(part)
            sync_file(final)
            self._record_archive(final)
            return True
        finally:
            for path in (tar_err_path, zstd_err_path):
                try:
                    path.unlink()
                except OSError:
                    pass
            if part in self.partial_files:
                try:
                    part.unlink()
                except OSError:
                    pass
                self.partial_files.remove(part)

    def _export_instances(self) -> None:

        assert self.work_dir is not None
        result = run_capture(
            ["incus", "list", "--format=csv", "--columns=n"], text=True
        )
        if result is None or result.returncode != 0:
            error_text = decode_error(result)
            if error_text:
                sys.stderr.write(error_text + "\n")
            log_error("Failed to get Incus instance list")
            self.failures += 1
            return

        for raw_name in result.stdout.splitlines():
            name = raw_name.strip()
            if not name:
                continue
            if "/" in name or name in (".", ".."):
                log_error(f"Skipping instance with invalid name: {name}")
                self.failures += 1
                continue
            tmp_file = self.work_dir / "containers" / f"{name}_{self.datetime}.tar.gz"
            final_file = self.containers_dir / f"{name}_{self.datetime}.tar.gz"
            log_info(f"Exporting Incus instance: {name}")
            try:
                export_result = subprocess.run(
                    ["incus", "export", name, str(tmp_file), "--instance-only"],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    check=False,
                )
            except OSError as exc:
                log_error(f"Failed to export Incus instance: {name}: {exc}")
                self.failures += 1
                continue
            if export_result.returncode != 0:
                if export_result.stderr.strip():
                    sys.stderr.write(export_result.stderr)
                log_error(f"Failed to export Incus instance: {name}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            if not tmp_file.is_file() or tmp_file.stat().st_size == 0:
                log_error(f"Incus export produced empty file for: {name}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            if final_file.exists():
                log_error(f"Instance backup already exists: {final_file}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            try:
                os.replace(tmp_file, final_file)
            except OSError as exc:
                log_error(f"Failed to move instance export: {final_file}: {exc}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            sync_file(final_file)
            size = final_file.stat().st_size
            self.files_created += 1
            self.bytes_created += size
            self.artifacts.append(str(final_file))
            log_info(f"Exported Incus instance: {final_file}")

    @staticmethod
    def _parse_resource_names(raw: str) -> list[str] | None:

        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            return None
        if isinstance(data, dict) and "metadata" in data:
            data = data["metadata"]
        if not isinstance(data, list):
            return None
        names: list[str] = []
        for item in data:
            if not isinstance(item, str):
                return None
            name = item.rstrip("/").split("/")[-1]
            if not name or "/" in name or name in (".", ".."):
                return None
            if name not in names:
                names.append(name)
        return names

    def _export_resources(self, kind: str) -> None:

        assert self.work_dir is not None
        endpoint = "/1.0/profiles" if kind == "profiles" else "/1.0/networks"
        label = "profile" if kind == "profiles" else "network"
        result = run_capture(["incus", "query", endpoint], text=True)
        if result is None or result.returncode != 0:
            error_text = decode_error(result)
            if error_text:
                sys.stderr.write(error_text + "\n")
            log_error(f"Failed to get Incus {kind} list")
            self.failures += 1
            return
        names = self._parse_resource_names(result.stdout)
        if names is None:
            log_error(f"Failed to parse Incus {kind} list response")
            self.failures += 1
            return

        for name in names:
            tmp_file = self.work_dir / kind / f"{name}.json"
            fetch = run_capture(
                ["incus", "query", f"{endpoint}/{name}"], text=True
            )
            if fetch is None or fetch.returncode != 0:
                error_text = decode_error(fetch)
                if error_text:
                    sys.stderr.write(error_text + "\n")
                log_error(f"Failed to fetch Incus {label}: {name}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            content = fetch.stdout or ""
            if not content.strip():
                log_error(f"Empty Incus {label} response: {name}")
                try:
                    tmp_file.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            try:
                tmp_file.write_text(content, encoding="utf-8")
            except OSError as exc:
                log_error(f"Failed to save Incus {label} {name}: {exc}")
                self.failures += 1
                continue

        final_file = self.incus_dir / f"{kind}_{self.datetime}.tar.zst"
        if not self.create_archive_from_dir(kind, final_file):
            self.failures += 1

    def _export_databases(self) -> None:

        assert self.work_dir is not None
        any_dump = False
        for scope in ("global", "local"):
            target = self.work_dir / "database" / f"{scope}.sql"
            try:
                with open(target, "wb") as handle:
                    dump = subprocess.run(
                        ["incus", "admin", "sql", scope, ".dump"],
                        stdin=subprocess.DEVNULL,
                        stdout=handle,
                        stderr=subprocess.PIPE,
                        text=False,
                        check=False,
                    )
            except OSError as exc:
                log_error(f"Failed to dump Incus {scope} database: {exc}")
                self.failures += 1
                try:
                    target.unlink()
                except OSError:
                    pass
                continue
            if dump.returncode != 0:
                if dump.stderr:
                    sys.stderr.write(dump.stderr.decode("utf-8", errors="replace"))
                log_error(f"Failed to dump Incus {scope} database")
                try:
                    target.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            if not target.is_file() or target.stat().st_size == 0:
                log_error(f"Incus {scope} database dump is empty")
                try:
                    target.unlink()
                except OSError:
                    pass
                self.failures += 1
                continue
            any_dump = True

        if any_dump:
            final_file = self.incus_dir / f"database_{self.datetime}.tar.zst"
            if not self.create_archive_from_dir("database", final_file):
                self.failures += 1
        else:
            log_error("No Incus database dumps available")

    def run(self) -> int:

        self.prepare()
        self._export_instances()
        self._export_resources("profiles")
        self._export_resources("networks")
        self._export_databases()
        if self.failures > 0:
            log_error(f"Incus backup completed with {self.failures} error(s)")
            return 1
        log_info("Incus backup completed successfully")
        return 0


class IncusModule(BackupModule):
    id = "incus"
    version = "0.10.0"
    description = "Incus instances, profiles, networks and databases backup"

    def __init__(self, context: ModuleContext) -> None:

        super().__init__(context)
        self._zstd_level, self._threads = parse_module_config(
            dict(context.module_config)
        )

    def help(self, action: str | None = None) -> str:

        if action is not None and action not in self.actions:
            raise ModuleUsageError(
                f"Unknown action for module '{self.id}': {action}"
            )
        return usage_text(action)

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:

        if args:
            raise ModuleUsageError("incus check accepts no arguments")
        failures = 0
        for command, package in (
            ("incus", "incus"),
            ("tar", "tar"),
            ("zstd", "zstd"),
        ):
            if not check_command(command, package):
                failures += 1
        if not self.context.backup_dir:
            log_error("Required setting 'general.backup_dir' is missing")
            failures += 1
        if failures:
            return ModuleResult(
                ok=False,
                summary=f"{failures} error(s)",
                exit_code=1,
            )
        log_info("Incus module check passed")
        return ModuleResult(ok=True, summary="all checks passed")

    @action(lock=True)
    def create(self, args: Sequence[str]) -> ModuleResult:

        if args:
            raise ModuleUsageError("incus create accepts no arguments")
        ctx = self.context
        backup_dir = ctx.backup_dir
        if not backup_dir:
            raise ModuleConfigError(
                "Required setting 'general.backup_dir' is missing"
            )

        dry_run = ctx.dry_run
        non_interactive = ctx.non_interactive
        orchestrated = ctx.orchestrated
        datetime_str = ctx.datetime or datetime.now().strftime("%Y.%m.%d-%H%M%S")
        month = ctx.month or datetime_str[:7]
        incus_dir = Path(backup_dir) / month / "incus"

        incus_available = shutil.which("incus") is not None
        if dry_run:
            log_info("Dry run: no files will be created or changed")
            log_info(f"Backup root: {backup_dir}")
            log_info(f"Month directory: {Path(backup_dir) / month}")
            if incus_available:
                log_info(f"Incus: would create separate archives in {incus_dir}")
                summary = "dry run: would export Incus data"
            else:
                log_info("Incus: not installed, backup would be skipped")
                summary = "dry run: incus not installed, would be skipped"
            return ModuleResult(ok=True, summary=summary)

        if not incus_available:
            if orchestrated:
                log_warn("Incus is not installed; Incus backup skipped")
                return ModuleResult(ok=True, skipped=True, summary="not installed")
            log_error("incus is not installed, but an Incus backup was requested")
            return ModuleResult(
                ok=False,
                summary="incus is not installed",
                exit_code=1,
            )

        for command, package in (("tar", "tar"), ("zstd", "zstd")):
            if not check_command(command, package):
                return ModuleResult(
                    ok=False,
                    summary=f"missing dependency: {command}",
                    exit_code=1,
                )

        if not non_interactive:
            log_info(f"Incus backup directory: {incus_dir}")

        backup = IncusBackup(
            Path(backup_dir),
            ctx.staging_dir,
            self._zstd_level,
            self._threads,
            datetime_str,
            month,
        )
        try:
            try:
                return_code = backup.run()
            except OSError as exc:
                log_error(f"Incus backup failed: {exc}")
                return ModuleResult(
                    ok=False,
                    summary=f"I/O error: {exc}",
                    exit_code=1,
                )
        finally:
            backup.cleanup()

        if return_code == 0:
            summary = (
                f"{backup.files_created} file(s), {backup.bytes_created} bytes -> {incus_dir}"
            )
            return ModuleResult(
                ok=True,
                summary=summary,
                artifacts=backup.artifacts,
            )
        summary = f"{backup.failures} error(s); {backup.files_created} file(s) created"
        return ModuleResult(
            ok=False,
            summary=summary,
            artifacts=backup.artifacts,
            exit_code=1,
        )


def usage_text(action: str | None = None) -> str:

    if action == "check":
        return """Usage: backup-tools check incus

Check that the dependencies required by the incus module are available.
"""
    return """Usage: backup-tools incus create

Create Incus backups (instances, profiles, networks and databases) in
BACKUP_DIR/YYYY.MM/incus. Incus backups are not encrypted in v1 and do not
require sudo or jq.

Global options (before incus):
  --dry-run             Show planned actions without changing files
  -h, --help            Show this help and exit

Configuration ([modules.incus] in backup.toml):
  zstd_level            zstd compression level (default: 10)
  threads               zstd threads, 0 = automatic (default: 0)

Run module checks with the core command: backup-tools check incus
"""
