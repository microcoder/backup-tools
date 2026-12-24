# Архитектура backup-tools 0.8

[English](architecture.md) | **Русский**

Этот документ описывает текущую архитектуру `backup-tools` 0.8. Инструкции
по CLI, шифрованию и восстановлению см. в [help.ru.md](help.ru.md). Правила
написания кода см. в [coding-style.md](coding-style.md).

## 1. Обзор

`backup-tools` — модульный CLI для резервного копирования в Linux/Arch и
Incus.

- **Ядро:** Python-пакет `backup_tools` (Python 3.11+, только стандартная
  библиотека). Реализует CLI, TOML-конфигурацию, реестр модулей, общую
  блокировку, staging-каталоги, sudo/привилегии, обработку сигналов,
  логирование и оркестрацию.
- **Plugin API:** модули — Python-классы, наследующие `BackupModule` из
  `backup_tools.api`. Модуль может быть написан на Python или вызывать
  внешний процесс/скрипт на любом языке.
- **Официальные модули:**
  - `files`: Python-обёртка над Bash-payload для инкрементальных tar/zstd
    архивов, опционального GPG-шифрования, перепаковки в SquashFS/LUKS2,
    проверки существующих архивов и образов и операций с образами.
  - `incus`: экспорт инстансов, профилей, сетей и баз данных Incus на чистом
    Python. Не требует `jq`; резервные копии в этой версии не шифруются;
    сам `incus` — необязательная зависимость.
- **Поставка:** один Arch-пакет `backup-tools`, содержащий ядро, оба
  официальных модуля, общий `backup.toml`, документацию и systemd units.
  Личные include/exclude-списки и личная конфигурация в пакет не входят.

API модулей строится на явных метаданных класса, декорированных
action-методах, keyword-only опциях действий, неизменяемом контексте,
передаваемом через конструктор, и типизированных результатах/исключениях.
Ядро не использует `module.toml` и не обменивается с модулями по
HTTP/JSON-протоколу запросов и ответов.

## 2. CLI

Глобальные опции разбирает ядро; они указываются до команды или модуля:

```text
backup-tools [GLOBAL OPTIONS] COMMAND [ARGS...]
```

Глобальные опции:

- `--config=PATH` или `--config PATH` — явный файл конфигурации;
- `--dry-run` — показать план без изменения данных (не берёт блокировку, не
  создаёт staging и не готовит sudo; модули сообщают о планируемых
  действиях);
- `--non-interactive` — никогда не запрашивать пароль; отключить вывод
  прогресса;
- `-h`, `--help` — справка ядра/модуля/действия;
- `-v`, `--version` — версия ядра; также поддерживается
  `backup-tools version`.

Команды ядра:

- `create [--full]` — запустить все модули из `[general].modules` по порядку;
- `modules [info MODULE]` — список установленных модулей или метаданные одного
  модуля;
- `check [MODULE]` — выполнить действие `check` для включённых модулей или
  одного модуля;
- `help [MODULE [ACTION]]` — показать справку ядра, модуля или действия;
- `version` — показать версию ядра.

`doctor` — скрытый устаревший алиас `check`, выводящий предупреждение в stderr.
Зарезервированные имена команд/модулей: `create`, `modules`, `check`, `doctor`,
`help`, `version`. Идентификаторы модулей и имена действий соответствуют
`[a-z][a-z0-9-]*`.

### Вызов модуля

```text
backup-tools [GLOBAL OPTIONS] MODULE ACTION [ARGS...] [OPTIONS...]
```

- `backup-tools <module> <action>` выполняет одно действие одного модуля.
  Модулю не обязательно быть включённым в `[general].modules`. Действие
  `check` модуля вызывается только командой ядра `backup-tools check [MODULE]`;
  прямой вызов `backup-tools <module> check` и `help MODULE check`
  отклоняются, а справка модуля не показывает `check` среди прямых действий.
- Опции действия указываются после имени действия и разбираются по
  keyword-only параметрам action-метода. Неизвестные опции, отсутствие
  обязательной опции или её значения, некорректное целое значение — ошибки
  аргументов.
