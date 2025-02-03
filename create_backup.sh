#!/usr/bin/env bash

# TODO: Подумать над шифрованием LUKS:
# Важно заметить, что вы можете шифровать не только разделы и диски, но и обычные файлы, создав в них файловую систему и подключив как loop устройство

# set -e


# Options for read - https://www.baeldung.com/linux/read-command:
# -a array: stores the results of the word split operation in an array rather than separate variables
# –e: use the Bash built-in Readline library to read the input line
# -s: does not echo the input line to the standard output stream
# –p prompt: print the prompt text before requesting the input from the standard input stream without a <newline> character
# –i text: print the text as default input on the standard output stream (can only be used in combination with -e)
# -d delim: specify the delimiter of the input line rather than using the <newline> character
# –u fd: read the input line from a given file descriptor
# –r: treat the <backslash> character as it is (cannot be used for escaping special characters)
# -t timeout: attempt to read the input for a given period of seconds
# –N: read exactly N characters from the input unless a timeout occurs or EOF is reached
# $REPLY - это переменная куда read записывает ответ, если переменная не указана в командной строке
# Получаем от пользователя пароль:

PASSWORD=$(read -t 30 -sp "Password for sudo & archive: "; echo $REPLY)
# print new line:
echo ""
# Validate sudo password:
sudo -klS &> /dev/null <<< $PASSWORD || (echo -e '\nWrong sudo password. Try again' && exit 1)

DATETIME=$(date '+%Y.%m.%d-%H%M')
MNOW=$(date +%Y.%m)

ARCHIVES_DIR="/mnt/work/backups"
SCRIPT_DIR=$(dirname $(realpath "$0"))
BACKUP_LIST="${SCRIPT_DIR}/backup_list.txt"
EXCLUDE_LIST="${SCRIPT_DIR}/exclude_list.txt"
export ZSTD_CLEVEL=10  # недокументированная в man-странице переменная окружения позволяет указать степень сжатия для TAR



function msg() {
    echo "==> $1"
}


# https://wiki.archlinux.org/index.php/MariaDB#Backup
# !!!!!!!!!!!! Для MariaDB (Если БД в контейнере, то для контейнера это скорее всего бэкап не нужен):
# MYSQL_USER="backupuser"
# MYSQL_PASSWD="ASop[]90"
# mysqldump --triggers --routines --events --user=$MYSQL_USER --password=$MYSQL_PASSWD --databases mysql > ~/backup/dumps/mysql_$DATETIME.sql
# mysqldump --triggers --routines --events --user=$MYSQL_USER --password=$MYSQL_PASSWD --databases digikam_core > ~/backup/dumps/mysql_digikam_core_$DATETIME.sql
# mysqldump --triggers --routines --events --user=$MYSQL_USER --password=$MYSQL_PASSWD --databases digikam_face > ~/backup/dumps/mysql_digikam_face_$DATETIME.sql
# mysqldump --triggers --routines --events --user=$MYSQL_USER --password=$MYSQL_PASSWD --databases digikam_similarity > ~/backup/dumps/mysql_digikam_similarity_$DATETIME.sql
# mysqldump --triggers --routines --events --user=$MYSQL_USER --password=$MYSQL_PASSWD --databases digikam_thumbs > ~/backup/dumps/mysql_digikam_thumbs_$DATETIME.sql

################################################ Бэкап контейнеров #######################################################
BACKUP_DIR="${ARCHIVES_DIR}/incus"
mkdir -p "${BACKUP_DIR}"
BACKUP_FILENAME="${BACKUP_DIR}/backup_incus_${DATETIME}.tar.zst"

