#!/usr/bin/env bash
# autoXRAY-dnscrypt.sh — dnscrypt-proxy для сервера, поставленного autoXRAY2.sh
#
# Что делает:
#   1. Ставит dnscrypt-proxy (официальный релиз с GitHub) в /opt/dnscrypt-proxy,
#      свой systemd-сервис autoxray-dnscrypt от отдельного пользователя:
#        - DNS только на 127.0.0.1:<случайный порт> (порт 53 не трогаем)
#        - upstream: проверенные DNSCrypt/DoH-резолверы (no-log, no-filter),
#          балансировка p2, кэш
#        - блокировка рекламы: AdGuard DNS filter + HaGeZi Pro
#          (списки качаются и конвертируются в blocked-names.txt, обновление по cron)
#        - заблокированные домены отвечают 0.0.0.0 (как null_ip в AdGuard Home),
#          чтобы Xray не уходил на запасной DNS и не "обходил" блокировку
#   2. Прописывает dnscrypt-proxy ПЕРВЫМ DNS-сервером в config.json Xray
#      (старые DoH-серверы остаются запасными), перезапускает Xray
#   3. По вопросу — DNS-over-TLS на :853 через nginx stream (Android «Частный DNS»)
#
# ВАЖНО: скрипт взаимозаменяем с autoXRAY-adguard.sh — оба занимают первую
# DNS-строку 127.0.0.1 в конфиге Xray. Ставьте что-то одно.
# dnscrypt-proxy — это клиент: веб-админки и DoH-сервера у него нет.
#
# Повторный запуск безопасен: порт, настройки и уровень NSFW сохраняются.
# После повторного запуска autoXRAY2.sh запустите этот скрипт снова —
# он вернёт DNS в конфиг Xray.
#
# Использование:
#   bash autoXRAY-dnscrypt.sh                  # установка / восстановление
#   bash autoXRAY-dnscrypt.sh -dot y|n         # без вопроса про DNS-over-TLS (853)
#   bash autoXRAY-dnscrypt.sh -nsfw n|y|max    # без вопроса про NSFW-списки блокировки
#   bash autoXRAY-dnscrypt.sh -blocked-log y|n  # без вопроса про лог заблокированных доменов
#   curl -fsSL https://github.com/EtoDets/AutoXRAY/raw/main/dnscrypt-proxy/dnscrypt_local.sh | bash -s -- -uninstall y  # полное удаление
#
# Обновить списки вручную:  /usr/local/bin/dnscrypt-blocklist-update
# Списки: /opt/dnscrypt-proxy/blocklists.conf (строки "Название|URL")
set -Eeuo pipefail