- Булевы опции — флаги без значения. Опции со значением принимают
  `--key=value` (предпочтительно в справке и документации) и `--key value`.
- Позиционные аргументы собираются в `args`; `--` завершает разбор опций.
- `--full` поддерживается действием `create`, только если метод `create`
  объявляет булеву опцию `full`. В `backup-tools create` опция `--full`
  передаётся только модулям, которые её поддерживают, и отклоняется, если её
  не поддерживает ни один включённый модуль.

### Коды возврата и сигналы

- `0` — успех;
- `1` — ошибка выполнения модуля, неожиданное исключение или ошибка любого
  модуля в оркестрированном `backup-tools create`;
- `2` — ошибка CLI, конфигурации, preflight, блокировки или загрузки модуля
  до начала работы; прямой вызов модуля также возвращает `2` для
  `ModuleUsageError`, `ModuleConfigError`, `ModulePreconditionError`;
- `check` (и устаревший алиас `doctor`) возвращает `0`, если все проверки
  прошли; при ошибках — `2`, если хотя бы одна проверка вернула `2`, иначе
  первый код ошибки;
- сигналы преобразуются в `128 + signal`: `SIGHUP` → `129`, `SIGINT` → `130`,
  `SIGTERM` → `143`. Коды сигналов имеют приоритет.

`files verify` и `files mount/umount/list/extract` не берут общую блокировку и
могут работать одновременно с созданием бэкапа или перепаковкой.

## 3. Ядро и API модулей

### 3.1 Ответственность ядра

Пакет ядра `src/backup_tools/` отвечает за:

- разбор аргументов CLI, справку и вывод версии (`cli.py`);
- поиск, разбор и проверку TOML-конфигурации (`config.py`);
- обнаружение модулей, проверку версии API и реестр (`modules.py`);
- публичный API модулей и метаданные действий (`api.py`);
- preflight-проверки, общую блокировку, staging-каталоги и очистку
  (`preflight.py`);
- централизованную подготовку sudo и ввод пароля (`privileges.py`);
- вызов действий в процессе ядра, преобразование сигналов и оркестрацию
  (`runner.py`);
- логирование и типы ошибок (`log.py`, `errors.py`).

Ядро не содержит логики конкретных бэкапов и не зависит от того, написан
модуль на Python или вызывает внешние команды.

### 3.2 Публичный API модулей

`src/backup_tools/api.py` экспортирует:

- `API_VERSION = 1` — поддерживаемая версия API модулей;
- `ActionSpec` — неизменяемая политика действия (`name`, `privileged`,
  `lock`);
- `ActionOption` — метаданные keyword-only опции (`name`, `param`,
  `value_type`, `default`, `required`, `flag`);
- `ModuleContext` — неизменяемый контекст одного вызова;
- `ModuleResult` — результат действия;
- `BackupModule` — базовый класс модуля;
- `action` — декоратор объявления action-метода;
- `action_options` — опции, объявленные для действия;
- исключения модуля: `ModuleUsageError`, `ModuleConfigError`,
  `ModulePreconditionError`, `ModuleError`, `ModuleInterrupted`.

#### Метаданные модуля

Класс модуля объявляет:

```python
class FilesModule(BackupModule):

    id = "files"
    version = "0.8.0"
    api_version = 1
    description = "File-level system backup"
```

`api_version` наследуется от `BackupModule` и по умолчанию равен
`API_VERSION`. Реестр проверяет идентификатор, зарезервированные имена,
версию API, непустую строку версии, тип описания и наличие хотя бы одного
действия.

#### Действия

Действиями CLI становятся только методы, явно помеченные `@action(...)`.
Методы, определённые только в базовых классах, в подклассы не копируются.
Метод модуля можно объявить так:

```python
@action
@action()
@action("list", privileged=True)
@action(privileged=True, lock=True)
```

- Имя действия по умолчанию — имя метода с заменой `_` на `-`.
- Явное имя действия должно соответствовать `[a-z][a-z0-9-]*`.
- Дубликаты имён действий в одном классе отклоняются при создании класса.
- `privileged=True` помечает действие, которому нужны права sudo.
- `lock=True` помечает действие, которому нужна общая блокировка бэкапа.
- `actions`, `privileged_actions` и `lock_actions` вычисляются автоматически
  из декораторов.

