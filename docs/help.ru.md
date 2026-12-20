# backup-tools — резервное копирование и восстановление

[English](help.md) | **Русский**

## Назначение и состав

`backup-tools` — проект и одноимённый системный пакет для создания резервных
копий системы и Incus в `BACKUP_DIR`, перепаковки системных архивов в образ
SquashFS внутри LUKS2 и работы с этим образом без распаковки всей резервной
копии.

В состав входят:

- `backup-tools` — единый CLI с подкомандами `create`, `repack`, `mount`,
  `umount`, `list`, `extract` и `help`;
- внутренние скрипты в `src/`: `create_system_backup.sh` — создание системных
  архивов; `create_incus_backup.sh` — создание резервных копий Incus;
  `repack_backup.sh` — ежемесячная перепаковка системных tar-архивов в один
  образ SquashFS внутри LUKS2; `backup_image.sh` — работа с SquashFS/LUKS2
  образом; `backup_common.sh` — общие функции (не запускается напрямую);
- `backup.conf` — общие постоянные настройки;
- `include_list.txt`, `exclude_list.txt` — списки включаемых и исключаемых
  файлов для системного бэкапа;
- `docs/help.md` и `docs/help.ru.md` — эта справка на английском и русском.

### Установленный пакет

Пакет `backup-tools` устанавливает единственную общедоступную команду
`/usr/bin/backup-tools` (симлинк на скрипт в `/usr/lib/backup-tools/`).
Вспомогательные скрипты и общая библиотека лежат в `/usr/lib/backup-tools/`;
запускать их напрямую не требуется.

| Назначение | Путь |
|---|---|
| Команда | `/usr/bin/backup-tools` |
| Внутренние скрипты и общая библиотека | `/usr/lib/backup-tools/` |
| Конфигурация | `/etc/backup-tools/backup.conf` |
| Списки include/exclude | `/etc/backup-tools/include_list.txt`, `/etc/backup-tools/exclude_list.txt` |
| Полная справка (EN) | `/usr/share/doc/backup-tools/help.md` |
| Полная справка (RU) | `/usr/share/doc/backup-tools/help.ru.md` |

Команды доступны через `PATH`, поэтому запускаются без указания пути:

```bash
backup-tools --version
backup-tools create --system --dry-run
backup-tools mount backup_system_..._full.squashfs.luks.img /mnt/backup
less /usr/share/doc/backup-tools/help.md
less /usr/share/doc/backup-tools/help.ru.md
```

### Запуск из исходников

Исходники проекта находятся в каталоге `src/`, документация — в `docs/`.
Запуск из исходников работает без установки: в `src/` рядом лежат
`backup-tools`, `backup_common.sh`, внутренние скрипты, `backup.conf`,
`include_list.txt` и `exclude_list.txt`.

```bash
cd /path/to/backup-tools/src
./backup-tools --version
./backup-tools create --system --dry-run
./backup-tools mount backup_system_..._full.squashfs.luks.img /mnt/backup
less ../docs/help.md
less ../docs/help.ru.md
```

В примерах ниже команды записаны как для установленного пакета. При запуске из
исходников перейдите в каталог `src/` и используйте `./backup-tools` или
полный путь к нему.

## Требования и доступы

### Пакеты

Для работы скриптов нужны стандартные утилиты (`bash`, `coreutils`,
`util-linux`, `tar`, `zstd`, `gpg`, `sudo`), а также:

- `findmnt` (пакет `util-linux`) — проверка точки монтирования перед системным
  бэкапом;
- `jq` — обработка ответов Incus;
- `squashfs-tools` (`mksquashfs`, `unsquashfs`) и `cryptsetup` — перепаковка
  в SquashFS/LUKS2 и работа с образом;
- `incus` — создание резервных копий Incus.

### Ключ шифрования

По умолчанию в `backup.conf` указан получатель `Backup Key <backup@localhost>`.
Список получателей задаётся параметром `BACKUP_GPG_KEYS`: это UID, key ID или
полные отпечатки через запятую. Для шифрования используются публичные ключи
всех получателей; приватный ключ хотя бы одного получателя нужен для
расшифровки и проверки.

