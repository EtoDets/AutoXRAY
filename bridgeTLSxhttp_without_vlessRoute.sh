#!/bin/bash
set -o pipefail

# Цвета для вывода
GRN='\033[1;32m'
RED='\033[1;31m'
YEL='\033[1;33m'
CYAN='\033[1;36m'
WHT='\033[1;37m'
NC='\033[0m' # No Color

echo -e "${GRN}Версия: 1.5.1 - без vlessRoute(на базе оригинала 168-Bridge)${NC}"
sleep 1

[[ $EUID -eq 0 ]] || { echo -e "${RED}❌ Скрипту нужны root права!${NC}"; exit 1; }

# Компактная проверка ОС (Debian / Ubuntu)
. /etc/os-release 2>/dev/null
[[ "$ID" =~ ^(debian|ubuntu)$ ]] || { echo -e "${RED}❌ Ошибка: поддерживаются только Debian и Ubuntu!${NC}"; exit 1; }
[[ "$ID" == "ubuntu" ]] && echo -e "${YEL}⚠️ Внимание: запуск на Ubuntu. Рекомендованная система: Debian 12/13.${NC}"

if [ -z "$1" ]; then
    echo -e "${RED}❌ Ошибка: домен не задан.${NC}"
    echo -e "${YEL}Использование: $0 domain.com \"vless://...\" [\"vless://...\"]${NC}"
    exit 1
fi

DOMAIN=$1
shift
VLESS_URLS=("$@")

