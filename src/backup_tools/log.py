"""Logging helpers shared by the core and Python modules."""

from __future__ import annotations

import os
import sys
from datetime import datetime
from typing import TextIO


def _timestamp() -> str:

    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def _colored(stream: TextIO) -> bool:

    return bool(getattr(stream, "isatty", lambda: False)()) and not os.environ.get("NO_COLOR")


def _emit(stream: TextIO, level: str, color: str, message: str) -> None:

    ts = _timestamp()
    if _colored(stream):
        stream.write(f"\033[2m[{ts}]\033[0m \033[1;{color}m[{level}]\033[0m {message}\n")
    else:
        stream.write(f"[{ts}] [{level}] {message}\n")
    stream.flush()


def log_info(message: str) -> None:

    _emit(sys.stdout, "INFO", "32", message)


def log_warn(message: str) -> None:

    _emit(sys.stderr, "WARN", "33", message)


def log_error(message: str) -> None:

    _emit(sys.stderr, "ERROR", "31", message)