| Операция | Публичные ключи | Приватный ключ |
|---|---|---|
| Системный бэкап (`backup-tools create --system`) | Все получатели из `BACKUP_GPG_KEYS` | Хотя бы одного получателя — для проверки созданного архива; без приватного ключа используется `BACKUP_SKIP_VERIFY=1` |
| Бэкап Incus (`backup-tools create --incus`) | Не используются | Не нужен |
| Перепаковка (`backup-tools repack`) | Все получатели из `BACKUP_GPG_KEYS` — для новых ключей образа | Нужен для расшифровки исходных tar-архивов; также для проверки нового ключа образа, если не задан `BACKUP_SKIP_VERIFY=1` |
| Работа с образом (`backup-tools mount/list/extract/umount`) | Не используются | Хотя бы одного получателя — для расшифровки `*.luks-key.gpg` |
| Ручное восстановление tar-архивов | Не используются | Хотя бы одного получателя — для расшифровки архивов |

Публичный ключ не защищён парольной фразой. GnuPG запрашивает парольную фразу
только при использовании приватного ключа: при создании ключа, расшифровке
архивов или ключа образа и при проверочном `gpg --decrypt`. Успешная
расшифровка кэшируется `gpg-agent`; повторный запрос зависит от настроек
времени жизни кэша (`default-cache-ttl` и `max-cache-ttl`). При перепаковке
парольная фраза может запрашиваться при расшифровке исходных tar-архивов, а
затем повторно при проверке нового ключа образа после сборки SquashFS, если
кэш `gpg-agent` успел истечь за время длительной операции.

Если в `BACKUP_GPG_KEYS` используется значение по умолчанию
`Backup Key <backup@localhost>` и такого ключа нет в связке,
`backup-tools create --system` (в том числе в составе `backup-tools create`)
при интерактивном запуске предложит создать его. Для других значений
`BACKUP_GPG_KEYS` отсутствующий ключ считается ошибкой.

```bash
# Найти ключ и посмотреть отпечаток:
gpg --list-secret-keys --keyid-format long "Backup Key <backup@localhost>"

# Создать ключ вручную (GnuPG спросит парольную фразу):
gpg --quick-generate-key "Backup Key <backup@localhost>" rsa4096 encr 0

# Импортировать публичный ключ второго получателя:
gpg --import recovery-public.asc

# Создать системный бэкап, зашифрованный для двух получателей:
# нужны публичные ключи обоих, для проверки архива — приватный ключ
# хотя бы одного из них.
BACKUP_GPG_KEYS='Backup Key <backup@localhost>,Recovery Key <recovery@localhost>' \
  backup-tools create --system

# Перепаковать цепочку, зашифровав ключ образа для двух получателей.
# Для расшифровки исходных tar-архивов нужен приватный ключ хотя бы одного
# получателя, для нового ключа образа — публичные ключи обоих.
# Вместо BACKUP_KEY_FPR и RECOVERY_KEY_FPR подставьте полные отпечатки
# (40 hex-символов) из gpg --list-keys; допустимы также UID и key ID.
BACKUP_GPG_KEYS='BACKUP_KEY_FPR,RECOVERY_KEY_FPR' \
  backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system
```

### sudo

Системный бэкап, перепаковка и работа с образом используют `sudo` для чтения
файлов с сохранением владельцев, создания SquashFS/LUKS2, управления
device-mapper и монтирования. Пароль sudo запрашивается один раз перед началом
привилегированных операций; скрипт хранит его до завершения и при
необходимости обновляет временную авторизацию sudo, в том числе после
длительных операций. Команды `backup-tools mount/umount/list/extract`
запрашивают пароль сразу после проверки аргументов и путей — до расшифровки
ключа и длительной проверки SHA-256 — и выводят сообщение о начале проверки
образа.

## Конфигурация

Постоянные параметры задаются в `backup.conf`. Скрипты ищут конфигурацию в
следующем порядке:

1. файл из переменной `BACKUP_CONFIG`, если она задана;
2. `backup.conf` рядом со скриптами — при запуске из исходников;
3. `/etc/backup-tools/backup.conf` — для установленного пакета.