if [ ${#VLESS_URLS[@]} -eq 0 ]; then
    echo -e "${RED}❌ Ошибка: конфиги vless не заданы. Укажите хотя бы одну vless:// ссылку.${NC}"
    exit 1
fi

WEB_PATH="/var/www/$DOMAIN"
NGINX_CONF="/etc/nginx/conf.d/default.conf"
UPDATE_MODE=false
OLD_SUBPAGE=""
OLD_SUB=""

# Поиск прошлой установки: пути страницы конфигов (20 симв.) и подписки (24 симв.) берём из nginx-конфига
if [ -f "$NGINX_CONF" ]; then
    OLD_SUBPAGE=$(grep -oE 'location = /[A-Za-z0-9]{20}\.html' "$NGINX_CONF" | head -n 1 | sed -E 's#^location = /([A-Za-z0-9]{20})\.html$#\1#')
    OLD_SUB=$(grep -oE 'location = /[A-Za-z0-9]{24} \{' "$NGINX_CONF" | head -n 1 | sed -E 's#^location = /([A-Za-z0-9]{24}) \{$#\1#')
fi

# Запасной вариант: ищем файлы с такими именами в каталоге сайта
if [ -z "$OLD_SUBPAGE" ] && [ -d "$WEB_PATH" ]; then
    for f in "$WEB_PATH"/*.html; do
        b=$(basename "$f" .html)
        if [[ "$b" =~ ^[A-Za-z0-9]{20}$ ]]; then OLD_SUBPAGE="$b"; break; fi
    done
fi
if [ -z "$OLD_SUB" ] && [ -d "$WEB_PATH" ]; then
    for f in "$WEB_PATH"/*; do
        [ -f "$f" ] || continue
        b=$(basename "$f")
        if [[ "$b" =~ ^[A-Za-z0-9]{24}$ ]]; then OLD_SUB="$b"; break; fi
    done
fi

if [ -n "$OLD_SUBPAGE" ]; then
    echo -e "\n${YEL}Найдена прошлая установка (страница конфигов: $OLD_SUBPAGE.html).${NC}"
    echo "1) Обновить (сохранить ссылки на подписку и страницу, пересоздать ключи и конфиги) [по умолчанию]"
    echo "2) Переустановить (новые ссылки и новые ключи)"
    read -p "Желаете обновить или переустановить? [1/2] (по умолчанию 1 - обновить): " install_choice
    case "$install_choice" in
        2|[Rr]|[Rr]einstall|[Пп]ереустановить)
            echo -e "${YEL}Выбрана переустановка.${NC}"
            ;;
        *)
            UPDATE_MODE=true
            echo -e "${GRN}Выбрано обновление: пути подписки и страницы сохранены.${NC}"
            echo -e "${YEL}⚠️ Ключи и путь XHTTP будут пересозданы. Клиентам нужно обновить подписку (ключи и путь XHTTP новые).${NC}"
            ;;
    esac
fi

urldecode() {
    printf '%b' "${1//%/\\x}"
}

COUNT=${#VLESS_URLS[@]}
echo -e "${GRN}Обнаружено ${CYAN}$COUNT vless ${GRN}ссылок для моста!${NC}"

declare -a NODE_UUID NODE_ADDR NODE_PORT NODE_NAME NODE_TYPE NODE_SEC NODE_FP NODE_SNI NODE_MODE NODE_PATH NODE_EXTRA NODE_ALPN
declare -a NODE_FLOW NODE_ALPN_JSON

# Единый UUID моста (один клиент, трафик идёт в балансировщик)
BASE_BRIDGE_UUID=$(openssl rand -hex 16 | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/')

for (( i=0; i<COUNT; i++ )); do
    url="${VLESS_URLS[$i]}"
    if [[ "$url" != vless://* ]]; then
        echo -e "${RED}❌ Ошибка: Неверный формат vless-ссылки: $url${NC}"
        exit 1
    fi

    url_body="${url#vless://}"
    if [[ "$url_body" == *"#"* ]]; then
        node_name_enc="${url_body##*#}"
        NODE_NAME[$i]="$(urldecode "$node_name_enc")"
        url_body="${url_body%%#*}"
    else
        NODE_NAME[$i]="Node_$((i + 1))"
    fi

    NODE_UUID[$i]="${url_body%@*}"
    host_port_query="${url_body#*@}"

    NODE_ADDR[$i]="${host_port_query%%:*}"
    restVL="${host_port_query#*:}"
    NODE_PORT[$i]="${restVL%%\?*}"

    query_string="${restVL#*\?}"

    unset params
    declare -A params
    IFS='&' read -ra pairs <<< "$query_string"
    for pair in "${pairs[@]}"; do
        key="${pair%%=*}"
        value="${pair#*=}"
        params["$key"]="$(urldecode "$value")"
    done

    NODE_SEC[$i]="${params[security]:-tls}"
    NODE_TYPE[$i]="${params[type]:-xhttp}"
    NODE_PATH[$i]="${params[path]:-/}"
    NODE_MODE[$i]="${params[mode]:-auto}"
    NODE_EXTRA[$i]="${params[extra]}"
    NODE_SNI[$i]="${params[sni]:-${NODE_ADDR[$i]}}"
    NODE_FP[$i]="${params[fp]:-firefox}"
    NODE_ALPN[$i]="${params[alpn]}"
    NODE_FLOW[$i]="${params[flow]}"

    if [[ "${NODE_SEC[$i]}" != "tls" && "${NODE_SEC[$i]}" != "none" ]]; then
        echo -e "${RED}❌ Ошибка: security=${NODE_SEC[$i]} не поддерживается мостом (только tls/none): ${NODE_NAME[$i]}${NC}"
        exit 1
    fi

    # Формирование валидного JSON-массива для ALPN
    if [ -n "${NODE_ALPN[$i]}" ]; then
        IFS=',' read -ra alpn_parts <<< "${NODE_ALPN[$i]}"
        alpn_formatted=()
        for a in "${alpn_parts[@]}"; do
            alpn_formatted+=("\"$a\"")
        done
        NODE_ALPN_JSON[$i]="[ $(IFS=,; echo "${alpn_formatted[*]}") ]"
    else
        NODE_ALPN_JSON[$i]='[ "h2", "http/1.1" ]'
    fi
done

SERVER_PORT=443
export DEBIAN_FRONTEND=noninteractive

# === НАСТРОЙКА SWAP ===
CURRENT_SWAP_MB=$(free -m | awk '/^Swap:/ {print $2}')
if [ "${CURRENT_SWAP_MB:-0}" -eq 0 ]; then
    TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
    if [ "$TOTAL_RAM_MB" -gt 2048 ]; then
        SWAP_MB=4096
    else
        SWAP_MB=2048
    fi

    if ! fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1

    if ! swapon /swapfile 2>/dev/null; then
        rm -f /swapfile
        dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1
        swapon /swapfile 2>/dev/null || true
    fi

    if swapon --show | grep -q "/swapfile"; then
        grep -q "^/swapfile " /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
        echo -e "${GRN}✅ Swap файл создан и активирован: ${SWAP_MB} МБ${NC}"
    else
        rm -f /swapfile
        echo -e "${YEL}⚠️ Не удалось включить Swap (возможно, ограничение контейнера LXC/OpenVZ).${NC}"
    fi
fi

# === ЛИМИТЫ (PAM + SYSTEMD + JOURNALD) ===
cat <<EOF > /etc/security/limits.d/99-autoXRAY.conf
*       soft    nofile  1048576
*       hard    nofile  1048576
root    soft    nofile  1048576
root    hard    nofile  1048576
EOF
ulimit -n 65535

mkdir -p /etc/systemd/system.conf.d
cat <<EOF > /etc/systemd/system.conf.d/99-limits.conf
[Manager]
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=512000
EOF
systemctl daemon-reexec

mkdir -p /etc/systemd/journald.conf.d
cat <<EOF > /etc/systemd/journald.conf.d/99-limit.conf
[Journal]
Storage=volatile
RuntimeMaxUse=20M
EOF
systemctl restart systemd-journald
rm -rf /var/log/journal/*

# === SYSCTL (BBR, БУФЕРЫ, ОЧЕРЕДИ И ПОРТЫ) ===
cat <<EOF > /etc/sysctl.d/999-autoXRAY.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_mtu_probing=1
net.core.somaxconn=65535
net.core.netdev_max_backlog=16384
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.tcp_syncookies=1
net.ipv4.ip_local_port_range=10000 65535
net.ipv4.ip_local_reserved_ports=10443,40000
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=15
fs.file-max=2097152
vm.swappiness=10
EOF
sysctl --system >/dev/null 2>&1
echo -e "${GRN}✅ BBR, TCP-буферы, лимиты (NOFILE=1048576) и Journald (RAM 20M) настроены${NC}"

KEYRING_PKG=$([ "$ID" = "ubuntu" ] && echo "ubuntu-keyring" || echo "debian-archive-keyring")

echo -e "${YEL}Подготовка официального репозитория Nginx для $ID ($VERSION_CODENAME)...${NC}"
apt-get update >/dev/null 2>&1 && apt-get install -y curl gnupg2 ca-certificates lsb-release $KEYRING_PKG jq dnsutils openssl wget tar socat cron gettext-base >/dev/null 2>&1

if ! curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor --yes \
    | tee /usr/share/keyrings/nginx-archive-keyring.gpg >/dev/null; then
    echo -e "${RED}❌ Ошибка загрузки GPG-ключа Nginx!${NC}"
    exit 1
fi

echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/$ID $VERSION_CODENAME nginx" \
    | tee /etc/apt/sources.list.d/nginx.list >/dev/null

echo -e "Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n" \
    | tee /etc/apt/preferences.d/99nginx >/dev/null

apt-get update >/dev/null 2>&1
apt-get install -y nginx >/dev/null 2>&1 || { echo -e "${RED}❌ Ошибка установки Nginx!${NC}"; exit 1; }

# Тюнинг воркеров в /etc/nginx/nginx.conf
sed -i 's/worker_connections.*/worker_connections 16384;/' /etc/nginx/nginx.conf
if ! grep -q "worker_rlimit_nofile" /etc/nginx/nginx.conf; then
    sed -i '/worker_processes/a worker_rlimit_nofile 65535;' /etc/nginx/nginx.conf
fi

# Drop-in для автоперезапуска Nginx, лимита дескрипторов и очистки сокета при аварийном завершении (OOM/SIGKILL)
mkdir -p /etc/systemd/system/nginx.service.d
cat <<'EOF' > /etc/systemd/system/nginx.service.d/override.conf
[Service]
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
ExecStartPre=-/bin/rm -f /dev/shm/nginx.sock
EOF
systemctl daemon-reload

systemctl enable --now nginx >/dev/null 2>&1
systemctl enable --now cron >/dev/null 2>&1

LOCAL_IP=$(hostname -I | awk '{print $1}')
DNS_IP=$(dig +short "$DOMAIN" | grep '^[0-9]' | head -n 1)

if [ "$LOCAL_IP" != "$DNS_IP" ]; then
    echo -e "${RED}❌ Внимание: IP-адрес ($LOCAL_IP) не совпадает с A-записью $DOMAIN ($DNS_IP).${NC}"
    read -p "Продолжить на ваш страх и риск? (y/N):" choice
	if [[ ! "$choice" =~ ^[Yy]$ ]]; then
		exit 1
	fi
fi

# === ВОПРОСЫ ПОЛЬЗОВАТЕЛЮ ===
read -p "$(echo -e "\n${YEL}Устанавливать Web Proxy для Telegram? (y/n, по умолчанию n): ${NC}")" choice_mtp
choice_mtp=${choice_mtp:-n}
if [[ "$choice_mtp" =~ ^[Yy]$ ]]; then
    INSTALL_MTP=true
    NGINX_web_proxy='    # web proxy
    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;

        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;

        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }'
else
    INSTALL_MTP=false
    NGINX_web_proxy='    location / {
        try_files $uri $uri/ =404;
    }'