GRN='\033[1;32m'; RED='\033[1;31m'; YEL='\033[1;33m'; CYAN='\033[1;36m'; NC='\033[0m'
info() { echo -e "${YEL}[*] $*${NC}"; }
ok()   { echo -e "${GRN}✅ $*${NC}"; }
warn() { echo -e "${RED}⚠️  $*${NC}"; }
die()  { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

XRAY_CFG="/usr/local/etc/xray/config.json"
NGINX_CONF="/etc/nginx/conf.d/default.conf"
DNSC_DIR="/opt/dnscrypt-proxy"
DNSC_LINK="/root/_dnscrypt-proxy"
DNSC_TOML="$DNSC_DIR/dnscrypt-proxy.toml"
DNSC_SERVICE="autoxray-dnscrypt"
DNSC_UNIT="/etc/systemd/system/${DNSC_SERVICE}.service"
DNSC_USER="dnscryptxr"
LISTS_CONF="$DNSC_DIR/blocklists.conf"
BLOCK_LOG_FILE="$DNSC_DIR/blocked-domains.log"
BLOCK_FILE="$DNSC_DIR/blocked-names.txt"
UPDATER="/usr/local/bin/dnscrypt-blocklist-update"
CRON_FILE="/etc/cron.d/autoxray-dnscrypt"

# DoT через nginx stream
NGINX_MAIN="/etc/nginx/nginx.conf"
STREAM_DIR="/etc/nginx/stream.d"
STREAM_CONF="$STREAM_DIR/dnscrypt-dot.conf"
STREAM_BEGIN="# >>> autoXRAY-dnscrypt stream >>>"
STREAM_END="# <<< autoXRAY-dnscrypt stream <<<"
CERT_FULL="/var/lib/xray/cert/fullchain.pem"
CERT_KEY="/var/lib/xray/cert/privkey.pem"
DOT_PORT=853

# Списки рекламы (всегда)
ADS_LISTS=(
    "AdGuard DNS filter|https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt"
    "HaGeZi Pro|https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/pro-onlydomains.txt"
    "OISD Big|https://big.oisd.nl/domainswild"
)
# NSFW-списки. Уровни кумулятивны: lite = LITE; y = LITE+STD; max = LITE+STD+MAX.
NSFW_LITE=(
    "HaGeZi NSFW|https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/nsfw-onlydomains.txt"
    "OISD NSFW|https://nsfw.oisd.nl/domainswild"
    "StevenBlack Porn|https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn-only/hosts"
)
NSFW_STD=(
    "Sinfonietta Porn|https://raw.githubusercontent.com/Sinfonietta/hostfiles/master/pornography-hosts"
)
NSFW_MAX=(
    "Anti-Porn HOSTS|https://raw.githubusercontent.com/4skinSkywalker/Anti-Porn-HOSTS-File/master/HOSTS.txt"
)

[[ $EUID -eq 0 ]] || die "Скрипту нужны root права!"

. /etc/os-release 2>/dev/null || true
[[ "${ID:-}" =~ ^(debian|ubuntu)$ ]] || die "Поддерживаются только Debian и Ubuntu!"

# ── аргументы ────────────────────────────────────────────────────────────────
uninstall=""; dot_arg=""; nsfw_arg=""; blocked_log_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -uninstall)   uninstall="${2:-}";       shift 2;;
        -dot)         dot_arg="${2:-}";           shift 2;;
        -nsfw)        nsfw_arg="${2:-}";          shift 2;;
        -blocked-log) blocked_log_arg="${2:-}";  shift 2;;
        *) die "Неизвестный аргумент: $1 (есть: -dot y|n, -nsfw n|y|max, -blocked-log y|n, -uninstall y)";;
    esac
done

