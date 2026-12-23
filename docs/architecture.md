# backup-tools 0.8 — архитектура и план рефакторинга

Рабочий документ проекта. Архитектура, CLI, конфигурация, модель шифрования
и план работ согласованы. Отметки в разделе 8 обновляются по мере работы.

## 1. Цели и рамки

- Переписываем проект в модульную архитектуру; текущая версия — `0.8.0`.
- Совместимость с монолитной версией `0.6.0` не сохраняется: старые команды,
  флаги и формат конфигурации не поддерживаются.
- Публикация на GitHub/AUR выполняется только после завершения рефакторинга.
- Ядро — Python 3.11+ (только стандартная библиотека).
- Контракт ядра с модулями — Python API (`BackupModule`, декоратор `@action`,
  constructor injection контекста). Реализация модуля может быть на Python или
  вызывать внешний процесс/скрипт на любом языке; например, `files` использует
  Bash через `subprocess` внутри Python-обёртки.
- Официальные модули первой версии: `files` (Python-обёртка + Bash payload) и
  `incus` (Python).
- Сейчас все модули входят в один системный пакет `backup-tools`. Структура
  Python-пакетов и реестра рассчитана на будущее разделение на
  `backup-tools` (ядро), `backup-tools-files` и `backup-tools-incus` без
  изменения API ядра; публикация в PyPI отложена.
- Личные списки `include_list.txt` / `exclude_list.txt` не должны попадать в
  пакет и в исходники перед публикацией. Старую историю git решено сохранить:
  секретов там нет, только пути.

## 2. CLI

Глобальные опции ядра указываются до команды/модуля, опции действия — после
имени действия. Позиционные аргументы действия идут после action.

```bash
# Глобальные опции — до модуля/команды
backup-tools --config=/etc/backup-tools/backup.toml --dry-run files create --full
backup-tools --config=/etc/backup-tools/backup.toml --dry-run files mount IMAGE MOUNTPOINT
backup-tools --dry-run files mount --image=IMAGE --mountpoint=MOUNTPOINT
backup-tools --non-interactive create

# Все включённые модули в порядке из конфигурации
backup-tools --dry-run create --full

# Конкретный модуль
backup-tools files create --full
backup-tools files repack [DIRECTORY]
backup-tools files mount IMAGE MOUNTPOINT
backup-tools files umount MOUNTPOINT
backup-tools files list IMAGE
backup-tools files extract IMAGE DEST

backup-tools incus create

# Служебные команды ядра
backup-tools --config=PATH modules
backup-tools --config=PATH modules info files
backup-tools --config=PATH doctor [MODULE]
backup-tools help
backup-tools help files
backup-tools help files create
backup-tools files --help
backup-tools files create --help
backup-tools --version
```

Правила:

- Глобальные опции (`--config`, `--dry-run`, `--non-interactive` и т.п.)
  разбирает ядро; они указываются до модуля/команды. `--dry-run` — глобальный:
  от него зависят lock, staging, sudo и поведение модулей.
- Опции действия указываются после action (`files create --full`,
  `files mount --image=... --mountpoint=...`). Ядро разбирает их по сигнатуре
  action-метода и передаёт как keyword-аргументы. Неизвестная опция — ошибка
  аргументов (код `2`).
- Опции со значением принимают `--key=value` (предпочтительно) и
  `--key value`; флаги булевых опций значения не принимают.
- Позиционные аргументы действия передаются в `args`.
- `--full` — опция действия `create`; ядро поддерживает её, если в сигнатуре
  метода `create` есть параметр `full` (см. раздел 3). Отдельного поля
  `supports_full` нет.
- `backup-tools create` — оркестратор: запускает модули из
  `[general].modules` в указанном порядке.
- `backup-tools <module> create` — запуск только одного модуля.
- `backup-tools <module> <action>` — действие конкретного модуля.
- `modules` и `doctor` — встроенные команды ядра. Они не являются обычными
  модулями, потому что работают с реестром и должны быть доступны даже при
  сломанном или отсутствующем модуле. Метаданные модулей берутся из их
  Python-классов; `doctor` вызывает действие `check` через `BackupModule.run`.
- Зарезервированные имена: `create`, `modules`, `doctor`, `help`, `version`.
  Идентификатор модуля: `[a-z][a-z0-9-]*`.
