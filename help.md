# Резервное копирование и восстановление

## Назначение и состав инструментов

Инструменты создают резервные копии системы и Incus в `BACKUP_DIR` и позволяют
работать с ними без распаковки всей резервной копии.

Все скрипты, конфигурация и списки файлов находятся в одном каталоге
инструментов (`TOOLS_DIR`):

- `create_system_backup.sh` — создание системных архивов;
- `create_incus_backup.sh` — создание резервных копий Incus;
- `create_backup.sh` — необязательный оркестратор, который запускает
  `create_incus_backup.sh` и `create_system_backup.sh` в одном сеансе;
- `backup_common.sh` — общие функции скриптов (не запускается напрямую);
- `repack_backup.sh` — ежемесячная перепаковка системных tar-архивов в один
  образ SquashFS внутри LUKS2;
- `backup_image.sh` — монтирование, просмотр, распаковка и размонтирование
  SquashFS/LUKS2 образа;
- `backup.conf` — общие постоянные настройки;
- `include_list.txt`, `exclude_list.txt` — списки включаемых и исключаемых
  файлов для системного бэкапа;
- `help.md` — эта справка.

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
| Системный бэкап (`create_system_backup.sh`) | Все получатели из `BACKUP_GPG_KEYS` | Хотя бы одного получателя — для проверки созданного архива; без приватного ключа используется `BACKUP_SKIP_VERIFY=1` |
| Бэкап Incus (`create_incus_backup.sh`) | Не используются | Не нужен |
| Перепаковка (`repack_backup.sh`) | Все получатели из `BACKUP_GPG_KEYS` — для новых ключей образа | Нужен для расшифровки исходных tar-архивов; также для проверки нового ключа образа, если не задан `BACKUP_SKIP_VERIFY=1` |
| Работа с образом (`backup_image.sh`) | Не используются | Хотя бы одного получателя — для расшифровки `*.luks-key.gpg` |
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
`create_system_backup.sh` (в том числе при запуске через `create_backup.sh`)
при интерактивном запуске предложит создать его. Для других значений
`BACKUP_GPG_KEYS` отсутствующий ключ считается ошибкой.

```bash
TOOLS_DIR=/path/to/backup-tools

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
  "$TOOLS_DIR/create_system_backup.sh"

# Перепаковать цепочку, зашифровав ключ образа для двух получателей.
# Для расшифровки исходных tar-архивов нужен приватный ключ хотя бы одного
# получателя, для нового ключа образа — публичные ключи обоих.
# Вместо BACKUP_KEY_FPR и RECOVERY_KEY_FPR подставьте полные отпечатки
# (40 hex-символов) из gpg --list-keys; допустимы также UID и key ID.
BACKUP_GPG_KEYS='BACKUP_KEY_FPR,RECOVERY_KEY_FPR' \
  "$TOOLS_DIR/repack_backup.sh" /path/to/BACKUP_DIR/YYYY.MM/system
```

### sudo

Системный бэкап, перепаковка и работа с образом используют `sudo` для чтения
файлов с сохранением владельцев, создания SquashFS/LUKS2, управления
device-mapper и монтирования. Пароль sudo запрашивается один раз перед началом
привилегированных операций; скрипт хранит его до завершения и при
необходимости обновляет временную авторизацию sudo, в том числе после
длительных операций.

## Конфигурация

Постоянные параметры задаются в файле `backup.conf` рядом со скриптами:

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

Перед системным бэкапом `create_system_backup.sh` (и оркестратор через него)
проверяет, что `BACKUP_DIR` находится не на корневой файловой системе (то есть
диск резервных копий смонтирован) и что на нём достаточно свободного места. Для
тестовых или нестандартных условий проверку точки монтирования можно отключить
`BACKUP_SKIP_MOUNT_CHECK=1`.

## Структура каталогов

Данные хранятся в подкаталогах по месяцам:

```
BACKUP_DIR/
  YYYY.MM/
    system/
      help.md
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
содержат `_full` в имени. Справка `help.md` копируется в `YYYY.MM/system/`
при каждом системном бэкапе.

## Создание резервных копий

### Самостоятельный запуск

`create_system_backup.sh` и `create_incus_backup.sh` можно запускать напрямую,
независимо друг от друга. Каждый скрипт сам читает `backup.conf`, проверяет
свои зависимости и берёт общую блокировку.

```bash
TOOLS_DIR=/path/to/backup-tools

"$TOOLS_DIR/create_system_backup.sh" --help
"$TOOLS_DIR/create_incus_backup.sh" --help

# Создать только системный бэкап:
"$TOOLS_DIR/create_system_backup.sh"

# Начать новую полную системную цепочку в текущем месяце:
"$TOOLS_DIR/create_system_backup.sh" --full

# Создать только резервную копию Incus:
"$TOOLS_DIR/create_incus_backup.sh"

# Показать план действий без изменения файлов:
"$TOOLS_DIR/create_system_backup.sh" --dry-run
"$TOOLS_DIR/create_incus_backup.sh" --dry-run
```

### Оркестратор

`create_backup.sh` — необязательная обёртка для совместного запуска. Она
поддерживает `--only system|incus`, `--full` и `--dry-run`.

```bash
# Создать системный бэкап и резервную копию Incus:
"$TOOLS_DIR/create_backup.sh"

# Создать только системный бэкап:
"$TOOLS_DIR/create_backup.sh" --only system

# Создать только резервную копию Incus:
"$TOOLS_DIR/create_backup.sh" --only incus

