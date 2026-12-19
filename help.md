# Восстановление системного бэкапа

Ежедневные системные архивы — инкрементальная цепочка
`backup_system_<дата-время>_{full,inc}.tar.zst.gpg`. При перепаковке месяца
она заменяется одним зашифрованным mountable-образом SquashFS внутри LUKS2.
Старые архивы `tar.zst.gpg` остаются восстанавливаемыми прежними способами.

Структура файлов в каталоге `YYYY.MM/system/`:

- `backup_system_<дата-время>_full.tar.zst.gpg` — полный архив (начало цепочки);
- `backup_system_<дата-время>_inc.tar.zst.gpg` — инкрементальные архивы;
- `backup_system_<дата-время>_full.squashfs.luks.img` — образ SquashFS в LUKS2
  (создаётся `repack_backup.sh` вместо цепочки tar-архивов);
- `backup_system_<дата-время>_full.squashfs.key.gpg` — GPG-шифрованный ключ
  образа (bundle: формат, имя/размер/sha256 образа, LUKS UUID, ключ);
- `backup_system_<дата-время>_full.squashfs.luks-header` — резервная копия
  заголовка LUKS2 (без дополнительного GPG-шифрования, права `0600`);
- `manifest.txt` — список файлов: тип, имя, время, размер и sha256;
- `help.md` — эта справка (копируется при каждом бэкапе);
- `backup_system_YYYY.MM.snar` — служебный файл инкрементов (до repack).

Скрипты и конфиг в каталоги бэкапов не копируются: `create_backup.sh`,
`repack_backup.sh`, `backup_image.sh`, `backup.conf`, `include_list.txt` и
`exclude_list.txt` лежат в одном каталоге инструментов рядом друг с другом.
Поэтому обновление скриптов сразу действует для всех месяцев. Справка
`help.md` копируется в каждый созданный каталог бэкапа (`YYYY.MM/system/` и
`YYYY.MM/incus/`), чтобы описание формата и команд восстановления было рядом
с архивами. Старые копии скриптов и `help.txt` в каталогах месяцев больше не
обновляются и не используются — их можно удалить вручную.

## Конфигурация

Постоянные параметры задаются в общем файле `backup.conf` рядом со скриптами:

- `BACKUP_DIR` — корень хранилища бэкапов;
- `BACKUP_GPG_KEYS` — получатели GPG (UID, ID ключа или отпечатки через
  запятую);
- `INCLUDE_LIST`, `EXCLUDE_LIST` — пути к спискам включаемых и исключаемых
  файлов;
- `ZSTD_SYSTEM_LEVEL`, `ZSTD_INCUS_LEVEL`, `ZSTD_THREADS`;
- `BACKUP_MIN_FREE_MB` — минимальный свободный объём на диске бэкапов.

Переменные окружения имеют приоритет над `backup.conf`. Другой файл
конфигурации можно указать через `BACKUP_CONFIG=/path/to/backup.conf`.
Если обязательный параметр не задан ни в `backup.conf`, ни в окружении
(или числовой параметр имеет неверный формат), скрипт завершается с ошибкой
до начала работы.

Образ LUKS2 использует один случайный 256-битный ключ и один LUKS2 keyslot.
`*.key.gpg` шифруется для всех получателей из `BACKUP_GPG_KEYS`, поэтому образ
можно открыть приватным ключом любого из них. **Потеря `*.key.gpg` означает
потерю образа**: резервная копия заголовка LUKS2 не заменяет ключ, её нужно
хранить вместе с образом, ключом и `manifest.txt` и реплицировать отдельно.

## Ключ шифрования

По умолчанию в `backup.conf` указан ключ с UID `Backup Key <backup@localhost>`.
Если при интерактивном запуске этого ключа нет, `create_backup.sh` предложит
его создать.

Список получателей задаётся через `BACKUP_GPG_KEYS` — UID, ID ключа или
отпечатки через запятую. Архив и ключ образа шифруются для всех ключей списка,
поэтому их можно расшифровать приватным ключом любого из них.

```bash
# Найти ключ и посмотреть отпечаток:
gpg --list-secret-keys --keyid-format long "Backup Key <backup@localhost>"

# Создать ключ вручную (GnuPG спросит парольную фразу):
gpg --quick-generate-key "Backup Key <backup@localhost>" rsa4096 encr 0

# Импортировать публичный ключ второго получателя (если его нет на машине):
gpg --import recovery-public.asc

# Бэкап, который можно расшифровать любым из двух ключей:
BACKUP_GPG_KEYS='Backup Key <backup@localhost>,Recovery Key <recovery@localhost>' \
  ./create_backup.sh

# Перепаковать существующую цепочку, зашифровав ключ образа для двух ключей:
BACKUP_GPG_KEYS='FPR1,FPR2' ./repack_backup.sh
```