- Версию ядра выводит только `backup-tools --version`; версии модулей видны
  в `backup-tools modules`.

## 3. Ядро и модули

Архитектура модулей — Python plugin API. Ядро не читает TOML-манифесты
модулей и не создаёт для каждого вызова `request.json`/`response.json`.
Модуль — это Python-класс с явными атрибутами и методом выполнения действия;
внутри модуль сам решает, работать ли ему на Python или запускать внешний
процесс (Bash, Go, Rust и т.д.).

### 3.1. Ответственность ядра

- CLI, разбор аргументов, справка и версия.
- Загрузка и валидация `backup.toml`.
- Реестр Python-модулей: обнаружение, проверка `api_version` и явных
  атрибутов, создание нового экземпляра модуля на каждый вызов.
- Общий lock (`BACKUP_DIR/.backup.lock`) на время составного запуска.
- Каталог месяца, staging-каталоги, атомарная публикация.
- Централизованные sudo/привилегии, `--non-interactive`, прогресс и логи.
- Оркестрация порядка модулей, `on_error`, коды возврата и сигналы.
- Вызов действия модуля как Python-метода; ядро не обязано запускать модуль
  отдельным процессом и не знает, как модуль реализован внутри.
- Общие вспомогательные сервисы (по запросу модуля): GPG/шифрование,
  контрольные суммы, работа со staging.

Ядро не содержит логики конкретных бэкапов и не требует от модуля
`module.toml`, `bin/<id>` или JSON-протокола.

### 3.2. Python-контракт модуля

Базовый контракт живёт в `backup_tools.api`:

```python
@dataclass(frozen=True)
class ActionSpec:
    name: str
    privileged: bool = False
    lock: bool = False


def action(
    name: str | None = None,
    *,
    privileged: bool = False,
    lock: bool = False,
):
    ...


class BackupModule:
    id: ClassVar[str]
    version: ClassVar[str]
    api_version: ClassVar[int] = 1
    description: ClassVar[str] = ""

    # Вычисляются автоматически в __init_subclass__ по методам с @action
    actions: ClassVar[tuple[str, ...]]
    privileged_actions: ClassVar[frozenset[str]]
    lock_actions: ClassVar[frozenset[str]]

    def __init__(self, context: "ModuleContext") -> None:
        self.context = context

    def run(
        self,
        action: str,
        args: Sequence[str],
        **options: object,
    ) -> "ModuleResult":
        ...

    def help(self, action: str | None = None) -> str:
        ...
```

Контракт состоит из явных частей:

- **Метаданные класса**: `id`, `version`, `api_version = 1`, `description`.
- **Только `@action`**: действием является только метод, явно помеченный
  `@action(...)`. Префикс `action_` не используется. Действия регистрируются
  только среди методов, определённых в самом классе модуля; имя действия по
  умолчанию совпадает с именем метода (`_` заменяется на `-`), при
  необходимости имя можно задать явно: `@action("list-images")`.
- **Политика действия**: декоратор `@action(privileged=..., lock=...)`
  сохраняет `ActionSpec` и управляет только привилегиями и блокировкой.
  `actions`, `privileged_actions`, `lock_actions` не пишутся руками, а
  вычисляются из декораторов при создании класса. Дубликат имени действия —
  ошибка определения класса.
- **Сигнатура action-метода — контракт его аргументов**:
  - `args` — только позиционные аргументы действия;
  - keyword-only параметры после `*` — опции действия (`full`, `image`,
    `mountpoint`, ...), которые ядро разбирает из CLI и передаёт в
    `run(action, args, **options)`;
  - типы опций: `bool` — флаг, `str`/`int`/`Path` — опция со значением;
    значение по умолчанию делает опцию необязательной, его отсутствие —
    обязательной;
  - отдельное поле `supports_full` не нужно: наличие `full: bool = False` в
    сигнатуре `create` само означает поддержку `--full`, а новая опция
    добавляется простым добавлением параметра;
  - `**kwargs` в action-методах запрещены: список допустимых опций должен быть
    явным. Неизвестная опция или неверное значение — ошибка аргументов
    (код `2`).