Каталог выбранного `backup.conf` доступен при чтении конфигурации как
`BACKUP_CONFIG_DIR` (при запуске из исходников он совпадает с каталогом
скриптов). Это позволяет хранить списки рядом с конфигурацией независимо от
способа запуска; именно так устроен поставляемый `backup.conf`:

```bash
INCLUDE_LIST="${BACKUP_CONFIG_DIR}/include_list.txt"
EXCLUDE_LIST="${BACKUP_CONFIG_DIR}/exclude_list.txt"
```

Поиск конфигурации, назначение параметров и использование `BACKUP_CONFIG_DIR`
также описаны в комментариях самого `backup.conf`.

Параметры конфигурации:

- `BACKUP_DIR` — корень хранилища резервных копий;
- `BACKUP_GPG_KEYS` — получатели GPG (UID, key ID или отпечатки через
  запятую);
- `INCLUDE_LIST`, `EXCLUDE_LIST` — пути к спискам включаемых и исключаемых
  файлов;
- `ZSTD_SYSTEM_LEVEL` — уровень сжатия zstd для системных архивов;
- `ZSTD_INCUS_LEVEL` — уровень сжатия zstd для архивов Incus;
- `ZSTD_THREADS` — число потоков zstd (`0` — автоматически);
- `BACKUP_MIN_FREE_MB` — минимальный свободный объём на диске резервных
  копий.

Переменные окружения имеют приоритет над значениями из `backup.conf`.
Другой файл конфигурации можно указать через
`BACKUP_CONFIG=/path/to/backup.conf`. Если обязательный параметр не задан ни в
конфигурации, ни в окружении (или числовой параметр имеет неверный формат),
скрипт завершается с ошибкой до начала работы.

Перед системным бэкапом `backup-tools create --system` (в том числе в составе
`backup-tools create`) проверяет, что `BACKUP_DIR` находится не на корневой
файловой системе (то есть диск резервных копий смонтирован) и что на нём
достаточно свободного места. Для
тестовых или нестандартных условий проверку точки монтирования можно отключить
`BACKUP_SKIP_MOUNT_CHECK=1`.

## Структура каталогов

Данные хранятся в подкаталогах по месяцам:

```
BACKUP_DIR/
  YYYY.MM/
    system/
      manifest.txt
      backup_system_YYYY.MM.snar
      backup_system_<дата-время>_full.tar.zst.gpg
      backup_system_<дата-время>_inc.tar.zst.gpg
      backup_system_<дата-время>_full.squashfs.luks.img
      backup_system_<дата-время>.luks-key.gpg
      backup_system_<дата-время>.luks-header
    incus/
      containers/<имя>_<дата-время>.tar.gz
      profiles_<дата-время>.tar.zst
      networks_<дата-время>.tar.zst
      database_<дата-время>.tar.zst
```

В каталоге `system` tar-цепочка месяца представлена файлами
`*_full.tar.zst.gpg`, `*_inc.tar.zst.gpg` и `.snar`. После перепаковки вместо
неё там находятся `*.squashfs.luks.img`, `*.luks-key.gpg` и `*.luks-header`.
Ключ и заголовок относятся к тому же моменту времени, что и образ, но не
содержат `_full` в имени.

Справка не копируется в каталоги резервных копий: она входит в пакет
`backup-tools` (`/usr/share/doc/backup-tools/help.md` и `help.ru.md`) и
обновляется вместе с ним. В старых каталогах бэкапов могут остаться `help.md`,
созданные прежними версиями; скрипты их не изменяют и не удаляют.

## Единый CLI backup-tools

Команда `backup-tools` — тонкий диспетчер над теми же скриптами. Она
предоставляет единый интерфейс с подкомандами:

| Команда | Действие |
|---|---|
| `backup-tools create [--system] [--incus] [--full] [--dry-run]` | Создание системного бэкапа и/или бэкапа Incus |
| `backup-tools repack [DIRECTORY]` | Перепаковка месячной tar-цепочки в SquashFS/LUKS2 |
| `backup-tools mount IMAGE MOUNTPOINT` | Монтирование образа только для чтения |
| `backup-tools umount MOUNTPOINT` | Размонтирование и закрытие LUKS2 |
| `backup-tools list IMAGE` | Просмотр списка файлов в образе |
| `backup-tools extract IMAGE DEST` | Распаковка образа в пустой каталог |
| `backup-tools help [COMMAND]` | Краткая справка по CLI или подкоманде |

