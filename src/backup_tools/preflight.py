"""Generic preflight checks, shared backup lock and staging directories."""

from __future__ import annotations

import fcntl
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from .errors import PreflightError


def existing_ancestor(path: str) -> str:

    current = os.path.normpath(path)
    while not os.path.exists(current):
        parent = os.path.dirname(current)
        if parent == current:
            break
        current = parent
    return current


def check_mount_and_space(backup_dir: str, min_free_mb: int) -> None:

    existing = existing_ancestor(backup_dir)
    if not os.path.isdir(existing):
        raise PreflightError(f"Cannot find directory for BACKUP_DIR: {backup_dir}")
    if not os.access(existing, os.W_OK):
        raise PreflightError(f"No write permission for BACKUP_DIR parent: {existing}")

    skip_mount = (
        os.environ.get("BACKUP_SKIP_MOUNT_CHECK") == "1"
        or os.environ.get("BACKUP_TOOLS_SKIP_MOUNT_CHECK") == "1"
    )
    if not skip_mount:
        findmnt = shutil.which("findmnt")
        if findmnt is None:
            raise PreflightError(
                "Command 'findmnt' is not installed. Please install package: "
                "sudo pacman -S util-linux"
            )
        try:
            result = subprocess.run(
                [findmnt, "-n", "-o", "TARGET", "-T", existing],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                check=False,
            )
            mount_target = result.stdout.strip() if result.returncode == 0 else ""
        except OSError:
            mount_target = ""
        if not mount_target or mount_target == "/":
            raise PreflightError(
                f"BACKUP_DIR '{backup_dir}' is on the root filesystem "
                "(is the backup disk mounted?)"
            )

    try:
        stats = os.statvfs(existing)
    except OSError as exc:
        raise PreflightError(f"Cannot determine free space for: {existing}") from exc
    avail_kb = (stats.f_bavail * stats.f_frsize) // 1024
    if min_free_mb > 0:
        min_kb = min_free_mb * 1024
        if avail_kb < min_kb:
            raise PreflightError(
                f"Not enough free space on {existing}: {avail_kb} KiB available, "
                f"{min_kb} KiB required"
            )


def check_writable_dir(directory: str) -> None:

    if os.path.exists(directory) and not os.access(directory, os.W_OK):
        raise PreflightError(f"No write permission for backup directory: {directory}")


class BackupLock:
    """Exclusive non-blocking lock on the BACKUP_DIR directory."""

    def __init__(self, backup_dir: str) -> None:

        self.backup_dir: Path = Path(backup_dir)
        self.fd: int | None = None
        self.held: bool = False

    def acquire(self) -> None:

        try:
            os.makedirs(self.backup_dir, exist_ok=True)
        except OSError as exc:
            raise PreflightError(f"Cannot create BACKUP_DIR: {self.backup_dir}") from exc
        try:
            fd = os.open(
                self.backup_dir,
                os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC,
            )
        except OSError as exc:
            raise PreflightError(
                f"Cannot open BACKUP_DIR for locking: {self.backup_dir}"
            ) from exc
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            os.close(fd)
            raise PreflightError(
                f"Another backup process is already running (lock: {self.backup_dir})"
            ) from exc
        except OSError as exc:
            os.close(fd)
            raise PreflightError(
                f"Cannot lock BACKUP_DIR: {self.backup_dir}: {exc}"
            ) from exc
        self.fd = fd
        self.held = True

    def release(self) -> None:

        if self.fd is None:
            return
        try:
            os.close(self.fd)
        except OSError:
            pass
        finally:
            self.fd = None
            self.held = False


def make_staging_dir(backup_dir: str) -> Path:

    try:
        path = Path(tempfile.mkdtemp(prefix=".tmp-backup-tools-", dir=backup_dir))
    except OSError as exc:
        raise PreflightError(f"Cannot create staging directory under {backup_dir}") from exc
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    return path


def cleanup_path(path: Path | str, *, allow_sudo: bool = False) -> None:
    """Best-effort removal of a staging directory, using sudo as a fallback."""

    path_str = str(path)
    if not os.path.exists(path_str):
        return
    try:
        shutil.rmtree(path_str)
        return
    except OSError:
        pass
    if allow_sudo:
        command = ["rm", "-rf", "--", path_str]
        if os.geteuid() != 0:
            command = ["sudo", "--non-interactive", "--"] + command
        subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
