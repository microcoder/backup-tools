# Maintainer: Vladimir Demenev <vademenev@gmail.com>
#
# Local development PKGBUILD. Replace the git source below with the GitHub
# release archive URL after the public repository and the v0.6.0 tag exist.

pkgname=backup-tools
pkgver=0.6.0
pkgrel=1
pkgdesc="Backup tools for system and Incus with SquashFS/LUKS2 image repacking"
arch=('any')
license=('MIT')
depends=(
    'bash'
    'coreutils'
    'util-linux'
    'tar'
    'zstd'
    'gnupg'
    'sudo'
    'gawk'
    'findutils'
    'squashfs-tools'
    'cryptsetup'
)
optdepends=(
    'incus: create and export Incus backups'
    'jq: process Incus API responses'
)
makedepends=('git')
backup=(
    'etc/backup-tools/backup.conf'
    'etc/backup-tools/include_list.txt'
    'etc/backup-tools/exclude_list.txt'
)
source=("${pkgname}.git::git+file://${startdir}")
sha256sums=('SKIP')

package() {
    local src="${srcdir}/${pkgname}.git"
    local libdir="${pkgdir}/usr/lib/backup-tools"
    local bindir="${pkgdir}/usr/bin"
    local configdir="${pkgdir}/etc/backup-tools"
    local docdir="${pkgdir}/usr/share/doc/backup-tools"
    local licensedir="${pkgdir}/usr/share/licenses/backup-tools"
    local cmd

    install -d "${libdir}" "${bindir}" "${configdir}" "${docdir}" "${licensedir}"

    install -m 0644 "${src}/backup_common.sh" "${libdir}/backup_common.sh"
    install -m 0755 \
        "${src}/backup-tools" \
        "${src}/backup_image.sh" \
        "${src}/create_backup.sh" \
        "${src}/create_incus_backup.sh" \
        "${src}/create_system_backup.sh" \
        "${src}/repack_backup.sh" \
        "${libdir}/"

    for cmd in backup-tools backup_image.sh create_backup.sh \
        create_incus_backup.sh create_system_backup.sh repack_backup.sh; do
        ln -s "../lib/backup-tools/${cmd}" "${bindir}/${cmd}"
    done

    install -m 0644 "${src}/backup.conf" "${configdir}/backup.conf"
    install -m 0644 "${src}/include_list.txt" "${configdir}/include_list.txt"
    install -m 0644 "${src}/exclude_list.txt" "${configdir}/exclude_list.txt"

    install -m 0644 "${src}/help.md" "${docdir}/help.md"
    install -m 0644 "${src}/LICENSE" "${licensedir}/LICENSE"
}
