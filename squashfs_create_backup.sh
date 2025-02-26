#!/usr/bin/env bash

# set -e


DATETIME=$(date '+%Y.%m.%d-%H%M')
MNOW=$(date +%Y.%m)

BACKUP_DIR="/mnt/data1/@archive/backups"
BACKUP_DIR_SYSTEM="${BACKUP_DIR}/$MNOW/system"
BACKUP_DIR_INCUS="${BACKUP_DIR}/$MNOW/incus"

KEY_FILE="${BACKUP_DIR}/keyfile.bin.gpg"
FILENAME="${BACKUP_DIR_SYSTEM}/backup_system_${DATETIME}.img"
SCRIPT_DIR=$(dirname $(realpath "$0"))
INCLUDE_LIST="${SCRIPT_DIR}/include_list.txt"
EXCLUDE_LIST="${SCRIPT_DIR}/exclude_list.txt"
ZSTD_LEVEL=22

#TODO: Проблема с хранением ключей. Надо разобраться где и как хранить ключи и не забывать от них пароли!!!!

########################################################################
# Options for read - https://www.baeldung.com/linux/read-command:
# -s: does not echo the input line to the standard output stream
# –p prompt: print the prompt text before requesting the input from the standard input stream without a <newline> character
# -t timeout: attempt to read the input for a given period of seconds
# SUDOPASS - это переменная куда read записывает ответ, если переменная не указана в командной строке

# Получаем от пользователя пароль:
if ! read -t 30 -sp "Password for sudo: " SUDOPASS; then
    echo "Password input timed out or failed."
    exit 1
fi
echo # Переводим курсор на новую строку

# Записываем значение SUDOPASS в файл:
TEMP_SUDOPASS=$(mktemp)
chmod 600 "$TEMP_SUDOPASS"
printf "%s" "$SUDOPASS" > "$TEMP_SUDOPASS"

# Validate sudo password:
if ! sudo -klS < "$TEMP_SUDOPASS" &> /dev/null; then
    echo -e "\n\033[31mError: Wrong sudo password. Please try again.\033[0m"
    unset SUDOPASS
    rm -f "$TEMP_SUDOPASS"
    exit 1
fi

# Расшифровываем файл-ключ и сохраняем его во временном файле
# Ключ зашифрован тем же паролем что используется в sudo
TEMP_KEYFILE=$(mktemp)
chmod 600 "$TEMP_KEYFILE"
printf "%s\n" "$SUDOPASS" | gpg --batch --yes --passphrase-fd 0 --decrypt "$KEY_FILE" > "$TEMP_KEYFILE"

# Уничтожаем из памяти переменную, чтобы её не перехватили:
unset SUDOPASS

# Создаём директории
mkdir -p "$BACKUP_DIR_SYSTEM" && mkdir -p "$BACKUP_DIR_INCUS" || { echo -e "\nPath $BACKUP_DIR don't available"; exit 1; }

############################## Бэкап системных файлов ########################

dd if=/dev/zero of="$FILENAME" bs=1M count=0 seek=20480 && \
# Форматируем криптоконтейнер
cryptsetup luksFormat --batch-mode --key-file "$TEMP_KEYFILE" "$FILENAME"

# Обновляем таймаут sudo:
sudo -Sv < "$TEMP_SUDOPASS" &> /dev/null

# Открываем контейнер ключом
sudo cryptsetup open --type luks --batch-mode --key-file "$TEMP_KEYFILE" "$FILENAME" encrypted_backup 2>/dev/null
# Записываем SquashFS образ в открытый LUKS-контейнер
sudo tar -cf - --exclude-from="$EXCLUDE_LIST" --files-from="$INCLUDE_LIST" --ignore-failed-read --warning=no-file-ignored | \
sudo mksquashfs - /dev/mapper/encrypted_backup \
    -tar -noappend -xattrs -no-recovery -comp zstd -Xcompression-level $ZSTD_LEVEL \
    -b 1M -processors $(nproc)

# Обновляем таймаут sudo
sudo -Sv < "$TEMP_SUDOPASS" &> /dev/null
# Закрываем контейнер
sudo cryptsetup close encrypted_backup

echo "Перед измерением. FILENAME=$FILENAME"
echo "Перед измерением. $(du --block-size=1 "$FILENAME" | cut -f1)"

# Определение реального размера sparse-файла
FILESIZE=$(du --block-size=1 "$FILENAME" | cut -f1)

# Усечение sparse-файла до реального размера
truncate -s $FILESIZE "$FILENAME"

# Удаляем расшифрованный ключ
rm -f "$TEMP_KEYFILE"
rm -f "$TEMP_SUDOPASS"