fi

read -p "$(echo -e "\n${YEL}Устанавливать Cloudflare WARP (y/n, по умолчанию n): ${NC}")" choice_warp
choice_warp=${choice_warp:-n}
if [[ "$choice_warp" =~ ^[Yy]$ ]]; then INSTALL_WARP=true; else INSTALL_WARP=false; fi

echo -e "\n${WHT}┌────────────────────────────────────────┐${NC}"
echo -e "${WHT}│${NC}   ${YEL}TLS fingerprint для маскировки${NC}       ${WHT}│${NC}"
echo -e "${WHT}├────────────────────────────────────────┤${NC}"
printf "${WHT}│${NC}  ${CYAN}[1]${NC} chrome     ${CYAN}[5]${NC} android            ${WHT}│${NC}\n"
printf "${WHT}│${NC}  ${CYAN}[2]${NC} firefox    ${CYAN}[6]${NC} edge               ${WHT}│${NC}\n"
printf "${WHT}│${NC}  ${CYAN}[3]${NC} safari     ${CYAN}[7]${NC} 360                ${WHT}│${NC}\n"
printf "${WHT}│${NC}  ${CYAN}[4]${NC} ios        ${CYAN}[8]${NC} qq                 ${WHT}│${NC}\n"
echo -e "${WHT}└────────────────────────────────────────┘${NC}"
echo -e "${GRN}"По умолчанию - ${CYAN}[2]${NC} firefox"${NC}"
echo -e "\n${YEL}Введите номер [1-8]${NC}"
read -p "$(echo -e "${CYAN}> ${NC}")" fp_choice

# echo -e "\n${YEL}Выберите TLS fingerprint для маскировки трафика:${NC}"
# echo "1) chrome    3) safari   5) android   7) 360"
# echo "2) firefox   4) ios      6) edge      8) qq"
# read -p "Введите номер [1-8] (по умолчанию 2 - firefox): " fp_choice

case $fp_choice in
    1) fpBro="chrome" ;;
    2) fpBro="firefox" ;;
    3) fpBro="safari" ;;
    4) fpBro="ios" ;;
    5) fpBro="android" ;;
    6) fpBro="edge" ;;
    7) fpBro="360" ;;
    8) fpBro="qq" ;;
    *) fpBro="firefox" ;;
esac

# Установка Xray
if ! bash -c "$(curl -fsSL https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh)" @ install --version v26.11.9 >/dev/null 2>&1; then
    echo -e "${RED}❌ Ошибка установки Xray!${NC}"
    exit 1
fi

# Drop-in для Xray: автоперезапуск, лимит дескрипторов и GOMEMLIMIT
# Резерв под систему растёт с каждым установленным сервисом (надбавка за WARP приблизительная)
TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
if [ "$INSTALL_MTP" = true ]; then
    XRAY_RESERVE=340
    XRAY_PCT=70
else
    XRAY_RESERVE=260
    XRAY_PCT=75
fi
[ "$INSTALL_WARP" = true ] && XRAY_RESERVE=$(( XRAY_RESERVE + 60 ))

BY_RESERVE=$(( TOTAL_RAM_MB - XRAY_RESERVE ))
BY_PERCENT=$(( TOTAL_RAM_MB * XRAY_PCT / 100 ))

XRAY_MEM_MB=$BY_RESERVE
[ "$BY_PERCENT" -lt "$XRAY_MEM_MB" ] && XRAY_MEM_MB=$BY_PERCENT
[ "$XRAY_MEM_MB" -lt 256 ] && XRAY_MEM_MB=256

mkdir -p /etc/systemd/system/xray.service.d
cat <<EOF > /etc/systemd/system/xray.service.d/override.conf
[Service]
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
Environment="GOMEMLIMIT=${XRAY_MEM_MB}MiB"
EOF
systemctl daemon-reload

# ==========================================
# WARP (socks5 на 127.0.0.1:40000)
# Список доменов, которые пойдут через WARP (пример - замените на свои):
WARP_DOMAINS='"domain:example.com", "domain:example.org"'
WARP_OUTBOUND=""
WARP_RULE=""
WARP_CLIENT=""
WARP_USER_RULE=""
SITE_OUTBOUND="direct"
if [ "$INSTALL_WARP" = true ]; then
    echo -e "\n${YEL}Установка Cloudflare WARP...${NC}"
    echo -e "1\n1\n40000" | bash <(curl -fsSL https://gitlab.com/fscarmen/warp/-/raw/main/menu.sh) w

    WARP_OK=false
    for _ in $(seq 1 15); do
        if ss -lnt 2>/dev/null | grep '127.0.0.1:40000' >/dev/null; then WARP_OK=true; break; fi
        sleep 2
    done

    if [ "$WARP_OK" = true ]; then
        echo -e "${GRN}✅ WARP запущен на 127.0.0.1:40000${NC}"
        WARP_OUTBOUND=',
    {
      "tag": "warp",
      "protocol": "socks",
      "settings": {
        "servers": [
          { "address": "127.0.0.1", "port": 40000 }
        ]
      },
      "targetStrategy": "ForceIPv4v6"
    }'
        WARP_RULE="{
        \"domain\": [ $WARP_DOMAINS ],
        \"outboundTag\": \"warp\"
      },"

        # Отдельный клиент RAW VISION, весь трафик которого идёт через WARP
        xray_uuid_warp=$(xray uuid)
        WARP_CLIENT=',
          {
            "id": "'"$xray_uuid_warp"'",
            "flow": "xtls-rprx-vision",
            "email": "warp-user@autoxray"
          }'
        WARP_USER_RULE="{
        \"user\": [ \"warp-user@autoxray\" ],
        \"outboundTag\": \"warp\"
      },"
        SITE_OUTBOUND="warp"
    else
        echo -e "${RED}⚠️ WARP не поднялся на порту 40000, правила WARP не добавлены.${NC}"
        INSTALL_WARP=false
    fi
else
    echo -e "${YEL}Установка WARP пропущена.${NC}"
fi

# Пользователь direct: RAW VISION, выход с IP RU-сервера, мимо балансера
xray_uuid_direct=$(xray uuid)
DIRECT_CLIENT=',
          {
            "id": "'"$xray_uuid_direct"'",
            "flow": "xtls-rprx-vision",
            "email": "direct-user@autoxray"
          }'