```bash
# Версия проекта:
backup-tools --version
backup-tools -v

# Справка:
backup-tools --help
backup-tools help
backup-tools help create

# Создание резервных копий:
backup-tools create --system
backup-tools create --incus
backup-tools create --system --incus
backup-tools create --system --full
backup-tools create --dry-run

# Перепаковка и работа с образом:
backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system
backup-tools mount "$IMG" /mnt/backup
backup-tools umount /mnt/backup
backup-tools list "$IMG"
backup-tools extract "$IMG" /mnt/restore
```

Без `--system` и `--incus` команда `create` обрабатывает обе доступные части.
Флаги `--system` и `--incus` выбирают только нужную часть. `--full` относится
к системному бэкапу и несовместим с `--incus`: сочетание `--incus --full`
завершается ошибкой. Вспомогательные скрипты (`create_system_backup.sh`,
`create_incus_backup.sh`, `repack_backup.sh`, `backup_image.sh`) являются
внутренней реализацией в `/usr/lib/backup-tools/`; в `/usr/bin/` устанавливается
только `backup-tools`. Версию проекта выводит только `backup-tools -v` /
`backup-tools --version` (`0.6.0`).

`backup-tools` не меняет правила блокировок и безопасности: он запускает те же
скрипты с теми же зависимостями, конфигурацией и общей блокировкой.

## Создание резервных копий

```bash
backup-tools create --help

# Создать системный бэкап и резервную копию Incus:
backup-tools create

# Создать только системный бэкап:
backup-tools create --system

# Начать новую полную системную цепочку в текущем месяце:
backup-tools create --system --full

# Создать только резервную копию Incus:
backup-tools create --incus

# Показать план действий без изменения файлов:
backup-tools create --dry-run
backup-tools create --system --dry-run
backup-tools create --incus --dry-run
```

Без `--system` и `--incus` команда `backup-tools create` выполняет обе части:
сначала резервную копию Incus (если `incus` установлен), затем системный бэкап.
`--system` выбирает только системный бэкап, `--incus` — только Incus (без
sudo и GPG). `--full` относится к системному бэкапу и несовместим с `--incus`.

Если `incus` не установлен, в совместном запуске бэкап Incus пропускается с
предупреждением, а системный бэкап выполняется; при `--incus` отсутствие
`incus` является ошибкой. Ошибка Incus в совместном запуске не прерывает
системный бэкап. Коды возврата `backup-tools create`: `0` — успех; `1` —
ошибка системного бэкапа (а также ошибка Incus при `--incus` или ошибка
подготовки); `2` — системный бэкап успешен, но бэкап Incus завершился с
ошибкой.

Все операции создания и перепаковки используют одну блокировку
`BACKUP_DIR/.backup.lock`. Поэтому системный бэкап, бэкап Incus и перепаковка
не могут выполняться одновременно; второй процесс завершается с ошибкой до
начала работы. `backup-tools create` при реальном совместном запуске удерживает
эту блокировку на всё время работы. Команды
`backup-tools mount/umount/list/extract` блокировку не берут и могут работать
параллельно с созданием или перепаковкой резервных копий.

### Системный бэкап

Первый запуск в месяце создаёт полный архив
`backup_system_<дата-время>_full.tar.zst.gpg`. Последующие запуски создают
инкрементальные архивы `backup_system_<дата-время>_inc.tar.zst.gpg` относительно
состояния из файла `backup_system_YYYY.MM.snar`. При `--full` создаётся новый
полный архив и начинается новая цепочка; уже существующие архивы не удаляются.

Содержимое системы читается через `tar` с сохранением владельцев, прав, xattrs
и POSIX ACL. Поток сжимается `zstd` и шифруется GnuPG для всех получателей из
`BACKUP_GPG_KEYS`. Имена файлов и параметры архива записываются в
`manifest.txt`:

```
# type	filename	created	size_bytes	sha256
full	backup_system_..._full.tar.zst.gpg	...	...	...
inc	backup_system_..._inc.tar.zst.gpg	...	...	...
```

