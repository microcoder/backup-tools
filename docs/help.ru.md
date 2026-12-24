# backup-tools — резервное копирование и восстановление

[English](help.md) | **Русский**

## Назначение и состав

`backup-tools` 0.8 — модульный инструмент резервного копирования. Ядро на
Python 3.11+ (только стандартная библиотека) реализует CLI, конфигурацию,
реестр модулей, блокировку, staging-каталоги, привилегии и оркестрацию.
Функциональность вынесена в модули, реализующие Python plugin API
(`BackupModule`); модуль может быть написан на Python или вызывать внешние
процессы и скрипты на любом языке.

Проект содержит:

- `backup-tools` — общедоступный лаунчер и Python-ядро;
- модуль `files` (Python-обёртка над Bash-реализацией) — файловый системный
  бэкап, месячные tar-цепочки,
  опциональное GPG-шифрование, перепаковка в SquashFS/LUKS2, проверка
  существующих архивов и образов и операции с образом;
- модуль `incus` (Python) — резервное копирование инстансов, профилей, сетей и
  баз данных Incus без `jq` (в версии 1 без шифрования);
- один TOML-файл конфигурации `backup.toml`;
- systemd units `backup-tools.service` и `backup-tools.timer` для
  автоматического запуска;
- `docs/help.md` и `docs/help.ru.md` — эта справка на английском и русском.

### Установленный пакет

Пакет `backup-tools` устанавливает одну общедоступную команду
`/usr/bin/backup-tools` (симлинк на лаунчер в `/usr/lib/backup-tools/`).

| Назначение | Путь |
|---|---|
| Команда | `/usr/bin/backup-tools` |
| Лаунчер и ядро | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Модули | `/usr/lib/backup-tools/modules/files/`, `/usr/lib/backup-tools/modules/incus/` |
| Конфигурация | `/etc/backup-tools/backup.toml` |
| Systemd units (не включены по умолчанию) | `/usr/lib/systemd/system/backup-tools.service`, `/usr/lib/systemd/system/backup-tools.timer` |
| Полная справка (EN) | `/usr/share/doc/backup-tools/help.md` |
| Полная справка (RU) | `/usr/share/doc/backup-tools/help.ru.md` |

Пакет не содержит личных списков include/exclude. Создайте
`/etc/backup-tools/include_list.txt` и
`/etc/backup-tools/exclude_list.txt` либо укажите в конфигурации свои файлы.

```bash
backup-tools --version
backup-tools --help
backup-tools modules
backup-tools check
backup-tools --dry-run create
less /usr/share/doc/backup-tools/help.md
less /usr/share/doc/backup-tools/help.ru.md
```

### Запуск из исходников

Структура исходников:

```
src/backup-tools             Python-лаунчер
src/backup.toml              пример/конфигурация для исходников
src/backup_tools/            Python-ядро
src/modules/files/           модуль files (Python-обёртка + Bash payload)
src/modules/incus/           модуль incus (Python)
docs/                        help (EN/RU), architecture (EN/RU), coding-style.md
tests/run_tests.sh           набор интеграционных тестов
packaging/arch/PKGBUILD      рецепт пакета Arch Linux
packaging/systemd/           service и timer
```

Запуск из `src/`:

```bash
cd /path/to/backup-tools/src
./backup-tools --version
./backup-tools --dry-run files create
./backup-tools help files create
```

При запуске из `src/` автоматически используется `src/backup.toml`. Укажите
другой файл через `--config=PATH` или `BACKUP_CONFIG=/path/to/backup.toml`. В
примерах ниже используется установленная команда; при запуске из исходников
перейдите в `src/` и используйте `./backup-tools`.

## Требования и доступ

### Пакеты

Обязательные пакеты: `python` (3.11 или новее), `bash`, `coreutils`,
`util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`, `findutils`,
`squashfs-tools` и `cryptsetup`. `findmnt` из `util-linux` используется для
проверки точки монтирования.

Необязательный пакет: `incus` для модуля `incus`. `jq` не требуется — модуль
`incus` разбирает JSON стандартной библиотекой Python.

Модуль `files` в режиме `encryption = "none"` не использует GPG и
`cryptsetup` для архивов, перепаковки и работы с образом, однако `cryptsetup`
остаётся зависимостью пакета для режима `gpg` по умолчанию. В режиме `gpg`
используются `gpg` и `cryptsetup`.

### Хранилище резервных копий

Перед `create` ядро проверяет, что `backup_dir` не находится на корневой
файловой системе (диск резервных копий должен быть смонтирован) и что на нём
достаточно свободного места согласно `min_free_mb`. Также проверяется, что
ближайший существующий предок `backup_dir` является каталогом и доступен для
записи.

Для тестов и нестандартных конфигураций проверку точки монтирования можно
отключить переменной `BACKUP_SKIP_MOUNT_CHECK=1`. Проверка свободного места
пропускается при `min_free_mb = 0`.

Общая блокировка `BACKUP_DIR/.backup.lock` запрещает одновременные `create` и
`repack` для всех модулей. Команды `backup-tools check`, `backup-tools files
verify` и `backup-tools files mount/umount/list/extract` блокировку не берут и
могут работать во время создания или перепаковки резервных копий.

## Шифрование, GPG-ключи и проверка

Настройки GPG и шифрования относятся к секции модуля, а не к `[general]`.
Резервные копии `incus` в версии 1 не шифруются. Для `files`:

```toml
[modules.files]
encryption = "gpg"          # "gpg" (по умолчанию) | "none"
verify = "auto"             # "auto" (по умолчанию) | "always" | "never"
gpg_recipients = [
  "Backup Key <backup@example.org>",
]
# gpg_home = "/path/to/gnupg"   # необязательный keyring GNUPGHOME
```

`gpg_recipients` принимает UID, идентификаторы ключей или полные отпечатки. Для
шифрования нужны публичные ключи всех получателей. Дубликаты разрешённых
ключей пропускаются с предупреждением. Если единственный настроенный
получатель — встроенная заготовка `Backup Key <backup@localhost>` и ключа нет,
интерактивный `create` предлагает его создать; для других отсутствующих ключей
выводится ошибка.

