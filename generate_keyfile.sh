#!/usr/bin/env bash

# ============ Создание keyfile ============
# dd if=/dev/urandom of=keyfile.bin bs=32 count=1
# chmod 600 keyfile.bin

# ===============  Шифрование keyfile ============
# Если используется gpg:
# gpg --symmetric --cipher-algo AES256 keyfile.bin

# Если используется openssl:
# openssl enc -aes-256-cbc -salt -in keyfile.bin -out keyfile.bin.enc

# =============== Дешифрование keyfile ============
# Расшифровка через поток если используется gpg:
# gpg --decrypt keyfile.bin.gpg | sudo cryptsetup open --type luks encrypted_container.img encrypted_container

# или через дескриптор файла:
# sudo cryptsetup open --type luks encrypted_container.img encrypted_container --key-file <(gpg --decrypt keyfile.bin.gpg)

# Расшифровка через поток если используется openssl:
# openssl enc -d -aes-256-cbc -in keyfile.bin.enc | sudo cryptsetup open --type luks encrypted_container.img encrypted_container

# или через дескриптор файла:
# sudo cryptsetup open --type luks /path/to/encrypted_container.img encrypted_backup --key-file <(openssl enc -d -aes-256-cbc -in keyfile.bin.enc)


if [ "$#" -eq 0 ]; then
cat <<EOF
No arguments provided!

USAGE:
    -s | --key-size: Optional. Key size by default 32
    -p | --key-pass: Password for key
    -f | --out-file: Path to output keyfile
EOF
exit 1
fi


while true; do
    case "$1" in
        -s | --key-size)
            if [ -n "$2" ] && [ "${2:0:1}" != "-" ]; then
                KEY_SIZE=$2
                shift 2
            else
                echo "-s or --key-size requires a non-empty option argument"
                exit 1
            fi
            ;;
        -p | --key-pass)
            if [ -n "$2" ] && [ "${2:0:1}" != "-" ]; then
                KEY_PASS=$2
                shift 2
            else
                echo "-p or --key-pass requires a non-empty option argument"
                exit 1
            fi
            ;;
        -f | --out-file)
            if [ -n "$2" ] && [ "${2:0:1}" != "-" ]; then
                KEY_FILE=$2
                shift 2
            else
                echo "-f or --out-file requires a non-empty option argument"
                exit 1
            fi
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done


# Set default values:
KEY_SIZE=${KEY_SIZE:-32}
KEY_FILE=${KEY_FILE:-$(pwd)/keyfile.bin}


dd if=/dev/urandom of="$KEY_FILE" bs=$KEY_SIZE count=1 || exit 1
chmod 600 "$KEY_FILE"

# Создаем временный файл с паролем. Это наиболее безопасный метод передачи пароля
PASSFILE=$(mktemp)
echo -n "$KEY_PASS" > "$PASSFILE"
chmod 600 "$PASSFILE"

gpg --symmetric --cipher-algo AES256 --batch --yes --passphrase-file "$PASSFILE" "$KEY_FILE"

# Удаляем временный файл
rm -f "$PASSFILE"
# Удаляем незашифрованный KEY_FILE
rm "$KEY_FILE"

[ "$?" -eq 0 ] && echo "Done! The keyfile generated to: ${KEY_FILE}.gpg"