Для проверки архива после создания на машине с бэкапом нужен приватный ключ
хотя бы одного из получателей. Если здесь хранятся только публичные ключи,
запускайте с `BACKUP_SKIP_VERIFY=1` (файл всё равно будет зашифрован, но его
целостность не будет проверена сразу после создания). При repack с
`BACKUP_SKIP_VERIFY=1` пропускаются расшифровка `*.key.gpg` и проверка
SquashFS через LUKS, но ключ всё равно проверяется на заголовке образа.

## Монтирование, просмотр и восстановление из SquashFS/LUKS2 образа

После repack в каталоге месяца остаются `*.squashfs.luks.img`, `*.key.gpg`,
`*.luks-header` и `manifest.txt`. Для работы с образом нужен приватный
GPG-ключ хотя бы одного получателя.

```bash
TOOLS_DIR=/path/to/backup-tools   # каталог, где лежат скрипты и backup.conf
cd /mnt/data1/@archive/backups/YYYY.MM/system

# Смонтировать образ только для чтения в точку монтирования:
"$TOOLS_DIR/backup_image.sh" --mount backup_system_..._full.squashfs.luks.img /mnt/backup

# ...работать с файлами в /mnt/backup...
# Размонтировать и закрыть LUKS-устройство:
"$TOOLS_DIR/backup_image.sh" --unmount /mnt/backup

# Посмотреть список файлов в образе (без монтирования и извлечения):
"$TOOLS_DIR/backup_image.sh" --list backup_system_..._full.squashfs.luks.img

# Полностью распаковать в пустой каталог (не интерактивно):
"$TOOLS_DIR/backup_image.sh" --extract backup_system_..._full.squashfs.luks.img /mnt/restore
```

Режим всегда задаётся явно ключом `--mount`, `--extract`, `--list` или
`--unmount`; неявного режима по умолчанию нет. Порядок аргументов везде
одинаковый: сначала `IMAGE` (что обрабатываем), затем `MOUNTPOINT`/`DEST`
(куда). Точка монтирования должна отсутствовать или быть пустым каталогом.

Порядок открытия образа: сначала проверяются размер и SHA-256 по
расшифрованному `*.key.gpg`, затем выполняется `cryptsetup open --readonly`
(появляется `/dev/mapper/backup-image-...`), и только после этого SquashFS
монтируется в точку монтирования с параметрами `ro,nosuid,nodev`. Пока образ
смонтирован, LUKS2-устройство остаётся открытым. Команда
`--unmount MOUNTPOINT` выполняет операции в обратном порядке: `umount`, затем
`cryptsetup close`. Если размонтировать вручную через `umount`, LUKS-устройство
останется открытым; `backup_image.sh --unmount MOUNTPOINT` всё равно найдёт и
закроет соответствующий mapper (имя mapper определяется по пути точки
монтирования) либо его можно закрыть вручную через
`sudo cryptsetup close <mapper>`.

`--list` только показывает содержимое образа (`unsquashfs -ll`) и ничего не
распаковывает. `--extract IMAGE DEST` полностью извлекает SquashFS через
`unsquashfs` в `DEST` (каталог должен отсутствовать или быть пустым) и
автоматически закрывает LUKS-устройство после завершения или ошибки. При
распаковке сохраняются владельцы, права, xattrs, hardlinks, symlinks и FIFO;
POSIX ACL SquashFS не поддерживает, поэтому ACL из старых tar-архивов при
перепаковке не сохраняются.

`backup_image.sh` проверяет размер и SHA-256 образа по расшифрованному
`*.key.gpg` до открытия LUKS2. Если SHA-256, размер или LUKS UUID не совпадают,
а также при повреждённом заголовке LUKS2, скрипт выводит предупреждение и
продолжает в аварийном read-only режиме (при необходимости использует
`*.squashfs.luks-header`), чтобы попытаться спасти уцелевшие файлы. Образ при
этом никогда не изменяется. Повреждённый образ всё равно лучше сначала
скопировать (`cp -a` / `ddrescue`), чтобы не потерять уцелевшие данные.

Ручной вариант открытия и монтирования (например, без `backup_image.sh`):