### Режимы

| | `encryption = "gpg"` | `encryption = "none"` |
|---|---|---|
| Tar-архивы | `backup_files_<дата-время>_full.tar.zst.gpg`, `..._inc.tar.zst.gpg` | `backup_files_<дата-время>_full.tar.zst`, `..._inc.tar.zst` |
| Образ после перепаковки | `backup_files_<дата-время>_full.squashfs.luks.img` + `backup_files_<дата-время>.luks-key.gpg` и `.luks-header` | `backup_files_<дата-время>_full.squashfs.img` |
| Создание архивов | Публичные ключи всех получателей; приватный ключ хотя бы одного для проверки, если она не пропущена | GPG-ключи не нужны |
| Repack | Нужен приватный ключ хотя бы одного получателя для расшифровки исходных архивов; публичные ключи всех получателей для нового key bundle | GPG-ключи не нужны |
| Verify/mount/list/extract/umount | Нужен приватный ключ хотя бы одного получателя для расшифровки архивов/key bundle | Без GPG и LUKS2 |
| Проверка | Расшифровка + `zstd --test`; расшифровка key bundle, проверка UUID/заголовка LUKS2, открытие только для чтения, проверка SquashFS | `zstd --test`, SHA-256, проверка SquashFS |

В режиме `none` нет шифрования и контейнера LUKS2: данные защищены только
файловой системой и диском, где расположен `BACKUP_DIR`. Не используйте `none`
для недоверенного хранилища.

Режим шифрования записывается в `manifest.txt`. Несовпадение конфигурации с
существующей месячной цепочкой или образом отклоняется; для смены режима
начните новую полную цепочку (`--full`) или используйте новый месяц.

### Политики проверки

`verify` управляет проверкой после создания для `files`:

- `auto` (по умолчанию) — в режиме `gpg`, если доступен приватный ключ хотя бы
  одного получателя, расшифровать и проверить архив/образ и записать
  `# verified	true`. Если приватного ключа нет, пропустить проверку с
  предупреждением и записать `# verified	false`; создание архива при этом
  успешно, поскольку для шифрования нужны только публичные ключи. В режиме
  `none` проверка всегда выполняется без GPG и записывает `true`.
- `always` — в режиме `gpg` требовать приватный ключ получателя и выполнять
  полную проверку. Без приватного ключа `create` завершается preflight-ошибкой
  с кодом 2, а `backup-tools check files` сообщает об ошибке.
- `never` — пропускать проверку после создания и записывать `# verified	false`.
  В режиме `gpg` значение `verify = "never"` **не отменяет** требование
  приватного ключа при `repack`: для перепаковки необходимо расшифровать
  исходные tar-архивы независимо от того, проверяется ли новый образ.

`files repack` принимает те же значения `verify`. В режиме `gpg` исходные
архивы всегда расшифровываются приватным ключом; при `verify = "never"`
пропускается расшифровка/монтирование нового key bundle для проверки (сам
LUKS-ключ всё равно проверяется на образе). В режиме `none` значение
`verify = "never"` пропускает этап проверки SquashFS.