Контракт action-метода:

```python
@action(privileged=True, lock=True)
def create(
    self, args: Sequence[str], *, full: bool = False) -> ModuleResult:
    """Create a backup."""

    ...
```

- `self` — экземпляр модуля; контекст доступен как `self.context`.
- `args: Sequence[str]` получает позиционные аргументы CLI.
- Keyword-only параметры после `*` объявляют опции действия. Поддерживаемые
  типы: `bool` (флаг), `str`, `int`, `pathlib.Path`; объединения `X | None`
  с `None` сводятся к `X`. Параметр без значения по умолчанию обязателен;
  значение по умолчанию делает опцию необязательной. Для `bool` допустимы
  `bool` или `None`; для `str`, `int`, `Path` — значение своего типа или
  `None`.
- Требуется ровно один позиционный параметр (`args`). `*varargs` и
  `**kwargs` запрещены; все опции должны быть явными.
- Action-метод возвращает `ModuleResult`.

`BackupModule.__init_subclass__` собирает декорированные методы и строит
карты обработчиков, метаданных и опций. `BackupModule.run(action, args,
**options)` проверяет неизвестные/отсутствующие опции и вызывает метод. Ядро
вызывает только `run()` и не заглядывает во внутреннюю реализацию модуля.

#### Контекст и результат

`ModuleContext` — неизменяемый dataclass с полями:

- `config_path`, `config_dir`, `backup_dir`, `month`, `datetime`;
- `dry_run`, `non_interactive`, `orchestrated`, `privileged`, `lock_held`;
- `staging_dir: Path | None`;
- `module_config: Mapping[str, Any]` — секция `[modules.<id>]` TOML-файла,
  переданная как read-only отображение; ядро делает глубокую копию вложенных
  данных для каждого вызова.

`ModuleResult` содержит:

- `ok: bool = True`;
- `skipped: bool = False`;
- `summary: str = ""`;
- `artifacts: list[str]`;
- `exit_code: int = 0`.

`effective_exit_code()` возвращает `exit_code` (нормализуя `0` к `1`, если
`not ok`). Ядро также нормализует неуспешный результат с `exit_code = 0` в
`1` на границе вызова.

`BackupModule.help(action=None)` строит базовую справку из метаданных,
docstring'ов и объявленных опций. Модуль может переопределить `help()` и
вернуть собственный текст (например, `FilesModule` делегирует справку
Bash-payload).

#### Жизненный цикл

Ядро создаёт новый экземпляр модуля для каждого вызова действия:
`module_cls(context)`. Конструктор сохраняет контекст и может проверить
`module_config` (с `ModuleConfigError`); он не выполняет тяжёлую работу и
побочные эффекты. Затем ядро вызывает `instance.run(action, args, **options)`.
Переиспользование одного экземпляра с другим контекстом не поддерживается.

`ModuleContext.orchestrated` равен `True` только для `backup-tools create`;
`backup-tools create` передаёт `full` только модулям, чей `create` объявляет
эту опцию.

### 3.3 Реестр и загрузка модулей

`ModuleRegistry` загружает классы модулей через реализации `ModuleProvider`:

- `BuiltinModuleProvider` загружает встроенные официальные модули:
  - `files` из `src/modules/files/backup_tools_files.py`;
  - `incus` из `src/modules/incus/backup_tools_incus.py`.
- `PythonDirectoryProvider` загружает `*.py` из каталога (используется в
  разработке/тестах через `BACKUP_TOOLS_MODULES_DIR`).

Каждый загруженный Python-файл проверяется на наличие подклассов
`BackupModule`, определённых в этом файле. Ошибки валидации собираются и
сообщаются через `modules`, `check` или CLI. Интерфейс `ModuleProvider` —
точка расширения для альтернативных источников модулей; сейчас реализованы
только встроенный провайдер и провайдер каталога.

### 3.4 Режимы вызова и оркестрация

Есть три основных режима:

1. **Прямое действие модуля** —
   `backup-tools [GLOBAL OPTIONS] MODULE ACTION [ARGS...] [OPTIONS...]`.
   Ядро находит модуль, разбирает опции действия, загружает конфигурацию,
   выполняет preflight, готовит блокировку/staging/sudo по флагам действия,
   создаёт `ModuleContext` и вызывает действие в процессе ядра.
2. **Оркестрированный `create`** — `backup-tools [GLOBAL OPTIONS] create
   [--full]`. Ядро разрешает все ID из `[general].modules` по порядку,
   проверяет существование модуля и наличие действия `create`, один раз берёт
   общую блокировку и staging-каталог, по необходимости готовит sudo для
   привилегированных `create` и вызывает каждый модуль с
   `orchestrated=True`. `on_error = "continue"` продолжает после ошибок;
   `stop` останавливается на первом упавшем модуле. Любая не сигнальная
   ошибка модуля даёт общий код `1`.
3. **`check`** — загружает конфигурацию, разрешает включённые модули или
   указанный модуль и вызывает действие `check` без sudo и блокировки.
   Отсутствие действия `check` считается ошибкой. `doctor` — скрытый
   устаревший алиас `check`, выводящий предупреждение в stderr. Действие
   `check` остаётся частью plugin API и вызывается только этой командой ядра;
   прямой CLI-вызов и справка по `check` как действию модуля отклоняются, а
   `modules info` не показывает его среди перечисленных прямых действий.
   `modules` только читает метаданные реестра и статус конфигурации, действия
   не выполняет.

### 3.5 Ошибки и изоляция

Ожидаемые ошибки модулей выражаются исключениями API:

| Исключение | Значение | Код при прямом вызове |
|---|---|---|
| `ModuleUsageError` | неверные аргументы/опции действия | `2` |
| `ModuleConfigError` | неверная конфигурация `[modules.<id>]` | `2` |
| `ModulePreconditionError` | не выполнено предусловие | `2` |
| `ModuleError` | ошибка выполнения | `1` |
| `ModuleInterrupted(signum)` | прерывание сигналом | `128 + signum` |

Неожиданные исключения логируются с типом и сообщением; traceback выводится,
если `BACKUP_TOOLS_DEBUG` или `BACKUP_DEBUG` установлены в значение, отличное
от пустого, `0` или `false`/`False`. В оркестрированном `create` не
сигнальные ошибки модулей преобразуются в общий код `1`; коды сигналов
сохраняются. Модули выполняются в процессе ядра. Ядро устанавливает и
восстанавливает обработчики сигналов и выполняет очистку на границе вызова.

### 3.6 Официальные модули

#### `files`

`src/modules/files/backup_tools_files.py` определяет `FilesModule`, который
проверяет секцию `[modules.files]` и вызывает Bash-точку входа
`src/modules/files/bin/files` через приватный протокол окружения и файла
ответа. Bash-payload подключает помощники из `src/modules/files/lib/`:

- `common.sh` — общие помощники, конфигурация, логирование, утилиты
  GPG/tar/zstd;
- `check.sh` — проверки зависимостей, списков, GPG и keyring;
- `create.sh` — создание полных/инкрементальных месячных tar/zstd/GPG архивов
  и манифеста;
- `repack.sh` — проверка и перепаковка в SquashFS/LUKS2;
- `verify.sh` — проверка существующих манифестов, архивов и образов без
  изменения файлов;
- `image.sh` — `mount`, `umount`, `list`, `extract` для перепакованных
  образов.

Допустимые ключи `[modules.files]`: `encryption` (`"gpg"` по умолчанию или
`"none"`), `verify` (`"auto"` по умолчанию, `"always"`, `"never"`),
`include_list`, `exclude_list`, `zstd_level`, `threads`, `gpg_recipients`,
`gpg_home`. Неизвестные ключи и неверные типы отклоняет
`validate_files_config()`.

Действия:

- `check` (без privileged/lock);
- `create` (`privileged=True`, `lock=True`, опция `full`);
- `repack` (`privileged=True`, `lock=True`, необязательный `DIRECTORY`);
- `verify` (`privileged=True`, необязательный `DIRECTORY`; без lock и staging);
- `mount` (`privileged=True`, image + mountpoint или именованные опции);
- `umount` (`privileged=True`, mountpoint или `--mountpoint=`);
- `list` (`privileged=True`, image или `--image=`; реализовано `list_images`
  с `@action("list", privileged=True)`);
