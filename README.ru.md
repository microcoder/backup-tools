# backup-tools

[English](README.md) | **Русский**

`backup-tools` — модульный инструмент резервного копирования с ядром на Python
3.11+ (только стандартная библиотека) и Python plugin API; модуль может быть
написан на Python или вызывать внешние инструменты на любом языке. Официальные
модули: `files` (Python-обёртка над Bash-реализацией) для файловых резервных
копий и `incus` (Python) для экспорта Incus. Месячные tar-цепочки `files` можно
перепаковать в единый образ SquashFS — внутри контейнера LUKS2 с зашифрованным
GPG key bundle либо в обычный SquashFS-образ.

## Возможности

- CLI с модулем в качестве команды первого уровня: `backup-tools files create`,
  `backup-tools incus create`, `backup-tools files repack` и т.д.
  `backup-tools create` запускает все включённые в `[general].modules` модули в
  заданном порядке.
- Модуль `files`: инкрементальные цепочки GNU tar, сжатие zstd, опциональное
  шифрование GnuPG (`encryption = "gpg"`) или обычные архивы
  (`encryption = "none"`), настраиваемая проверка после создания
  (`verify = "auto" | "always" | "never"`) и месячный `manifest.txt`.
- Ежемесячная перепаковка в SquashFS/LUKS2 с GPG-зашифрованным key bundle и
  резервной копией заголовка LUKS2 либо в обычный SquashFS-образ.
- Проверка существующих месячных бэкапов только для чтения командой
  `backup-tools files verify [DIRECTORY]`: структура манифеста и контрольные
  суммы, расшифровка/`zstd --test` архивов, проверка key bundle/LUKS2/SquashFS
  и предупреждения о правах и временных остатках.
- Монтирование только для чтения, просмотр списка, распаковка,
  размонтирование и аварийное восстановление повреждённых образов LUKS2.
- Модуль `incus`: экспорт инстансов, профилей, сетей и баз данных без `jq`;
  в версии 1 не шифруется. `incus` остаётся необязательной зависимостью.
- Python plugin API: подклассы `BackupModule` с методами, помеченными
  `@action`; опции действия берутся из keyword-only параметров метода, ядро
  передаёт неизменяемый `ModuleContext` и получает `ModuleResult`.
- Один TOML-файл конфигурации, общая блокировка, staging-каталоги, действие
  `check`, вызываемое `backup-tools check`, и systemd service/timer для
  автоматического запуска.
- Ядро запрашивает sudo один раз на привилегированный запуск; модули никогда
  не запрашивают пароль.
- Запуски `create` завершаются компактной сводкой `Backup summary` с
  длительностью и человекочитаемыми двоичными размерами архивов
  (`KiB`/`MiB`/`GiB`).

## Требования

Пакету Arch Linux требуются: `python` (3.11+), `bash`, `coreutils`,
`util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`, `findutils`,
`squashfs-tools` и `cryptsetup`. `incus` — необязательная зависимость для
модуля `incus`; `jq` не требуется.

Для резервных копий `files` нужен каталог хранения не на корневой файловой
системе (то есть смонтированный диск резервных копий), достаточное свободное
место и списки include/exclude. Создайте личные списки самостоятельно — пакет
не содержит `include_list.txt` и `exclude_list.txt`.

