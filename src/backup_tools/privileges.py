"""Centralized sudo/privilege handling.

The core obtains sudo credentials once for a privileged module invocation and
keeps the sudo timestamp fresh in the background while the module runs.  A
sandboxed module calls plain ``sudo -n`` (or runs commands directly when the
whole process is already root); it never prompts for a password itself.
"""

from __future__ import annotations

import os
import select
import shutil
import subprocess
import sys
import termios
import threading

from .errors import PreflightError
from .log import log_info

SUDO_REFRESH_INTERVAL = 60.0
PASSWORD_TIMEOUT = 30.0


def _sudo_works() -> bool:

    if shutil.which("sudo") is None:
        return False
    try:
        result = subprocess.run(
            ["sudo", "--non-interactive", "true"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        return False
    return result.returncode == 0


def read_password(prompt: str = "Password for sudo: ") -> str:
    """Read a password from stdin with echo disabled on a terminal."""

    sys.stderr.write(prompt)
    sys.stderr.flush()
    fd = sys.stdin.fileno()
    is_tty = sys.stdin.isatty()
    old_attrs = None
    if is_tty:
        try:
            old_attrs = termios.tcgetattr(fd)
            new_attrs = list(old_attrs)
            new_attrs[3] &= ~termios.ECHO
            termios.tcsetattr(fd, termios.TCSADRAIN, new_attrs)
        except termios.error:
            old_attrs = None
    try:
        ready, _, _ = select.select([fd], [], [], PASSWORD_TIMEOUT)
        if not ready:
            sys.stderr.write("\n")
            raise PreflightError("Password input failed (timeout, EOF or Ctrl+D)")
        line = sys.stdin.readline()
    finally:
        if old_attrs is not None:
            try:
                termios.tcsetattr(fd, termios.TCSADRAIN, old_attrs)
            except termios.error:
                pass
        sys.stderr.write("\n")
        sys.stderr.flush()
    if line == "":
        raise PreflightError("Password input failed (timeout, EOF or Ctrl+D)")
    return line.rstrip("\r\n")


class Privileges:
    """Prepare and maintain sudo credentials for module execution."""

    def __init__(self, non_interactive: bool = False) -> None:

        self.non_interactive: bool = non_interactive
        self.is_root: bool = os.geteuid() == 0
        self.ready: bool = False
        self.used_sudo: bool = False
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def prepare(self) -> None:

        if self.ready:
            return
        if self.is_root:
            self.ready = True
            return
        if shutil.which("sudo") is None:
            raise PreflightError(
                "Command 'sudo' is not installed. Please install package: sudo pacman -S sudo"
            )
        if _sudo_works():
            self.ready = True
            self.used_sudo = True
            self._start_refresher()
            return
        if self.non_interactive:
            raise PreflightError(
                "sudo requires a password, but non-interactive mode is enabled "
                "(configure NOPASSWD sudo, run as root, or run interactively)"
            )
        password = read_password("Password for sudo: ")
        if password == "":
            raise PreflightError("Empty password is not allowed")
        try:
            result = subprocess.run(
                ["sudo", "--stdin", "--prompt=", "--validate"],
                input=(password + "\n").encode(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
        finally:
            password = ""
        if result.returncode != 0:
            raise PreflightError("Wrong sudo password")
        self.ready = True
        self.used_sudo = True
        self._start_refresher()

    def _start_refresher(self) -> None:

        if self._thread is not None:
            return
        self._stop.clear()

        def loop() -> None:

            while not self._stop.wait(SUDO_REFRESH_INTERVAL):
                try:
                    subprocess.run(
                        ["sudo", "--non-interactive", "--validate"],
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        check=False,
                    )
                except OSError:
                    return

        self._thread = threading.Thread(target=loop, name="sudo-refresher", daemon=True)
        self._thread.start()

    def stop(self) -> None:

        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=1.0)
            self._thread = None
        self.ready = False

    def log_summary(self) -> None:

        if self.is_root:
            log_info("Running as root; sudo is not required")
