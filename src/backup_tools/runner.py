"""In-process module invocation, signal handling and orchestration helpers."""

from __future__ import annotations

import os
import signal
import time
import traceback
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import datetime
from typing import Any

from .api import BackupModule, ModuleContext, ModuleResult
from .errors import (
    ModuleConfigError,
    ModuleError,
    ModuleInterrupted,
    ModulePreconditionError,
    ModuleUsageError,
)
from .log import log_error, log_info, log_warn


def now_context() -> tuple[str, str]:

    timestamp = datetime.now().strftime("%Y.%m.%d-%H%M%S")
    return timestamp, timestamp[:7]


@dataclass
class ModuleOutcome:
    result: ModuleResult
    exception: BaseException | None = None

    @property
    def exit_code(self) -> int:

        return self.result.effective_exit_code()


def _debug_enabled() -> bool:

    value = os.environ.get("BACKUP_TOOLS_DEBUG", os.environ.get("BACKUP_DEBUG", ""))
    return value not in ("", "0", "false", "False")


class _SignalGuard:
    """Translate SIGINT/SIGTERM/SIGHUP into ModuleInterrupted."""

    def __init__(self) -> None:

        self._old: dict[int, Any] = {}
        self.warned: bool = False

    def __enter__(self) -> "_SignalGuard":

        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            try:
                self._old[sig] = signal.getsignal(sig)
                signal.signal(sig, self._handle)
            except (ValueError, OSError):
                # Signal installation is only valid in the main thread.
                pass
        return self

    def __exit__(self, _exc_type: Any, _exc: Any, _tb: Any) -> None:

        for sig, handler in self._old.items():
            try:
                signal.signal(sig, handler)
            except (ValueError, OSError):
                pass
        self._old.clear()

    def _handle(self, signum: int, _frame: Any) -> None:
        if not self.warned:
            try:
                log_warn(
                    f"Interrupted by {_signal_label(signum)}; cleaning up..."
                )
            except Exception:
                # A re-entrant signal may interrupt an active stderr write;
                # invoke_module() retries logging outside the handler.
                pass
            else:
                self.warned = True
        raise ModuleInterrupted(signum)


def _signal_label(signum: int) -> str:

    try:
        return signal.Signals(signum).name
    except ValueError:
        return str(signum)


def invoke_module(
    module_cls: type[BackupModule], action: str, args: Sequence[str],
    options: dict[str, object], context: ModuleContext) -> ModuleOutcome:
    """Instantiate a fresh module and invoke one action in-process."""

    module_id = getattr(module_cls, "id", module_cls.__name__)
    guard = _SignalGuard()
    try:
        with guard:
            instance = module_cls(context)
            result = instance.run(action, args, **options)
            if not isinstance(result, ModuleResult):
                raise TypeError(
                    f"action returned {type(result).__name__}, expected ModuleResult"
                )
    except ModuleInterrupted as exc:
        if not guard.warned:
            log_warn(
                f"Interrupted by {_signal_label(exc.signum)}; cleaning up..."
            )
            guard.warned = True
        result = ModuleResult(
            ok=False,
            summary="interrupted",
            exit_code=128 + exc.signum,
        )
        return ModuleOutcome(result=result, exception=exc)
    except KeyboardInterrupt:
        if not guard.warned:
            log_warn("Interrupted by SIGINT; cleaning up...")
            guard.warned = True
        result = ModuleResult(ok=False, summary="interrupted", exit_code=130)
        return ModuleOutcome(
            result=result,
            exception=ModuleInterrupted(signal.SIGINT),
        )
    except (ModuleUsageError, ModuleConfigError, ModulePreconditionError) as exc:
        log_error(str(exc))
        result = ModuleResult(ok=False, summary=str(exc), exit_code=2)
        return ModuleOutcome(result=result, exception=exc)
    except ModuleError as exc:
        log_error(str(exc))
        result = ModuleResult(ok=False, summary=str(exc), exit_code=1)
        return ModuleOutcome(result=result, exception=exc)
    except Exception as exc:
        log_error(
            f"Module '{module_id}' action '{action}' failed unexpectedly: "
            f"{type(exc).__name__}: {exc}"
        )
        if _debug_enabled():
            traceback.print_exc()
        result = ModuleResult(
            ok=False,
            summary=f"unexpected error: {exc}",
            exit_code=1,
        )
        return ModuleOutcome(result=result, exception=exc)

    # A module may return a non-normalized result (for example ok=False with
    # the default exit_code 0).  Normalize only the code used at the boundary.
    if not result.ok and result.exit_code == 0:
        result.exit_code = 1
    if result.exit_code in (129, 130, 143) and not guard.warned:
        log_warn(
            f"Interrupted by {_signal_label(result.exit_code - 128)}; "
            "cleaning up..."
        )
        guard.warned = True
    return ModuleOutcome(result=result)


def print_create_summary(results: Sequence[tuple[str, ModuleResult]], elapsed: float) -> None:

    log_info(f"Backup summary ({elapsed:.0f}s):")
    for module_id, result in results:
        if result.ok and result.skipped:
            detail = f" ({result.summary})" if result.summary else ""
            log_info(f"  {module_id}: SKIPPED{detail}")
        elif result.ok:
            detail = f" ({result.summary})" if result.summary else ""
            log_info(f"  {module_id}: OK{detail}")
        else:
            code = result.exit_code or 1
            detail = f" - {result.summary}" if result.summary else ""
            log_error(f"  {module_id}: FAILED (exit {code}){detail}")
