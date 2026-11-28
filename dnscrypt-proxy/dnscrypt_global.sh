#!/bin/bash

# Цвета для вывода
GRN='\033[1;32m'
RED='\033[1;31m'
YEL='\033[1;33m'
CYN='\033[1;36m'
NC='\033[0m'

DNSCRYPT_CONF_DIR="/etc/dnscrypt-proxy"
DNSCRYPT_BIN="/usr/local/bin/dnscrypt-proxy"
DNSCRYPT_LOG_DIR="/var/log/dnscrypt-proxy"
BLOCKLIST_NSFW="$DNSCRYPT_CONF_DIR/blocked-nsfw.txt"
BLOCKLIST_SMALL="$DNSCRYPT_CONF_DIR/blocked-big-ads.txt"
BLOCKLIST_1HOSTS="$DNSCRYPT_CONF_DIR/blocked-1hosts.txt"
BLOCKLIST_MERGED="$DNSCRYPT_CONF_DIR/blocked-full-merger.txt"
UPDATE_SCRIPT="$DNSCRYPT_CONF_DIR/update-blocklists.sh"
STATE_DIR="/var/lib/dnscrypt-global"

# These paths are managed by the installer.
MANAGED=("$DNSCRYPT_BIN" /etc/systemd/system/dnscrypt-proxy.service /etc/cron.d/dnscrypt-blocklists
    "$DNSCRYPT_CONF_DIR/dnscrypt-proxy.toml" "$UPDATE_SCRIPT" "$BLOCKLIST_NSFW" "$BLOCKLIST_SMALL"
    "$BLOCKLIST_1HOSTS" "$BLOCKLIST_MERGED" "$HOME/!dnscrypt" "$HOME/!dnscrypt-log")

echo -e "${GRN}=== dnscrypt-proxy installer ===${NC}"

[[ $EUID -eq 0 ]] || { echo -e "${RED}❌ Скрипту нужны root права${NC}"; exit 1; }