- `extract` (`privileged=True`, image + destination или именованные опции).

Действия `files` (изменяющие, проверочные и операции с образом) поддерживают
`--dry-run`. `create` проверяет конфигурацию и списки include/exclude и сообщает
планируемый архив без требования `sudo` и создания staging, но по-прежнему
разрешает настроенные публичные GPG-ключи. `repack` проверяет аргументы,
расположение целевого каталога и структуру манифеста без требования приватного
ключа и без проверки наличия, размера и SHA-256 архивов, не вызывая `sudo`,
`gpg`, `cryptsetup`, `tar`, `mksquashfs` и `unsquashfs`. `mount`, `umount`,
`list` и `extract` проверяют аргументы и пути образов (а для `mount`/`extract`
также назначение) и сообщают план без key bundle и приватного ключа, без
вызовов `sudo`, `mount`, `umount`, `gpg`, `cryptsetup` и `unsquashfs` и без
создания точек монтирования, каталогов назначения или mapper'ов. `verify`
сообщает планируемые проверки без `sudo`, GPG и `cryptsetup`. Dry-run не берёт
блокировку, не создаёт staging-каталог и не меняет файлы.

Python-обёртка передаёт значения контекста (backup-каталог, месяц, дату и
время, флаги dry-run/non-interactive/orchestrated/privileged/lock-held,
staging-каталог) и конфигурацию модуля в Bash-payload через переменные
окружения `BACKUP_TOOLS_*`. Bash-payload пишет JSON-ответ, по которому
обёртка формирует `ModuleResult`. Эти переменные окружения и файл ответа —
приватный контракт обёртки и payload, а не часть API ядра.

#### `incus`

`src/modules/incus/backup_tools_incus.py` определяет `IncusModule` и
вспомогательный класс `IncusBackup`. Требуются необязательная команда `incus`,
а также `tar` и `zstd`; `jq` не нужен. `[modules.incus]` принимает только
`zstd_level` (по умолчанию `10`) и `threads` (по умолчанию `0` — авто), оба
неотрицательные целые.

Действия:

- `check` — проверяет наличие `incus`, `tar`, `zstd` и конфигурацию;
- `create` (`lock=True`, без sudo) — экспортирует:
  - инстансы через `incus list` и `incus export --instance-only` в
    `containers/<name>_<datetime>.tar.gz`;
  - профили и сети через Incus query API/CLI, сохраняет JSON и упаковывает в
    `profiles_<datetime>.tar.zst` и `networks_<datetime>.tar.zst`;
  - глобальную и локальную БД через `incus admin sql ... .dump`, упаковывает в
    `database_<datetime>.tar.zst`.

Если `incus` не установлен, прямой вызов `create` завершается ошибкой; в
оркестрированном `backup-tools create` действие возвращает успешный
пропущенный результат. Резервные копии Incus в этой версии не шифруются.

## 4. Конфигурация

Конфигурация — один TOML-файл. Порядок поиска:

1. `--config=PATH` (или `--config PATH`) — явный путь;
2. переменная окружения `BACKUP_CONFIG` — явный путь;
3. `backup.toml` рядом с лаунчером/в дереве исходников (`src/backup.toml`);
4. `/etc/backup-tools/backup.toml` — путь установленного пакета.

В тестах `BACKUP_SYSTEM_CONFIG` переопределяет системный путь. Явные пути
должны существовать; путь в исходниках и системный путь проверяются по
порядку. Отсутствие конфигурации для команд, которым она нужна, — ошибка
конфигурации (код `2`).

Верхнеуровневые секции — `[general]` и `[modules]`. Отклоняются неизвестные
верхнеуровневые ключи, неизвестные ключи `[general]`, неизвестные секции
модуля внутри самого модуля, неверные типы, дубликаты ID модулей,
зарезервированные ID и неверные значения `on_error`.

Ключи `[general]`:

- `backup_dir` — обязательная непустая строка; относительный путь считается
  от каталога файла конфигурации;