# ── jq-правки конфига Xray ───────────────────────────────────────────────────
# Наш сервер: строка "tcp+local://127.0.0.1:PORT".
# ВАЖНО: именно +local — запрос идёт напрямую, мимо routing. Без +local DNS-запрос
# к 127.0.0.1 проходит через routing и попадает под правило geoip:private → block,
# из-за чего весь трафик перестаёт работать.
AGH_SEL='(type=="string" and startswith("tcp+local://127.0.0.1:")) or (type=="object" and .address=="127.0.0.1")'
xray_dns_remove() {
    local tmp; tmp=$(mktemp)
    jq ".dns.servers |= ((. // []) | map(select(($AGH_SEL)|not)))" "$XRAY_CFG" > "$tmp"
    cat "$tmp" > "$XRAY_CFG"; rm -f "$tmp"
}
xray_dns_set() {
    local port="$1" tmp; tmp=$(mktemp)
    jq --arg s "tcp+local://127.0.0.1:$port" "
        .dns //= {} |
        .dns.servers = (
            [\$s] + ((.dns.servers // []) | map(select(($AGH_SEL)|not)))
        ) |
        if (.routing.rules | type) == \"array\" then
            .routing.rules |= map(
                if (.domain | type) == \"array\" and (.domain | index(\"geosite:category-porn\")) != null then
                    .domain |= map(select(. != \"geosite:category-porn\")) |
                    if (.domain | length) == 0 then empty else . end
                else . end
            )
        else . end" "$XRAY_CFG" > "$tmp"
    cat "$tmp" > "$XRAY_CFG"; rm -f "$tmp"
}
xray_apply() {  # $1 = функция правки, остальное — её аргументы
    cp -f "$XRAY_CFG" "$XRAY_CFG.bak-dnscrypt"
    "$@"
    if command -v xray &>/dev/null && ! xray run -test -c "$XRAY_CFG" &>/dev/null; then
        cp -f "$XRAY_CFG.bak-dnscrypt" "$XRAY_CFG"
        die "Xray не принял новый конфиг, изменения откатаны (бэкап: $XRAY_CFG.bak-dnscrypt)"
    fi
    systemctl restart xray
}

# Убирает наш stream-файл; сам блок stream{} из nginx.conf — только если
# в stream.d больше не осталось чужих конфигов (например, от AdGuard-скрипта)
nginx_stream_remove() {
    rm -f "$STREAM_CONF"
    if [[ -f "$NGINX_MAIN" ]] && ! compgen -G "$STREAM_DIR/*.conf" >/dev/null; then
        sed -i "\|^$STREAM_BEGIN\$|,\|^$STREAM_END\$|d" "$NGINX_MAIN"
    fi
    return 0
}

# ufw: открыть/закрыть 853/tcp, только если ufw установлен и активен
ufw_dot() {  # $1 = allow | delete
    command -v ufw &>/dev/null || return 0
    [[ "$(ufw status 2>/dev/null)" == *"Status: active"* ]] || return 0
    if [[ "$1" == "allow" ]]; then
        ufw allow "$DOT_PORT/tcp" &>/dev/null && info "ufw: открыт порт $DOT_PORT/tcp"
    else
        ufw delete allow "$DOT_PORT/tcp" &>/dev/null || true
    fi
    return 0
}

# Настраивает DoT. 0 — готово (конфиг записан, nginx ещё не проверен), 1 — нельзя.
setup_dot() {
    local nv ssout
    command -v nginx &>/dev/null || { warn "DoT: nginx не установлен — пропускаю"; return 1; }
    [[ -n "$DOMAIN" ]] || { warn "DoT: не удалось определить домен — пропускаю"; return 1; }
    nv=$(nginx -V 2>&1 || true)
    if [[ "$nv" == *"--with-stream=dynamic"* ]]; then
        warn "DoT: модуль stream в nginx динамический (нужен load_module) — пропускаю"; return 1
    fi
    if [[ "$nv" != *"--with-stream"* || "$nv" != *"--with-stream_ssl_module"* ]]; then
        warn "DoT: в вашем nginx нет модулей stream/stream_ssl — пропускаю"; return 1
    fi
    if [[ ! -r "$CERT_FULL" || ! -r "$CERT_KEY" ]]; then
        warn "DoT: не найден сертификат ($CERT_FULL) — пропускаю"; return 1
    fi
    if [[ ! -f "$STREAM_CONF" ]]; then
        ssout=$(ss -Hlnt "sport = :$DOT_PORT" 2>/dev/null || true)
        if [[ -n "$ssout" ]]; then
            warn "DoT: порт $DOT_PORT/tcp уже занят другим сервисом — пропускаю"; return 1
        fi
    fi
    if ! grep -qF "include $STREAM_DIR/" "$NGINX_MAIN"; then
        if grep -qE '^[[:space:]]*stream[[:space:]]*\{' "$NGINX_MAIN"; then
            warn "DoT: в $NGINX_MAIN уже есть свой блок stream. Добавьте в него вручную: include $STREAM_DIR/*.conf;"
            return 1
        fi
        printf '\n%s\nstream {\n    include %s/*.conf;\n}\n%s\n' "$STREAM_BEGIN" "$STREAM_DIR" "$STREAM_END" >> "$NGINX_MAIN"
    fi
    mkdir -p "$STREAM_DIR"
    cat > "$STREAM_CONF" <<EOF
# dnscrypt-proxy: DNS-over-TLS (Android «Частный DNS»).
# TLS терминирует nginx тем же сертификатом, что и сайт; dnscrypt-proxy слушает только localhost.
limit_conn_zone \$binary_remote_addr zone=dnsc_dot_conn:10m;

server {
    listen ${DOT_PORT} ssl;
    ssl_certificate     ${CERT_FULL};
    ssl_certificate_key ${CERT_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:dnsc_dot:5m;
    ssl_session_timeout 10m;

    limit_conn dnsc_dot_conn 20;
    proxy_connect_timeout 5s;
    proxy_timeout 60s;
    proxy_pass 127.0.0.1:${dnsc_port};
}
EOF
    return 0
}

# ── удаление ─────────────────────────────────────────────────────────────────
if [[ "$uninstall" == "y" ]]; then
    info "Удаление dnscrypt-proxy..."
    if [[ -f "$XRAY_CFG" ]] && command -v jq &>/dev/null; then
        xray_apply xray_dns_remove
        ok "DNS dnscrypt-proxy убран из конфига Xray"
    fi
    systemctl disable --now "$DNSC_SERVICE" 2>/dev/null || true
    rm -f "$DNSC_UNIT" "$UPDATER" "$CRON_FILE" "$BLOCK_LOG_FILE"
    systemctl daemon-reload
    rm -rf "$DNSC_DIR"
    rm -f "$DNSC_LINK"
    id -u "$DNSC_USER" &>/dev/null && userdel "$DNSC_USER" 2>/dev/null || true
    [[ -f "$STREAM_CONF" ]] && ufw_dot delete
    nginx_stream_remove
    if command -v nginx &>/dev/null && nginx -t &>/dev/null; then systemctl reload nginx; fi
    ok "dnscrypt-proxy удалён."
    exit 0
fi

# ── проверки окружения ───────────────────────────────────────────────────────
[[ -f "$XRAY_CFG" ]] || die "Не найден $XRAY_CFG — сначала запустите autoXRAY2.sh"

DOMAIN=""
if [[ -f "$NGINX_CONF" ]]; then
    DOMAIN=$(awk '/^[[:space:]]*server_name/ && $2!="_;" {gsub(/;/,"",$2); print $2; exit}' "$NGINX_CONF")
fi
[[ -n "$DOMAIN" ]] && echo -e "${CYAN}Домен: $DOMAIN${NC}"

if [[ -d /opt/AdGuardHome ]]; then
    warn "Найден AdGuard Home: DNS в конфиге Xray будет заменён на dnscrypt-proxy (AdGuard останется запущенным, но Xray его использовать не будет)"
fi

# ── вопрос про DNS-over-TLS (Android «Частный DNS») ──────────────────────────
dot_default="n"; DOT_WAS=false
if [[ -f "$STREAM_CONF" ]]; then dot_default="y"; DOT_WAS=true; fi
if [[ -z "$dot_arg" ]]; then
    read -r -p "$(echo -e "\n${YEL}Открыть DNS-over-TLS (порт $DOT_PORT) для Android «Частный DNS»${DOMAIN:+ ($DOMAIN)}? (y/n, по умолчанию $dot_default): ${NC}")" dot_arg || true
    dot_arg="${dot_arg:-$dot_default}"
fi
[[ "$dot_arg" =~ ^[Yy]$ ]] && ENABLE_DOT=true || ENABLE_DOT=false

# ── вопрос про лог заблокированных доменов ─────────────────────────────────────
blocked_log_default="n"
[[ -f "$DNSC_TOML" ]] && grep -qF "log_file = '$BLOCK_LOG_FILE'" "$DNSC_TOML" && blocked_log_default="y"
if [[ -z "$blocked_log_arg" ]]; then
    read -r -p "$(echo -e "\n${YEL}Вести лог заблокированных доменов ($BLOCK_LOG_FILE)? (y/n, по умолчанию $blocked_log_default): ${NC}")" blocked_log_arg || true
    blocked_log_arg="${blocked_log_arg:-$blocked_log_default}"
fi
[[ "$blocked_log_arg" =~ ^[Yy]$ ]] && BLOCKED_LOG_ENABLED=y || BLOCKED_LOG_ENABLED=n

# ── вопрос про NSFW-списки блокировки ────────────────────────────────────────
# На первой установке по умолчанию y, на повторном запуске — сохранённый уровень.
nsfw_default="y"
if [[ -f "$LISTS_CONF" ]]; then
    nsfw_default="n"
    grep -qF "${NSFW_LITE[0]}" "$LISTS_CONF" && nsfw_default="lite"
    grep -qF "${NSFW_STD[0]}" "$LISTS_CONF" && nsfw_default="y"
    grep -qF "${NSFW_MAX[0]}" "$LISTS_CONF" && nsfw_default="max"
fi
if [[ -z "$nsfw_arg" ]]; then
    echo -e "\n${YEL}Списки блокировки NSFW (порно/18+) на уровне DNS. Действуют и на пользователей Xray:${NC}"
    echo "  n   — не добавлять"
    echo "  y   — стандарт: 4 списка"
    echo "  max — максимум: 5 списков"
    read -r -p "$(echo -e "${YEL}Выбор (n/y/max, по умолчанию $nsfw_default): ${NC}")" nsfw_arg || true
    nsfw_arg="${nsfw_arg:-$nsfw_default}"
fi
case "${nsfw_arg,,}" in
    y|yes|std) NSFW_LEVEL=std;;
    max)       NSFW_LEVEL=max;;
    lite)      NSFW_LEVEL=lite;;
    *)         NSFW_LEVEL=none;;
esac
mem_mb=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
if [[ "$NSFW_LEVEL" == std && "$mem_mb" -lt 700 ]]; then
    warn "ОЗУ ${mem_mb} МБ — ставлю облегчённый набор (HaGeZi + StevenBlack)"; NSFW_LEVEL=lite
fi

# ── вспомогательное ──────────────────────────────────────────────────────────
free_port() {
    local p
    while true; do
        p=$(( ((RANDOM<<15)|RANDOM) % 49152 + 10000 ))
        ss -Hlntu "sport = :$p" 2>/dev/null | grep -q . || { echo "$p"; return; }
    done
}
toml_port() { sed -n "s/^listen_addresses = \['127\.0\.0\.1:\([0-9]*\)'\].*/\1/p" "$DNSC_TOML" 2>/dev/null | head -1; }

info "Установка пакетов..."
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl tar ca-certificates jq dnsutils cron gawk

# ── порт (переиспользуем при повторном запуске) ──────────────────────────────
dnsc_port=""
[[ -f "$DNSC_TOML" ]] && dnsc_port=$(toml_port || true)
[[ -n "$dnsc_port" ]] || dnsc_port=$(free_port)

# ── бинарник dnscrypt-proxy ──────────────────────────────────────────────────
case "$(uname -m)" in
    x86_64)  dc_arch="x86_64";;
    aarch64) dc_arch="arm64";;
    armv7l)  dc_arch="arm";;
    *) die "Неподдерживаемая архитектура: $(uname -m)";;