- **`run(action, args, **options)`** — конкретный метод базового класса, а не
  абстрактный: он находит обработчик в вычисленной карте и вызывает
  `handler(args, **options)`. Ядро вызывает только `run()` и не заглядывает в
  реализацию action-методов.
- **Constructor injection**: `ModuleContext` создаёт ядро и передаёт в
  конструктор модуля. Новый экземпляр модуля создаётся на каждый вызов
  действия (один экземпляр — один `run()`); action-методы читают контекст через
  `self.context`. Конструктор не выполняет тяжёлую работу и побочные эффекты —
  только сохраняет контекст и при необходимости валидирует `module_config`.
  Переиспользование одного экземпляра с подменой `context` запрещено.
- **Метод `help(action=None)`** (необязательный): текст справки по модулю или
  действию. По умолчанию ядро может построить справку из метаданных и сигнатур
  действий.
- **`ModuleContext`**: неизменяемый контекст вызова — `config_path`,
  `config_dir`, `backup_dir`, `month`, `datetime`, `dry_run`, `non_interactive`,
  `orchestrated`, `privileged`, `lock_held`, `staging_dir` и секция
  `[modules.<id>]` как отображение `module_config`. Глобальные флаги
  (`dry_run`, `non_interactive`) находятся здесь, потому что нужны ядру до
  вызова; опции конкретного действия (`full` и т.п.) — нет.
- **`ModuleResult`**: `ok`, `skipped`, `summary`, `artifacts`, `exit_code`.
  `ok = false` означает ошибку выполнения; `exit_code` используется для
  одиночного вызова (`1` — ошибка выполнения, `2` — ошибка аргументов или
  конфигурации модуля). В оркестрированном `create` любая ошибка модуля даёт
  общий код `1`.

Пример модуля:

```python
class FilesModule(BackupModule):
    id = "files"
    version = "0.8.0"
    description = "File-level system backup"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:
        ...

    @action(privileged=True, lock=True)
    def create(
        self,
        args: Sequence[str],
        *,
        full: bool = False,
    ) -> ModuleResult:
        if args:
            raise ModuleUsageError("files create takes no positional arguments")
        if full:
            ...
        if self.context.dry_run:
            ...
        return self._run_bash("create", args)

    @action(privileged=True, lock=True)
    def repack(self, args: Sequence[str]) -> ModuleResult:
        ...
```

Ядро проверяет `api_version` и имена действий, но не заглядывает во
внутреннюю реализацию модуля. Общий lock и staging принадлежат ядру: модуль не
захватывает и не удаляет lock, а пишет в `BACKUP_DIR/YYYY.MM/<module>/` через
переданный staging и атомарную публикацию. Модуль не запрашивает пароль sudo
самостоятельно; ядро заранее готовит привилегии для действий из
`privileged_actions`.

```mermaid
flowchart LR
    CLI["backup-tools CLI (ядро)"] --> CFG["backup.toml"]
    CLI --> REG["ModuleRegistry"]
    CLI --> CORE["Core services:<br/>lock, staging, sudo,<br/>логи, коды возврата"]
    CORE --> CTX["ModuleContext"]
    REG -->|"v1: built-in provider<br/>позже: entry points"| FM["FilesModule<br/>(Python-обёртка)"]
    REG --> IM["IncusModule<br/>(Python)"]
    CTX -->|"constructor injection<br/>новый экземпляр на вызов"| FM
    CTX --> IM
    FM -->|"subprocess.Popen<br/>bash assets"| BASH["Bash files implementation:<br/>tar, zstd, GPG,<br/>SquashFS, LUKS2"]
    IM -->|"Python + incus CLI/API"| INCUS["Incus"]
    FM --> RES["ModuleResult"]
    IM --> RES
    RES --> CLI
```

### 3.3. Загрузка и активация модулей

- `backup.toml` остаётся единственным пользовательским конфигом. Секция
  `[general].modules` задаёт включённые модули и порядок вызова.
- В v1 официальные модули регистрируются встроенным провайдером реестра
  (`files`, `incus`). Это не мешает позже добавить отдельный
  `EntryPointModuleProvider`, который будет читать entry points из
  `pyproject.toml` установленных пакетов.