```bash
img=backup_system_..._full.squashfs.luks.img
key_hex="$(gpg --decrypt "${img%.luks.img}.key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Открыть только для чтения (при повреждённом заголовке добавить
# --header "${img%.luks.img}.luks-header"):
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

Восстановление заголовка LUKS2 из резервной копии (выполнять на копии образа):

```bash
cp -a "$img" image.repaired
sudo cryptsetup luksHeaderRestore image.repaired \
  --header-backup-file "${img%.luks.img}.luks-header"
```

## Распаковать старый полный tar-архив (без промежуточного файла)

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

## Применить старые инкрементальные архивы

Инкременты применяются **по очереди, от старых к новым**, в том же каталоге:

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

Порядок файлов в `manifest.txt` уже соответствует порядку применения.
Если инкрементов нет, достаточно распаковать только
`*_full.tar.zst.gpg`.

## Расшифровать старый архив в отдельный файл

```bash
gpg --decrypt backup_system_..._full.tar.zst.gpg > archive.tar.zst
tar -I zstd -tvf archive.tar.zst | less
```

## Перепаковка цепочки в SquashFS/LUKS2

Выполняется вручную, когда новые инкременты уже не нужны (например, в начале
следующего месяца). Запускать можно из каталога `system` месяца или из любого
места, передав этот каталог аргументом (он должен находиться внутри
`BACKUP_DIR` из `backup.conf`):

```bash
TOOLS_DIR=/path/to/backup-tools

"$TOOLS_DIR/repack_backup.sh" --help

# Вариант 1: из каталога system месяца (DIRECTORY по умолчанию — текущий):
cd /mnt/data1/@archive/backups/YYYY.MM/system
"$TOOLS_DIR/repack_backup.sh"

# Вариант 2: из любого каталога с явным путём:
"$TOOLS_DIR/repack_backup.sh" /mnt/data1/@archive/backups/YYYY.MM/system
```

`DIRECTORY` по умолчанию — текущий каталог (`PWD`). Скрипт не ищет образы по
маске: он читает `manifest.txt` в этом каталоге, проверяет перечисленные в нём
`full`/`inc` архивы и должен находиться внутри `BACKUP_DIR` из `backup.conf`.

Скрипт проверит цепочку по `manifest.txt`, распакует полный и все инкременты
во временный каталог внутри `BACKUP_DIR`, соберёт SquashFS
(`mksquashfs -comp xz -b 1M -Xdict-size 100% -Xbcj x86`), упакует его в LUKS2
с одним случайным ключом, сохранит header backup, зашифрует ключ для всех
получателей `BACKUP_GPG_KEYS`, проверит новый образ, обновит `manifest.txt` и
только после этого удалит старые tar-архивы и `.snar`. Нужны пакеты
`squashfs-tools` и `cryptsetup`; для проверки через LUKS нужен доступ к
device-mapper (без него можно `BACKUP_SKIP_VERIFY=1`, но открытие образа всё
равно требует `cryptsetup open` в системе).

После успешного repack `.snar` этого месяца удаляется, поэтому цепочка
tar-инкрементов не продолжается. Повторный запуск `create_backup.sh` в том же
каталоге месяца создаст новую полную цепочку и заменит `manifest.txt`, поэтому
перепаковывайте месяц после завершения инкрементов. Старые архивы
`tar.zst.gpg` до перепаковки (и архивы других месяцев) восстанавливаются
командами выше.

# Бэкап Incus (отдельные файлы, без шифрования)

Каталог `YYYY.MM/incus/`:

- `containers/<имя>_<дата-время>.tar.gz` — экспорт контейнера/ВМ;
- `profiles_<дата-время>.tar.zst` — JSON профилей (`profiles/*.json`);
- `networks_<дата-время>.tar.zst` — JSON сетей (`networks/*.json`);
- `database_<дата-время>.tar.zst` — SQL-дампы `database/global.sql` и
  `database/local.sql`;
- `help.md` — эта справка (копируется при каждом бэкапе).

Просмотр/распаковка:

```bash
tar -I zstd -tvf profiles_...tar.zst
tar -I zstd -xf profiles_...tar.zst -C /tmp/incus-restore
incus import containers/<имя>_<дата-время>.tar.gz <новое-имя>
```

# Дополнительно

```bash
# Проверить целостность zstd-потока:
zstd -t archive.tar.zst

# Распаковать обычный tar.zst:
tar -I zstd -xvf archive.tar.zst

# Разбить архив на части по 3800 MB:
split -d -b 3800M ./archive.tar.zst archive.tar.zst.
```
