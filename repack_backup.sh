#!/usr/bin/env bash


PASSWORD=$(read -t 30 -sp "Password for sudo & archive: "; echo $REPLY)
# print new line:
echo ""
# Validate sudo password:
sudo -klS &> /dev/null <<< $PASSWORD || (echo -e '\nWrong sudo password. Try again' && exit 1)


REPACKDIR="$(pwd)/repack/"
mkdir -p $REPACKDIR
BACKUP_FILENAME="$(pwd)/backup_system_${PWD##*/}.tar.zst.gpg"


remove_old_vscode_extensions() {
    local ext_dir="${REPACKDIR}/home/*/.vscode/extensions"
    [ ! -d "$ext_dir" ] && return

    # Получаем список всех расширений
    local ext
    declare -A latest

    # Собираем базовые имена и определяем новейшую версию
    while IFS= read -r -d '' ext; do
        # Извлекаем базовое имя: убираем -версия[-платформа]
        if [[ "$ext" =~ ^([a-zA-Z0-9._-]+)-[0-9]+(\.[0-9]+)* ]]; then
            base="${BASH_REMATCH[1]}"
            full_path="$ext_dir/$ext"

            # Сравниваем версии: используем sort -V через временное хранение
            if [[ -z "${latest[$base]}" ]] || \
               [[ "$(printf '%s\n%s' "${latest[$base]##*/}" "$ext" | sort -V | tail -n1)" == "$ext" ]]; then
                latest[$base]="$full_path"
            fi
        fi
    done < <(find "$ext_dir" -maxdepth 1 -type d -name '*-[0-9]*' -printf '%f\0')

    # Теперь выводим ВСЕ папки, кроме последних
    while IFS= read -r -d '' ext; do
        if [[ "$ext" =~ ^([a-zA-Z0-9._-]+)-[0-9]+(\.[0-9]+)* ]]; then
            base="${BASH_REMATCH[1]}"
            full_path="$ext_dir/$ext"
            if [[ "${latest[$base]}" != "$full_path" ]]; then
                echo "Delete: $full_path"
                rm -rf "$full_path"
            fi
        fi
    done < <(find "$ext_dir" -maxdepth 1 -type d -name '*-[0-9]*' -printf '%f\0')
}


# ======================================= Begin

for efile in $(ls | grep -E '\.gpg$' | sort); do
    afile="$(echo "$efile" | sed -e 's/.gpg$//')"
    echo "===> Decrypt $efile"
    echo "$PASSWORD" | sudo --stdin --preserve-env -- gpg --decrypt --batch --passphrase="$PASSWORD" "$efile" > $afile && rm "$efile"
    [ $? -ne 0 ] && echo "===> Error Decrypt ($?) !!!!" && exit 1
    echo "===> Extract $afile" && \
    echo "$PASSWORD" | sudo --stdin --preserve-env -- tar -I zstd --same-owner --directory "$REPACKDIR" -xf $afile && rm "$afile"
    [ $? -ne 0 ] && echo "===> Error Decrypt ($?) !!!!" && exit 2
done


echo "===> Cleanup duplicates (old vscode etensions, etc)"

remove_old_vscode_extensions


echo "===> Create a new encrypted archive: $BACKUP_FILENAME"

echo "$PASSWORD" \
  | sudo --stdin --preserve-env -- tar --create --directory="$REPACKDIR" .\
  | zstd --threads=0 -19 \
  | gpg --symmetric \
        --cipher-algo=AES256 \
        --compress-algo=none \
        --passphrase="$PASSWORD" \
        --batch \
        --output="$BACKUP_FILENAME" && \
sync "$BACKUP_FILENAME"

[ $? -eq 0 ] && echo "===> Done!"

# =================Расшифровать:
# Если зашифрован — сначала расшифруйте в поток:
# gpg --decrypt --passphrase="$PASSWORD" --batch "$BACKUP_FILENAME" \
#   | zstd -d \
#   | tar -t