- Целевая группа entry points для будущего PyPI/раздельных пакетов:
  `backup_tools.modules.v1`. Отдельные дистрибутивы смогут объявлять:

  ```toml
  [project.entry-points."backup_tools.modules.v1"]
  files = "backup_tools_files:FilesModule"
  incus = "backup_tools_incus:IncusModule"
  ```

  После этого ядру не потребуется менять API: реестр будет получать
  классы модулей через тот же интерфейс.
- Модуль, установленный, но не включённый в `[general].modules`, можно
  вызвать явно: `backup-tools <module> create`.

```mermaid
flowchart TB
    CFG["backup.toml<br/>[general].modules: files, incus"] --> REG["ModuleRegistry"]
    REG -->|"v1: built-in provider"| BUILTIN["Официальные модули<br/>backup_tools_files<br/>backup_tools_incus"]
    REG -.->|"будущее: entry points<br/>backup_tools.modules.v1"| EXTERNAL["Отдельные Python-пакеты<br/>backup-tools-files<br/>backup-tools-incus"]
    BUILTIN --> INST["Классы BackupModule<br/>(метаданные + @action + run())"]
    EXTERNAL --> INST
    INST --> DISPATCH["Диспетчер ядра:<br/>проверить action и разобрать опции,<br/>подготовить lock/staging/sudo,<br/>создать экземпляр и вызвать run()"]
```

### 3.4. Вызовы и оркестрация

Есть три режима вызова.

1. **Один модуль напрямую**:
   `backup-tools --dry-run files create --full`. Глобальные опции
   (`--dry-run`) разбирает ядро и кладёт в `ModuleContext`; опции действия
   (`--full`) ядро разбирает по сигнатуре метода и передаёт как keyword в
   `run()`. Затем ядро готовит контекст, создаёт `FilesModule(context)` и
   вызывает `run("create", [], full=True)`.
2. **Оркестратор `backup-tools create`**: ядро берёт модули из
   `[general].modules` в заданном порядке, один раз готовит lock/staging и
   при необходимости sudo, затем для каждого модуля создаёт новый экземпляр с
   контекстом и вызывает `run("create", [], ...)`. Опции действия передаются
   только тем модулям, чей `create` объявляет соответствующий параметр.
   `on_error` управляет продолжением после ошибки.
3. **`doctor`**: ядро создаёт новый экземпляр модуля и вызывает
   `run("check", [])` у включённых модулей (или у указанного модуля) без sudo
   и без lock; `modules` только показывает метаданные из классов/реестра и не
   выполняет действия.

```mermaid
sequenceDiagram
    actor U as Пользователь
    participant CLI as CLI ядра
    participant REG as ModuleRegistry
    participant CORE as Core services
    participant M as FilesModule
    participant B as Bash payload

    U->>CLI: backup-tools files create --full
    CLI->>REG: resolve("files")
    REG-->>CLI: класс FilesModule (метаданные, @action, run)
    CLI->>CLI: validate action и разобрать опции по сигнатуре
    CLI->>CORE: preflight, lock, staging, sudo
    CORE-->>CLI: ModuleContext(dry_run, privileged, ...)
    CLI->>M: FilesModule(context)
    CLI->>M: run("create", [], full=True)
    M->>M: dispatch -> self.create(args, full=True)
    M->>B: subprocess(["bash", script, "create"], env)
    B-->>M: exit code и вывод
    M-->>CLI: ModuleResult(ok, exit_code, summary)
    CLI->>CORE: cleanup staging, lock, sudo
    CLI-->>U: exit code
```

```mermaid
sequenceDiagram
    actor U as Пользователь
    participant CORE as backup-tools create
    participant F as FilesModule
    participant I as IncusModule

    U->>CORE: backup-tools create
    CORE->>CORE: resolve modules из backup.toml
    CORE->>CORE: lock + staging + sudo (один раз)
    CORE->>F: FilesModule(context).run("create", [], ...)
    F-->>CORE: ModuleResult
    alt on_error = "stop" и ошибка
        CORE->>CORE: остановить цикл
    else continue или успех
        CORE->>I: IncusModule(context).run("create", [])
        I-->>CORE: ModuleResult
    end
    CORE->>CORE: cleanup + summary
    CORE-->>U: 0 или 1
```