Явная команда `backup-tools files verify [DIRECTORY]` не зависит от политики
`verify` после создания: она выполняется всегда, в том числе при
`verify = "never"`, и определяет режим шифрования по `manifest.txt`, а не по
настроенному значению `encryption` (см.
[Проверка существующих резервных копий](#проверка-существующих-резервных-копий)).

`backup-tools check files` запускает действие `check` модуля и проверяет
зависимости, списки include/exclude, настроенных получателей и keyring. В
режиме `gpg` с `verify = "never"` проверка проходит без приватного ключа и
предупреждает, что проверка и доступ к зашифрованному образу недоступны. При
`verify = "always"` отсутствие приватного ключа является ошибкой.

### Keyring для приватного ключа

GPG работает с keyring, а не с отдельным файлом ключа. Для выбора keyring
используйте `gpg_home` (каталог GNUPGHOME) для `files`. В версии 1 это основной
способ указать приватные ключи; относительные пути считаются от каталога
конфигурации. Если `gpg_home` не задан, используется keyring GnuPG по умолчанию
для текущего пользователя (для systemd-сервиса — keyring root).

Публичный ключ не защищён паролем. GnuPG запрашивает парольную фразу только при
использовании приватного ключа (расшифровка или проверка). `gpg-agent` кэширует
успешную парольную фразу согласно настройкам кэша. Во время перепаковки пароль
может понадобиться для расшифровки исходных архивов и повторно для проверки
нового key bundle, если кэш агента истёк.

```bash
# Показать ключи и отпечатки:
gpg --list-secret-keys --keyid-format long "Backup Key <backup@example.org>"

# Создать ключ вручную (GnuPG спросит парольную фразу):
gpg --quick-generate-key "Backup Key <backup@example.org>" rsa4096 encr 0

# Импортировать публичный ключ второго получателя:
gpg --import recovery-public.asc
```

## sudo, неинтерактивный режим и systemd

### Ручной режим

Для привилегированных действий модуля (`files create`, `repack`, `verify`,
`mount`, `umount`, `list`, `extract`) ядро один раз получает права sudo перед
вызовом модуля в обычном (не dry-run) режиме. Сначала проверяется sudo без
пароля; иначе ядро один раз запрашивает пароль sudo и проверяет его. Фоновый
поток поддерживает sudo timestamp свежим, пока работает модуль. Модули вызывают
sudo неинтерактивно (`sudo --non-interactive`) и никогда не запрашивают пароль
сами. Запрос пароля появляется до проверки аргументов/путей внутри модуля. При
`--dry-run` ядро пропускает подготовку sudo и не запрашивает пароль для всех
действий модулей, включая `files create`; payload `files` в этом режиме также
не требует наличия `sudo` в `PATH`.

Если инструмент запущен от root, sudo не требуется. Строка прогресса
показывается только если stderr является TTY и включён интерактивный режим.
`NO_COLOR=1` отключает ANSI-цвета.

### Неинтерактивный режим

`backup-tools --non-interactive КОМАНДА` (глобальная опция перед командой)
никогда не запрашивает пароль и отключает строки прогресса. Если учётные данные
sudo не кэшированы и sudo без пароля
недоступно, ядро завершается до запуска модулей с кодом 2 и сообщением
`sudo requires a password, but non-interactive mode is enabled`. Dry-run никогда
не запрашивает sudo.

### Автоматический сервисный режим

Пакет предоставляет systemd unit и timer, отключённые по умолчанию. Сервис
запускается от root:

```ini
ExecStart=/usr/bin/backup-tools --non-interactive create
Environment=NO_COLOR=1
```

Включите timer вручную:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now backup-tools.timer
systemctl status backup-tools.timer
journalctl -u backup-tools.service
```

Timer запускается ежедневно со случайной задержкой и `Persistent=true`.
Поскольку сервис работает от root, пароль sudo и настройка `NOPASSWD` не
нужны. Автоматическая настройка `NOPASSWD` в sudoers никогда не выполняется.
Если приватные GPG-ключи находятся не в keyring root по умолчанию, задайте
`gpg_home` в `[modules.files]`.

## Конфигурация

Постоянные настройки хранятся в одном TOML-файле. Порядок поиска:

1. `--config=PATH`;
2. переменная окружения `BACKUP_CONFIG`;
3. `backup.toml` рядом со скриптами (при запуске из исходников);
4. `/etc/backup-tools/backup.toml` (установленный пакет).

Явные пути `--config` и `BACKUP_CONFIG` должны существовать. Для тестов и
альтернативных установок переменная `BACKUP_SYSTEM_CONFIG` переопределяет
только системный путь на шаге 4.

Относительные пути в `[general]` и секциях модулей считаются от каталога
активного файла конфигурации. Неизвестные ключи верхнего уровня и `[general]`,
неверные типы, зарезервированные имена модулей, дубликаты модулей и неверные
значения `on_error` отклоняются до запуска модулей. Секции конфигурации модулей
передаются модулю, который также отклоняет неизвестные ключи.

Пример `backup.toml`:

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
gpg_recipients = [
  "Backup Key <backup@example.org>",
]
# gpg_home = "/etc/backup-tools/gnupg"
zstd_level = 19
threads = 0

[modules.incus]
zstd_level = 10
threads = 0
```

`[general]`:

- `backup_dir` (обязательно) — корень хранилища резервных копий;
- `min_free_mb` (по умолчанию `1024`) — минимальный свободный объём в MiB на
  файловой системе резервных копий перед `create`;
- `modules` (по умолчанию `["files"]`) — включённые модули и порядок их запуска;
- `on_error` (`"continue"` по умолчанию или `"stop"`) — поведение
  `backup-tools create` после ошибки модуля.

`[modules.files]`:

- `include_list` — путь к списку include (по умолчанию `include_list.txt`,
  относительно каталога конфигурации);
- `exclude_list` — путь к списку exclude (по умолчанию `exclude_list.txt`);
- `encryption` — `"gpg"` (по умолчанию) или `"none"`;
- `verify` — `"auto"` (по умолчанию), `"always"` или `"never"`;
- `gpg_recipients` — список получателей (обязателен в режиме `gpg`);
- `gpg_home` — необязательный каталог GNUPGHOME;
- `zstd_level` — неотрицательное целое (по умолчанию `19`);
- `threads` — неотрицательное целое, `0` = автоматически (по умолчанию `0`).

`[modules.incus]`:

- `zstd_level` — неотрицательное целое (по умолчанию `10`);
- `threads` — неотрицательное целое, `0` = автоматически (по умолчанию `0`).

Формат списков include/exclude: по одному пути или shell-шаблону в строке;
пустые строки и строки, начинающиеся с `#`, игнорируются. Несуществующие
буквальные пути и шаблоны без совпадений пропускаются с предупреждением. Если
после фильтрации не осталось ни одного include-пути, бэкап завершается ошибкой.
Шаблоны exclude передаются в `--exclude-from` GNU tar.

## Интерфейс командной строки

Модуль — команда первого уровня:

```bash
backup-tools [ГЛОБАЛЬНЫЕ ОПЦИИ] КОМАНДА [АРГУМЕНТЫ...]
```

Глобальные опции (до команды): `--config=PATH`, `--dry-run`,
`--non-interactive`, `-h/--help`, `-v/--version`. Опции действия идут после
имени действия и выводятся из сигнатуры метода действия. Опции со значением
принимают `--key=value` (предпочтительно) и `--key value`; булевы флаги
значения не принимают.

Служебные команды ядра (встроены в ядро, не являются модулями):

| Команда | Действие |
|---|---|
| `backup-tools create [--full]` | Запуск включённых модулей из `[general].modules` по порядку |
| `backup-tools modules [info MODULE]` | Список установленных модулей или метаданные и состояние одного модуля |
| `backup-tools check [MODULE]` | Запуск действия `check` для включённых модулей или одного модуля |
| `backup-tools help [MODULE [ACTION]]` | Справка по ядру, модулю или действию |
| `backup-tools version`, `--version`, `-v` | Версия ядра (`0.8.0`) |

`backup-tools doctor` — скрытый устаревший алиас `backup-tools check`; он
выводит предупреждение в stderr. Действия `check` модулей вызываются только
через команду ядра `backup-tools check [MODULE]`: прямой вызов и справка по
`check` как действию модуля отклоняются, а справка модулей и `modules info` не
показывают `check` среди перечисленных действий.

Команды модулей:

```bash
backup-tools files create [--full]
backup-tools --dry-run files create [--full]
backup-tools files repack [DIRECTORY]
backup-tools --dry-run files repack [DIRECTORY]
backup-tools files verify [DIRECTORY]
backup-tools --dry-run files verify [DIRECTORY]
backup-tools files mount IMAGE MOUNTPOINT
backup-tools files umount MOUNTPOINT
backup-tools files list IMAGE
backup-tools files extract IMAGE DEST
backup-tools files extract --image=IMAGE --destination=DEST
backup-tools --dry-run files mount --image=IMAGE --mountpoint=MOUNTPOINT
backup-tools --dry-run files umount --mountpoint=MOUNTPOINT
backup-tools --dry-run files list --image=IMAGE
backup-tools --dry-run files extract --image=IMAGE --destination=DEST

backup-tools incus create
backup-tools --dry-run incus create
```

`--dry-run` — глобальная опция, она указывается до модуля/команды; `--full` —
опция действия `create`. Dry-run пропускает общую блокировку, staging-каталог
и подготовку sudo, а действия модулей сообщают план работы без изменения
файлов резервных копий. `create --dry-run` не требует `sudo`; dry-run `repack`
в режиме `gpg` не требует приватного ключа, а dry-run действий с образом не
требует key bundle или приватного ключа.

`backup-tools create` запускает модули из `[general].modules` в заданном
порядке, удерживая общую блокировку и один общий staging-каталог. `--full`
передаётся только модулям, чей action `create` объявляет опцию `full`
(`files`); если ни один включённый модуль не поддерживает его, команда
завершается с кодом 2 до запуска. Если `incus` установлен, но не включён,
запустите его явно: `backup-tools incus create`.

`backup-tools <модуль> create` запускает только этот модуль. Глобальные опции
передаются в неизменяемом `ModuleContext`; опции действия разбираются по
сигнатуре метода и передаются как keyword-аргументы. Для действий одного
модуля код возврата модуля передаётся напрямую (`1` — ошибка выполнения, `2` —
ошибка аргументов/конфигурации/предусловий). Для оркестрированного
`backup-tools create` любая ошибка модуля (включая ошибку предусловий,
аргументов или конфигурации модуля) даёт общий код 1, а `on_error` определяет,
будут ли запущены следующие модули. Прерывание сигналом останавливает запуск и
передаётся как `129` (`SIGHUP`), `130` (`SIGINT`) или `143` (`SIGTERM`).

Коды возврата:

- `0` — успех;
- `1` — одна или несколько ошибок модулей во время выполнения либо любая
  ошибка модуля в оркестрированном `backup-tools create`;
- `2` — ошибка конфигурации/аргументов/предусловий/блокировки/загрузки модуля
  до запуска модулей либо `ModuleUsageError`, `ModuleConfigError`,
  `ModulePreconditionError` при прямом вызове действия модуля;
- `backup-tools check` возвращает 0, если все проверки прошли; при ошибках —
  2, если хотя бы одна проверка вернула 2, иначе первый код ошибки; код
  сигнала имеет приоритет.

`backup-tools help MODULE BADACTION` и `backup-tools MODULE help BADACTION`
проверяют действие в ядре и завершаются с кодом 2 для неизвестного действия.

### Кратко о контракте модуля

Модули используют Python plugin API из `backup_tools.api`. Модуль — подкласс
`BackupModule` с метаданными класса `id`, `version`, `api_version = 1` и
`description`. Действиями являются только методы, помеченные `@action` и
определённые непосредственно в классе модуля; имя действия по умолчанию — имя
метода с заменой `_` на `-` (можно задать явно: `@action("name")`).
`@action(privileged=True, lock=True)` задаёт политику действия, а `actions`,
`privileged_actions` и `lock_actions` вычисляются автоматически. Идентификатор
модуля соответствует `[a-z][a-z0-9-]*`; `create`, `modules`, `check`, `doctor`,
`help` и `version` зарезервированы (`doctor` остаётся зарезервированным, пока
существует устаревший алиас).

Метод действия имеет вид `(self, args, *, option: type = default)`. `args`
получает позиционные аргументы; keyword-only параметры — опции действия типов
`bool`, `str`, `int` или `pathlib.Path` (допускается `T | None`). Отсутствие
значения по умолчанию делает опцию обязательной; `**kwargs` запрещён. Ядро
разбирает опции CLI по этой сигнатуре; неизвестные, отсутствующие или
неверные опции дают код 2. Например:

```python
class ExampleModule(BackupModule):
    id = "example"
    version = "0.8.0"
    description = "Example module"

    @action()
    def check(self, args: Sequence[str]) -> ModuleResult:
        return ModuleResult(ok=True, summary="ok")

    @action(privileged=True, lock=True)
    def create(self, args: Sequence[str], *, full: bool = False) -> ModuleResult:
        if args:
            raise ModuleUsageError("create takes no positional arguments")
        return ModuleResult(ok=True, summary="created")
```

Ядро создаёт новый экземпляр модуля на каждый вызов с неизменяемым
`ModuleContext` (`config_path`, `config_dir`, `backup_dir`, `month`,
`datetime`, `dry_run`, `non_interactive`, `orchestrated`, `privileged`,
`lock_held`, `staging_dir` и доступный только для чтения `module_config`) и
вызывает конкретный метод базового класса `run(action, args, **options)`.
Действие возвращает `ModuleResult` с полями `ok`, `skipped`, `summary`,
`artifacts` и `exit_code`. Необязательный метод `help(action=None)` задаёт
собственный текст справки.

В версии 1 реестр использует встроенный провайдер официальных модулей `files`
и `incus`; entry points для будущих раздельных пакетов отложены. Ядро не
читает TOML-манифесты и не обменивается с модулями JSON request/response;
модуль сам решает, использовать Python или запускать внешний процесс
(например, обёртка `files` вызывает Bash payload).

Ошибки выражаются типизированными исключениями: `ModuleUsageError`,
`ModuleConfigError` и `ModulePreconditionError` дают код 2 при одиночном
вызове модуля, `ModulePreconditionError` даёт код 1 в оркестрированном
`create`, `ModuleError` даёт код 1, а `ModuleInterrupted(signum)` —
`128 + signum`. Ядро перехватывает ожидаемые исключения без traceback;
неожиданное исключение модуля выводится понятным сообщением с кодом 1
(подробности — при `BACKUP_TOOLS_DEBUG=1`).

## Создание резервных копий

```bash
backup-tools create --help
backup-tools create                      # включённые модули в порядке конфигурации
backup-tools create --full               # начать новую полную цепочку files
backup-tools --dry-run create            # показать план действий
backup-tools files create --full         # модуль files напрямую
backup-tools --dry-run files create
backup-tools incus create
backup-tools --dry-run incus create      # модуль incus напрямую
```

Dry-run ничего не записывает, не создаёт блокировку или staging-каталог, не
запрашивает sudo и устанавливает `context.dry_run = True` для модулей.

### Файловый бэкап `files`

Первый `files create` в месяце создаёт полный архив
`backup_files_<дата-время>_full.tar.zst.gpg` (или `.tar.zst` в режиме `none`).
Последующие запуски создают инкрементальные архивы
`backup_files_<дата-время>_inc.tar.zst.gpg` относительно
`backup_files_YYYY.MM.snar`. `--full` начинает новую полную цепочку (заменяя
snapshot и цепочку в манифесте), сохраняя существующие архивы. Каталог
`files`: `BACKUP_DIR/YYYY.MM/files/`.

Содержимое читается через GNU tar под sudo с сохранением владельцев, прав,
xattrs, POSIX ACL, sparse-файлов, hardlinks, symlinks и FIFO. Предупреждения
tar об изменённых/исчезнувших файлах выводятся как warning и не считаются
ошибкой; реальная ошибка tar, zstd или GPG удаляет частичный архив и оставляет
snapshot и манифест без изменений. Публикация архива атомарна через `.part`-файл;
манифест заменяется атомарно. Если публикация архива или обновление манифеста
завершаются ошибкой после публикации архива или snapshot, новый архив удаляется,
а предыдущие snapshot и манифест восстанавливаются (либо удаляются для новой
цепочки), оставляя согласованное предыдущее состояние.

Манифест до перепаковки:

```
# type	filename	created	size_bytes	sha256
# encryption	gpg
# verified	true
full	backup_files_2026.01.15-120000_full.tar.zst.gpg	2026.01.15-120000	12345	<sha256>
inc	backup_files_2026.01.16-120000_inc.tar.zst.gpg	2026.01.16-120000	2345	<sha256>
```

Права архивов и манифеста — `0600`. Строка `# verified` фиксирует, была ли
фактически выполнена проверка после создания (`true` или `false`). Политики
проверки описаны выше: в режиме `gpg` при `auto` без приватного ключа выводится
предупреждение и записывается `false`; при `never` выводится
`Skipping files archive verification (verify = never)` и записывается `false`.
В режиме `none` проверка выполняется через `zstd --test` и записывает `true`,
если `verify` не равен `"never"`.

Смена `encryption` при наличии существующей цепочки/манифеста месяца
завершается preflight-ошибкой несовпадения режима; используйте `--full` для
новой цепочки или новый месяц.

### Бэкап Incus

Резервные копии Incus сохраняются в `BACKUP_DIR/YYYY.MM/incus/` без
шифрования, GPG, sudo и `jq`:

- `containers/<имя>_<дата-время>.tar.gz` — `incus export <имя> ... --instance-only`;
- `profiles_<дата-время>.tar.zst` — JSON-профили, полученные через API Incus;
- `networks_<дата-время>.tar.zst` — JSON-сети;
- `database_<дата-время>.tar.zst` — SQL-дампы `database/global.sql` и
  `database/local.sql`.

Модуль обрабатывает инстансы, профили, сети и базы данных, учитывает частичные
ошибки и возвращает код 1, если что-то не удалось; успешно созданные архивы
сохраняются. Если `incus` отсутствует и модуль запущен в составе
`backup-tools create`, он пишет предупреждение, сообщает о пропуске и
возвращает 0. Прямой запуск `backup-tools incus create` без `incus` — ошибка
(код 1). `--dry-run` сообщает, установлен ли incus и куда были бы записаны
архивы, без создания файлов.

## Ежемесячная перепаковка архивов

Перепаковка заменяет месячную tar-цепочку, описанную `manifest.txt`, одним
монтируемым образом. Запуск: `backup-tools files repack`; без `DIRECTORY`
используется текущий каталог, иначе принимается ровно один явный каталог.
`DIRECTORY` должен существовать, быть доступным для записи и находиться внутри
`BACKUP_DIR` (`BACKUP_DIR` тоже должен существовать и быть доступным для
записи). Исходная цепочка может быть из текущего или прошлого месяца.

```bash
backup-tools files repack --help

# Из каталога files месяца (DIRECTORY по умолчанию — текущий):
cd /mnt/backup/2026.01/files
backup-tools files repack

# С явным путём:
backup-tools files repack /mnt/backup/2026.01/files

# Проверить и показать только план:
backup-tools --dry-run files repack /mnt/backup/2026.01/files
```

`files repack` не ищет по маске. Он читает `manifest.txt`, отклоняет манифесты
без метаданных `# encryption`/`# verified` или с некорректными метаданными,
с несовпадающим режимом шифрования и уже перепакованные, а также сверяет
размер и SHA-256 каждого архива `full`/`inc`. Проверка манифеста общая с
`files verify`: проверяются порядок метаданных, порядок/типы/поля/имена файлов
в строках, временные метки, дубликаты имён, один первый архив `full`,
соответствие имён файлов режиму шифрования; комментарии после записей
отклоняются. Первая строка должна быть `full`, полный архив должен быть ровно
один.

`backup-tools --dry-run files repack [DIRECTORY]` проверяет аргументы,
конфигурацию, целевой каталог и его расположение внутри `BACKUP_DIR`, а также
структуру манифеста (включая метаданные, порядок/типы/поля/имена файлов,
временные метки, дубликаты, несовпадающие метаданные шифрования и уже
перепакованные манифесты). Он печатает целевой каталог, состав манифеста,
режим шифрования и планируемый образ, затем завершается с кодом `0` без
создания блокировки, staging-каталога или файлов. Наличие, размер
и SHA-256 архивов не проверяются, приватный GPG-ключ не требуется, а `sudo`,
`gpg`, `cryptsetup`, `tar`, `mksquashfs` и `unsquashfs` не вызываются. Ошибки
аргументов, конфигурации, целевого каталога, отсутствующего манифеста и
структуры манифеста завершаются с кодом `2`.

Требования:

- в режиме `gpg`: публичные ключи всех настроенных получателей (для нового key
  bundle) и приватный ключ хотя бы одного получателя (для расшифровки исходных
  архивов, даже при `verify = "never"`); `gpg`, `cryptsetup`;
- в обоих режимах: `mksquashfs`, `unsquashfs`, `sudo` (если не root), tar,
  zstd и доступ к device-mapper в режиме `gpg`;
- общая блокировка `BACKUP_DIR/.backup.lock`.

Перепаковка:

1. Распаковывает полный архив и все инкременты в порядке манифеста во
   временный каталог внутри `BACKUP_DIR` (живая файловая система не
   изменяется).
2. Собирает и проверяет SquashFS командой
   `mksquashfs -noappend -comp xz -b 1M -Xdict-size 100% -Xbcj x86 -xattrs -no-progress`.
3. В режиме `gpg`: создаёт LUKS2-контейнер (`aes-xts-plain64`, ключ 512 бит,
   argon2id) с одним случайным 256-битным ключом и одним keyslot, копирует
   SquashFS внутрь, сохраняет резервную копию заголовка LUKS2 (`*.luks-header`,
   права `0600`) и шифрует key bundle (`*.luks-key.gpg`, права `0600`) для всех
   получателей.
4. Записывает key bundle с полями `format=squashfs-luks-key-v1`, `created`,
   `image`, `image_size`, `image_sha256`, `luks_uuid`, `key_hex`.
5. Проверяет новый образ согласно `verify` (см. выше).
6. Публикует образ/ключ/заголовок через временные `.part`-файлы и атомарно
   заменяет `manifest.txt`.
7. Удаляет исходные tar-архивы и файлы `.snar` только после успешной проверки
   и фиксации манифеста.

При ошибке до публикации временные файлы, частично опубликованные файлы,
LUKS-mapper и staging-каталог очищаются; исходные архивы и `manifest.txt`
остаются без изменений. Удаление распакованных файлов и промежуточного
SquashFS сразу после использования уменьшает пиковый объём, но свободное
место всё равно должно покрывать сумму исходных архивов, распакованного
дерева, SquashFS и (в режиме `gpg`) образа LUKS2 на пересекающихся этапах.
После успешной перепаковки `.snar` удаляется, поэтому цепочка инкрементов месяца
не продолжается; последующий `files create` в том же месяце начнёт новую полную
цепочку и заменит `manifest.txt`.

**Потеря `*.luks-key.gpg` означает потерю образа LUKS2**: резервная копия
`.luks-header` не заменяет ключ. Храните образ, key bundle, заголовок и манифест
вместе и реплицируйте их в отдельное хранилище.

Режим `none` (`encryption = "none"`) создаёт один обычный
`backup_files_<дата-время>_full.squashfs.img` без LUKS2, key bundle и
заголовка; проверка использует проверки SquashFS (`unsquashfs -s`, `-ll`) и
SHA-256 в манифесте.

Манифест после перепаковки (режим `gpg`):

```
# type	filename	created	size_bytes	sha256
# encryption	gpg
# verified	true
image	backup_files_2026.01.31-120000_full.squashfs.luks.img	2026.01.31-120000	123456	<sha256>
key	backup_files_2026.01.31-120000.luks-key.gpg	2026.01.31-120000	456	<sha256>
header	backup_files_2026.01.31-120000.luks-header	2026.01.31-120000	12345	<sha256>
```

В режиме `none` манифест содержит только строку `image` для
`backup_files_<дата-время>_full.squashfs.img` с `# encryption	none`.

## Проверка существующих резервных копий

`backup-tools files verify [DIRECTORY]` проверяет существующий месячный
каталог `files`, не изменяя его. `DIRECTORY` по умолчанию — текущий каталог;
он должен существовать, быть доступным для чтения и находиться внутри
`BACKUP_DIR`. Это привилегированное действие модуля (ядро один раз запрашивает
sudo, если запуск не от root, кроме `--dry-run`); оно не берёт общую
блокировку, не создаёт staging-каталог и ничего не записывает в каталог
резервных копий. В режиме `gpg` в настроенном keyring (`gpg_home` или keyring
по умолчанию) должен быть доступен приватный ключ для расшифровки данных;
используются `gpg` и `cryptsetup`. В режиме `none` команда никогда не вызывает
`gpg` и `cryptsetup`.

Режим шифрования и ожидаемые файлы берутся из `manifest.txt`, а не из
настроенного значения `encryption`. Значение `verify = "never"` в
`[modules.files]` отключает только проверку после создания и не пропускает
эту явную команду. Если режим в манифесте отличается от настроенного
`encryption`, выводится предупреждение и проверка следует манифесту. Команда
проверяет заголовок и метаданные манифеста (`# encryption`, `# verified`),
порядок метаданных, порядок/типы/поля/имена файлов в строках, временные метки,
дубликаты имён, один первый архив `full` для tar-цепочек и имена сопутствующих
файлов для перепакованных образов (`image`, `key`, `header` в режиме `gpg`;
один `image` в режиме `none`). Отсутствие манифеста и структурные ошибки
манифеста завершают команду с кодом `2`.

```bash
backup-tools files verify --help

# Из каталога files месяца (DIRECTORY по умолчанию — текущий):
cd /mnt/backup/2026.01/files
backup-tools files verify

# С явным путём или только с показом плана:
backup-tools files verify /mnt/backup/2026.01/files
backup-tools --dry-run files verify /mnt/backup/2026.01/files
```

Для каждой строки манифеста `verify` проверяет, что файл существует, доступен
для чтения, имеет записанный размер и совпадает с записанным SHA-256.

- Tar-цепочки: в режиме `gpg` поток архива расшифровывается через GnuPG и
  проверяется `zstd --test`; в режиме `none` выполняется только `zstd --test`.
- Обычный перепакованный образ: `unsquashfs -s` и `unsquashfs -ll` проверяют
  SquashFS-образ.
- Перепакованный образ `gpg`: key bundle расшифровывается и проверяется (все
  семь полей, форматы `format`, `created`, имени образа, размера/SHA-256/UUID
  и ключа); размер/SHA-256 образа из bundle и UUID встроенного или резервного
  заголовка LUKS2 сверяются строго; резервный заголовок проверяется через
  `luksUUID` и `cryptsetup open --test-passphrase`; образ открывается только
  для чтения со встроенным заголовком или, если он повреждён, с резервным
  заголовком и проверяется через `unsquashfs -s` и `-ll`. LUKS-mapper
  закрывается при успехе, ошибке или прерывании.

`verify` работает строго, а не в аварийном режиме: несовпадения размера или
SHA-256, неверные или непригодные key bundle/резервный заголовок, ошибки
расшифровки или SquashFS и неудачное открытие LUKS2 только для чтения
считаются ошибками и дают код `1`. Повреждённый встроенный заголовок считается
ошибкой проверки, даже если резервный заголовок позволяет открыть образ.
Предупреждения выводятся для слишком открытых прав (ожидаются `0700` для
`DIRECTORY` и `0600` для манифеста и файлов), временных остатков (`*.part`,
`.tmp-*`, `.manifest.*` в `DIRECTORY` или `BACKUP_DIR`), значения `# verified`
в манифесте, отличного от `true`, и несовпадения режима с конфигурацией.

`--dry-run` (глобальная опция перед `files`) проверяет каталог и структуру
манифеста, печатает планируемые проверки, завершается с кодом `0`, не
запрашивает sudo, не требует приватного GPG-ключа и не вызывает ни GPG, ни
`cryptsetup`. Он не создаёт блокировку, staging-каталог или LUKS-mapper.
Ошибки каталога, конфигурации, аргументов, отсутствия манифеста и структуры
манифеста дают код `2`; фактические ошибки проверки, целостности или
расшифровки — код `1`.

## Работа с образом SquashFS

Образ определяется по суффиксу имени файла:

- `*.squashfs.luks.img` — зашифрованный образ LUKS2; рядом нужен
  соответствующий `*.luks-key.gpg` (и `.luks-header` для восстановления).
  Ключ и заголовок имеют тот же момент времени, что и образ, но без `_full`:
  `backup_files_<ts>.luks-key.gpg`, `backup_files_<ts>.luks-header`.
- `*.squashfs.img` — обычный образ SquashFS; GPG и LUKS2 не нужны.

Эти команды не берут общую блокировку. Команды `mount`, `list`, `extract` и
`umount` являются привилегированными действиями модуля `files` в обоих
режимах шифрования, поэтому ядро запрашивает sudo один раз до проверки в
модуле (даже для обычных образов). Для образов `gpg` key bundle должен
расшифровываться приватным ключом получателя в настроенном keyring
(`gpg_home` или keyring GPG по умолчанию).

```bash
IMG=backup_files_2026.01.31-120000_full.squashfs.luks.img

backup-tools files help mount

# Посмотреть список файлов без монтирования и распаковки:
backup-tools files list "$IMG"

# Смонтировать только для чтения (точка монтирования отсутствует или пуста):
backup-tools files mount "$IMG" /mnt/backup

# ...работать с файлами в /mnt/backup...
# Размонтировать файловую систему и закрыть LUKS-mapper:
backup-tools files umount /mnt/backup

# Полностью распаковать в отсутствующий или пустой каталог (не /):
backup-tools files extract "$IMG" /mnt/restore

# Предварительный просмотр любого действия с образом:
backup-tools --dry-run files mount "$IMG" /mnt/backup
backup-tools --dry-run files umount /mnt/backup
backup-tools --dry-run files list "$IMG"
backup-tools --dry-run files extract "$IMG" /mnt/restore
```

`--dry-run` (глобальная опция перед `files`) проверяет аргументы действия,
существование и суффикс пути образа, а для `mount`/`extract` — правила
назначения (точки монтирования), затем печатает режим образа и планируемое
действие. Команда завершается с кодом `0`, не требуя key bundle или приватного
GPG-ключа, не вызывая `sudo`, `mount`, `umount`, `cryptsetup`, `gpg` или
`unsquashfs`, не создавая точки монтирования или каталоги назначения и не
изменяя файлы. `umount --dry-run` работает без смонтированного образа. Ошибки
аргументов и конфигурации дают код `2`; существующие ошибки проверки пути образа
и каталога назначения (отсутствующий/нечитаемый образ, неизвестный суффикс,
непустой каталог назначения, отказ для `/`) дают код `1`.

Для образов `gpg` команды `mount/list/extract`:

1. Читают и проверяют `*.luks-key.gpg` (все семь полей, `format`, имя образа,
   формат size/sha, формат UUID, формат ключа).
2. Сверяют размер и SHA-256 образа с bundle и сообщают о начале проверки. При
   несовпадении размера или SHA-256 выводятся предупреждения, и работа
   продолжается в аварийном режиме только для чтения (salvage).
3. Проверяют встроенный заголовок/UUID LUKS2. Несовпадение UUID даёт
   предупреждение и продолжение в salvage-режиме; если встроенный заголовок не
   читается и есть `.luks-header`, используется резервная копия заголовка.
4. Открывают LUKS2 только для чтения через `cryptsetup open --readonly` (mapper
   `backup-image-...` для mount или уникальный `backup-image-<pid>-...` для
   list/extract) и монтируют с `ro,nosuid,nodev` / выводят список через
   `unsquashfs -ll` / распаковывают через `unsquashfs`.

Образ никогда не изменяется. Для повреждённого образа сначала сделайте копию
(`cp -a` / `ddrescue`), прежде чем продолжать попытки восстановления. Очистка
mapper выполняется при успехе, ошибке или прерывании. `umount MOUNTPOINT`
размонтирует файловую систему, затем закрывает mapper, вычисленный по пути
точки монтирования (`backup-image-<hash>`). Если файловую систему
размонтировали вручную, `files umount` всё равно закроет оставшийся mapper при
наличии.

Для обычного `*.squashfs.img` команды `list`, `mount`, `extract` и `umount`
работают без GPG/cryptsetup; mount использует
`mount -t squashfs -o ro,nosuid,nodev`. Распаковка `unsquashfs` сохраняет
владельцев, права, xattrs, hardlinks, symlinks, FIFO и размеры sparse-файлов;
POSIX ACL SquashFS не поддерживает, поэтому ACL из tar при перепаковке не
сохраняются.

Ручное открытие образа `gpg`:

```bash
img=backup_files_2026.01.31-120000_full.squashfs.luks.img
base="${img%_full.squashfs.luks.img}"

# Расшифровать key bundle (нужен приватный ключ получателя):
key_hex="$(gpg --decrypt "${base}.luks-key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Открыть только для чтения (для повреждённого заголовка добавить
# --header "${base}.luks-header"):
printf '%s' "$key_hex" | sudo cryptsetup open --readonly --key-file - "$img" backup-image

# Смонтировать только для чтения:
sudo mount -t squashfs -o ro,nosuid,nodev /dev/mapper/backup-image /mnt/backup

# Посмотреть список или распаковать (umask 000 сохраняет права файлов):
sudo unsquashfs -ll /dev/mapper/backup-image
sudo sh -c 'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
  sh /mnt/restore /dev/mapper/backup-image

# Размонтировать и закрыть:
sudo umount /mnt/backup
sudo cryptsetup close backup-image
unset key_hex
```

Восстановление заголовка LUKS2 из резервной копии (выполнять на копии
образа):

```bash
cp -a "$img" image.repaired
sudo cryptsetup luksHeaderRestore image.repaired \
  --header-backup-file "${base}.luks-header"
```

Ручной доступ к обычному образу:

```bash
img=backup_files_2026.01.31-120000_full.squashfs.img
unsquashfs -ll "$img"
unsquashfs -d /mnt/restore "$img"
```

## Восстановление из tar-архивов

До перепаковки tar-архивы `files` находятся в `BACKUP_DIR/YYYY.MM/files/`.
Порядок инкрементов — порядок строк в `manifest.txt`. В режиме `gpg`
расшифровывайте приватным ключом любого получателя; в режиме `none` шаг `gpg`
не нужен, используйте обычные файлы.

### Полное восстановление

Режим `gpg`:

```bash
gpg --decrypt backup_files_..._full.tar.zst.gpg \
  | zstd -dc \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

Режим `none`:

```bash
zstd -dc backup_files_..._full.tar.zst \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

Замените `/mnt/restore` на `/` для восстановления прямо в корень системы.
`--listed-incremental=/dev/null` нужен для корректного применения инкрементов
(включая удалённые файлы) и допустим для полного архива.

### Применение инкрементальных архивов

Инкременты применяются **по одному, от старых к новым**, в тот же каталог.
Режим `gpg`:

```bash
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  echo "==> $f"
  gpg --decrypt "$f" \
    | zstd -dc \
    | sudo tar --numeric-owner --same-owner --xattrs --acls \
        --listed-incremental=/dev/null -xpf - -C /mnt/restore || exit 1
done < <(awk -F '\t' '$1=="inc" {print $2}' manifest.txt)
```

Режим `none`:

```bash
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  echo "==> $f"
  zstd -dc "$f" \
    | sudo tar --numeric-owner --same-owner --xattrs --acls \
        --listed-incremental=/dev/null -xpf - -C /mnt/restore || exit 1
done < <(awk -F '\t' '$1=="full" || $1=="inc" {print $2}' manifest.txt)
```

Порядок строк в `manifest.txt` соответствует порядку применения. Если
инкрементов нет, достаточно распаковать только полный архив.

### Просмотр и расшифровка архивов

```bash
# Расшифровать и посмотреть зашифрованный архив:
gpg --decrypt backup_files_..._full.tar.zst.gpg > archive.tar.zst
file archive.tar.zst
tar -I zstd -tvf archive.tar.zst | less
zstd -t archive.tar.zst

# Обычный архив:
tar -I zstd -tvf backup_files_..._full.tar.zst
tar -I zstd -xvf backup_files_..._full.tar.zst -C /mnt/restore
```

## Восстановление резервных копий Incus

Архивы Incus не зашифрованы:

```bash
tar -I zstd -tvf profiles_...tar.zst
tar -I zstd -xf profiles_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf networks_...tar.zst
tar -I zstd -xf networks_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf database_...tar.zst
tar -I zstd -xf database_...tar.zst -C /tmp/incus-restore

incus import containers/<имя>_<дата-время>.tar.gz <новое-имя>
```

## Обслуживание и проверка

```bash
# Список модулей и состояние включения:
backup-tools modules
backup-tools modules info files

# Проверка включённых модулей или одного модуля (локально, sudo не нужен):
backup-tools check
backup-tools check files
backup-tools check incus

# Проверка существующего каталога files без изменения файлов:
backup-tools files verify /mnt/backup/2026.01/files
backup-tools --dry-run files verify /mnt/backup/2026.01/files
```

`backup-tools check` запускает действие `check` каждого модуля и печатает
сводку; возвращает 0, если все проверки прошли, 2 — если хотя бы одна
проверка вернула 2, иначе первый код ошибки (код сигнала имеет приоритет).
Действия `check` модулей недоступны как прямые CLI-действия; используйте
`backup-tools check MODULE`, который проверяет один модуль, даже если он не
включён. Действие `check` модуля `files` проверяет необходимые команды, списки
include/exclude, настройки шифрования, ключи получателей и необязательный
каталог `gpg_home`. Действие `check` модуля `incus` проверяет `incus`, `tar` и
`zstd`. `backup-tools doctor` — скрытый устаревший алиас `backup-tools check`,
выводящий предупреждение в stderr.

`backup-tools files verify` проверяет существующие данные резервных копий по
`manifest.txt` (см.
[Проверка существующих резервных копий](#проверка-существующих-резервных-копий));
это отдельная операция от локальной проверки окружения в
`backup-tools check files`.

## Лицензия

MIT — см. `LICENSE` в репозитории или
`/usr/share/licenses/backup-tools/LICENSE` в установленном пакете.