if [[ "$1" == "-uninstall" ]]; then
    valid_backup=false
    if [[ ! -L "$STATE_DIR" && ! -L /var/lib && ! -L /var && -f "$STATE_DIR/ready" && -f "$STATE_DIR/resolved-active" && -f "$STATE_DIR/resolved-enabled" && -f "$STATE_DIR/resolv-kind" && -f "$STATE_DIR/immutable" && -f "$STATE_DIR/managed" ]]; then
        kind=$(cat "$STATE_DIR/resolv-kind")
        if [[ ( "$kind" == absent || "$kind" == file || "$kind" == symlink ) &&
              ( "$kind" != file || ( -f "$STATE_DIR/resolv.conf" && ! -L "$STATE_DIR/resolv.conf" ) ) &&
              ( "$kind" != symlink || -L "$STATE_DIR/resolv.conf" ) &&
              ( $(cat "$STATE_DIR/immutable") == yes || $(cat "$STATE_DIR/immutable") == no ) &&
              -s "$STATE_DIR/resolved-active" && -s "$STATE_DIR/resolved-enabled" ]] &&
              cmp -s "$STATE_DIR/managed" <(printf '%s\n' "${MANAGED[@]}"); then
            valid_backup=true
        fi
    fi
    no_symlink_parents() {
        local dir=${1%/*}
        while [[ -n "$dir" && "$dir" != / ]]; do
            [[ ! -L "$dir" ]] || return 1
            dir=${dir%/*}
        done
    }
    if no_symlink_parents /etc/cron.d/dnscrypt-blocklists && [[ -f /etc/cron.d/dnscrypt-blocklists && ! -L /etc/cron.d/dnscrypt-blocklists ]] &&
        { [[ "$valid_backup" == true ]] || { grep -Fxq "0 6 * * * root $UPDATE_SCRIPT" /etc/cron.d/dnscrypt-blocklists && [[ $(wc -l < /etc/cron.d/dnscrypt-blocklists) -eq 1 ]]; }; }; then
        rm -f /etc/cron.d/dnscrypt-blocklists || exit 1
    fi
    if systemctl cat dnscrypt-proxy.service >/dev/null 2>&1; then
        systemctl stop dnscrypt-proxy || exit 1
        systemctl disable dnscrypt-proxy || exit 1
    fi
    if [[ "$valid_backup" != true ]]; then
        if [[ -e /etc/resolv.conf && ! -L /etc/resolv.conf ]]; then
            chattr -i /etc/resolv.conf 2>/dev/null || true
        fi
        rm -f /etc/resolv.conf || exit 1
        printf 'nameserver 1.1.1.1\n' > /etc/resolv.conf || exit 1
    else
    if [[ $(cat "$STATE_DIR/resolved-enabled") == enabled ]]; then
        systemctl enable systemd-resolved || exit 1
    fi
    if [[ $(cat "$STATE_DIR/resolved-active") == active ]]; then
        systemctl start systemd-resolved || exit 1
    fi
    if [[ -e /etc/resolv.conf && ! -L /etc/resolv.conf ]]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
    fi
    rm -f /etc/resolv.conf || exit 1
    if [[ "$kind" != absent ]]; then
        cp -a --no-preserve=links "$STATE_DIR/resolv.conf" /etc/resolv.conf || exit 1
        if [[ $(cat "$STATE_DIR/immutable") == yes && ! -L /etc/resolv.conf ]]; then
            chattr +i /etc/resolv.conf || exit 1
        fi
    fi
    fi
    for path in "${MANAGED[@]}"; do
        [[ "$path" == /etc/cron.d/dnscrypt-blocklists ]] && continue
        no_symlink_parents "$path" || continue
        rm -f -- "$path" || exit 1
    done
    systemctl daemon-reload || exit 1
    for path in "$DNSCRYPT_CONF_DIR" "$DNSCRYPT_LOG_DIR"; do
        no_symlink_parents "$path" && [[ ! -L "$path" ]] && rmdir "$path" 2>/dev/null || true
    done
    if [[ "$valid_backup" == true ]]; then
        rm -rf -- "$STATE_DIR"
        echo -e "${GRN}✅ DNS восстановлен из резервной копии; файлы dnscrypt удалены.${NC}"
    else
        echo -e "${YEL}Нет полной корректной резервной копии: DNS установлен на 1.1.1.1; резервная копия сохранена.${NC}"
    fi
    echo -e "${YEL}Кэши, логи, общие пакеты и другие файлы сохранены.${NC}"
    echo -e "${YEL}Проверка системного DNS: getent ahosts google.com${NC}"
    if DNS_RESULT=$(timeout 10 getent ahosts google.com); then
        echo "$DNS_RESULT"
        echo -e "${GRN}✅ Системный DNS работает.${NC}"
    else
        echo -e "${RED}❌ Не удалось разрешить google.com через системный DNS.${NC}"
    fi
    exit 0
fi

# ── Флаг -default: возврат к системному DNS ───────────────────────────────────
if [[ "$1" == "-default" ]]; then
    echo -e "${YEL}Режим -default: отключаем dnscrypt-proxy, восстанавливаем DNS...${NC}"

    rm -f /etc/cron.d/dnscrypt-blocklists
    systemctl stop dnscrypt-proxy 2>/dev/null
    systemctl disable dnscrypt-proxy 2>/dev/null
    echo -e "${GRN}✅ dnscrypt-proxy остановлен и отключён из автозапуска${NC}"

    chattr -i /etc/resolv.conf 2>/dev/null
    if [[ -L /etc/resolv.conf ]]; then rm /etc/resolv.conf || exit 1; fi
    cat > /etc/resolv.conf << EOF
nameserver 1.1.1.1
nameserver 9.9.9.9
EOF
    echo -e "${GRN}✅ resolv.conf → 1.1.1.1 / 9.9.9.9 (без chattr)${NC}"

    echo -e "\n${YEL}Проверка резолвинга:${NC}"
    RESULT=$(dig +short +time=5 google.com 2>&1)
    if [ -n "$RESULT" ]; then
        echo -e "google.com: ${GRN}OK ($RESULT)${NC}"
    else
        echo -e "google.com: ${RED}FAIL${NC}"
    fi

    echo -e "\n${CYN}DNS сброшен на дефолт. dnscrypt-proxy установлен но не активен.${NC}"
    echo -e "${CYN}Для повторного включения запустите скрипт без флагов.${NC}"
    exit 0
fi

# Snapshot before installation changes; keep the first backup on subsequent runs.
if [[ ! -e "$STATE_DIR" && ! -L "$STATE_DIR" ]]; then
    old_umask=$(umask)
    umask 077
    mkdir -p "$STATE_DIR" || exit 1
    if [[ -L /etc/resolv.conf ]]; then
        echo symlink > "$STATE_DIR/resolv-kind" || exit 1
        cp -a /etc/resolv.conf "$STATE_DIR/resolv.conf" || exit 1
    elif [[ -f /etc/resolv.conf ]]; then
        echo file > "$STATE_DIR/resolv-kind" || exit 1
        cp -a /etc/resolv.conf "$STATE_DIR/resolv.conf" || exit 1
    elif [[ ! -e /etc/resolv.conf ]]; then
        echo absent > "$STATE_DIR/resolv-kind" || exit 1
    else
        echo -e "${RED}❌ Необычный тип /etc/resolv.conf; установка отменена.${NC}"
        exit 1
    fi
    immutable=no
    if [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf ]]; then
        attrs=$(lsattr -d /etc/resolv.conf) || exit 1
        [[ ${attrs%% *} == *i* ]] && immutable=yes
    fi
    echo "$immutable" > "$STATE_DIR/immutable" || exit 1
    systemctl is-active systemd-resolved > "$STATE_DIR/resolved-active" || true
    systemctl is-enabled systemd-resolved > "$STATE_DIR/resolved-enabled" 2>/dev/null || true
    printf '%s\n' "${MANAGED[@]}" > "$STATE_DIR/managed" || exit 1
    touch "$STATE_DIR/ready" || exit 1
    umask "$old_umask"
elif [[ ! -f "$STATE_DIR/ready" ]]; then
    echo -e "${RED}❌ Неполная резервная копия в $STATE_DIR; требуется ручная проверка.${NC}"
    exit 1
fi

# ── 1. Определяем архитектуру ──────────────────────────────────────────────────
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  ARCH_NAME="x86_64" ;;
    aarch64) ARCH_NAME="arm64" ;;
    armv7l)  ARCH_NAME="arm" ;;
    *)
        echo -e "${RED}❌ Неподдерживаемая архитектура: $ARCH${NC}"
        exit 1
        ;;
esac
echo -e "${GRN}Архитектура: $ARCH_NAME${NC}"

# ── 2. Установка зависимостей ──────────────────────────────────────────────────
echo -e "${YEL}Установка необходимых пакетов...${NC}"
apt-get update -qq && apt-get install -y curl tar dnsutils

# ── 3. Директория логов и конфигов ────────────────────────────────────────────
mkdir -p "$DNSCRYPT_LOG_DIR"
mkdir -p "$DNSCRYPT_CONF_DIR"

# ── 4. Определяем последнюю версию ───────────────────────────────────────────
echo -e "${YEL}Получение последней версии dnscrypt-proxy с GitHub...${NC}"

LATEST_URL="https://api.github.com/repos/DNSCrypt/dnscrypt-proxy/releases/latest"
DOWNLOAD_URL=$(curl -sL "$LATEST_URL" \
    | grep "browser_download_url" \
    | grep "linux_${ARCH_NAME}-" \
    | grep -v "\.minisig" \
    | head -1 \
    | cut -d'"' -f4)

if [ -z "$DOWNLOAD_URL" ]; then
    echo -e "${RED}❌ Не удалось получить URL для скачивания (arch: $ARCH_NAME)${NC}"
    exit 1
fi

LATEST_VERSION=$(echo "$DOWNLOAD_URL" | grep -oP 'download/\K[^/]+')
INSTALLED_VERSION=$("$DNSCRYPT_BIN" --version 2>/dev/null || echo "none")

if [ "$INSTALLED_VERSION" = "$LATEST_VERSION" ]; then
    echo -e "${GRN}✅ dnscrypt-proxy $INSTALLED_VERSION уже установлен, пропускаем скачивание${NC}"
else
    echo -e "${YEL}Установлена: ${INSTALLED_VERSION} → Новая: ${LATEST_VERSION}${NC}"
    TARBALL=$(basename "$DOWNLOAD_URL")
    TMP_DIR=$(mktemp -d)

    curl -fsSL "$DOWNLOAD_URL" -o "$TMP_DIR/$TARBALL"
    if [ $? -ne 0 ]; then
        echo -e "${RED}❌ Ошибка скачивания dnscrypt-proxy${NC}"
        rm -rf "$TMP_DIR"
        exit 1
    fi

    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"
    EXTRACTED_BIN=$(find "$TMP_DIR" -name "dnscrypt-proxy" -type f | head -n1)
    if [ -z "$EXTRACTED_BIN" ]; then
        echo -e "${RED}❌ Не найден бинарник dnscrypt-proxy в архиве${NC}"
        rm -rf "$TMP_DIR"
        exit 1
    fi

    # Останавливаем сервис только когда нужно заменить бинарник
    systemctl stop dnscrypt-proxy 2>/dev/null
    systemctl disable dnscrypt-proxy.socket 2>/dev/null
    systemctl stop dnscrypt-proxy.socket 2>/dev/null

    cp "$EXTRACTED_BIN" "$DNSCRYPT_BIN"
    chmod +x "$DNSCRYPT_BIN"
    rm -rf "$TMP_DIR"
    echo -e "${GRN}✅ dnscrypt-proxy $LATEST_VERSION установлен в $DNSCRYPT_BIN${NC}"
fi

# ── 5. Режим блокировок ───────────────────────────────────────────────────────
BLOCKLIST_MODE="both"
if [[ "$1" == "-ads-only" ]]; then
    BLOCKLIST_MODE="ads"
    echo -e "${YEL}Режим: только реклама (-ads-only)${NC}"
elif [[ "$1" == "-nsfw-only" ]]; then
    BLOCKLIST_MODE="nsfw"
    echo -e "${YEL}Режим: только nsfw (-nsfw-only)${NC}"
else
    echo -e "${YEL}Режим: nsfw + реклама (по умолчанию)${NC}"
fi

# ── 6. Скачивание списков блокировок ──────────────────────────────────────────
# ВАЖНО: скачиваем ДО остановки сервиса, чтобы не ломать DNS
echo -e "${YEL}Скачивание списков блокировок oisd...${NC}"

if [[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "nsfw" ]]; then
    curl -fsSL "https://nsfw.oisd.nl/domainswild" -o "$BLOCKLIST_NSFW"
    if [ $? -eq 0 ]; then
        echo -e "${GRN}✅ blocked-nsfw.txt: $(wc -l < "$BLOCKLIST_NSFW") строк${NC}"
    else
        echo -e "${RED}❌ Ошибка скачивания nsfw.oisd.nl${NC}"
        exit 1
    fi
fi

if [[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "ads" ]]; then
    curl -fsSL "https://big.oisd.nl/domainswild" -o "$BLOCKLIST_SMALL"
    if [ $? -eq 0 ]; then
        echo -e "${GRN}✅ blocked-big-ads.txt: $(wc -l < "$BLOCKLIST_SMALL") строк${NC}"
    else
        echo -e "${RED}❌ Ошибка скачивания big.oisd.nl${NC}"
        exit 1
    fi
    curl -fsSL "https://raw.githubusercontent.com/badmojr/1Hosts/master/Lite/wildcards.txt" -o "$BLOCKLIST_1HOSTS"
    if [ $? -eq 0 ]; then
        echo -e "${GRN}✅ blocked-1hosts.txt: $(wc -l < "$BLOCKLIST_1HOSTS") строк${NC}"
    else
        echo -e "${RED}❌ Ошибка скачивания 1Hosts Lite${NC}"
        exit 1
    fi
fi

if [[ "$BLOCKLIST_MODE" == "both" ]]; then
    cat "$BLOCKLIST_NSFW" "$BLOCKLIST_SMALL" "$BLOCKLIST_1HOSTS" | grep -v '^# ' | grep -v '^$' | awk '!seen[$0]++' > "$BLOCKLIST_MERGED"
elif [[ "$BLOCKLIST_MODE" == "nsfw" ]]; then
    grep -v '^# ' "$BLOCKLIST_NSFW" | grep -v '^$' > "$BLOCKLIST_MERGED"
elif [[ "$BLOCKLIST_MODE" == "ads" ]]; then
    cat "$BLOCKLIST_SMALL" "$BLOCKLIST_1HOSTS" | grep -v '^# ' | grep -v '^$' | awk '!seen[$0]++' > "$BLOCKLIST_MERGED"
fi
echo -e "${GRN}✅ blocked-full-merger.txt: $(wc -l < "$BLOCKLIST_MERGED") строк${NC}"

# ── 7. Конфиг ─────────────────────────────────────────────────────────────────
cat > "$DNSCRYPT_CONF_DIR/dnscrypt-proxy.toml" << EOF
# dnscrypt-proxy config

listen_addresses = ['127.0.0.1:53', '[::1]:53']

max_clients = 250
ipv4_servers = true
ipv6_servers = false
dnscrypt_servers = true
doh_servers = true
require_dnssec = false
require_nolog = true
require_nofilter = true

cache = true
cache_size = 8192
cache_min_ttl = 2400
cache_max_ttl = 86400
cache_neg_min_ttl = 60
cache_neg_max_ttl = 300

log_files_max_size = 20
log_files_max_age = 7
log_files_max_backups = 3

log_level = 0
log_file = '$DNSCRYPT_LOG_DIR/dnscrypt-proxy.log'

[sources]
  [sources.public-resolvers]
  urls = ['https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/public-resolvers.md', 'https://download.dnscrypt.info/resolvers-list/v3/public-resolvers.md']
  cache_file = '$DNSCRYPT_CONF_DIR/public-resolvers.md'
  minisign_key = 'RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3'
  refresh_delay = 72

[blocked_names]
  blocked_names_file = '$BLOCKLIST_MERGED'
  log_file = '$DNSCRYPT_LOG_DIR/blocked.log'

EOF
echo -e "${GRN}✅ Конфиг создан: $DNSCRYPT_CONF_DIR/dnscrypt-proxy.toml${NC}"

# ── 8. Systemd сервис ──────────────────────────────────────────────────────────
cat > "/etc/systemd/system/dnscrypt-proxy.service" << EOF
[Unit]
Description=dnscrypt-proxy
Documentation=https://github.com/DNSCrypt/dnscrypt-proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$DNSCRYPT_BIN -config $DNSCRYPT_CONF_DIR/dnscrypt-proxy.toml
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --quiet dnscrypt-proxy
systemctl restart dnscrypt-proxy
sleep 3

if systemctl is-active --quiet dnscrypt-proxy; then
    echo -e "${GRN}✅ dnscrypt-proxy запущен${NC}"
else
    echo -e "${RED}❌ dnscrypt-proxy не запустился! Логи:${NC}"
    journalctl -u dnscrypt-proxy -n 20 --no-pager
    exit 1
fi

# ── 9. resolv.conf ─────────────────────────────────────────────────────────────
chattr -i /etc/resolv.conf 2>/dev/null

if systemctl is-active --quiet systemd-resolved; then
    echo -e "${YEL}Отключаем systemd-resolved...${NC}"
    systemctl stop systemd-resolved
    systemctl disable systemd-resolved
fi
if [ -L /etc/resolv.conf ]; then
    rm /etc/resolv.conf || exit 1
fi

cat > /etc/resolv.conf << EOF
nameserver 127.0.0.1
EOF

chattr +i /etc/resolv.conf
echo -e "${GRN}✅ resolv.conf → 127.0.0.1 (chattr +i)${NC}"

# ── 10. Скрипт обновления списков блокировок ──────────────────────────────────
if [[ "$BLOCKLIST_MODE" == "both" ]]; then
    cat > "$UPDATE_SCRIPT" << 'UPDEOF'
#!/bin/bash
DNSCRYPT_CONF_DIR="/etc/dnscrypt-proxy"
BLOCKLIST_NSFW="$DNSCRYPT_CONF_DIR/blocked-nsfw.txt"
BLOCKLIST_SMALL="$DNSCRYPT_CONF_DIR/blocked-big-ads.txt"
BLOCKLIST_1HOSTS="$DNSCRYPT_CONF_DIR/blocked-1hosts.txt"
BLOCKLIST_MERGED="$DNSCRYPT_CONF_DIR/blocked-full-merger.txt"

curl -fsSL https://nsfw.oisd.nl/domainswild -o "$BLOCKLIST_NSFW" && \
curl -fsSL https://big.oisd.nl/domainswild -o "$BLOCKLIST_SMALL" && \
curl -fsSL https://raw.githubusercontent.com/badmojr/1Hosts/master/Lite/wildcards.txt -o "$BLOCKLIST_1HOSTS" && \
cat "$BLOCKLIST_NSFW" "$BLOCKLIST_SMALL" "$BLOCKLIST_1HOSTS" | grep -v '^# ' | grep -v '^$' | awk '!seen[$0]++' > "$BLOCKLIST_MERGED" && \
systemctl restart dnscrypt-proxy
UPDEOF
elif [[ "$BLOCKLIST_MODE" == "nsfw" ]]; then
    cat > "$UPDATE_SCRIPT" << 'UPDEOF'
#!/bin/bash
DNSCRYPT_CONF_DIR="/etc/dnscrypt-proxy"
BLOCKLIST_NSFW="$DNSCRYPT_CONF_DIR/blocked-nsfw.txt"
BLOCKLIST_MERGED="$DNSCRYPT_CONF_DIR/blocked-full-merger.txt"

curl -fsSL https://nsfw.oisd.nl/domainswild -o "$BLOCKLIST_NSFW" && \
grep -v '^# ' "$BLOCKLIST_NSFW" | grep -v '^$' > "$BLOCKLIST_MERGED" && \
systemctl restart dnscrypt-proxy
UPDEOF
elif [[ "$BLOCKLIST_MODE" == "ads" ]]; then
    cat > "$UPDATE_SCRIPT" << 'UPDEOF'
#!/bin/bash
DNSCRYPT_CONF_DIR="/etc/dnscrypt-proxy"
BLOCKLIST_SMALL="$DNSCRYPT_CONF_DIR/blocked-big-ads.txt"
BLOCKLIST_1HOSTS="$DNSCRYPT_CONF_DIR/blocked-1hosts.txt"
BLOCKLIST_MERGED="$DNSCRYPT_CONF_DIR/blocked-full-merger.txt"

curl -fsSL https://big.oisd.nl/domainswild -o "$BLOCKLIST_SMALL" && \
curl -fsSL https://raw.githubusercontent.com/badmojr/1Hosts/master/Lite/wildcards.txt -o "$BLOCKLIST_1HOSTS" && \
cat "$BLOCKLIST_SMALL" "$BLOCKLIST_1HOSTS" | grep -v '^# ' | grep -v '^$' | awk '!seen[$0]++' > "$BLOCKLIST_MERGED" && \
systemctl restart dnscrypt-proxy
UPDEOF
fi

chmod +x "$UPDATE_SCRIPT"
echo -e "${GRN}✅ Скрипт обновления создан: $UPDATE_SCRIPT${NC}"

# ── 11. Cron — запуск скрипта обновления в 6:00 ──────────────────────────────
cat > "/etc/cron.d/dnscrypt-blocklists" << EOF
0 6 * * * root $UPDATE_SCRIPT
EOF
chmod 644 /etc/cron.d/dnscrypt-blocklists
echo -e "${GRN}✅ Cron обновление списков: ежедневно в 6:00 (режим: $BLOCKLIST_MODE)${NC}"

# ── 12. Проверка ───────────────────────────────────────────────────────────────
echo -e "\n${YEL}=== Проверка (ждём 15 сек пока загрузятся upstream серверы) ===${NC}"
sleep 15

echo -n "Резолвинг google.com:  "
RESULT=$(dig +short +time=5 google.com @127.0.0.1 2>&1)
if [ -n "$RESULT" ]; then
    echo -e "${GRN}OK ($RESULT)${NC}"
else
    echo -e "${RED}FAIL (нет ответа)${NC}"
fi

if [[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "nsfw" ]]; then
    echo -n "Блокировка pornhub.com: "
    STATUS=$(dig +time=5 pornhub.com @127.0.0.1 2>&1 | grep -oP 'status: \K\w+')
    BLOCKED=$(dig +short +time=5 pornhub.com @127.0.0.1 2>&1)
    if [ "$STATUS" = "NXDOMAIN" ] || [ -z "$BLOCKED" ]; then
        echo -e "${GRN}BLOCKED ($STATUS)${NC}"
        NSFW_CHECK_INFO="${YEL}NSFW блокировка:${NC}         ${GRN}BLOCKED ($STATUS)${NC}"
    else
        echo -e "${YEL}WARN — ответ: $BLOCKED${NC}"
        NSFW_CHECK_INFO="${YEL}NSFW блокировка:${NC}         ${RED}WARN ($BLOCKED)${NC}"
    fi
fi

# ── 13. Итог ───────────────────────────────────────────────────────────────────
SVCSTATUS=$(systemctl is-active dnscrypt-proxy)
[[ "$SVCSTATUS" == "active" ]] && SVCCOLOR="$GRN" || SVCCOLOR="$RED"

BLOCKLIST_INFO=""
[[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "nsfw" ]] && BLOCKLIST_INFO+="${YEL}blocked-nsfw.txt:${NC}        ${CYN}$(wc -l < $BLOCKLIST_NSFW) строк${NC}\n"
[[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "ads" ]] && BLOCKLIST_INFO+="${YEL}blocked-big-ads.txt:${NC}     ${CYN}$(wc -l < $BLOCKLIST_SMALL) строк${NC}\n"
[[ "$BLOCKLIST_MODE" == "both" || "$BLOCKLIST_MODE" == "ads" ]] && BLOCKLIST_INFO+="${YEL}blocked-1hosts.txt:${NC}      ${CYN}$(wc -l < $BLOCKLIST_1HOSTS) строк${NC}\n"
BLOCKLIST_INFO+="${YEL}blocked-full-merger.txt:${NC} ${CYN}$(wc -l < $BLOCKLIST_MERGED) строк (режим: $BLOCKLIST_MODE)${NC}"

ln -sfn /etc/dnscrypt-proxy/ ~/!dnscrypt
ln -sfn /var/log/dnscrypt-proxy/ ~/!dnscrypt-log

echo -e "
${CYN}╔══════════════════════════════════════════╗
║               === Итог ===               ║
╚══════════════════════════════════════════╝${NC}
${YEL}Версия:${NC}                  ${GRN}$($DNSCRYPT_BIN --version 2>/dev/null || echo 'n/a')${NC}
${YEL}Сервис:${NC}                  ${SVCCOLOR}${SVCSTATUS}${NC}
${YEL}resolv.conf:${NC}             ${GRN}$(cat /etc/resolv.conf | tr '\n' ' ')${NC}
$(echo -e "$BLOCKLIST_INFO")
$([ -n "$NSFW_CHECK_INFO" ] && echo -e "$NSFW_CHECK_INFO")
${YEL}Cron:${NC}                    ${GRN}/etc/cron.d/dnscrypt-blocklists${NC}
${YEL}Update script:${NC}           ${GRN}$UPDATE_SCRIPT${NC}
${YEL}Config:${NC}                  ${GRN}$DNSCRYPT_CONF_DIR/dnscrypt-proxy.toml/${NC}
${YEL}Логи:${NC}                    ${GRN}$DNSCRYPT_LOG_DIR/${NC}

${CYN}Для сброса DNS на дефолт (1.1.1.1/9.9.9.9):${NC}
  bash <(curl -sL https://github.com/EtoDets/Auto-XRAY_Telemt/raw/main/dnscrypt-oisd/dnscrypt_global.sh) -default
"