При ошибке модуля в одиночном режиме ядро сохраняет его код возврата
(например, `2` для ошибки аргументов/конфигурации/предусловий модуля), а в
оркестрированном `create` преобразует любую ошибку модуля в общий код `1`.
Сигналы `SIGHUP`/`SIGINT`/`SIGTERM` дают `129`/`130`/`143` и прерывают
выполнение. `doctor` возвращает `0`, если все проверки прошли; при ошибках —
`2`, если хотя бы одна проверка вернула `2`, иначе первый код ошибки; код
сигнала имеет приоритет.

### 3.5. Официальные модули и не-Python реализации

- `files` — Python-класс `FilesModule`, который оборачивает существующую
  Bash-реализацию:
  - инкрементальные tar-цепочки, zstd, манифест;
  - опциональное шифрование и проверка (раздел 6);
  - `repack`, `mount`, `umount`, `list`, `extract`;
  - пользовательские include/exclude списки.
  Класс строит окружение для Bash из `ModuleContext`, вызывает
  `subprocess` и преобразует код возврата/вывод в `ModuleResult`. Переменные
  `BACKUP_TOOLS_*` и временные файлы для Bash — внутренний контракт
  Python-обёртки и её Bash-ассетов, а не контракт ядра: ядро про Bash и его
  переменные окружения не знает.
- `incus` — Python-класс `IncusModule`:
  - экспорт инстансов, профилей, сетей и баз через Incus API/CLI;
  - по умолчанию без шифрования;
  - не требует `jq` (JSON обрабатывается средствами Python);
  - `incus` остаётся необязательной зависимостью пакета.
- Для не-Python модулей предусмотрен опциональный адаптер `ProcessModule`,
  реализующий тот же `BackupModule`: он сам запускает внешний процесс и
  инкапсулирует любой внутренний протокол (JSON, env, файлы). Он может быть
  добавлен позже; официальным модулям v1 этот адаптер не нужен. Ядро не знает
  об этом протоколе и не заставляет все модули быть процессами.

### 3.6. Ошибки и изоляция модулей

В v1 модули выполняются **в процессе ядра**. Это осознанный выбор для
официальных модулей: ядро — единственный доверенный загрузчик, API вызывает
Python-методы напрямую, а `files` и `incus` основное время ждут внешние
процессы (`tar`, `zstd`, `gpg`, `cryptsetup`, `incus`), поэтому GIL не мешает.
Вызов внешних процессов освобождает GIL; при будущем параллельном запуске
модулей тяжёлые pure-Python вычисления можно будет вынести в отдельный процесс
через опциональный `ProcessModule` без изменения API ядра.

Ошибки модулей выражаются типизированными исключениями API:

- `ModuleUsageError` — неверные аргументы/опции действия; код `2`;
- `ModuleConfigError` — неверная секция `[modules.<id>]`; код `2`;
- `ModulePreconditionError` — не выполнены предусловия модуля; код `2`
  (в одиночном вызове) или `1` в оркестрированном `create`;
- `ModuleError` — ошибка выполнения; код `1`;
- `ModuleInterrupted(signum)` — прерывание сигналом; код `128 + signum`.

Ядро перехватывает эти исключения и не завершается traceback'ом; для
неожиданных исключений выводится понятная ошибка и код `1` (подробности — в
отладочном режиме). Ошибки конфигурации/аргументов/блокировки/preflight,
которые ядро обнаруживает до запуска модуля, всегда дают код `2`. В
оркестрированном `create` ошибка любого модуля даёт общий код `1`; `on_error`
определяет, продолжать ли остальные модули.

## 4. Конфигурация

TOML, один основной файл конфигурации (метаданные модулей в TOML больше не
описываются — они находятся в Python-классах):

- установленный пакет: `/etc/backup-tools/backup.toml`;
- запуск из исходников: `src/backup.toml`;
- явный путь: `--config=PATH` (или `--config PATH`) или `BACKUP_CONFIG`.

Пример:

```toml
[general]
backup_dir = "/mnt/backup"
min_free_mb = 2048
modules = ["files", "incus"]
on_error = "continue"   # continue | stop

[modules.files]
include_list = "include_list.txt"
exclude_list = "exclude_list.txt"
encryption = "gpg"          # gpg | none
verify = "auto"             # auto | always | never
gpg_recipients = ["Backup Key <backup@localhost>"]
# gpg_home = "/etc/backup-tools/gnupg"
zstd_level = 19
threads = 0
```

