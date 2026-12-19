# Работа с образом резервной копии системы

В этом каталоге находится готовый системный образ и его спутники:

- `backup_system_YYYY.MM.DD-HHMMSS_full.squashfs.luks.img` — SquashFS внутри
  LUKS2-контейнера;
- `backup_system_YYYY.MM.DD-HHMMSS.luks-key.gpg` — зашифрованный GPG ключ
  LUKS2 и метаданные образа;
- `backup_system_YYYY.MM.DD-HHMMSS.luks-header` — резервная копия заголовка
  LUKS2;
- `manifest.txt` — список файлов, их размеры и SHA-256.

Храните и копируйте все эти файлы вместе. **Потеря `*.luks-key.gpg` означает
потерю образа**: резервная копия заголовка не заменяет ключ. Для работы с
образом нужен приватный GPG-ключ хотя бы одного получателя, которому
зашифрован `*.luks-key.gpg`, и `sudo`.

## Программа backup_image.sh

Скрипт `backup_image.sh` находится в каталоге инструментов резервного
копирования (`TOOLS_DIR`). Он проверяет размер и SHA-256 образа, открывает
LUKS2 только для чтения и не изменяет образ.

```bash
TOOLS_DIR=/path/to/backup-tools
IMG=backup_system_YYYY.MM.DD-HHMMSS_full.squashfs.luks.img

# Показать справку по всем режимам:
"$TOOLS_DIR/backup_image.sh" --help

# Посмотреть список файлов в образе:
"$TOOLS_DIR/backup_image.sh" --list "$IMG"

# Смонтировать образ только для чтения:
"$TOOLS_DIR/backup_image.sh" --mount "$IMG" /mnt/backup

# ...работать с файлами в /mnt/backup...

# Размонтировать и закрыть LUKS-устройство:
"$TOOLS_DIR/backup_image.sh" --umount /mnt/backup

# Полностью распаковать образ в отсутствующий или пустой каталог:
"$TOOLS_DIR/backup_image.sh" --extract "$IMG" /mnt/restore
```

Режим всегда задаётся явно ключом `--mount`, `--extract`, `--list` или
`--umount`; вызов без аргументов выводит справку. Аргументы указываются в
порядке: сначала `IMAGE`, затем `MOUNTPOINT` или `DEST`. Точка монтирования и
каталог распаковки должны отсутствовать или быть пустыми.

Пароль `sudo` запрашивается в начале работы, до расшифровки ключа и проверки
SHA-256. Если размер или SHA-256 не совпадают, а также при повреждённом
заголовке LUKS2, скрипт выводит предупреждение и продолжает в аварийном
read-only режиме (при необходимости используя `*.luks-header`), чтобы спасти
уцелевшие файлы. Повреждённый образ перед попытками восстановления лучше
скопировать (`cp -a` или `ddrescue`).

Команда `--umount MOUNTPOINT` размонтирует файловую систему SquashFS и затем
закрывает соответствующий LUKS-mapper. Если файловая система была
размонтирована вручную через `umount`, команда `--umount` всё равно закроет
оставшийся открытым mapper.

## Ручное открытие и монтирование

Если нужно выполнить операции без `backup_image.sh`:

```bash
img=backup_system_YYYY.MM.DD-HHMMSS_full.squashfs.luks.img
base="${img%_full.squashfs.luks.img}"

# Расшифровать ключ LUKS2 (нужен приватный GPG-ключ получателя):
key_hex="$(gpg --decrypt "${base}.luks-key.gpg" | sed -n 's/^key_hex=//p')"
sha256sum "$img"

# Открыть образ только для чтения:
# при повреждённом заголовке добавить --header "${base}.luks-header"
printf '%s' "$key_hex" | sudo cryptsetup open --readonly --key-file - "$img" backup-image

# Смонтировать SquashFS только для чтения:
sudo mkdir -p /mnt/backup
sudo mount -t squashfs -o ro,nosuid,nodev /dev/mapper/backup-image /mnt/backup

# Посмотреть список или распаковать:
sudo unsquashfs -ll /dev/mapper/backup-image
sudo sh -c 'umask 000; exec unsquashfs -no-progress -d "$1" "$2"' \
  sh /mnt/restore /dev/mapper/backup-image

# Размонтировать и закрыть:
sudo umount /mnt/backup
sudo cryptsetup close backup-image
unset key_hex
```

Для восстановления заголовка LUKS2 из резервной копии выполните операцию на
копии образа:

```bash
cp -a "$img" image.repaired
sudo cryptsetup luksHeaderRestore image.repaired \
  --header-backup-file "${base}.luks-header"
```

Полное описание всех скриптов и создания резервных копий находится в файле
`help.md` в каталоге инструментов (`TOOLS_DIR`), из которого запускаются
скрипты.