if pacman -Q incus > /dev/null 2>&1; then
    # Выделяем место в /tmp (файловая система в ОЗУ), чтобы не насиловать SSD:
    TMP_DIR=$(mktemp -d -t backup-XXXXXXXXXX)
    mkdir -p $TMP_DIR/containers
    mkdir -p $TMP_DIR/profiles
    mkdir -p $TMP_DIR/networks
    cd $TMP_DIR

    for CNAME in $(incus list --format=csv --columns=n)
    do
        msg "Create backup image container: ${CNAME}"
        incus export ${CNAME} ./containers/${CNAME}_${DATETIME}.tar.gz --instance-only
    done

    # Incus API Documentation: https://linuxcontainers.org/incus/docs/main/rest-api-spec/#
    for NAME in $(curl -s --unix-socket /var/lib/incus/unix.socket a/1.0/profiles | jq --raw-output '.metadata[]' | cut -f 4 -d '/')
    do
        curl -s --unix-socket /var/lib/incus/unix.socket a/1.0/profiles/$NAME | jq '.metadata' > ./profiles/$NAME.json
    done

    for NAME in $(curl -s --unix-socket /var/lib/incus/unix.socket a/1.0/networks | jq --raw-output '.metadata[]' | cut -f 4 -d '/')
    do
        curl -s --unix-socket /var/lib/incus/unix.socket a/1.0/networks/$NAME | jq '.metadata' > ./networks/$NAME.json
    done

    echo "$PASSWORD" | sudo --stdin --preserve-env -- tar --verbose --zstd --create --file="${BACKUP_FILENAME}" . && \
    sync "${BACKUP_FILENAME}"  # Synchronize cached writes to persistent storage

    # Лишний раз проверяем и удаляем временный каталог
    if [ -d "$TMP_DIR" ] && [[ "$TMP_DIR" != "/" ]]; then
        rm -rf "$TMP_DIR"
    fi
fi


################################################ Бэкап системных файлов #######################################################
BACKUP_DIR="${ARCHIVES_DIR}/system/${MNOW}"
mkdir -p "$BACKUP_DIR"
BACKUP_FILENAME="${BACKUP_DIR}/backup_system_${DATETIME}.tar.zst.gpg"

HELPTEXT="
# Все архивы в этом каталоге инкрементные и зашифрованы GPG с парольной фразой пользователя.
# Чтобы распаковать архив на нужную дату, нужно распаковать первый полный архив, а затем
# последовательно распаковать инкрементные tar-архивы в этот же каталог до нужной даты.

# Расшифровать архив:
gpg --decrypt --batch --passphrase="MYPASS" archive.tar.zst.gpg > archive.tar.zst

# Распаковать архив зашифрованный паролем в текущую директорию:
gpg --decrypt --batch --passphrase="MYPASS" archive.tar.zst.gpg | tar -I zstd -xv

# ================ Дополнительно =========================

# Распаковать архив tar.zst:
tar -I zstd -xvf archive.tar.zst

# Если нужно извлечь только конкретные каталоги из архива:
tar -xjGf levelX.tar --wildcards 'example/foo*' 'example/bar*'

# Разбить архив на части по 3800 Mb:
split -d -b 3800M ./archive.tar.zst archive.tar.zst.
"

# Создадим Help-файл:
if [ ! -f "$BACKUP_DIR/help.txt" ]; then
    echo "$HELPTEXT" > "$BACKUP_DIR/help.txt"
fi

# Скопируем скрипт перепаковки архивов в один архив
if [ ! -f "$BACKUP_DIR/repack_backup.sh" ]; then
    cp repack_backup.sh "$BACKUP_DIR/repack_backup.sh"
    chmod +x "$BACKUP_DIR/repack_backup.sh"
fi

# https://devpew.com/blog/linux-backups/
# https://github.com/facebook/zstd/blob/dev/programs/README.md#restricted-usage-of-environment-variables
# Опция --batch для gpg отключает запрос-диалог парольной фразы - https://unix.stackexchange.com/questions/60213/gpg-asks-for-password-even-with-passphrase
# 
# Ещё некоторые опции для TAR:
# --absolute-names
# --file="$BACKUP_FILENAME"

echo "$PASSWORD" | sudo --stdin --preserve-env -- tar \
    --verbose \
    --exclude-from="$EXCLUDE_LIST" \
    --files-from="$BACKUP_LIST" \
    --zstd \
    --create \
    --listed-incremental="${BACKUP_DIR}/backup_system_${MNOW}.snar" | gpg --symmetric --passphrase="$PASSWORD" --batch --output="$BACKUP_FILENAME" && \
sync "$BACKUP_FILENAME"  # Synchronize cached writes to persistent storage (HDD)