Правила:

- `[general].modules` задаёт одновременно включённые модули и порядок их
  запуска. По умолчанию — `["files"]`.
- Секция `[modules.<id>]` передаётся классу модуля как отображение
  `context.module_config`; модуль сам проверяет свои ключи и типы.
- Установленный, но не включённый модуль можно запустить явно:
  `backup-tools <module> create`.
- Относительные пути в секции модуля считаются от каталога конфигурации.
- `on_error = "continue"` — продолжать остальные модули после ошибки,
  вернуть ненулевой код и показать сводку.
- `on_error = "stop"` — остановиться на первой ошибке.
- Коды возврата: `0` — успех; `1` — ошибка одного или нескольких модулей;
  `2` — ошибка конфигурации/аргументов/предусловий/блокировки до запуска.
- Порядок модулей не заменяет корректное исключение файлов БД из `files`;
  это ответственность списков include/exclude.

## 5. Привилегии и сервисный режим

- Ручной режим: `backup-tools` запускается пользователем; ядро при
  необходимости один раз запрашивает sudo. Модули не запрашивают пароль
  самостоятельно. Интерактивный прогресс показывается только в TTY.
- Автоматический режим: systemd `backup-tools.service` + `backup-tools.timer`,
  отключённые по умолчанию. Запуск без пароля, логи в journald, прогресс-строка
  отключена (этапы и сводка пишутся в лог).
- Автоматическая настройка `NOPASSWD` sudoers не выполняется.
- Права root нужны для чтения всей системы, LUKS2 и mount; отдельный
  пользователь с capabilities не является принципиально менее
  привилегированным для `files`. В v1 не делаем отдельный привилегированный
  демон; оставляем абстракцию для возможного расширения позже.
- Для сервисного режима можно указать отдельный GPG keyring.

## 6. Шифрование, GPG и проверка (согласовано)

Решение: настройки GPG/шифрования не являются общими для всех модулей —
они относятся к конкретному модулю. `incus` по умолчанию не шифрует.
Общие вспомогательные функции GPG могут жить в ядре, но конфигурация —
в секции модуля.

Согласованная модель для `files`:

```toml
[modules.files]
encryption = "gpg"        # "gpg" | "none"; default — "gpg"
verify = "auto"           # "auto" | "always" | "never"; default — "auto"
gpg_recipients = [
  "Backup Key <backup@example.org>",
]
gpg_home = "/path/to/gnupg"  # опционально; каталог keyring
```

### 6.1. `encryption = "gpg"`

Поведение как сейчас:

- tar-архивы шифруются GPG для всех `gpg_recipients`;
- после перепаковки создаётся LUKS2-образ, ключ которого хранится в
  GPG-зашифрованном key bundle;
- для создания архива достаточно публичных ключей получателей;
- `repack` всегда требует приватный ключ хотя бы одного получателя: без него
  невозможно расшифровать исходные tar-архивы. Публичные ключи всех
  получателей при этом нужны для шифрования нового key bundle;
- для проверки расшифровкой, `mount`, `list`, `extract` (для LUKS-образа)
  нужен приватный ключ хотя бы одного получателя;
- без приватного ключа создание работает, а проверка расшифровкой
  пропускается при `verify = "auto"`; `mount`/`list`/`extract` и `repack`
  завершаются понятной ошибкой о необходимости приватного ключа.
  `verify = "never"` не отменяет требование приватного ключа для `repack`:
  он нужен для чтения исходной цепочки, а не только для проверки.

### 6.2. `encryption = "none"`

- tar-архивы: обычные `.tar.zst`, без GPG;
- после перепаковки: обычный SquashFS-образ (`.squashfs.img`) без LUKS2,
  key bundle и `.luks-header`;
- проверка выполняется без GPG: `zstd --test`, SHA-256, проверка SquashFS;
- `repack`, `mount`, `list`, `extract` не требуют GPG-ключей;
- защита данных в этом режиме обеспечивается только файловой системой/диском,
  на котором лежит `BACKUP_DIR`; это должно быть явно описано в документации.
- Режим шифрования фиксируется для цепочки/месяца; смена режима требует новой
  полной цепочки/нового месяца (модуль должен это проверять).

### 6.3. `verify`