DIRECT_USER_RULE='{
        "user": [ "direct-user@autoxray" ],
        "outboundTag": "direct"
      },'
# ==========================================

# Создание директории сайта и очистка старых файлов (включая прошлый файл подписки без расширения)
mkdir -p "$WEB_PATH"
rm -f "$WEB_PATH"/*.html "$WEB_PATH"/*.json 2>/dev/null
find "$WEB_PATH" -maxdepth 1 -type f -regextype posix-extended -regex '.*/[A-Za-z0-9]{24}' -delete 2>/dev/null

echo -e "${YEL}Генерация страницы маскировки...${NC}"
bash -c "$(curl -fsSL https://raw.githubusercontent.com/xVRVx/autoXRAY/main/test/gen_page3.sh)" -- "$WEB_PATH"

# Проверка активности IPv6 для корректной работы ACME HTTP-01 на порту 80
IPV6_LISTEN_DEFAULT=""
IPV6_LISTEN=""
if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != "1" ]; then
    IPV6_LISTEN_DEFAULT="listen [::]:80 default_server;"
    IPV6_LISTEN="listen [::]:80;"
fi

# ================= ACME.SH =================
CONFIG_PATH="/etc/nginx/conf.d/default.conf"
mkdir -p /var/www/html /var/lib/xray/cert/

export HOME=/root
ACME_BIN="$HOME/.acme.sh/acme.sh"

if [ ! -f "$ACME_BIN" ]; then
    echo -e "${YEL}Установка acme.sh...${NC}"

    # 1. Основной вариант: через GitHub raw
    curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh | sh -s -- --install-online -m mail@$DOMAIN

    # 2. Фоллбек: через get.acme.sh
    if [ ! -f "$ACME_BIN" ]; then
        echo -e "${YEL}Попытка через get.acme.sh...${NC}"
        curl -fsSL --connect-timeout 10 https://get.acme.sh | sh -s email=mail@$DOMAIN
    fi
fi

if [ ! -f "$ACME_BIN" ]; then
    echo -e "${RED}❌ Не удалось установить acme.sh!${NC}"
    exit 1
fi

if [ -s /var/lib/xray/cert/fullchain.pem ] && { \
   ! openssl x509 -in /var/lib/xray/cert/fullchain.pem -noout -checkhost "$DOMAIN" >/dev/null 2>&1 || \
   ! openssl x509 -in /var/lib/xray/cert/fullchain.pem -noout -checkend 604800 >/dev/null 2>&1; \
}; then
    echo -e "${YEL}⚠️ Старый сертификат не подходит для $DOMAIN или скоро истекает — удаляем для перевыпуска...${NC}"
    rm -f /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem
fi

# Если сертификата или ключа нет — поднимаем ACME HTTP-01 конфиг, вычищаем старые домены из acme.sh и выпускаем новый
if [ ! -s /var/lib/xray/cert/fullchain.pem ] || [ ! -s /var/lib/xray/cert/privkey.pem ]; then
    cat <<EOF > "$CONFIG_PATH"