После создания архив проверяется расшифровкой и `zstd --test`. Для этой
проверки на машине нужен приватный ключ хотя бы одного получателя. Если
доступны только публичные ключи, установите `BACKUP_SKIP_VERIFY=1`: архив
будет создан и зашифрован, но его расшифровка и проверка сразу после создания
выполняться не будут. Права на архивы и `manifest.txt` — `0600`.

### Бэкап Incus

Резервная копия Incus создаётся в `YYYY.MM/incus/` без шифрования и без
использования GPG и sudo. Она содержит:

- `containers/<имя>_<дата-время>.tar.gz` — экспорт контейнера или виртуальной
  машины;
- `profiles_<дата-время>.tar.zst` — JSON-профили (`profiles/*.json`);
- `networks_<дата-время>.tar.zst` — JSON-сети (`networks/*.json`);
- `database_<дата-время>.tar.zst` — SQL-дампы `database/global.sql` и
  `database/local.sql`.

Если `incus` не установлен, в совместном запуске
`backup-tools create` эта часть пропускается с предупреждением. При запуске
`backup-tools create --incus` отсутствие `incus` является ошибкой.

## Ежемесячная перепаковка архивов

Перепаковка выполняется, когда новые инкременты за месяц уже не нужны.
При перепаковке месячных полных и инкрементных архивов создаётся один образ
SquashFS внутри LUKS2, после чего исходные tar-архивы и `.snar` удаляются.

Для перепаковки нужны:

- приватный GPG-ключ хотя бы одного получателя, которым можно расшифровать
  исходные tar-архивы; без него перепаковка невозможна;
- публичные ключи всех получателей из `BACKUP_GPG_KEYS` — для шифрования
  нового ключа образа;
- `sudo`, `mksquashfs`, `unsquashfs`, `cryptsetup` и доступ к
  device-mapper;
- каталог `system` месяца внутри `BACKUP_DIR`.

Перепаковка запускается через `backup-tools repack` из каталога `system`
месяца или из любого места с передачей этого каталога аргументом:

```bash
backup-tools help repack

# Из каталога system месяца (DIRECTORY по умолчанию — текущий):
cd /mnt/data1/@archive/backups/YYYY.MM/system
backup-tools repack

# Из любого каталога с явным путём:
backup-tools repack /mnt/data1/@archive/backups/YYYY.MM/system
```

При запуске из исходников укажите путь к команде в каталоге `src/`, например
`/path/to/backup-tools/src/backup-tools`.

`backup-tools repack` не ищет архивы по маске: он читает `manifest.txt` в
указанном каталоге, проверяет размеры и SHA-256 перечисленных в нём
`full`/`inc` архивов и берёт ту же общую блокировку `BACKUP_DIR/.backup.lock`,
что и скрипты создания бэкапов. Затем он:

1. распаковывает полный и все инкременты во временный каталог внутри
   `BACKUP_DIR` (живая файловая система не изменяется);
2. собирает и проверяет SquashFS
   (`mksquashfs -comp xz -b 1M -Xdict-size 100% -Xbcj x86`), после чего сразу
   удаляет распакованные файлы, не дожидаясь финальной очистки;
3. создаёт LUKS2-контейнер с одним случайным 256-битным ключом и одним
   keyslot, копирует в него SquashFS и сразу удаляет промежуточный файл
   SquashFS из временного каталога, чтобы не занимать диск дважды;
4. сохраняет резервную копию заголовка LUKS2 (`*.luks-header`, права `0600`);
5. записывает ключ и метаданные в `*.luks-key.gpg`, шифруя его для всех
   получателей `BACKUP_GPG_KEYS`;
6. проверяет новый образ и обновляет `manifest.txt`;
7. только после успешной проверки удаляет исходные tar-архивы и `.snar`.

Промежуточные данные всё равно требуют свободного места. При реальных размерах
полный tar занимает около 15 GB, инкременты за месяц — около 20 GB в сумме
(исходные архивы — примерно 35 GB). Во время сборки SquashFS на диске
одновременно находятся исходные архивы, распакованное дерево и SquashFS, а на
этапе создания LUKS2 — исходные архивы, SquashFS и образ LUKS2. Удаление
распакованного дерева и промежуточного SquashFS сразу после их использования
уменьшает пиковый объём, но свободное место на `BACKUP_DIR` нужно заранее
закладывать с запасом на сумму этих объёмов.