esac

mkdir -p "$DNSC_DIR"
ln -sfn "$DNSC_DIR" "$DNSC_LINK"
if [[ -x "$DNSC_DIR/dnscrypt-proxy" ]]; then
    info "dnscrypt-proxy уже установлен — бинарник не трогаю."
else
    info "Скачивание dnscrypt-proxy (linux_${dc_arch})..."
    dc_url=$(curl -fsSL https://api.github.com/repos/DNSCrypt/dnscrypt-proxy/releases/latest \
        | jq -r --arg a "$dc_arch" '.assets[] | select(.name | test("^dnscrypt-proxy-linux_" + $a + "-[0-9.]+\\.tar\\.gz$")) | .browser_download_url' \
        | head -1)
    [[ -n "$dc_url" ]] || die "Не удалось получить ссылку на релиз dnscrypt-proxy (GitHub API)"
    curl -fsSL "$dc_url" | tar -xz -C "$DNSC_DIR" --strip-components=1
    [[ -x "$DNSC_DIR/dnscrypt-proxy" ]] || die "Не удалось распаковать dnscrypt-proxy"
fi

id -u "$DNSC_USER" &>/dev/null || useradd -r -s /usr/sbin/nologin -d "$DNSC_DIR" "$DNSC_USER"

# ── конфиг dnscrypt-proxy (только при первой установке) ──────────────────────
if [[ -f "$DNSC_TOML" ]]; then
    info "Найден dnscrypt-proxy.toml — настройки сохранены."