# Показать план действий без изменения файлов:
"$TOOLS_DIR/create_backup.sh" --dry-run
```

`--only system` пропускает Incus, `--only incus` пропускает систему и не
требует sudo и GPG. Без `--only` выполняются обе части; ошибка Incus не
прерывает системный бэкап, но итоговый код возврата будет ненулевым.

Все скрипты создания и перепаковки используют одну блокировку
`BACKUP_DIR/.backup.lock`. Поэтому системный бэкап, бэкап Incus и перепаковка
не могут выполняться одновременно; второй процесс завершается с ошибкой до
начала работы. Оркестратор удерживает эту блокировку на всё время совместного
запуска. `backup_image.sh` блокировку не берёт и может работать параллельно с
созданием или перепаковкой резервных копий.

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

Если `incus` не установлен, `create_incus_backup.sh` пропускает эту часть с
предупреждением. При запуске через `create_backup.sh --only incus` отсутствие
`incus` является ошибкой.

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

Запускать скрипт можно из каталога `system` месяца или из любого места,
передав этот каталог аргументом:

```bash
TOOLS_DIR=/path/to/backup-tools

"$TOOLS_DIR/repack_backup.sh" --help

# Из каталога system месяца (DIRECTORY по умолчанию — текущий):
cd /mnt/data1/@archive/backups/YYYY.MM/system
"$TOOLS_DIR/repack_backup.sh"

# Из любого каталога с явным путём:
"$TOOLS_DIR/repack_backup.sh" /mnt/data1/@archive/backups/YYYY.MM/system
```

`repack_backup.sh` не ищет архивы по маске: он читает `manifest.txt` в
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
этого месяца не продолжается. Повторный запуск `create_system_backup.sh` в том
же каталоге месяца создаст новую полную цепочку и заменит `manifest.txt`;
перепаковку запускайте после завершения инкрементов. При ошибке до публикации
нового образа исходные tar-архивы и `manifest.txt` остаются без изменений,
временные файлы и LUKS-mapper удаляются.

## Работа с SquashFS/LUKS2 образом

После перепаковки в каталоге `YYYY.MM/system/` находятся
`*.squashfs.luks.img`, `*.luks-key.gpg`, `*.luks-header` и `manifest.txt`.
Для работы с образом нужен приватный GPG-ключ хотя бы одного получателя.
`backup_image.sh` не использует общую блокировку и может работать параллельно
с созданием или перепаковкой резервных копий.

```bash
TOOLS_DIR=/path/to/backup-tools
cd /mnt/data1/@archive/backups/YYYY.MM/system

# Смонтировать образ только для чтения в точку монтирования:
"$TOOLS_DIR/backup_image.sh" --mount backup_system_..._full.squashfs.luks.img /mnt/backup

# ...работать с файлами в /mnt/backup...
# Размонтировать и закрыть LUKS-устройство:
"$TOOLS_DIR/backup_image.sh" --unmount /mnt/backup

# Посмотреть список файлов в образе (без монтирования и извлечения):
"$TOOLS_DIR/backup_image.sh" --list backup_system_..._full.squashfs.luks.img

# Полностью распаковать в пустой каталог:
"$TOOLS_DIR/backup_image.sh" --extract backup_system_..._full.squashfs.luks.img /mnt/restore
```

Режим всегда задаётся явно ключом `--mount`, `--extract`, `--list` или
`--unmount`; неявного режима по умолчанию нет. Порядок аргументов везде
одинаковый: сначала `IMAGE` (что обрабатываем), затем `MOUNTPOINT`/`DEST`
(куда). Точка монтирования и каталог распаковки должны отсутствовать или быть
пустыми.

Порядок открытия образа: сначала проверяются размер и SHA-256 образа по
расшифрованному `*.luks-key.gpg`, затем выполняется
`cryptsetup open --readonly` (появляется `/dev/mapper/backup-image-...`), и
только после этого SquashFS монтируется в точку монтирования с параметрами
`ro,nosuid,nodev`. Пока образ смонтирован, LUKS2-устройство остаётся открытым.
Команда `--unmount MOUNTPOINT` выполняет операции в обратном порядке: `umount`,
затем `cryptsetup close`. Если размонтировать вручную через `umount`,
LUKS-устройство останется открытым; `backup_image.sh --unmount MOUNTPOINT`
всё равно найдёт и закроет соответствующий mapper (имя mapper определяется по
пути точки монтирования) либо его можно закрыть вручную через
`sudo cryptsetup close <mapper>`.

`--list` только показывает содержимое образа (`unsquashfs -ll`) и ничего не
распаковывает. `--extract IMAGE DEST` полностью извлекает SquashFS через
`unsquashfs` в `DEST` и автоматически закрывает LUKS-устройство после
завершения или ошибки. При распаковке сохраняются владельцы, права, xattrs,
hardlinks, symlinks и FIFO; POSIX ACL SquashFS не поддерживает, поэтому ACL из
tar-архивов при перепаковке не сохраняются.

`backup_image.sh` проверяет размер и SHA-256 образа по расшифрованному
`*.luks-key.gpg` до открытия LUKS2. Если SHA-256, размер или LUKS UUID не
совпадают, а также при повреждённом заголовке LUKS2, скрипт выводит
предупреждение и продолжает в аварийном read-only режиме (при необходимости
использует `*.luks-header`), чтобы попытаться спасти уцелевшие файлы.
Образ при этом никогда не изменяется. Повреждённый образ лучше сначала
скопировать (`cp -a` / `ddrescue`), чтобы не потерять уцелевшие данные.

Ручной вариант открытия и монтирования (например, без `backup_image.sh`):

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
