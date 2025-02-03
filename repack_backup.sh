#!/usr/bin/env bash


PASSWORD=$(read -t 30 -sp "Password for sudo & archive: "; echo $REPLY)
# print new line:
echo ""
# Validate sudo password:
sudo -klS &> /dev/null <<< $PASSWORD || (echo -e '\nWrong sudo password. Try again' && exit 1)


REPACKDIR="$(pwd)/repack/"
mkdir -p $REPACKDIR
BACKUP_FILENAME="$(pwd)/backup_system_${PWD##*/}.tar.zst.gpg"


for efile in $(ls | grep -E '\.gpg$' | sort); do
    afile="$(echo "$efile" | sed -e 's/.gpg$//')"
    echo "===> Decrypt $efile"
    echo "$PASSWORD" | sudo --stdin --preserve-env -- gpg --decrypt --batch --passphrase="$PASSWORD" "$efile" > $afile && rm "$efile"
    [ $? -ne 0 ] && echo "===> Error Decrypt ($?) !!!!" && exit 1
    echo "===> Extract $afile" && \
    echo "$PASSWORD" | sudo --stdin --preserve-env -- tar -I zstd --same-owner --directory "$REPACKDIR" -xf $afile && rm "$afile"
    [ $? -ne 0 ] && echo "===> Error Decrypt ($?) !!!!" && exit 2
done

echo "===> Create a new encrypted archive: $BACKUP_FILENAME"

cd "$REPACKDIR" && \
echo "$PASSWORD" | \
sudo --stdin --preserve-env -- tar --zstd --create * | gpg --symmetric --passphrase="$PASSWORD" --batch --output="$BACKUP_FILENAME" && \
sync "$BACKUP_FILENAME"  && \
echo "$PASSWORD" | sudo --stdin --preserve-env -- rm -rf "$REPACKDIR"

[ $? -eq 0 ] && echo "===> Done!"
