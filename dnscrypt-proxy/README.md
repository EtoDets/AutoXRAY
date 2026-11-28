# autoXRAY DNScrypt-oisd

`dnscrypt_global.sh` устанавливает `dnscrypt-proxy` и настраивает локальный DNS с блокировкой доменов по спискам oisd и 1Hosts Lite. Требуются root, Linux с systemd и пакетным менеджером apt.

## Запуск

### Реклама и NSFW — по умолчанию

```bash
bash <(curl -fsSL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh)
```

### Другие режимы

- `-ads-only` — только реклама и трекеры.
- `-nsfw-only` — только NSFW.
- `-default` — отключить dnscrypt-proxy и установить публичные DNS.
- `-uninstall` — восстановить сохранённый DNS и удалить управляемые файлы.

```bash
bash <(curl -fsSL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh) -ads-only
bash <(curl -fsSL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh) -nsfw-only
bash <(curl -fsSL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh) -default
bash <(curl -fsSL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh) -uninstall
```

## Списки и обновление

- [oisd NSFW](https://nsfw.oisd.nl/domainswild) — NSFW.
- [oisd Big](https://big.oisd.nl/domainswild) и [1Hosts Lite](https://raw.githubusercontent.com/badmojr/1Hosts/master/Lite/wildcards.txt) — реклама и трекеры.

Выбранные списки объединяются в `/etc/dnscrypt-proxy/blocked-full-merger.txt`. Скрипт `/etc/dnscrypt-proxy/update-blocklists.sh` обновляет их ежедневно в 06:00 через `/etc/cron.d/dnscrypt-blocklists`.

Скрипт переключает системный DNS на `127.0.0.1`, устанавливает `chattr +i` на `/etc/resolv.conf` и при необходимости отключает `systemd-resolved`. Режим `-default` снимает защиту файла и устанавливает DNS `1.1.1.1` и `9.9.9.9`, но не восстанавливает прежние настройки. При этом cron-задача обновления списков удаляется; при повторном запуске скрипта она создаётся заново.