else
    info "Генерирую dnscrypt-proxy.toml..."
    cat > "$DNSC_TOML" <<EOF
# autoXRAY: dnscrypt-proxy как локальный DNS для Xray
listen_addresses = ['127.0.0.1:${dnsc_port}']
max_clients = 1000

ipv4_servers = true
ipv6_servers = false
dnscrypt_servers = true
doh_servers = true
odoh_servers = false
require_dnssec = false
require_nolog = true
require_nofilter = true

force_tcp = false
timeout = 5000
keepalive = 30
lb_strategy = 'p2'
lb_estimator = true
cert_refresh_delay = 240

log_level = 2
use_syslog = false

bootstrap_resolvers = ['9.9.9.11:53', '1.1.1.1:53']
ignore_system_dns = true
netprobe_timeout = 30
netprobe_address = '1.1.1.1:53'

block_ipv6 = false
block_unqualified = true
block_undelegated = true
reject_ttl = 10
# 0.0.0.0 вместо REFUSED/HINFO, чтобы Xray не шёл на запасной DNS в обход блокировки
blocked_query_response = 'a:0.0.0.0,aaaa:::'

cache = true
cache_size = 8192
cache_min_ttl = 600
cache_max_ttl = 86400
cache_neg_min_ttl = 60
cache_neg_max_ttl = 600