В режиме `encryption = "gpg"` в `[modules.files].gpg_recipients` должен быть
указан хотя бы один получатель GPG (пробелы по краям обрезаются; пустые или
состоящие из пробелов записи не считаются). Для создания архивов достаточно
публичных ключей; приватный ключ хотя бы одного получателя нужен для проверки
расшифровкой, перепаковки и работы с образом (см. [Шифрование и
проверка](#шифрование-и-проверка)). В режиме `encryption = "none"` GPG-ключи не
нужны. Для файловых резервных копий, перепаковки, проверки и работы с образом
требуются права через `sudo`, если только инструмент не запущен от root или с
`--dry-run` (dry-run никогда не требует `sudo`).

## Установка

### Пакет Arch Linux

Рецепт пакета находится в `packaging/arch/PKGBUILD`. Он скачивает архив
исходников GitHub для тега `v$pkgver` и проверяет закреплённую контрольную
сумму SHA-256:

```bash
cd packaging/arch
makepkg -f
sudo pacman -U backup-tools-0.11.0-1-any.pkg.tar.zst
```

При подготовке релиза запушьте тег `vX.Y.Z`, обновите `sha256sums` в
`PKGBUILD` для архива этого тега и закоммитьте изменение в `main`. CI собирает
пакет при публикации GitHub Release из ветки по умолчанию и прикрепляет
`.pkg.tar.zst` и контрольную сумму `.sha256` к релизу.

Установленный пакет содержит:

| Назначение | Путь |
|---|---|
| Общедоступная команда | `/usr/bin/backup-tools` (симлинк на лаунчер) |
| Ядро и лаунчер | `/usr/lib/backup-tools/backup-tools`, `/usr/lib/backup-tools/backup_tools/` |
| Модули | `/usr/lib/backup-tools/modules/files/`, `/usr/lib/backup-tools/modules/incus/` (в каждом `module.py`) |
| Конфигурация | `/etc/backup-tools/backup.toml` |
| Systemd units (не включены по умолчанию) | `/usr/lib/systemd/system/backup-tools.service`, `backup-tools.timer` |
| Документация | `/usr/share/doc/backup-tools/help.md`, `help.ru.md` |
| Лицензия | `/usr/share/licenses/backup-tools/LICENSE` |

После установки создайте `/etc/backup-tools/include_list.txt` и
`/etc/backup-tools/exclude_list.txt` для своей системы либо укажите в
`[modules.files].include_list` / `exclude_list` другие файлы. Пакет содержит
только общий пример `backup.toml` без личных путей и списков.

### Запуск из исходников

Для разработки и тестирования установка не требуется. Структура проекта:

```
src/backup-tools             Python-лаунчер
src/backup.toml              конфигурация для запуска из исходников
src/backup_tools/            Python-ядро
src/modules/files/           модуль files (module.py + Bash payload)
src/modules/incus/           модуль incus (module.py)
docs/                        help (EN/RU), developer guide (EN/RU), coding-style.md
tests/run_tests.sh           набор интеграционных тестов
packaging/arch/              PKGBUILD для Arch Linux
packaging/systemd/           backup-tools.service, backup-tools.timer
```

Команды запускаются из каталога `src/`:

```bash
cd src
./backup-tools --version
./backup-tools --dry-run files create
./backup-tools --help
./backup-tools modules
./backup-tools check files
```

При запуске из `src/` автоматически используется `src/backup.toml`. Его можно
изменить или указать другой файл через `--config=PATH` или
`BACKUP_TOOLS_CONFIG=/path/to/backup.toml`. Относительные пути в конфигурации
считаются от каталога файла конфигурации.

### Раскладка модулей и обнаружение

Каждый модуль располагается в собственном каталоге с одним стандартизированным
входным файлом `module.py` (например, `src/modules/files/module.py` и
`src/modules/incus/module.py`). Ядро динамически обходит непосредственные
подкаталоги корня встроенных модулей и не хранит список имён или файлов
модулей. ID модуля берётся из `BackupModule.id`, а не из имени каталога или
файла. Для локальной разработки укажите `BACKUP_TOOLS_MODULES_DIR` на корень с
такой же раскладкой `<каталог-модуля>/module.py` и запустите
`./backup-tools modules`. Подробности API и алгоритма обнаружения см. в
[docs/developer-guide.ru.md](docs/developer-guide.ru.md).

## Конфигурация

Конфигурация — один TOML-файл; поиск выполняется в порядке:

1. `--config=PATH`;
2. переменная окружения `BACKUP_TOOLS_CONFIG`;
3. `backup.toml` рядом со скриптами (при запуске из исходников);
4. `/etc/backup-tools/backup.toml` (установленный пакет; в тестах системный
   путь можно переопределить переменной `BACKUP_TOOLS_SYSTEM_CONFIG`).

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
check_device = false
one_file_system = false
encryption = "gpg"          # "gpg" | "none"
verify = "auto"             # "auto" | "always" | "never"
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

Ключи `[general]`:

- `backup_dir` — корень хранилища резервных копий; не должен находиться на
  корневой файловой системе;
- `min_free_mb` — минимальный свободный объём перед запуском (по умолчанию
  1024);
- `modules` — включённые модули и порядок их запуска (по умолчанию
  `["files"]`);
- `on_error` — `"continue"` (по умолчанию) продолжает остальные модули после
  ошибки; `"stop"` останавливается на первом сбойном модуле. При сбое модуля
  `backup-tools create` возвращает код 1.

`[modules.files].check_device` по умолчанию равен `false` и добавляет
`--no-check-device` при создании инкрементальных архивов tar, поэтому смена
номера устройства (например, `st_dev` subvolume Btrfs после перезагрузки) не
вызывает ложный полный дамп. Установите `check_device = true`, чтобы вернуть
поведение GNU tar `--check-device`. Инкрементальный tar по-прежнему опирается
на пути, inode и метки времени: воссозданный каталог с повторно использованным
inode и файлами со старыми mtime может быть пропущен в обоих режимах, а
`check_device = true` перевыгружает поддерево при смене устройства
файловой системы/subvolume.

`files create` всегда исключает разрешённый реальный путь `BACKUP_DIR` из
tar-архивов, даже если список include охватывает диск резервных копий или `/`,
и выводит строку `Excluding BACKUP_DIR from archive: <path>` (включая
`--dry-run`). Сопоставление пользовательских шаблонов exclude по маскам не
меняется. Подробности — в [docs/help.ru.md](docs/help.ru.md).

`[modules.files].one_file_system` по умолчанию равен `false`. Значение `true`
передаёт GNU tar `--one-file-system` для полных и инкрементальных архивов,
поэтому tar не переходит в другие файловые системы (например, отдельный
`/home` или диск с `BACKUP_DIR`), если эти пути не включены отдельными
записями. Прямой вызов `backup-tools files create` принимает
`--one-file-system[=true|false]` для переопределения настройки на один запуск
(без значения = `true`; работают обе формы `--key=value` и `--key value`);
`backup-tools create` такую опцию не принимает. `--dry-run` проверяет и
сообщает эффективное значение.

Прямой вызов `backup-tools files create --include-list=PATH` и
`--exclude-list=PATH` переопределяет списки include/exclude из конфигурации на
один запуск. Относительные CLI-пути разрешаются от текущего рабочего каталога,
а `~` раскрывается; списки можно переопределять по отдельности, причём пути из
конфигурации для переопределённых списков не обязаны существовать. Эффективный
include-список должен существовать, быть читаемым и непустым; пустой
exclude-список допустим. Отсутствующие, нечитаемые или пустые include-файлы
завершают работу с exit 2 до запуска tar. `--dry-run` проверяет и сообщает
эффективные пути списков.

Прямой вызов `backup-tools files create` также переопределяет
`[modules.files]` на один запуск опциями `--check-device[=true|false]`,
`--verify=auto|always|never`, `--zstd-level=N` и `--threads=N` (поддерживаются
формы `--key=value` и `--key value`; `--check-device` без значения означает
`true` и является обычной valued-boolean опцией, а не флагом `--no-*`).
`--check-device=false` передаёт tar `--no-check-device`, а `true` —
`--check-device`; `--verify` управляет проверкой после создания и её
preflight-требованием приватного ключа при `always`; `--zstd-level` и
`--threads` (`0` = автоматически) управляют zstd. Неверные значения CLI
завершают работу с exit 2 до запуска tar, а неверная конфигурация по-прежнему
отклоняется, даже если перекрыта опцией. `--dry-run` проверяет значения и
выводит `Check device: true|false`, `Verify: auto|always|never`,
`Zstd level: <N>` и `Threads: <N>`. `backup-tools create` эти опции не
принимает. Подробности — в [docs/help.ru.md](docs/help.ru.md).

Неизвестные секции и ключи отклоняются. `create`, `modules`, `check`, `help`
и `version` — встроенные команды ядра, а не обычные модули, и
зарезервированные имена модулей.

## Использование

```bash
# Версия и справка
backup-tools --version
backup-tools --help
backup-tools help files
backup-tools help files create
backup-tools files create --help

# Служебные команды ядра
backup-tools --config=/path/to/backup.toml --dry-run create
backup-tools modules
backup-tools modules info files
backup-tools check
backup-tools check files

# Запуск всех включённых модулей в заданном порядке
backup-tools create
backup-tools create --full
backup-tools --dry-run create --full
backup-tools --non-interactive create

# Запуск одного модуля напрямую (коды возврата модуля сохраняются)
backup-tools files create [--full] [--one-file-system[=true|false]]
                          [--check-device[=true|false]]
                          [--verify=auto|always|never]
                          [--zstd-level=N] [--threads=N]
                          [--include-list=PATH] [--exclude-list=PATH]
backup-tools --dry-run files create [--full] [--one-file-system[=true|false]]
                                    [--check-device[=true|false]]
                                    [--verify=auto|always|never]
                                    [--zstd-level=N] [--threads=N]
                                    [--include-list=PATH] [--exclude-list=PATH]
backup-tools incus create
backup-tools --dry-run incus create

# Перепаковка месячной цепочки files в образ
backup-tools files repack [DIRECTORY]
backup-tools --dry-run files repack [DIRECTORY]

# Проверка существующего месячного каталога files без изменения файлов
backup-tools files verify [DIRECTORY]
backup-tools --dry-run files verify [DIRECTORY]

# Работа с образом
backup-tools files list IMAGE
backup-tools files mount IMAGE MOUNTPOINT
backup-tools files umount MOUNTPOINT
backup-tools files extract IMAGE DEST
backup-tools --dry-run files list IMAGE
backup-tools --dry-run files mount IMAGE MOUNTPOINT
backup-tools --dry-run files umount MOUNTPOINT
backup-tools --dry-run files extract IMAGE DEST
```

Глобальные опции (`--config=PATH`, `--dry-run`, `--non-interactive`) задаются
до модуля/команды; опции действия, например `--full`, — после действия.
Опции со значением принимают `--key=value` (предпочтительно) и `--key value`.
Действия с образом принимают позиционные аргументы или именованные опции:
`backup-tools files mount --image=IMAGE --mountpoint=MOUNTPOINT`,
`files umount --mountpoint=MOUNTPOINT`, `files list --image=IMAGE` и
`files extract --image=IMAGE --destination=DEST`.

Без `DIRECTORY` команды `backup-tools files repack` и
`backup-tools files verify` работают с каталогом текущего месяца
`BACKUP_DIR/YYYY.MM/files`, как `files create`; для прошлого месяца укажите
путь явно.

`--dry-run` пропускает общую блокировку, staging-каталог и подготовку sudo.
Dry-run `files` проверяет аргументы/конфигурацию и печатает планируемые
действия без изменения файлов резервных копий: `create` не требует `sudo`;
`repack` проверяет каталог и структуру манифеста без приватного GPG-ключа и
без вызова `sudo`, `gpg`, `cryptsetup`, `tar`, `mksquashfs` или `unsquashfs`;
действия с образом проверяют путь образа и назначение без key bundle и
приватного ключа, монтирования, расшифровки, распаковки и создания каталогов.
`verify --dry-run` показывает планируемые проверки без `sudo`, GPG и
`cryptsetup`. Точные планы и коды возврата см. в русской справке.

`backup-tools create` запускает модули из `[general].modules` по порядку,
удерживая общую `flock`-блокировку каталога `BACKUP_DIR` и staging-каталог.
`--full` передаётся только модулям, чей action `create` объявляет опцию `full`
(`files`), и отклоняется, если ни один включённый модуль его не поддерживает.
Если `incus` установлен, но не включён в `modules`, его можно запустить явно
командой `backup-tools incus create`. Действия `check` модулей вызываются
только через команду ядра `backup-tools check [MODULE]`; прямые CLI-вызовы
вроде `files check` отклоняются.

Коды возврата:

- `0` — успех;
- `1` — ошибка модуля во время выполнения либо любая ошибка модуля в
  `backup-tools create` (включая `ModulePreconditionError`, ошибки аргументов и
  конфигурации модуля);
- `2` — ошибка конфигурации, аргументов, предусловий, блокировки или загрузки
  модуля до начала работы модулей; при прямом вызове действия модуля
  `ModuleUsageError`, `ModuleConfigError` и `ModulePreconditionError` также
  дают код 2;
- `backup-tools check` возвращает 0, если все проверки прошли; при ошибках —
  2, если хотя бы одна проверка вернула 2, иначе первый код ошибки; код
  сигнала имеет приоритет.

Сигналы (`SIGHUP`/`SIGINT`/`SIGTERM`) передаются как `129`/`130`/`143`.
`backup-tools check` и `backup-tools files verify/mount/umount/list/extract`
не берут общую блокировку и могут выполняться параллельно с созданием или
перепаковкой резервных копий.

## Шифрование и проверка

Настройки находятся в `[modules.files]`. Резервные копии `incus` в версии 1 не
шифруются.

| Режим | Tar-архивы | Образ после перепаковки | Repack/verify/mount/list/extract |
|---|---|---|---|
| `encryption = "gpg"` | `.tar.zst.gpg`, шифруются для всех `gpg_recipients` | `*_full.squashfs.luks.img` + `*.luks-key.gpg` + `*.luks-header` | Нужен приватный ключ хотя бы одного получателя; для создания архивов GPG-ключи не нужны, если проверка пропускается |
| `encryption = "none"` | обычные `.tar.zst` | обычный `*_full.squashfs.img` | Без GPG, LUKS2 и key bundle |

`verify` управляет проверкой созданных архивов и образов:

- `auto` (по умолчанию): в режиме `gpg` проверяет, если доступен приватный
  ключ получателя; иначе пропускает проверку с предупреждением и записывает в
  манифест `# verified	false`. В режиме `none` проверка выполняется всегда.
- `always`: в режиме `gpg` требует приватный ключ хотя бы одного получателя и
  полную проверку; при отсутствии приватного ключа завершается ошибкой на
  этапе preflight.
- `never`: пропускает проверку после создания и записывает
  `# verified	false`. В режиме `gpg` для `repack` всё равно нужен приватный
  ключ получателя, потому что исходные tar-архивы необходимо расшифровать.

`gpg_home` задаёт необязательный каталог GNUPGHOME с keyring для проверки,
расшифровки, перепаковки и работы с образом. Относительные пути считаются от
каталога конфигурации. В сервисном режиме systemd укажите `gpg_home`, если
приватные ключи находятся не в keyring root по умолчанию.

Явная команда `backup-tools files verify [DIRECTORY]` проверяет существующий
месячный каталог без изменения файлов, определяет режим шифрования по
`manifest.txt` независимо от настроек `verify` и предупреждает о слишком
открытых правах и временных остатках. В режиме `gpg` ей нужен приватный ключ
и используются `gpg`/`cryptsetup`; в обычном режиме они не вызываются.
Полный список проверок и коды возврата см. в
[docs/help.ru.md](docs/help.ru.md#проверка-существующих-резервных-копий).

Режим шифрования фиксируется для месячной цепочки/образа: для его смены нужна
новая цепочка (`--full`) или новый месяц. Режим `none` не обеспечивает
шифрование и защиту целостности сверх файловой системы/диска, где расположен
`BACKUP_DIR`. Подробности и команды ручного восстановления — в
[docs/help.ru.md](docs/help.ru.md).

## Структура каталогов

```
BACKUP_DIR/
  YYYY.MM/
    files/
      manifest.txt
      backup_files_YYYY.MM.snar
      backup_files_<дата-время>_full.tar.zst[.gpg]
      backup_files_<дата-время>_inc.tar.zst[.gpg]
      backup_files_<дата-время>_full.squashfs.luks.img   # gpg после repack
      backup_files_<дата-время>.luks-key.gpg             # gpg после repack
      backup_files_<дата-время>.luks-header              # gpg после repack
      backup_files_<дата-время>_full.squashfs.img        # none после repack
    incus/
      containers/<имя>_<дата-время>.tar.gz
      profiles_<дата-время>.tar.zst
      networks_<дата-время>.tar.zst
      database_<дата-время>.tar.zst
```

`manifest.txt` начинается со строк-комментариев `# encryption` и `# verified`,
затем идут строки архивов (`full`, `inc`) либо образа (`image`, а в режиме
`gpg` также `key` и `header`). `repack` и `verify` используют общую
структурную проверку манифеста. После успешной перепаковки исходные tar-архивы
и `.snar` удаляются; при ошибке старая цепочка и манифест остаются без
изменений. Ошибка публикации `files create` удаляет новый архив и
восстанавливает предыдущие snapshot и манифест (либо удаляет их для новой
цепочки).

## Привилегии и сервисный режим

В ручном режиме ядро один раз запрашивает пароль sudo перед привилегированным
действием модуля и поддерживает sudo timestamp в фоне. Модули используют
неинтерактивный `sudo` и никогда не запрашивают пароль. `--dry-run` пропускает
подготовку sudo и не требует его ни для одного действия модуля.
`--non-interactive` отключает запрос пароля и вывод прогресса; он требует sudo
без пароля или запуска от root (к dry-run не относится). Строка прогресса
показывается только в TTY; `NO_COLOR=1` отключает цвета.

Для автоматических резервных копий установите и включите предоставленный
systemd timer (сервис запускается от root, поэтому пароль sudo не нужен):

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now backup-tools.timer
systemctl status backup-tools.timer
journalctl -u backup-tools.service
```

Сервис запускает `backup-tools --non-interactive create` с `NO_COLOR=1`. При
установке пакета он не включается автоматически. Автоматическая настройка
`NOPASSWD` в sudoers никогда не выполняется.

## Документация

- [English help](docs/help.md)
- [Русская справка](docs/help.ru.md)
- [Developer guide (English)](docs/developer-guide.md)
- [Руководство разработчика (русский)](docs/developer-guide.ru.md)
- [Стиль кода (English)](docs/coding-style.md)

Та же справка устанавливается в `/usr/share/doc/backup-tools/`.

## Тесты

Интеграционный набор использует временные каталоги, локальные заглушки и
настоящие GnuPG, tar, zstd, cryptsetup и squashfs-tools; привилегированные
команды (`sudo`, `mount`, `umount`) и `incus` заменяются заглушками, кроме
регрессии include-glob для root-only каталога — она использует настоящий
`sudo` без пароля, когда доступен, и иначе пропускается:

```bash
bash tests/run_tests.sh
```

CI проверяет синтаксис Bash/Python, запускает набор тестов, собирает пакет Arch
Linux и проверяет его состав.

## Лицензия

MIT — см. [LICENSE](LICENSE).