Ключ образа хранится в `*.luks-key.gpg` в виде полей: формат
(`squashfs-luks-key-v1`), время создания, имя/размер/SHA-256 образа, LUKS UUID
и `key_hex` (256-битный ключ). Образ можно открыть приватным ключом любого из
получателей, для которых зашифрован этот файл. **Потеря `*.luks-key.gpg`
означает потерю образа**: резервная копия заголовка LUKS2 не заменяет ключ.
Образ, ключ, заголовок и `manifest.txt` нужно хранить рядом и реплицировать
в отдельное хранилище вместе.

По умолчанию после создания проверяется расшифровка нового ключа образа,
монтирование образа через LUKS и чтение SquashFS. Если проверка через
device-mapper недоступна, можно установить `BACKUP_SKIP_VERIFY=1`: тогда
пропускаются расшифровка `*.luks-key.gpg` и проверка SquashFS через LUKS,
но ключ всё равно проверяется на заголовке образа, а исходные tar-архивы
всё равно расшифровываются приватным ключом.

После успешной перепаковки `.snar` удаляется, поэтому цепочка tar-инкрементов
этого месяца не продолжается. Повторный запуск `backup-tools create --system` в
том же каталоге месяца создаст новую полную цепочку и заменит `manifest.txt`;
перепаковку запускайте после завершения инкрементов. При ошибке до публикации
нового образа исходные tar-архивы и `manifest.txt` остаются без изменений,
временные файлы и LUKS-mapper удаляются.

## Работа с SquashFS/LUKS2 образом

После перепаковки в каталоге `YYYY.MM/system/` находятся
`*.squashfs.luks.img`, `*.luks-key.gpg`, `*.luks-header` и `manifest.txt`.
Полная справка по проекту находится в `/usr/share/doc/backup-tools/help.md` и
`/usr/share/doc/backup-tools/help.ru.md` (в исходниках — `docs/help.md` и
`docs/help.ru.md`).

Для работы с образом нужен приватный GPG-ключ хотя бы одного получателя.
`backup-tools mount/umount/list/extract` не используют общую блокировку и могут
работать параллельно с созданием или перепаковкой резервных копий.

Краткая шпаргалка:

```bash
IMG=backup_system_YYYY.MM.DD-HHMMSS_full.squashfs.luks.img

# Показать справку по всем режимам:
backup-tools help mount

# Посмотреть список файлов в образе (без монтирования и извлечения):
backup-tools list "$IMG"

# Смонтировать образ только для чтения:
backup-tools mount "$IMG" /mnt/backup

# ...работать с файлами в /mnt/backup...
# Размонтировать и закрыть LUKS-устройство:
backup-tools umount /mnt/backup

# Полностью распаковать в отсутствующий или пустой каталог:
backup-tools extract "$IMG" /mnt/restore
```

Режим задаётся подкомандой (`mount`, `extract`, `list`, `umount`). Порядок
аргументов везде одинаковый: сначала `IMAGE` (что обрабатываем), затем
`MOUNTPOINT`/`DEST` (куда). Точка монтирования и каталог распаковки должны
отсутствовать или быть пустыми.

Порядок открытия образа: сначала скрипт запрашивает пароль `sudo`, читает
`*.luks-key.gpg`, проверяет размер и SHA-256 образа (выводя сообщение о
проверке), затем выполняет `cryptsetup open --readonly` (появляется
`/dev/mapper/backup-image-...`), и только после этого SquashFS монтируется в
точку монтирования с параметрами `ro,nosuid,nodev`. Пока образ смонтирован,
LUKS2-устройство остаётся открытым. Команда `backup-tools umount MOUNTPOINT`
выполняет операции в обратном порядке:
`umount`, затем `cryptsetup close`. Если размонтировать вручную через `umount`,
LUKS-устройство останется открытым; команда размонтирования `backup-tools`
всё равно найдёт и закроет соответствующий mapper (имя mapper определяется по
пути точки монтирования) либо его можно закрыть вручную через
`sudo cryptsetup close <mapper>`.

