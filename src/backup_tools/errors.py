"""Common exception types for the backup-tools core and module API."""

from __future__ import annotations


class BackupToolsError(Exception):
    """Base error for expected failures reported to the user."""


class UsageError(BackupToolsError):
    """Invalid command line usage."""


class ConfigError(BackupToolsError):
    """Missing, unreadable or invalid configuration."""


class PreflightError(BackupToolsError):
    """Precondition or configuration error detected before module work."""


class ModuleLoadError(BackupToolsError):
    """Module registry or plugin loading error."""


class ModuleUsageError(BackupToolsError):
    """Invalid arguments or options for a module action (exit code 2)."""


class ModuleConfigError(BackupToolsError):
    """Invalid [modules.<id>] configuration (exit code 2)."""


class ModulePreconditionError(BackupToolsError):
    """Module precondition failed before work started (exit code 2)."""


class ModuleError(BackupToolsError):
    """Module action failed during execution (exit code 1)."""


class ModuleInterrupted(BackupToolsError):
    """Module execution was interrupted by a signal."""

    def __init__(self, signum: int) -> None:

        super().__init__(f"interrupted by signal {signum}")
        self.signum: int = signum

    @property
    def exit_code(self) -> int:

        return 128 + self.signum