server {
	listen 80 default_server;
	${IPV6_LISTEN_DEFAULT}
	server_name _;

	location /.well-known/acme-challenge/ {
		root /var/www/html;
		allow all;
	}

	location / {
		return 301 https://\$host\$request_uri;
	}
}
EOF
    nginx -t && systemctl reload-or-restart nginx

    for old_conf in "$HOME/.acme.sh"/*/*.conf; do
        [ -f "$old_conf" ] || continue
        grep -q "^Le_Domain=" "$old_conf" || continue
        old_dom=$(grep -m1 "^Le_Domain=" "$old_conf" | cut -d'=' -f2 | tr -d "'\"")
        if [ -n "$old_dom" ] && [ "$old_dom" != "$DOMAIN" ]; then
            echo -e "${YEL}🧹 Удаляем старый домен $old_dom из acme.sh...${NC}"
            "$ACME_BIN" --remove -d "$old_dom" --ecc >/dev/null 2>&1 || true
            "$ACME_BIN" --remove -d "$old_dom" >/dev/null 2>&1 || true
            rm -rf "$HOME/.acme.sh/${old_dom}_ecc" "$HOME/.acme.sh/${old_dom}"
        fi
    done

    $ACME_BIN --register-account -m mail@$DOMAIN --server zerossl

    echo -e "\n${YEL}Выпуск сертификата (сначала ZeroSSL, затем Let's Encrypt)...${NC}"
    $ACME_BIN --issue -d "$DOMAIN" -w /var/www/html --server zerossl --keylength ec-384
    acme_rc=$?
    if [ "$acme_rc" -ne 0 ] && [ "$acme_rc" -ne 2 ]; then
        $ACME_BIN --issue -d "$DOMAIN" -w /var/www/html --server letsencrypt --keylength ec-384
        acme_rc=$?
    fi

    if [ "$acme_rc" -eq 0 ] || [ "$acme_rc" -eq 2 ]; then
        $ACME_BIN --install-cert -d "$DOMAIN" --ecc \
          --fullchain-file /var/lib/xray/cert/fullchain.pem \
          --key-file /var/lib/xray/cert/privkey.pem \
          --reloadcmd "chmod 644 /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem; systemctl reload nginx; systemctl restart xray"
    fi
fi

# Жесткая проверка: оба файла появились и не пустые?
if [ ! -s /var/lib/xray/cert/fullchain.pem ] || [ ! -s /var/lib/xray/cert/privkey.pem ]; then
    echo -e "\n${RED}========================================"
    echo    "❌ ОШИБКА: Сертификат не получен! Проверьте DNS-записи (A и AAAA)."
    echo    "========================================${NC}"
    exit 1
fi

chmod 644 /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem
echo -e "${GRN}✅ Сертификат успешно настроен и применен!${NC}"
# ========================================== #

# Путь XHTTP в 2 уровня, похож на обычные пути статики/API: /api/sync-3fa9c1
P1=(api assets static cdn media content v1 v2)
P2=(events feed update sync track metrics session chunk delta)
path_xhttp="${P1[$RANDOM % ${#P1[@]}]}/${P2[$RANDOM % ${#P2[@]}]}-$(openssl rand -hex 3)"
path_xhttp_enc="${path_xhttp//\//%2F}"

# В режиме обновления сохраняем прежние пути страницы и подписки
if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_SUBPAGE" ]; then
    path_subpage="$OLD_SUBPAGE"
else
    path_subpage=$(openssl rand -base64 15 | tr -dc 'A-Za-z0-9' | head -c 20)
fi
if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_SUB" ]; then
    path_sub="$OLD_SUB"
else
    path_sub=$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 24)
fi

cat <<EOF > "$CONFIG_PATH"
http2 on;
server_tokens off;

# Защита: лимиты запросов по реальному IP клиента
limit_req_zone \$binary_remote_addr zone=authlimit:10m rate=5r/s;
limit_req_zone \$binary_remote_addr zone=sublimit:10m rate=2r/s;
limit_req_status 429;

map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    server_name $DOMAIN;
    listen unix:/dev/shm/nginx.sock proxy_protocol;

    set_real_ip_from unix:;
    real_ip_header proxy_protocol;

    server_tokens off;
    access_log off;
    error_log /var/log/nginx/error.log crit;

    # Защита
    client_header_timeout 15s;
    client_max_body_size 4m;
    large_client_header_buffers 4 8k;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
    add_header Strict-Transport-Security "max-age=31536000" always;

    root /var/www/$DOMAIN;
    index index.html;

    location = /${path_subpage}.html {
        limit_req zone=sublimit burst=5 nodelay;
        try_files \$uri =404;
    }

    # Подписка (base64 со всеми ссылками)
    location = /${path_sub} {
        limit_req zone=sublimit burst=5 nodelay;
        default_type text/plain;
        add_header profile-title "base64:YXV0b1hSQVk=";
        add_header profile-update-interval 24;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Cache-Control "no-store" always;
        try_files \$uri =404;
    }

    # XHTTP endpoint
    # при малом числе юзеров и RTT >80мс можно поднять до 1m для увеличения скорости upload
    location /${path_xhttp} {
        client_max_body_size 0;
        client_body_buffer_size 512k;
        grpc_buffer_size 64k;

        client_body_timeout 120s;
        grpc_read_timeout 180s;
        grpc_send_timeout 180s;
        grpc_socket_keepalive on;

        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$remote_addr;

        grpc_pass grpc://127.0.0.1:3333;
    }

$NGINX_web_proxy

    # скрытые файлы (кроме .well-known)
    location ~ /\.(?!well-known) {
        return 404;
    }
}

# Неизвестные хосты/сканеры по IP на :80 - закрываем соединение
server {
    listen 80 default_server;
    ${IPV6_LISTEN_DEFAULT}
    server_name _;
    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
    location / {
        return 444;
    }
}

server {
    listen 80;
    ${IPV6_LISTEN}
    server_name $DOMAIN;
    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
nginx -t && systemctl restart nginx || { echo -e "${RED}❌ Ошибка в конфигурации Nginx!${NC}"; exit 1; }

SCRIPT_DIR=/usr/local/etc/xray
socksUser=$(openssl rand -base64 16 | tr -dc 'A-Za-z0-9' | head -c 6)
socksPasw=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16)

# Функция сборки streamSettings для подключения к EU ноде (TLS или none; raw/xhttp)
build_node_stream_settings() {
    local idx=$1
    local net="${NODE_TYPE[$idx]}"
    local sec="${NODE_SEC[$idx]}"
    local extra_val="${NODE_EXTRA[$idx]}"
    if [ -z "$extra_val" ]; then extra_val="null"; fi

    local stream_json="\"network\": \"$net\""

    if [ "$net" = "xhttp" ]; then
        stream_json+=",
        \"xhttpSettings\": {
          \"extra\": $extra_val,
          \"mode\": \"${NODE_MODE[$idx]}\",
          \"path\": \"${NODE_PATH[$idx]}\"
        }"
    fi

    if [ "$sec" = "tls" ]; then
        stream_json+=",
        \"security\": \"tls\",
        \"tlsSettings\": {
          \"serverName\": \"${NODE_SNI[$idx]}\",
          \"fingerprint\": \"${NODE_FP[$idx]}\",
          \"alpn\": ${NODE_ALPN_JSON[$idx]}
        }"
    else
        stream_json+=",
        \"security\": \"none\""
    fi

    echo "$stream_json"
}

OUTBOUNDS=""

for (( i=0; i<COUNT; i++ )); do
    # Динамическая сборка объекта пользователя с учетом flow из ссылки
    USER_SETTINGS="{ \"id\": \"${NODE_UUID[$i]}\", \"encryption\": \"none\""
    if [ -n "${NODE_FLOW[$i]}" ]; then
        USER_SETTINGS+=", \"flow\": \"${NODE_FLOW[$i]}\""
    fi
    USER_SETTINGS+=" }"

    STREAM_CFG="$(build_node_stream_settings "$i")"

    OUTBOUNDS+="$(cat <<EOF
    {
      "mux": { "concurrency": -1, "enabled": false },
      "tag": "proxy-$i",
      "protocol": "vless",
      "settings": {
        "vnext":[
          {
            "port": ${NODE_PORT[$i]},
            "users":[ $USER_SETTINGS ],
            "address": "${NODE_ADDR[$i]}"
          }
        ]
      },
      "streamSettings": {
        $STREAM_CFG
      }
    },
EOF
)"
done

# Создаем JSON конфигурацию сервера-моста
cat << EOF > "$SCRIPT_DIR/config.json"
{
  "log": {
    "dnsLog": false,
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "none"
  },
  "burstObservatory": {
    "pingConfig": {
      "timeout": "3s",
      "interval": "40s",
      "sampling": 1,
      "destination": "https://www.gstatic.com/generate_204",
      "connectivity": ""
    },
    "subjectSelector": [
      "proxy"
    ]
  },
  "dns": {
    "servers": [
      {
        "address": "https+local://77.88.8.8/dns-query",
        "domains": [
          "domain:ru",
          "domain:su",
          "domain:xn--p1ai",
          "geosite:vk",
          "geosite:yandex",
          "geosite:tld-ru",
          "geosite:category-ru",
          "geosite:mailru",
          "geosite:mailru-group",
          "geosite:category-gov-ru",
          "geosite:category-ecommerce-ru",
          "geosite:ru-available-only-inside"
        ],
        "skipFallback": true
      },
      "https://1.1.1.1/dns-query",
      "https://9.9.9.9/dns-query",
      "https://8.8.8.8/dns-query"
    ],
    "queryStrategy": "UseIPv4"
  },
  "inbounds": [
    {
      "tag": "RUbrEUtlsVISION",
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${BASE_BRIDGE_UUID}",
            "flow": "xtls-rprx-vision"
          }${WARP_CLIENT}${DIRECT_CLIENT}
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "dest": "/dev/shm/nginx.sock",
            "xver": 2
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            {
              "certificateFile": "/var/lib/xray/cert/fullchain.pem",
              "keyFile": "/var/lib/xray/cert/privkey.pem"
            }
          ],
          "minVersion": "1.2",
          "cipherSuites": "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256:TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256",
          "alpn": [ "h2", "http/1.1" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [ "http", "tls", "quic" ]
      }
    },
    {
      "tag": "RUbrEUxhttpTLS",
      "port": 3333,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${BASE_BRIDGE_UUID}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "mode": "stream-up",
          "path": "/$path_xhttp"
        },
        "security": "none",
        "sockopt": {
          "acceptProxyProtocol": false,
          "trustedXForwardedFor": [ "X-Real-IP" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [ "http", "tls", "quic" ]
      }
    },
    {
      "tag": "RUsocks5",
      "port": 10443,
      "listen": "127.0.0.1",
      "protocol": "mixed",
      "settings": {
        "ip": "127.0.0.1",
        "udp": true,
        "auth": "password",
        "accounts": [
          {
            "user": "$socksUser",
            "pass": "$socksPasw"
          }
        ]
      }
    }
  ],
  "outbounds": [
$OUTBOUNDS
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {},
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "ForceIPv4"
        }
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }${WARP_OUTBOUND}
  ],
  "routing": {
    "domainMatcher": "hybrid",
    "domainStrategy": "IPIfNonMatch",
    "balancers": [
      {
        "tag": "Super_Balancer",
        "selector": [
          "proxy"
        ],
        "strategy": {
          "type": "leastLoad",
          "settings": {
            "maxRTT": "1s",
            "expected": $COUNT,
            "baselines": [
              "1s"
            ],
            "tolerance": 0.01
          }
        },
        "fallbackTag": "direct"
      },
      {
        "tag": "AI_Balancer",
        "selector": [
          "proxy"
        ],
        "strategy": {
          "type": "leastPing"
        },
        "fallbackTag": "block"
      }
    ],
    "rules": [
      {
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "block"
      },
      {
        "port": "25, 135, 137-139, 445",
        "outboundTag": "block"
      },
      {
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "block"
      },
      {
        "domain": [
          "geosite:win-spy",
          "geosite:category-ads",
          "geosite:category-ads-all"
        ],
        "outboundTag": "block"
      },
      ${WARP_USER_RULE}
      ${WARP_RULE}
      {
        "domain": [
          "domain:testipv6.net"
        ],
        "outboundTag": "direct"
      },
      {
        "domain": [
          "geosite:category-ip-geo-detect"
        ],
        "outboundTag": "block"
      },
      {
        "domain": [
          "geosite:xai",
          "geosite:openai",
          "geosite:anthropic",
          "geosite:perplexity",
          "geosite:category-ai-!cn",
          "geosite:google-deepmind"
        ],
        "balancerTag": "AI_Balancer"
      },
      ${DIRECT_USER_RULE}
      {
        "domain": [
          "domain:gradle.org"
        ],
        "outboundTag": "${SITE_OUTBOUND}"
      },
      {
        "domain": [
          "domain:ru",
          "domain:su",
          "domain:xn--p1ai",
          "geosite:vk",
          "geosite:yandex",
          "geosite:tld-ru",
          "geosite:mailru",
          "geosite:mailru-group",
          "geosite:category-ru",
          "geosite:category-gov-ru",
          "geosite:category-bank-ru",
          "geosite:category-ecommerce-ru",
          "geosite:ru-available-only-inside"
        ],
        "outboundTag": "direct"
      },
      {
        "ip": [
          "geoip:ru"
        ],
        "outboundTag": "direct"
      },
      {
        "inboundTag": [
          "RUsocks5"
        ],
        "balancerTag": "Super_Balancer"
      },
      {
        "network": "tcp,udp",
        "balancerTag": "Super_Balancer"
      }
    ]
  }
}
EOF

GEODATA_UPDATE_URL="https://raw.githubusercontent.com/EtoDets/AutoXRAY/main/geodata_update.sh"
if ! bash <(curl -fsSL "$GEODATA_UPDATE_URL"); then
    echo -e "${RED}❌ Не удалось скачать или выполнить обновление geodata.${NC}"
    exit 1
fi

# Проверка конфига перед перезапуском
if ! xray run -test -c "$SCRIPT_DIR/config.json" >/dev/null 2>&1; then
    echo -e "${RED}❌ Xray не принял сгенерированный конфиг:${NC}"
    xray run -test -c "$SCRIPT_DIR/config.json"
    exit 1
fi

systemctl restart xray

# Флаг 🇷🇺
FLAG_ENC="%F0%9F%87%B7%F0%9F%87%BA%20"

subLink="https://$DOMAIN/$path_sub"
configListLink="https://$DOMAIN/$path_subpage.html"

EXTRA_ENC="%7B%22noGRPCHeader%22%3Atrue%2C%22xPaddingBytes%22%3A%22150-400%22%2C%22scMaxEachPostBytes%22%3A500000%2C%22scMinPostsIntervalMs%22%3A%225-15%22%2C%22scMaxBufferedPosts%22%3A20%2C%22scStreamUpServerSecs%22%3A%2290-180%22%2C%22xmux%22%3A%7B%22maxConcurrency%22%3A%222-4%22%2C%22cMaxReuseTimes%22%3A%22800-1500%22%2C%22hMaxReusableSecs%22%3A%22900-1200%22%7D%7D"

declare -a CONFIGS_ARRAY
ALL_LINKS_TEXT=""

# Мосты RU>EU на едином UUID (балансировка по всем EU-нодам)
link_xhttp="vless://${BASE_BRIDGE_UUID}@$DOMAIN:443?security=tls&alpn=h2&type=xhttp&mode=stream-up&path=%2F${path_xhttp_enc}&extra=${EXTRA_ENC}&sni=$DOMAIN&fp=$fpBro#${FLAG_ENC}%3E%20%F0%9F%87%AA%F0%9F%87%BA%20%7C%20XHTTP"
link_raw="vless://${BASE_BRIDGE_UUID}@$DOMAIN:443?security=tls&type=tcp&headerType=&path=&host=&flow=xtls-rprx-vision&sni=$DOMAIN&fp=$fpBro&spx=%2F#${FLAG_ENC}%3E%20%F0%9F%87%AA%F0%9F%87%BA%20%7C%20TCP"

CONFIGS_ARRAY+=( "XHTTP TLS stream-up (RU>EU)|$link_xhttp" )
CONFIGS_ARRAY+=( "RAW VISION (RU>EU)|$link_raw" )

# Прямые EU конфиги
for (( i=0; i<COUNT; i++ )); do
    REMARK_BASE="${NODE_NAME[$i]}"
    if [ -z "$REMARK_BASE" ]; then REMARK_BASE="Node_$i"; fi
    CONFIGS_ARRAY+=( "Direct EU ($REMARK_BASE)|${VLESS_URLS[$i]}" )
done

linkDIRECT="vless://${xray_uuid_direct}@$DOMAIN:443?security=tls&type=tcp&headerType=&path=&host=&flow=xtls-rprx-vision&sni=$DOMAIN&fp=$fpBro&spx=%2F#${FLAG_ENC}Direct"
CONFIGS_ARRAY+=( "RAW VISION DIRECT (выход с RU-сервера)|$linkDIRECT" )

if [ "$INSTALL_WARP" = true ]; then
    linkWARP="vless://${xray_uuid_warp}@$DOMAIN:443?security=tls&type=tcp&headerType=&path=&host=&flow=xtls-rprx-vision&sni=$DOMAIN&fp=$fpBro&spx=%2F#${FLAG_ENC}WARP"
    CONFIGS_ARRAY+=( "RAW VISION WARP (весь трафик через WARP)|$linkWARP" )
fi

# --- Файл подписки: base64 со всеми ссылками (без Telegram) ---
for item in "${CONFIGS_ARRAY[@]}"; do echo "${item#*|}"; done | base64 -w0 > "$WEB_PATH/$path_sub"
chmod 644 "$WEB_PATH/$path_sub"

if [ "$INSTALL_MTP" = true ]; then
    echo -e "\n\n${GRN}Устанавливаем Telegram Web Proxy ${NC}"
    source <(curl -sL https://raw.githubusercontent.com/xVRVx/autoXRAY/refs/heads/main/test/telegram/web-proxy.sh)
else
    MTProto=""
fi

# --- Текстовый файл со всеми ссылками в домашней директории ---
LINKS_FILE="$HOME/_xray-links.txt"
{
    echo "# autoXRAY bridge: $DOMAIN ($(date '+%Y-%m-%d %H:%M'))"
    echo
    echo "Subscription: $subLink"
    echo "Web UI:       $configListLink"
    echo
    for item in "${CONFIGS_ARRAY[@]}"; do
        echo "## ${item%%|*}"
        echo "${item#*|}"
        echo
    done
    if [ "$INSTALL_MTP" = true ] && [ -n "$MTProto" ]; then
        echo "## Telegram Web Proxy"
        echo "$MTProto"
        echo
    fi
} > "$LINKS_FILE"
chmod 600 "$LINKS_FILE"

cat > "$WEB_PATH/$path_subpage.html" <<'EOF'
<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1.0">
<meta name="robots" content="noindex,nofollow">
<title>autoXRAY bridge configs</title>
<link rel="icon" type="image/svg+xml" href='data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgc3Ryb2tlPSIjMDBCRkZGIiBzdHJva2Utd2lkdGg9IjIiIHN0cm9rZS1saW5lY2FwPSJyb3VuZCIgc3Ryb2tlLWxpbmVqb2luPSJyb3VuZCI+PHBhdGggZD0iTTIxIDJsLTIgMm0tNy42MSA3LjYxYTUuNSA1LjUgMCAxIDEtNy43NzggNy43NzggNS41IDUuNSAwIDAgMSA3Ljc3Ny03Ljc3N3ptMCAwTDE1LjUgNy41bTAgMGwzIDNMMjIgN2wtMy0zbS0zLjUgMy41TDE5IDQiLz48L3N2Zz4='>
<script src="https://cdnjs.cloudflare.com/ajax/libs/qrcode/1.5.1/qrcode.min.js"></script>
<style>
body{font-family:monospace;background:#121212;color:#e0e0e0;padding:10px;max-width:900px;margin:0 auto}h2{color:#c3e88d;border-top:2px solid #333;padding-top:20px;margin:15px 0 10px;font-size:18px}.config-row{background:#1e1e1e;border:1px solid #333;border-radius:6px;padding:5px;display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-bottom:8px}.config-label{background:#2c2c2c;color:#82aaff;padding:6px 10px;border-radius:4px;font-weight:700;font-size:13px;white-space:nowrap;min-width:140px;text-align:center}.config-code{flex:1;white-space:nowrap;overflow-x:auto;padding:8px;background:#121212;border-radius:4px;color:#c3e88d;font-size:12px;scrollbar-width:none}.config-code::-webkit-scrollbar{display:none}.btn-action{border:1px solid #555;padding:6px 12px;border-radius:4px;cursor:pointer;font-weight:700;font-size:12px;transition:all .2s;height:32px;display:flex;align-items:center;justify-content:center}.copy-btn{background:#333;color:#e0e0e0;min-width:60px}.copy-btn:hover{background:#c3e88d;color:#121212;border-color:#c3e88d}.qr-btn{background:#333;color:#82aaff;border-color:#82aaff;min-width:40px}.qr-btn:hover{background:#82aaff;color:#121212}.btn-group{display:flex;gap:10px;margin:10px 0 20px}.btn{flex:1;background:#2c2c2c;color:#c3e88d;border:1px solid #c3e88d;padding:10px;text-align:center;border-radius:6px;text-decoration:none;font-weight:700;font-size:14px}.btn:hover{background:#c3e88d;color:#121212}.btn.download{border-color:#82aaff;color:#82aaff}.btn.download:hover{background:#82aaff;color:#121212}.btn.tg{border-color:#2AABEE;color:#2AABEE}.btn.tg:hover{background:#2AABEE;color:#fff}.modal-overlay{display:none;position:fixed;top:0;left:0;width:100%;height:100%;background:rgba(0,0,0,.85);z-index:999;justify-content:center;align-items:center;backdrop-filter:blur(3px)}.modal-content{background:#1e1e1e;padding:20px;border-radius:10px;border:1px solid #82aaff;text-align:center}#qrcode{background:#fff;padding:10px;border-radius:6px;margin-bottom:10px}#qrcode canvas,#qrcode img{display:block;margin:0 auto}.qr-err{color:#c31e1e;font-size:13px;padding:10px;background:#fff;border-radius:4px;font-weight:700}.close-modal-btn{background:#c31e1e;color:#fff;border:none;padding:8px 20px;border-radius:4px;cursor:pointer}@media(max-width:600px){.config-label{width:100%;margin-bottom:2px}.config-code{min-width:100%;order:3}.btn-action{flex:1;order:2}}
</style>
<script>
function copyText(e,t){navigator.clipboard.writeText(document.getElementById(e).innerText.trim()).then(()=>{let o=t.innerText;t.innerText="OK",t.style.cssText="background:#c3e88d;color:#121212",setTimeout(()=>{t.innerText=o,t.style.cssText=""},1500)}).catch(e=>console.error(e))}
function showQR(e){
    let t=document.getElementById(e).innerText.trim(),o=document.getElementById("qrModal"),n=document.getElementById("qrcode");
    n.innerHTML="";
    if(e==='cAll'||t.length>1800){
        n.innerHTML="<div class='qr-err'>❌ Слишком много данных для одного QR-кода.<br>Используйте кнопку Copy.</div>";
        o.style.display="flex";
        return;
    }
    let c=document.createElement("canvas");
    n.appendChild(c);
    QRCode.toCanvas(c,t,{width:256,margin:2,errorCorrectionLevel:'L'},function(err){
        if(err){
            console.error(err);
            n.innerHTML="<div class='qr-err'>❌ Ошибка создания QR.<br>Скопируйте ссылку вручную.</div>";
        }
    });
    o.style.display="flex";
}
function closeModal(){document.getElementById("qrModal").style.display="none"}
window.onclick=function(e){e.target==document.getElementById("qrModal")&&closeModal()};
</script>
</head><body>
EOF

cat >> "$WEB_PATH/$path_subpage.html" <<EOF

<h2>📂 Ссылка на подписку (все конфиги)</h2>
<div class="config-row">
    <div class="config-label">Subscription</div>
    <div class="config-code" id="subLink">$subLink</div>
    <button class="btn-action copy-btn" onclick="copyText('subLink', this)">Copy</button>
    <button class="btn-action qr-btn" onclick="showQR('subLink')">QR</button>
</div>

<h2>➡️ Конфиги</h2>
EOF

idx=1
for item in "${CONFIGS_ARRAY[@]}"; do
    title="${item%%|*}"
    link="${item#*|}"

    if [ -z "$ALL_LINKS_TEXT" ]; then ALL_LINKS_TEXT="$link"; else ALL_LINKS_TEXT="$ALL_LINKS_TEXT<br>$link"; fi

    cat >> "$WEB_PATH/$path_subpage.html" <<EOF
<div class="config-row">
    <div class="config-label">$title</div>
    <div class="config-code" id="c$idx">$link</div>
    <button class="btn-action copy-btn" onclick="copyText('c$idx', this)">Copy</button>
    <button class="btn-action qr-btn" onclick="showQR('c$idx')">QR</button>
</div>
EOF
    ((idx++))
done

if [ "$INSTALL_MTP" = true ]; then
cat >> "$WEB_PATH/$path_subpage.html" <<EOF
<div class="config-row">
    <div class="config-label">Telegram Web Proxy</div>
    <div class="config-code" id="mtproto">${MTProto}</div>
    <button class="btn-action copy-btn" onclick="copyText('mtproto', this)">Copy</button>
    <a href="${MTProto}" target="_blank" class="btn-action qr-btn" title="автодобавление прокси в тг" style="text-decoration:none">✈️ Add to TG</a>
</div>
EOF
fi

cat >> "$WEB_PATH/$path_subpage.html" <<EOF
<h2>💠 Все конфиги вместе</h2>
<div class="config-row">
    <div class="config-code" id="cAll" style="max-height:60px;white-space:pre-wrap;word-break:break-all">$ALL_LINKS_TEXT</div>
    <button class="btn-action copy-btn" onclick="copyText('cAll', this)">Copy ALL</button>
</div>

<div><a style="color:white;margin:40px auto 20px;display:block;text-align:center;" href="https://github.com/xVRVx/autoXRAY">https://github.com/xVRVx/autoXRAY</a></div>

<div id="qrModal" class="modal-overlay"><div class="modal-content"><div id="qrcode"></div><button class="close-modal-btn" onclick="closeModal()">Close</button></div></div>
</body></html>
EOF

# --- Ссылки в домашней директории ---
ln -sfn /usr/local/etc/xray/config.json "$HOME/_xray-config.json"
ln -sfn /var/log/xray "$HOME/_xray-logs"
ln -sfn /var/www "$HOME/_web-root"

echo -e "\n${YEL}=== Финальная проверка статусов ===${NC}"
if [ "$INSTALL_MTP" = true ]; then
    if systemctl is-active --quiet telemt; then echo -e "Telemt: ${GRN}RUNNING${NC}"; else echo -e "Telemt: ${RED}STOPPED/ERROR${NC}"; fi
    if systemctl is-active --quiet tproxy-server; then echo -e "WebProxy: ${GRN}RUNNING${NC}"; else echo -e "WebProxy: ${RED}STOPPED/ERROR${NC}"; fi
fi
if systemctl is-active --quiet nginx; then echo -e "Nginx: ${GRN}RUNNING${NC}" ; else echo -e "Nginx: ${RED}STOPPED/ERROR${NC}"; fi
if systemctl is-active --quiet xray; then echo -e "XRAY: ${GRN}RUNNING${NC}"; else echo -e "XRAY: ${RED}STOPPED/ERROR${NC}"; fi
if [ "$INSTALL_WARP" = true ]; then
    if ss -lnt 2>/dev/null | grep -q '127.0.0.1:40000'; then echo -e "WARP: ${GRN}RUNNING (127.0.0.1:40000)${NC}"; else echo -e "WARP: ${RED}STOPPED/ERROR (порт 40000 не слушается)${NC}"; fi
fi

echo -e "\n"
if [ "$INSTALL_MTP" = true ]; then
    echo -e "${YEL}Telegram Web Proxy для ТГ:${NC}"
    echo -e "${CYAN}$MTProto${NC}\n"
fi

WARP_INFO=""
if [ "$INSTALL_WARP" = true ]; then
    WARP_INFO="${YEL}RAW VISION WARP (весь трафик через WARP): ${NC}
${GRN}$linkWARP${NC}

"
fi

DIRECT_INFO="${YEL}RAW VISION DIRECT (выход с RU-сервера, без EU): ${NC}
${GRN}$linkDIRECT${NC}

"

printf "\n${WHT}┌─────────────────────────────┐${NC}\n"
printf "${WHT}│${NC} ${GRN}✅ ${YEL}Сгенерировано мостов: ${GRN}%s${NC}%*s${WHT}│${NC}\n" "$COUNT" "$((3 - ${#COUNT}))" ""
printf "${WHT}└─────────────────────────────┘${NC}\n"

echo -e "
${WARP_INFO}${DIRECT_INFO}${YEL}Ваша ссылка подписки (все конфиги, кроме Telegram): ${NC}
${GRN}$subLink${NC}

${YEL}Ссылка на сохраненные конфиги (Web UI): ${NC}
${GRN}$configListLink ${NC}

${GRN}✅ ${YEL}Ссылки сохранены в файл: ${GRN}$LINKS_FILE${NC}

Маршрутизация (блок рекламы, RU напрямую, WARP и т.д.) настроена на стороне сервера-моста.

${GRN}Поддержать автора: https://github.com/xVRVx/autoXRAY ${NC}
"
