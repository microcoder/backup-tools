# Coding style

This document defines the coding conventions for `backup-tools`. It applies to
all source files, tests, and embedded Python snippets. See
[AGENTS.md](../AGENTS.md) for repository workflow and verification commands.

## Python baseline

- Target Python 3.11+.
- The core and official modules use only the Python standard library. Do not
  add third-party runtime dependencies.
- Start every Python file with `from __future__ import annotations`.
- Base style is [PEP 8](https://peps.python.org/pep-0008/), with the documented
  project adjustments below (line length and method-signature layout).
- Use 4-space indentation, LF line endings, a final newline, and no trailing
  whitespace.
- Use double quotes for strings unless single quotes avoid escaping.
- Use `snake_case` for functions, methods, variables, and modules,
  `CapWords` for classes, `UPPER_SNAKE_CASE` for constants, and a leading `_`
  for private helpers. Follow [PEP 8](https://peps.python.org/pep-0008/).

## Type annotations

Type annotations are mandatory for:

- every explicit function and method parameter (`self` and `cls` are implicit
  and do not need annotations) and every return type (write `-> None`
  explicitly);
- all dataclass fields;
- public instance attributes of helper/state classes. Module metadata
  attributes (`id`, `version`, `api_version`, `description`) inherit their
  annotations from `BackupModule`.

Annotate local variables when the type is not obvious from the initializer or
when it improves readability.

Use modern typing syntax:

- Built-in generic types: `list[str]`, `dict[str, Any]`, `tuple[str, ...]`,
  `set[int]` instead of `typing.List`, `typing.Dict`, `typing.Tuple`,
  `typing.Set` ([PEP 585](https://peps.python.org/pep-0585/)).
- Union types with `|`: `str | None`, `Path | str` instead of `Optional[...]`
  and `Union[...]` ([PEP 604](https://peps.python.org/pep-0604/)).
- Abstract collection interfaces from `collections.abc` in parameter and return
  annotations: `Sequence`, `Mapping`, `Callable`, `Iterable`, `Iterator`.
  Use concrete built-ins (`list`, `dict`, etc.) for constructed values and
  where mutation is part of the contract.
- Import from `typing` only for special forms such as `Any`, `ClassVar`,
  `TypeVar`, `overload`, `TextIO`, `Protocol`, `Literal`, `Self`, or
  `TypedDict`.
- Use `Any` only at dynamic boundaries such as parsed TOML/JSON data; prefer
  `object` or a specific type elsewhere.
- Because Python 3.11 is the minimum, do not use Python 3.12+ syntax such as
  PEP 695 `type Alias = ...` statements or generic class parameter lists. Use
  `TypeVar` / `TypeAlias` where needed.

Follow [PEP 484](https://peps.python.org/pep-0484/) and
[PEP 526](https://peps.python.org/pep-0526/); use [PEP 544](https://peps.python.org/pep-0544/),
[PEP 586](https://peps.python.org/pep-0586/), [PEP 673](https://peps.python.org/pep-0673/),
and [PEP 675](https://peps.python.org/pep-0675/) when those tools fit the
problem.

Use `@dataclass` for structured records. Prefer `frozen=True` for immutable
values, and `field(default_factory=...)` for mutable defaults.

## Method and function signatures

These rules are mandatory for `def` and `async def` definitions.

- Preferred line length is **110 characters** from the start of the line,
  including indentation. The hard maximum is **120 characters**.
- If keeping the final parameter on its current line makes the line 111–120
  characters long, it may stay there. If it would exceed 120, wrap parameters
  onto continuation lines (indented 4 spaces from the `def`/`async def` line).
- The closing `)` and return annotation (`-> ReturnType:`) must **not** be
  moved to a separate line. Keep them on the same line as the last parameter.
- Multiple parameters may share a continuation line when they fit within the
  length limits.
- If a parameter would have an inline comment on the same line, move that
  parameter to a new line.
- The 110/120-character limit applies to the entire physical line, including
  the closing `)` and return annotation.

For every implemented function or method, separate the signature from the
implementation with one blank line:

- If the body starts with a docstring or a comment directly after the
  signature, keep the docstring/comment immediately after the signature and
  insert one blank line after it, before the code.
- Do not add this blank line to one-line definitions or bodyless/abstract
  stubs whose body is only `pass`, `...`, or `raise NotImplementedError`.

Example with no docstring:

```python
    def extract(
        self, args: Sequence[str], *, image: str | None = None,
        destination: Path | None = None, overwrite: bool = False) -> ModuleResult:

        payload_args = self._two_arguments(...)
        return self._run_bash("extract", payload_args)
```

Example with a docstring:

```python
    def extract(
        self, args: Sequence[str], *, image: str | None = None,
        destination: Path | None = None, overwrite: bool = False) -> ModuleResult:
        """Extract an image into DEST."""

        payload_args = self._two_arguments(...)
        return self._run_bash("extract", payload_args)
```

Do not use an automatic formatter that moves the closing signature
parenthesis/return annotation onto its own line; no such formatter is
configured for this repository.

## Wrapping other code

For code other than `def` / `async def` signatures, the same 110-character
target and 120-character tolerated maximum apply as **recommendations**, not
hard rules. Readability takes precedence.

- Inline conditional expressions (`A if CONDITION else B`) must always stay on
  one line, as `XXXX if YYYY else ZZZZ`, even when the line exceeds the 110/120
  character limits. Do not split them before or after `if` / `else`, and do not
  parenthesize them just to break the line. This includes nested/chained
  conditional expressions and conditional expressions inside comprehensions or
  calls.
- If a statement, call, or collection exceeds the limit (including any inline
  comment), split arguments/elements one per line with a trailing comma and put
  the closing bracket on its own line.
- Use 4-space continuation indentation; do not align continuations to an
  opening parenthesis.
- You may leave a longer line when wrapping would make it less readable (for
  example long log messages, URLs, simple expressions, or inline conditional
  expressions).

Inline conditional expressions (always one line, even beyond the limits):

```python
artifacts = [str(item) for item in artifacts_raw] if isinstance(artifacts_raw, list) else []
exit_code = returncode if returncode > 0 else 1
```

Wrapping a long call:

```python
result = subprocess.run(
    command,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
    text=True,
    env=env,
    check=False,
)
```

## Imports, naming, and documentation

- Import order: `from __future__ import annotations`, standard library
  imports, then local/project imports. Alphabetize within each group when
  practical. Do not use wildcard imports.
- Keep imports at the top of the file; use a local import only to break a real
  circular dependency.
- Use double quotes consistently and trailing commas in multiline collections
  and calls.
- Action methods must not shadow built-ins in a confusing way (for example, use
  `list_images` with `@action("list")` instead of naming the method `list`).
- Write docstrings for modules, classes, and public functions according to
  [PEP 257](https://peps.python.org/pep-0257/). Use concise English docstrings.
- Write source comments and docstrings in English. Explain *why*, not *what*,
  and keep comments up to date.
- Keep user-facing documentation synchronized: `README.md` / `README.ru.md`,
  `docs/help.md` / `docs/help.ru.md`, `docs/architecture.md` /
  `docs/architecture.ru.md`, and this file's linked summaries.
- `AGENTS.md` is an English, current-state quick-start for AI agents. It should
  link to detailed docs rather than duplicate them, and it must not become a
  changelog.

## Errors, subprocesses, and resources

- Raise project-defined exceptions for expected failures:
  `ModuleUsageError`, `ModuleConfigError`, `ModulePreconditionError`,
  `ModuleError`, and `ModuleInterrupted`.
- Preserve exception context with `raise ... from exc` when translating errors.
- Do not use bare `except:` or silently swallow exceptions. Catch specific
  exceptions, and use `finally` or context managers for cleanup.
- Do not use `assert` for validating runtime inputs; use explicit checks and
  appropriate exceptions.
- For external commands:
  - pass an argument list, never `shell=True`;
  - set `check=False` explicitly when inspecting the return code;
  - set `stdin=subprocess.DEVNULL` for non-interactive commands;
  - pass `env` explicitly when a controlled environment is required;
  - do not include secrets in argv or logs.
- Use `pathlib.Path` for filesystem paths in Python. Use `with` for file
  handles and clean up temporary files/directories reliably.
- Never log or commit secrets, tokens, private keys, or personal configuration.

## Bash and shell scripts

- Start executable scripts with `#!/usr/bin/env bash`; entry points use
  `set -Eeuo pipefail` and `umask 077` when creating files.
- Quote parameter expansions and command substitutions. Prefer arrays over
  word-splitting strings; prefer `[[ ... ]]` over `[ ... ]`.
- Declare function-local variables with `local`; use `UPPER_SNAKE_CASE` for
  module-level state in sourced libraries.
- Use the existing error helpers (`die`, `die_usage`, `die_preflight`) and
  `write_response` conventions in the `files` payload.
- Avoid `eval`. Clean up temporary artifacts with traps or the existing
  `finally`/cleanup patterns.
- Keep scripts free of ShellCheck errors, and run `bash -n` on changed scripts.
- Prefer Python for new logic outside the existing Bash `files` payload.

## Workflow and commits

- Use plain English imperative commit messages, for example `Add ...` or
  `Fix ...`. Do not use prefixes such as `feat:` / `fix:` (Conventional
  Commits) unless the project explicitly adopts them.
- After every local commit, remind the user to push from the host machine.
- Update tests and documentation with code changes. Run the verification
  commands listed in [AGENTS.md](../AGENTS.md) before committing.