- `min_free_mb` — минимальный свободный объём на диске бэкапов перед запуском
  (`1024` по умолчанию, неотрицательное целое);
- `modules` — включённые модули в порядке запуска (`["files"]` по умолчанию,
  список допустимых незарезервированных ID);
- `on_error` — `"continue"` (по умолчанию) или `"stop"`.

Пример:

```toml
[general]
backup_dir = "/mnt/backup"
min_free_mb = 2048
modules = ["files"]
on_error = "continue"

[modules.files]
include_list = "/etc/backup-tools/include_list.txt"
exclude_list = "/etc/backup-tools/exclude_list.txt"
encryption = "gpg"
verify = "auto"
gpg_recipients = ["Backup Key <backup@example.org>"]
zstd_level = 19
threads = 0

[modules.incus]
zstd_level = 10
threads = 0
```

Каждый модуль получает только своё отображение `[modules.<id>]` и проверяет
ключи/типы в конструкторе. Относительные пути внутри секции модуля считаются
от каталога конфигурации. Пакет поставляет общий `src/backup.toml` без личных
путей и списков.

## 5. Привилегии, блокировка, staging и сервисный режим

### Привилегии

- В ручном режиме ядро один раз готовит sudo для вызова с привилегированным
  действием:
  - под root sudo не готовится;
  - если sudo без пароля уже проходит проверку, он используется;
  - при `--non-interactive` запрос пароля — ошибка;
  - иначе ядро читает пароль sudo с терминала без эха (таймаут ввода 30 с),
    проверяет его через `sudo --stdin --validate` и запускает фоновый поток,
    обновляющий sudo через `sudo --non-interactive --validate` каждые 60 с,
    пока выполняется модуль.
- Модули никогда не запрашивают пароль и используют неинтерактивный sudo (или
  работают напрямую, если процесс уже под root).
- `--dry-run` полностью пропускает подготовку sudo; payload `files` в этом
  режиме также пропускает проверку зависимости `sudo`.
- `ModuleContext.privileged` и `lock_held` сообщают модулю, какие ресурсы
  подготовило ядро.
- Автоматическая настройка `NOPASSWD` в sudoers не выполняется.

### Общая блокировка и staging

- `BACKUP_DIR/.backup.lock` берётся неблокирующим эксклюзивным `flock`.
  Второй бэкап или заблокированное действие завершается ошибкой до работы
  модуля. Файл блокировки удаляется при освобождении.
- Staging-каталоги создаются в `BACKUP_DIR` как `.tmp-backup-tools-*` с
  правами `0700`. Они используются для месячного staging и удаляются в
  `finally`; после привилегированной работы очистка может использовать sudo.
- Изменяющие действия объявляют `lock=True`; проверка и операции с образами
  (`files verify`, `files mount/umount/list/extract`) блокировку не берут.
  Прямые вызовы создают staging только для `create`/`repack`; `verify` не
  создаёт staging и ничего не пишет в каталоги бэкапов. Оркестрированный
  `create` создаёт блокировку и staging один раз на весь запуск.
- `repack` и `create` используют staging и атомарную публикацию в
  Bash-payload, чтобы не оставлять частичные итоговые артефакты.

### Логи и прогресс

- INFO пишется в stdout; WARN/ERROR — в stderr.
- Цвета используются только на TTY и отключаются `NO_COLOR=1`.
- Строки прогресса показываются только на терминале и без
  `--non-interactive`.
- `--non-interactive` отключает запросы пароля и вывод прогресса.
- В dry-run модуль `files` сообщает планируемые действия и ничего не меняет.

### Systemd units

`packaging/systemd/backup-tools.service` и `backup-tools.timer` ставятся
пакетом, но не включаются автоматически:

- service: `Type=oneshot`,
  `ExecStart=/usr/bin/backup-tools --non-interactive create`,
  `Environment=NO_COLOR=1`, `Nice=10`, best-effort I/O-приоритет, без
  таймаута;
- timer: ежедневно (`OnCalendar=daily`), `RandomizedDelaySec=1h`,
  `Persistent=true`.

В сервисном режиме сервис запускается от root, поэтому пароль sudo не нужен.
Если приватные GPG-ключи лежат не в ключнице root по умолчанию, укажите
`[modules.files].gpg_home`.

