# DNSCrypt Proxy

`dnscrypt_local.sh` — основной скрипт установки и настройки `dnscrypt-proxy` для autoXRAY. Он запускает DNSCrypt на локальном порту, добавляет его первым DNS-сервером в конфигурацию Xray и настраивает блокировку доменов. Требуется `root`; поддерживаются Debian и Ubuntu.

## Запуск

### Установка или повторная настройка

```bash
curl -fsSL https://github.com/EtoDets/AutoXRAY/raw/main/dnscrypt-proxy/dnscrypt_local.sh | bash
```

Повторный запуск сохраняет выбранный порт, настройки и уровень NSFW-блокировки. После повторного запуска `autoXRAY_v2.sh` запустите скрипт ещё раз, чтобы вернуть DNS в конфигурацию Xray.

Параметры, позволяющие не отвечать на вопросы скрипта:

- `-dot y|n` — включить или отключить DNS-over-TLS на порту 853 через nginx.
- `-nsfw n|y|max` — уровень NSFW-списков: отключён, обычный или максимальный.
- `-blocked-log y|n` — включить или отключить лог заблокированных доменов.

Пример запуска с параметрами:

```bash
curl -fsSL https://github.com/EtoDets/AutoXRAY/raw/main/dnscrypt-proxy/dnscrypt_local.sh | bash -s -- -dot n -nsfw y -blocked-log n
```

### Удаление

```bash
curl -fsSL https://github.com/EtoDets/AutoXRAY/raw/main/dnscrypt-proxy/dnscrypt_local.sh | bash -s -- -uninstall y
```

## Исключения для локальной установки

Скрипт `unblock-domains.sh` удаляет точные совпадения доменов из `/opt/dnscrypt-proxy/blocked-names.txt` и сохраняет исключения в `/opt/dnscrypt-proxy/unblocked-names.txt`:

```bash
bash unblock-domains.sh example.com example.org
bash unblock-domains.sh  # ввод доменов через пробел
```

После добавления исключений сервис перезапускается, если он запущен. При ежедневном обновлении исключения применяются повторно. Для уже установленного dnscrypt-proxy сначала повторно запустите обновлённый `dnscrypt_local.sh`, чтобы обновить скрипт загрузки списков. Для отмены исключения удалите строку из `unblocked-names.txt` и запустите `/usr/local/bin/dnscrypt-blocklist-update`.

Исключение не удаляет поддомены или правила, блокирующие родительский домен.

## Списки и обновление

- AdGuard DNS filter, HaGeZi Pro и [OISD Big](https://big.oisd.nl/domainswild) — реклама и трекеры.
- [OISD NSFW](https://nsfw.oisd.nl/domainswild) — NSFW.
- Дополнительный список Anti-Porn HOSTS включается при максимальном уровне NSFW.

Список источников хранится в `/opt/dnscrypt-proxy/blocklists.conf`, итоговый список — в `/opt/dnscrypt-proxy/blocked-names.txt`. Скрипт `/usr/local/bin/dnscrypt-blocklist-update` обновляет его ежедневно в 04:00 через `/etc/cron.d/autoxray-dnscrypt`.

Xray использует dnscrypt-proxy как первый DNS-сервер на `127.0.0.1:<порт>`, а прежние DoH-серверы остаются запасными. Статус сервиса: `journalctl -u autoxray-dnscrypt -e`.

`dnscrypt_global.sh` — старый вариант скрипта, который устанавливает DNS глобально для всей системы.