- `auto` — если приватный ключ доступен, выполняется полная проверка
  расшифровкой; если нет — для `gpg` проверка пропускается с предупреждением и
  пометкой в манифесте, для `none` выполняется проверка без GPG.
- `always` — требовать полную проверку; при отсутствии приватного ключа в
  режиме `gpg` завершаться ошибкой.
- `never` — не выполнять проверку после создания (создание и так проверяет
  базовые предусловия).

### 6.4. Приватный ключ

GPG работает с keyring, а не с одиночным файлом ключа. Поэтому основная
настройка — `gpg_home` (каталог GNUPGHOME). Если в keyring есть приватный ключ
хотя бы одного получателя, доступны проверка/расшифровка/mount/repack.
Поддержку отдельного файла секретного ключа можно добавить только если она
реально нужна: это потребует импорта во временный keyring и отдельной
обработки passphrase/gpg-agent.

## 7. Пакет и раскладка

Основная поставка v1 — системный пакет Arch/AUR `backup-tools`, содержащий
Python-ядро и официальные модули `files` и `incus`. Системные зависимости
(`tar`, `zstd`, `gnupg`, `cryptsetup`, `squashfs-tools`, `sudo` и т.д.),
systemd units и `/etc/backup-tools/backup.toml` остаются ответственностью
системного пакета. `incus` — необязательная зависимость для модуля `incus`.

Целевая Python-структура для будущего разделения и PyPI:

```text
backup_tools            # ядро и API
backup_tools_files      # FilesModule + Bash-ассеты
backup_tools_incus      # IncusModule
```

Будущие дистрибутивы:

```text
backup-tools            # ядро
backup-tools-files      # зависит от backup-tools, регистрирует entry point files
backup-tools-incus      # зависит от backup-tools, регистрирует entry point incus
```

PyPI-поставка сейчас не реализуется. На этапе упаковки для неё будут
добавлены `pyproject.toml`, `[project.scripts]` и entry points группы
`backup_tools.modules.v1`; реестр ядра уже проектируется с интерфейсом
провайдера (встроенный сейчас, entry-point loader позже), чтобы это не
потребовало переписывать API модулей. Поиск конфигурации вынесен в отдельный
resolver ядра (`--config`, `BACKUP_CONFIG`, системный путь, путь из
исходников), поэтому добавление пользовательского пути для pip-установки
позже не затронет API модулей. Системный `/etc`, systemd units и права
доступа остаются ответственностью дистрибутивного пакета, а не требованием
ядра.

Текущая раскладка исходников:

```text
src/backup-tools             лаунчер (добавляет src/ в sys.path)
src/backup.toml              пример конфигурации для запуска из исходников
src/backup_tools/            Python-ядро и plugin API (пакет backup_tools)
src/modules/files/           FilesModule + Bash payload
src/modules/incus/           IncusModule (Python)
```

Пакет `backup_tools` лежит непосредственно в `src/` (и в
`/usr/lib/backup-tools/` после установки), без отдельного каталога `core/`;
это соответствует будущему Python-пакету `backup_tools` и упрощает установку.

Публичные пути установленного системного пакета:

```text
/usr/bin/backup-tools
/usr/lib/backup-tools/backup_tools/...
/usr/lib/backup-tools/modules/files/backup_tools_files.py
/usr/lib/backup-tools/modules/files/bin/files
/usr/lib/backup-tools/modules/files/lib/*.sh
/usr/lib/backup-tools/modules/incus/backup_tools_incus.py
/etc/backup-tools/backup.toml
/usr/share/doc/backup-tools/...
/usr/share/licenses/backup-tools/LICENSE
```

## 8. План работ

### Этап 0. Зафиксировать архитектуру
- [x] Согласовать CLI, конфигурацию, Python plugin API, привилегии,
  упаковку и порядок работ.
- [x] Подтвердить модель шифрования/GPG/проверки (раздел 6).
- [x] Утвердить новую архитектуру модулей: Python-контракт, декоратор
  `@action` без префикса `action_`, политика `ActionSpec`, опции действия по
  сигнатуре метода, constructor injection `ModuleContext`, новый экземпляр
  модуля на вызов, `ModuleResult`, опциональный `ProcessModule`, без
  `module.toml` и request/response JSON в ядре (раздел 3).
