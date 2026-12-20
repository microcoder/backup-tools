# backup-tools

[English](README.md) | **Русский**

`backup-tools` создаёт зашифрованные резервные копии системы и Incus,
перепаковывает месячные цепочки системных tar-архивов в единый образ SquashFS
внутри LUKS2 и позволяет просматривать, монтировать, распаковывать и
размонтировать этот образ без распаковки всей резервной копии.

## Возможности

- Системные бэкапы с инкрементальными цепочками GNU tar, сжатием zstd и
  шифрованием GnuPG для нескольких получателей.
- Резервные копии Incus: инстансы, профили, сети и базы данных.
- Ежемесячная перепаковка tar-цепочки в монтируемый образ SquashFS/LUKS2 с
  резервными копиями ключа и заголовка LUKS2.
- Монтирование образа только для чтения, просмотр списка, распаковка и
  аварийное восстановление повреждённых образов.
- Единый CLI `backup-tools` с подкомандами `create`, `repack`, `mount`,
  `umount`, `list`, `extract` и `help`.
- Общая блокировка, запрещающая одновременные создание и перепаковку, при
  сохранении доступа к образам.

## Требования

Необходимые пакеты Arch Linux перечислены в `packaging/arch/PKGBUILD`:
`bash`, `coreutils`, `util-linux`, `tar`, `zstd`, `gnupg`, `sudo`, `gawk`,
`findutils`, `squashfs-tools` и `cryptsetup`. Необязательные пакеты: `incus`
(для резервных копий Incus) и `jq` (для обработки ответов Incus API).

Также нужны хотя бы один GPG-ключ в `BACKUP_GPG_KEYS`, смонтированный каталог
резервных копий `BACKUP_DIR` (не на корневой файловой системе) с достаточным
свободным местом и доступ `sudo` для системных бэкапов, перепаковки и работы с
образом.

## Установка

### Пакет Arch Linux

Рецепт пакета находится в `packaging/arch/PKGBUILD`. Сборка выполняется из
закоммиченного HEAD репозитория:

```bash
cd packaging/arch
makepkg -f
sudo pacman -U backup-tools-0.6.0-1-any.pkg.tar.zst
```

Установленный пакет содержит:

- `/usr/bin/backup-tools` — единственную общедоступную команду (симлинк в
  `/usr/lib/backup-tools/`);
- `/usr/lib/backup-tools/` — внутренние скрипты и общую библиотеку;
- `/etc/backup-tools/backup.conf`, `include_list.txt`, `exclude_list.txt` —
  конфигурацию и списки include/exclude;
- `/usr/share/doc/backup-tools/help.md` и `help.ru.md` — полную справку;
- `/usr/share/licenses/backup-tools/LICENSE`.

### Запуск из исходников

Для разработки и тестирования установка не требуется. Структура проекта:

```
src/                  CLI, внутренние скрипты, конфигурация, списки include/exclude
docs/                 help.md (английская справка) и help.ru.md (русская)
tests/run_tests.sh    набор интеграционных тестов
packaging/arch/       PKGBUILD для Arch Linux
```

Команды запускаются из каталога `src/`:

```bash
cd src
./backup-tools --version
./backup-tools create --system --dry-run
./backup-tools --help
```

При запуске из `src/` автоматически используется `src/backup.conf`; его можно
изменить или указать другой файл через `BACKUP_CONFIG=/path/to/backup.conf`.
Переменные окружения имеют приоритет над значениями из файла конфигурации.

## Конфигурация

Конфигурация ищется в следующем порядке:

1. `BACKUP_CONFIG` (явный путь, если задан);
2. `backup.conf` рядом со скриптами (при запуске из исходников);
3. `/etc/backup-tools/backup.conf` (для установленного пакета).

Основные параметры `backup.conf`:

- `BACKUP_DIR` — корень хранилища резервных копий;
- `BACKUP_GPG_KEYS` — получатели GPG через запятую;
- `INCLUDE_LIST`, `EXCLUDE_LIST` — пути к спискам включаемых и исключаемых
  файлов;
- `ZSTD_SYSTEM_LEVEL`, `ZSTD_INCUS_LEVEL`, `ZSTD_THREADS` — параметры сжатия;
- `BACKUP_MIN_FREE_MB` — минимальный свободный объём на целевой файловой
  системе.

Во время чтения `backup.conf` доступна переменная `BACKUP_CONFIG_DIR`,
указывающая на каталог выбранной конфигурации, поэтому списки можно задавать
как `${BACKUP_CONFIG_DIR}/include_list.txt`.

## Использование

```bash
# Версия и справка
backup-tools --version
backup-tools --help
backup-tools help create
backup-tools help repack
backup-tools help mount

# Системный бэкап и бэкап Incus
backup-tools create                  # обе части (Incus пропускается, если не установлен)
backup-tools create --system         # только система
backup-tools create --incus          # только Incus
backup-tools create --system --full  # начать новую полную системную цепочку
backup-tools create --dry-run        # показать план действий

# Перепаковать месячную цепочку tar в SquashFS/LUKS2
backup-tools repack /path/to/BACKUP_DIR/YYYY.MM/system

# Работа с образом
backup-tools list IMAGE
backup-tools mount IMAGE MOUNTPOINT
backup-tools umount MOUNTPOINT
backup-tools extract IMAGE DEST
```

`backup-tools create` без селекторов запускает Incus (если установлен), а затем
системный бэкап, удерживая общую блокировку `BACKUP_DIR/.backup.lock`. Коды
возврата: `0` — успех, `1` — ошибка системы или подготовки, `2` — системный
бэкап успешен, но бэкап Incus завершился с ошибкой.

## Документация

- [English help](docs/help.md)
- [Русская справка](docs/help.ru.md)

Та же документация устанавливается в `/usr/share/doc/backup-tools/`.

## Тесты

Набор тестов использует временные каталоги и локальные заглушки для
привилегированных команд (GnuPG, tar и zstd при этом настоящие):

```bash
./tests/run_tests.sh
```

CI запускает проверку синтаксиса, набор тестов и сборку пакета Arch Linux.

## Лицензия

MIT — см. [LICENSE](LICENSE).