[blocked_names]
blocked_names_file = '${BLOCK_FILE}'

[sources]
[sources.public-resolvers]
urls = ['https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/public-resolvers.md', 'https://download.dnscrypt.info/resolvers-list/v3/public-resolvers.md']
cache_file = 'public-resolvers.md'
minisign_key = 'RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3'
refresh_delay = 73
prefix = ''
EOF
fi

# ── лог заблокированных доменов ───────────────────────────────────────────────
if [[ "$BLOCKED_LOG_ENABLED" == y ]]; then
    grep -qF "log_file = '$BLOCK_LOG_FILE'" "$DNSC_TOML" || \
        sed -i "/^blocked_names_file = /a log_file = '${BLOCK_LOG_FILE}'" "$DNSC_TOML"
else
    sed -i "\\|^log_file = '${BLOCK_LOG_FILE}'$|d" "$DNSC_TOML"
fi

# ── списки блокировки ────────────────────────────────────────────────────────
{
    printf '%s\n' "${ADS_LISTS[@]}"
    if [[ "$NSFW_LEVEL" != none ]]; then
        printf '%s\n' "${NSFW_LITE[@]}"
        [[ "$NSFW_LEVEL" == lite ]] || printf '%s\n' "${NSFW_STD[@]}"
        [[ "$NSFW_LEVEL" != max ]] || printf '%s\n' "${NSFW_MAX[@]}"
    fi
} > "$LISTS_CONF"
ok "Списки блокировки: $(wc -l < "$LISTS_CONF") (NSFW: $NSFW_LEVEL)"

# Скрипт обновления: качает списки, нормализует (adblock ||d^, hosts, plain) в домены
cat > "$UPDATER" <<'EOF'
#!/usr/bin/env bash
# Обновление blocked-names.txt для dnscrypt-proxy (autoXRAY)
set -u
DIR=/opt/dnscrypt-proxy
OUT="$DIR/blocked-names.txt"
SERVICE=autoxray-dnscrypt
tmp=$(mktemp); raw=$(mktemp)
trap 'rm -f "$tmp" "$raw"' EXIT