- [x] Зафиксировать план в этом документе.

### Этап 1. Ядро и Python plugin API
- [x] Прототип Python-ядра: CLI, TOML-конфигурация, lock, staging,
  sudo/привилегии, коды возврата, логи/прогресс, service mode.
- [x] API `BackupModule`/`ModuleContext`/`ModuleResult`, декоратор `@action`,
  вычисление метаданных действий и типизированные исключения.
- [x] Реестр модулей с built-in провайдером и заделом на entry-point
  провайдер для будущего PyPI.
- [x] Перевод `create`, прямых вызовов, `doctor`, `modules` и help на
  Python-классы, constructor injection и `run(action, args, **options)` с
  разбором опций по сигнатурам action-методов.
- [x] Удалить `module.toml`, `BACKUP_TOOLS_REQUEST`/`RESPONSE` и плоские
  `BACKUP_TOOLS_MODULE_CFG_*` из контракта ядра.
- [x] Юнит- и интеграционные тесты нового контракта ядра.

### Этап 2. Модуль `files`
- [x] Bash-реализация: файловый бэкап, «system» → «files», tar/zstd/GPG,
  SquashFS/LUKS2, шифрование и проверка, команды
  `create/repack/mount/umount/list/extract`.
- [x] Сохранены поведение очистки, метаданные и адаптированные
  интеграционные тесты.
- [x] Личные списки не входят в исходники и пакет.
- [x] Python-обёртка `backup_tools_files:FilesModule` поверх Bash-ассетов;
  передача `ModuleContext` в окружение Bash и преобразование результата в
  `ModuleResult`.

### Этап 3. Модуль `incus`
- [x] Python-реализация экспорта Incus без `jq`, `check`/`doctor` и тесты.
- [x] Оформить `backup_tools_incus:IncusModule` с `@action`-методами,
  `help()` и чтением `self.context`; сохранить существующую логику экспорта.

### Этап 4. Привилегии и сервисный режим
- [x] Централизованный запрос sudo в ядре.
- [x] `--non-interactive` и отключение прогресса без TTY.
- [x] Systemd unit/timer (отключённые по умолчанию).
- [x] Документация по keyring и сервисному запуску.
- [x] Адаптировать передачу `privileged`/`lock_held` через `ModuleContext`.

### Этап 5. Упаковка, документация, CI
- [x] Один PKGBUILD-прототип: ядро + `files` + `incus`.
- [x] Обновить README и help EN/RU под CLI/конфигурацию 0.8.
- [x] CI: тесты, синтаксис, сборка пакета, проверка состава.
- [x] Проверить отсутствие личных списков и персональных путей в пакете.
- [x] Обновить упаковку под Python-пакеты/обёртки модулей и документацию
  под Python plugin API; `pyproject.toml`/PyPI отложить до отдельного этапа.

### Этап 6. Публикация
- [x] Удалить `include_list.txt` / `exclude_list.txt` из рабочего дерева,
  PKGBUILD, CI и документации, если они там остаются.
- [x] Проверить `backup.toml`/примеры на личные значения.
- [x] Убедиться, что локальные значения конфигурации не закоммичены.
- [ ] Опубликовать GitHub, затем AUR. История git сохраняется по решению
  пользователя.

## 9. Решения по шифрованию и ключам (закрыто)

1. `encryption = "gpg" | "none"` и `verify = "auto" | "always" | "never"`
   согласованы.
2. Default для `files`: `encryption = "gpg"`, `verify = "auto"`.
3. Основная настройка приватного ключа — `gpg_home` (каталог GNUPGHOME);
   отдельный `gpg_secret_key_file` в v1 не делается.
4. `incus` в v1 не шифрует; архитектура позволит добавить модульное шифрование
   позже.
5. Приватный ключ не нужен для создания GPG-архива. `repack` всегда требует
   приватный ключ хотя бы одного получателя, потому что расшифровывает
   исходные tar-архивы; `verify = "never"` этого требования не отменяет.
   `mount`/`list`/`extract` зашифрованного LUKS-образа также требуют приватный
   ключ. При `verify = "auto"` отсутствие приватного ключа при создании
   приводит к пропуску проверки с предупреждением, при `verify = "always"` —
   к ошибке.