## 6. Данные бэкапа, шифрование и проверка

### Структура каталогов

```text
BACKUP_DIR/
  YYYY.MM/
    files/
      manifest.txt
      backup_files_YYYY.MM.snar
      backup_files_<date-time>_full.tar.zst[.gpg]
      backup_files_<date-time>_inc.tar.zst[.gpg]
      backup_files_<date-time>_full.squashfs.luks.img   # gpg-режим после repack
      backup_files_<date-time>.luks-key.gpg             # gpg-режим после repack
      backup_files_<date-time>.luks-header              # gpg-режим после repack
      backup_files_<date-time>_full.squashfs.img        # none-режим после repack
    incus/
      containers/<name>_<date-time>.tar.gz
      profiles_<date-time>.tar.zst
      networks_<date-time>.tar.zst
      database_<date-time>.tar.zst
```

Цепочки `files` месячные: `.snar` хранит состояние инкрементов, а
`manifest.txt` начинается с метаданных `# encryption` и `# verified` и
содержит строки архивов или образов с именем файла, временем создания,
размером и SHA-256. После успешной перепаковки исходные tar-архивы и `.snar`
удаляются; при ошибке существующая цепочка и манифест остаются целы.
Резервные копии Incus хранятся отдельно в `YYYY.MM/incus/`.

### Режимы шифрования `files`

Настройки находятся в `[modules.files]`:

| Режим | Tar-архивы | Перепакованный образ | Repack/verify/mount/list/extract |
|---|---|---|---|
| `encryption = "gpg"` | `.tar.zst.gpg`, зашифрованы для всех `gpg_recipients` | `*_full.squashfs.luks.img` + `*.luks-key.gpg` + `*.luks-header` | Нужен приватный ключ хотя бы одного получателя; архивы можно создавать только с публичными ключами, если проверка пропускается |
| `encryption = "none"` | обычные `.tar.zst` | обычный `*_full.squashfs.img` | Без GPG, LUKS2 и key bundle |

Режим шифрования фиксирован для месячной цепочки/образа; для смены нужна
новая цепочка (`--full`) или новый месяц. Режим `none` не даёт шифрования и
защиты целостности сверх файловой системы/диска с `BACKUP_DIR`.

### Политики `verify`

- `auto` (по умолчанию): в режиме `gpg` проверять, если доступен приватный
  ключ получателя; иначе пропустить проверку с предупреждением и записать
  `# verified false` в манифест. В режиме `none` проверять всегда.
- `always`: в режиме `gpg` требовать приватный ключ получателя и выполнять
  полную проверку; ошибка preflight, если ключа нет.
- `never`: не проверять после создания и записать `# verified false`. В
  режиме `gpg` для `repack` приватный ключ всё равно нужен, потому что нужно
  расшифровать исходные tar-архивы.

Явное действие `backup-tools files verify [DIRECTORY]` не зависит от этих
политик. Оно работает только для чтения, не берёт блокировку и staging,
игнорирует `verify = "never"` и определяет обычный/зашифрованный режим и
ожидаемые артефакты по `manifest.txt`, а не по настроенному `encryption`. Оно
проверяет структуру манифеста (отсутствие манифеста и структурные ошибки дают
код `2`), а для каждого файла — наличие, размер и SHA-256; потоки tar
проверяются через `zstd --test`, а в режиме `gpg` ещё и расшифровкой GPG.
Обычные образы проверяются `unsquashfs -s`/`-ll`; для образов `gpg`
проверяются key bundle, UUID и резервный заголовок LUKS2, образ открывается
только для чтения и проверяется SquashFS. В обычном режиме `gpg` и
`cryptsetup` не вызываются. Слишком открытые права и временные остатки —
предупреждения. В режиме `gpg` наличие пригодного приватного ключа —
требование preflight; ошибки целостности/расшифровки дают код `1`, а
`--dry-run` показывает план без вызова sudo, GPG и `cryptsetup`.