okn=0
while IFS='|' read -r name url; do
    [[ -n "${url:-}" ]] || continue
    if curl -fsSL --max-time 180 --retry 2 "$url" -o "$raw"; then
        awk '
        { sub(/\r$/, ""); $0 = tolower($0); gsub(/^[ \t]+|[ \t]+$/, "") }
        $0 == "" || /^[#!\[]/ { next }
        {
            line = $0; sub(/[ \t]+#.*$/, "", line)
            n = split(line, f, /[ \t]+/); d = ""
            if (line ~ /^\|\|[a-z0-9._-]+\^$/)                      d = substr(line, 3, length(line) - 3)
            else if (n == 2 && f[1] ~ /^(0\.0\.0\.0|127\.0\.0\.1|::1?)$/) d = f[2]
            else if (n == 1 && line ~ /^(\*\.)?[a-z0-9._-]+$/)      { d = line; sub(/^\*\./, "", d) }
            if (d ~ /^[a-z0-9_-]+(\.[a-z0-9_-]+)+$/ && d !~ /^[0-9.]+$/ && d != "localhost.localdomain") print d
        }' "$raw" >> "$tmp"
        okn=$((okn+1))
    else
        echo "WARN: не скачался список: $name" >&2
    fi
done < "$DIR/blocklists.conf"

if (( okn == 0 )); then
    echo "Ни один список не скачался — оставляю прежний blocked-names.txt" >&2
    [[ -f "$OUT" ]] || : > "$OUT"
    exit 1
fi

sort -u "$tmp" > "$tmp.s"
n=$(wc -l < "$tmp.s")
if (( n < 1000 )); then
    echo "Слишком мало правил ($n) — оставляю прежний blocked-names.txt" >&2
    rm -f "$tmp.s"; [[ -f "$OUT" ]] || : > "$OUT"
    exit 1
fi

if [[ -s "$DIR/unblocked-names.txt" ]]; then
    awk 'NR == FNR { excluded[tolower($0)] = 1; next } !excluded[tolower($0)]' \
        "$DIR/unblocked-names.txt" "$tmp.s" > "$tmp" || exit 1
    mv "$tmp" "$tmp.s" || exit 1
    n=$(wc -l < "$tmp.s")
fi

if [[ -f "$OUT" ]] && cmp -s "$tmp.s" "$OUT"; then
    rm -f "$tmp.s"; echo "Списки не изменились ($n правил)"; exit 0
fi
cat "$tmp.s" > "$OUT"; rm -f "$tmp.s"
chown dnscryptxr:dnscryptxr "$OUT" 2>/dev/null || true
echo "Правил: $n"
systemctl is-active --quiet "$SERVICE" && systemctl restart "$SERVICE"
exit 0
EOF
chmod 755 "$UPDATER"

printf '0 4 * * * root %s >/dev/null 2>&1\n' "$UPDATER" > "$CRON_FILE"
chmod 644 "$CRON_FILE"
systemctl enable --now cron &>/dev/null || true

info "Загрузка списков блокировки..."
"$UPDATER" || warn "Списки скачались не полностью — повторите: $UPDATER"
[[ -f "$BLOCK_FILE" ]] || : > "$BLOCK_FILE"

# ── проверка конфига и systemd ───────────────────────────────────────────────
"$DNSC_DIR/dnscrypt-proxy" -check -config "$DNSC_TOML" >/dev/null 2>&1 \
    || { "$DNSC_DIR/dnscrypt-proxy" -check -config "$DNSC_TOML" || true; die "dnscrypt-proxy не принял конфиг $DNSC_TOML"; }
chown -R "$DNSC_USER:$DNSC_USER" "$DNSC_DIR"

cat > "$DNSC_UNIT" <<EOF
[Unit]
Description=dnscrypt-proxy (autoXRAY)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${DNSC_USER}
Group=${DNSC_USER}
WorkingDirectory=${DNSC_DIR}
ExecStart=${DNSC_DIR}/dnscrypt-proxy -config ${DNSC_TOML}
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
ReadWritePaths=${DNSC_DIR}
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable "$DNSC_SERVICE" &>/dev/null || true
systemctl restart "$DNSC_SERVICE"

info "Жду запуска dnscrypt-proxy (первый старт скачивает список резолверов, до 90 сек)..."
up=0
for _ in $(seq 1 45); do
    if [[ -n "$(dig +short +time=2 +tries=1 @127.0.0.1 -p "$dnsc_port" example.com 2>/dev/null)" ]]; then
        up=1; break
    fi
    sleep 2
done
[[ $up -eq 1 ]] || die "dnscrypt-proxy не отвечает на 127.0.0.1:$dnsc_port — journalctl -u $DNSC_SERVICE -e"
ok "dnscrypt-proxy отвечает (DNS 127.0.0.1:$dnsc_port)"

# ── DoT через nginx stream ───────────────────────────────────────────────────
DOT_ACTIVE=false
if [[ "$ENABLE_DOT" == true || "$DOT_WAS" == true ]]; then
    cp -f "$NGINX_MAIN" "$NGINX_MAIN.bak-dnscrypt"
    if [[ "$ENABLE_DOT" == true ]]; then
        if setup_dot; then DOT_ACTIVE=true
        else nginx_stream_remove; warn "DoT не настроен (причина выше), остальное продолжаю"; fi
    else
        nginx_stream_remove
    fi

    # если именно DoT ломает конфиг nginx — отключаем его
    if [[ "$DOT_ACTIVE" == true ]] && ! nginx -t &>/dev/null; then
        warn "nginx -t не прошёл с DoT — отключаю DoT"
        nginx -t || true
        nginx_stream_remove
        DOT_ACTIVE=false
    fi

    if nginx -t &>/dev/null; then
        systemctl reload nginx
        if [[ "$DOT_ACTIVE" == true ]]; then ufw_dot allow
        elif [[ "$DOT_WAS" == true ]]; then ufw_dot delete; fi
    else
        cp -f "$NGINX_MAIN.bak-dnscrypt" "$NGINX_MAIN"
        rm -f "$STREAM_CONF"
        nginx -t || true
        die "nginx -t не прошёл, изменения откатаны"
    fi
fi

# ── DNS Xray → dnscrypt-proxy ────────────────────────────────────────────────
info "Прописываю dnscrypt-proxy в DNS Xray..."
xray_apply xray_dns_set "$dnsc_port"
if systemctl is-active --quiet xray; then ok "Xray перезапущен, DNS: 127.0.0.1:$dnsc_port"; else warn "Xray не запущен! journalctl -u xray -e"; fi

# ── проверки ─────────────────────────────────────────────────────────────────
info "Проверка блокировки..."
r=""
for _ in $(seq 1 5); do
    r=$(dig +short A +time=5 +tries=1 @127.0.0.1 -p "$dnsc_port" doubleclick.net 2>/dev/null | head -1 || true)
    [[ "$r" == "0.0.0.0" ]] && break
    sleep 2
 done
if [[ "$r" == "0.0.0.0" ]]; then
    ok "doubleclick.net → 0.0.0.0 (реклама блокируется)"
else
    systemctl is-active --quiet "$DNSC_SERVICE" || warn "Сервис $DNSC_SERVICE не запущен: journalctl -u $DNSC_SERVICE -e"
    warn "doubleclick.net → '${r:-пусто}', ожидалось 0.0.0.0. Проверьте $BLOCK_FILE и blocked_query_response в $DNSC_TOML (при ответе REFUSED Xray уйдёт на запасной DNS в обход блокировки)"
fi

if [[ "$DOT_ACTIVE" == true ]]; then
    r=$(dig +tls +tls-hostname="$DOMAIN" +time=5 +tries=1 +short @127.0.0.1 -p "$DOT_PORT" example.com 2>/dev/null | head -1 || true)
    if [[ -n "$r" ]]; then ok "DoT отвечает (порт $DOT_PORT, example.com → $r)"
    else warn "DoT self-test не прошёл: проверьте nginx (journalctl -u nginx -e) и сертификат"; fi
fi

# ── итог ─────────────────────────────────────────────────────────────────────
echo -e "
${GRN}══════════════ dnscrypt-proxy готов ══════════════${NC}

${YEL}DNS:${NC} 127.0.0.1:$dnsc_port (UDP/TCP), сервис: $DNSC_SERVICE
${YEL}Правил в blocked-names.txt:${NC} $(wc -l < "$BLOCK_FILE")  (обновление ежедневно 04:00, вручную: $UPDATER)
${YEL}Лог заблокированных доменов:${NC} $([[ "$BLOCKED_LOG_ENABLED" == y ]] && echo "включён: $BLOCK_LOG_FILE" || echo "выключен")
${YEL}Списки:${NC} $LISTS_CONF
${YEL}Папка:${NC} $DNSC_LINK → $DNSC_DIR
${YEL}Логи:${NC} journalctl -u $DNSC_SERVICE -e"
if [[ "$DOT_ACTIVE" == true ]]; then
    echo -e "\n${YEL}DoT для Android:${NC} Настройки → Сеть → Частный DNS → имя хоста: ${CYAN}$DOMAIN${NC}
Порт $DOT_PORT/tcp должен быть доступен снаружи (фаервол хостера/ufw)."
fi
if [[ "$NSFW_LEVEL" != none ]]; then
    echo -e "\n${YEL}NSFW:${NC} уровень $NSFW_LEVEL. Ложные срабатывания: уберите список из $LISTS_CONF
или добавьте домен в исключения dnscrypt-proxy вручную."
fi
echo -e "
Xray теперь резолвит через dnscrypt-proxy (127.0.0.1:$dnsc_port), прежние DoH-серверы
остались запасными. Бэкап конфига Xray: $XRAY_CFG.bak-dnscrypt

После повторного запуска autoXRAY2.sh запустите этот скрипт ещё раз.
Удаление: curl -fsSL https://github.com/EtoDets/AutoXRAY/raw/main/dnscrypt-proxy/dnscrypt_local.sh | bash -s -- -uninstall y
"