`backup-tools list IMAGE` только показывает содержимое образа
(`unsquashfs -ll`) и ничего не распаковывает. `backup-tools extract IMAGE DEST`
полностью извлекает SquashFS через `unsquashfs` в `DEST` и автоматически
закрывает LUKS-устройство после
завершения или ошибки. При распаковке сохраняются владельцы, права, xattrs,
hardlinks, symlinks и FIFO; POSIX ACL SquashFS не поддерживает, поэтому ACL из
tar-архивов при перепаковке не сохраняются.

`backup-tools mount/list/extract` проверяют размер и SHA-256 образа по
расшифрованному `*.luks-key.gpg` до открытия LUKS2 и сообщают о начале этой
проверки. Если
SHA-256, размер или LUKS UUID не совпадают, а также при повреждённом заголовке
LUKS2, скрипт выводит предупреждение и продолжает в аварийном read-only режиме
(при необходимости использует `*.luks-header`), чтобы попытаться спасти
уцелевшие файлы.
Образ при этом никогда не изменяется. Повреждённый образ лучше сначала
скопировать (`cp -a` / `ddrescue`), чтобы не потерять уцелевшие данные.

Ручной вариант открытия и монтирования (например, без `backup-tools`):

```bash
img=backup_system_..._full.squashfs.luks.img
base="${img%_full.squashfs.luks.img}"
# Для расшифровки ключа образа нужен приватный GPG-ключ получателя:
key_hex="$(gpg --decrypt "${base}.luks-key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Открыть только для чтения (при повреждённом заголовке добавить
# --header "${base}.luks-header"):
printf '%s' "$key_hex" | sudo cryptsetup open --readonly --key-file - "$img" backup-image

# Смонтировать только для чтения:
sudo mount -t squashfs -o ro,nosuid,nodev /dev/mapper/backup-image /mnt/backup

# Посмотреть список или распаковать (umask 000 сохраняет точные права файлов):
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

## Восстановление из tar-архивов

Системные tar-архивы (`*_full.tar.zst.gpg` и `*_inc.tar.zst.gpg`)
расшифровываются приватным ключом любого получателя. Они находятся в
`YYYY.MM/system/` до перепаковки; порядок применения инкрементов определяется
строками `manifest.txt`.

### Полное восстановление

```bash
gpg --decrypt backup_system_..._full.tar.zst.gpg \
  | zstd -dc \
  | sudo tar --numeric-owner --same-owner --xattrs --acls \
      --listed-incremental=/dev/null -xpf - -C /mnt/restore
```

Для восстановления прямо в корень системы замените `/mnt/restore` на `/`.
Флаг `--listed-incremental=/dev/null` нужен для корректного применения
инкрементальных архивов (включая удалённые файлы); для полного архива он также
допустим.

### Применение инкрементальных архивов

Инкременты применяются **по очереди, от более ранних к более поздним**, в тот же
каталог:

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

Порядок файлов в `manifest.txt` соответствует порядку применения. Если
инкрементов нет, достаточно распаковать только `*_full.tar.zst.gpg`.

### Расшифровка архива в файл

```bash
gpg --decrypt backup_system_..._full.tar.zst.gpg > archive.tar.zst
tar -I zstd -tvf archive.tar.zst | less
```

### Дополнительные операции с tar- и zstd-файлами

```bash
# Проверить целостность zstd-потока:
zstd -t archive.tar.zst

# Посмотреть или распаковать обычный tar.zst:
tar -I zstd -tvf archive.tar.zst
tar -I zstd -xvf archive.tar.zst -C /mnt/restore

# Разбить архив на части по 3800 MB:
split -d -b 3800M ./archive.tar.zst archive.tar.zst.
```

## Восстановление резервных копий Incus

Архивы Incus не зашифрованы и распаковываются обычными `tar`/`zstd`:

```bash
tar -I zstd -tvf profiles_...tar.zst
tar -I zstd -xf profiles_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf networks_...tar.zst
tar -I zstd -xf networks_...tar.zst -C /tmp/incus-restore

tar -I zstd -tvf database_...tar.zst
tar -I zstd -xf database_...tar.zst -C /tmp/incus-restore

incus import containers/<имя>_<дата-время>.tar.gz <новое-имя>
```