`gpg_home` задаёт необязательный каталог `GNUPGHOME` для проверки,
расшифровки, перепаковки и доступа к образам. Публичных ключей достаточно для
создания архивов; приватный ключ хотя бы одного получателя нужен для проверки
расшифровкой, перепаковки и операций с зашифрованными образами. Для `mount`,
`list` и `extract` зашифрованного LUKS-образа нужны приватный ключ и
`cryptsetup`; обычным образам не нужны ни GPG-ключи, ни инструменты LUKS2.

## 7. Упаковка и структура исходников

### Структура исходников

```text
src/backup-tools             исполняемый Python-лаунчер
src/backup.toml              общая конфигурация для запуска из исходников
src/backup_tools/            Python-пакет ядра (backup_tools)
src/modules/files/           FilesModule + Bash-payload (bin/files, lib/*.sh)
src/modules/incus/           IncusModule (Python)
docs/                        справка, архитектура, стиль кода
tests/run_tests.sh           интеграционные тесты и тесты Python API
packaging/arch/PKGBUILD      рецепт Arch-пакета
packaging/systemd/           backup-tools.service, backup-tools.timer
```

Лаунчер в дереве исходников добавляет свой каталог в `sys.path`, поэтому
`src/backup-tools` и установленный `/usr/lib/backup-tools/backup-tools`
используют одинаковую раскладку ядра: пакет `backup_tools` лежит рядом с
лаунчером, модули — в `modules/`.

### Раскладка установленного пакета

| Назначение | Путь |
|---|---|
| Публичная команда | `/usr/bin/backup-tools` (симлинк на лаунчер) |
| Лаунчер и ядро | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Модули | `/usr/lib/backup-tools/modules/files/`, `/usr/lib/backup-tools/modules/incus/` |
| Конфигурация | `/etc/backup-tools/backup.toml` |
| Systemd units (не включены) | `/usr/lib/systemd/system/backup-tools.service`, `backup-tools.timer` |
| Справочная документация | `/usr/share/doc/backup-tools/help.md`, `help.ru.md` |
| Лицензия | `/usr/share/licenses/backup-tools/LICENSE` |

`packaging/arch/PKGBUILD` собирает пакет из закоммиченного HEAD репозитория
(`git+file://${startdir}/../..`) и устанавливает лаунчер, все файлы ядра,
обёртки/payload модулей, общую конфигурацию, systemd units, справку и
лицензию. Python — runtime-зависимость; `incus` — необязательная зависимость.
Код ядра и модулей использует только стандартную библиотеку Python.

Внешние инструменты зависят от модуля:

- `files` (режим `gpg`): `bash`, `coreutils`, `util-linux`, `tar`, `zstd`,
  `gnupg`, `sudo`, `gawk`, `findutils`, `squashfs-tools`, `cryptsetup`;
- `files` (режим `none`): те же без GPG/cryptsetup для обычных сценариев, как
  сообщает `backup-tools check files`;
- `incus`: `incus`, `tar`, `zstd`.

### CI

`.github/workflows/ci.yml` запускается на push и pull request:

- проверка синтаксиса Bash (`bash -n`) для скриптов payload и тестов;
- проверка синтаксиса Python (`compileall` для ядра/модулей, `py_compile` для
  лаунчера);
- ShellCheck (`--severity=error`, совещательная проверка с
  `continue-on-error: true`);
- полный набор интеграционных тестов (`bash tests/run_tests.sh`);
- сборка Arch-пакета в `archlinux:latest` из закоммиченного HEAD и проверка
  обязательных путей пакета и отсутствия запрещённых/личных файлов.

## 8. Тестирование

`tests/run_tests.sh` — самодостаточный набор Bash-тестов интеграции и API. Он
использует временные каталоги для данных бэкапов и конфигурации, реальные
`tar`, `zstd`, GnuPG, `cryptsetup` и `squashfs-tools`, а также локальные
заглушки для привилегированных команд (`sudo`, `mount`, `umount`) и `incus`.
Проверяются разбор CLI, валидация API модулей, загрузка плагинов, валидация
конфигурации, блокировка/staging, шифрование/проверка (включая явный
`files verify`)/перепаковка/операции с образами `files`, поведение экспорта
`incus`, ожидания упаковки и регрессии справки/документации.
