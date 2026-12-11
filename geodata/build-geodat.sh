#!/bin/bash
# build-geodat.sh — сборка кастомных geosite-custom.dat и geoip-custom.dat для Xray
#
# Использование:
#   bash build-geodat.sh init              # создать каталоги и примеры списков (существующее не трогает)
#   bash build-geodat.sh check             # только проверить и нормализовать списки, без сборки
#   bash build-geodat.sh                   # (или build) собрать и установить dat в /usr/local/share/xray
#   bash build-geodat.sh build --restart   # + перезапустить xray после установки
#   bash build-geodat.sh build --rebuild-tools   # пересобрать утилиты (обновить до latest)
#
# Рабочий каталог: /opt/geodat (можно сменить: GEODAT_DIR=/path bash build-geodat.sh)
#   lists/domains/<тег>   списки доменов (формат v2fly, имя файла = тег, без расширения)
#   lists/ip/<тег>.txt    списки IP/CIDR (по одному в строке)
#   sources.conf          внешние списки по URL (добавляются к локальным)
#   go/ bin/              Go и собранные утилиты (остаются между запусками)
#
# Использование в роутинге Xray:
#   "domain": ["ext:geosite-custom.dat:тег"]   "ip": ["ext:geoip-custom.dat:тег"]
#   с атрибутом: "ext:geosite-custom.dat:тег@ads"

set -o pipefail
shopt -s nullglob

GRN='\033[1;32m'; RED='\033[1;31m'; YEL='\033[1;33m'; CYAN='\033[1;36m'; NC='\033[0m'
info() { echo -e "${YEL}[*] $*${NC}"; }
ok()   { echo -e "${GRN}✅ $*${NC}"; }
warn() { echo -e "${RED}⚠️  $*${NC}" >&2; }
die()  { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

BASE="${GEODAT_DIR:-/opt/geodat}"
DOM_DIR="$BASE/lists/domains"
IP_DIR="$BASE/lists/ip"
SOURCES="$BASE/sources.conf"
GO_ROOT="$BASE/go"          # не /opt/go: web-proxy.sh из autoXRAY удаляет /opt/go
BIN="$BASE/bin"
OUT="$BASE/out"
STAGE="$BASE/.stage"
ASSET_DIR="${XRAY_ASSET_DIR:-/usr/local/share/xray}"
XRAY_CFG="/usr/local/etc/xray/config.json"
GEOSITE_NAME="geosite-custom.dat"
GEOIP_NAME="geoip-custom.dat"

CMD="build"; REBUILD_TOOLS=false; RESTART=false
for a in "$@"; do
    case "$a" in
        init|check|build) CMD="$a" ;;
        --rebuild-tools)  REBUILD_TOOLS=true ;;
        --restart)        RESTART=true ;;
        -h|--help)        sed -n '2,20p' "$0"; exit 0 ;;
        *) die "Неизвестный аргумент: $a (init | check | build, --restart, --rebuild-tools)" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "Скрипту нужны root права!"

# ── init: каталоги и примеры ─────────────────────────────────────────────────
put() {  # $1 = путь, stdin = содержимое; существующий файл не перезаписывается
    if [ -e "$1" ]; then cat >/dev/null; info "Уже есть, не трогаю: $1"
    else cat > "$1"; ok "Создан: $1"; fi
}

cmd_init() {
    mkdir -p "$DOM_DIR" "$IP_DIR"

    put "$DOM_DIR/example-proxy" <<'EOF'
# ═══ Пример списка доменов ═══
# Имя файла = тег. Этот файл -> "ext:geosite-custom.dat:example-proxy"
# Имя файла: только a-z, 0-9, ! и -  (строчные, без расширения).
# Домены только в нижнем регистре; IDN — в punycode (xn--...).
# Строка, начинающаяся с #, и всё после " #" — комментарий.

# domain: — домен И все его поддомены (example.com, a.example.com, ...).
# Префикс domain: можно не писать — строка без префикса считается domain:
domain:example.com
example.org

# full: — только точное совпадение, поддомены не затрагиваются
full:www.example.net

# keyword: — любой домен, содержащий подстроку
keyword:examplecdn

# regexp: — регулярное выражение (Go/RE2). Экранируйте точки: \.
regexp:^ads[0-9]+\.example\.com$
regexp:\.cdn[0-9]*\.example\.io$
regexp:^(www|m)\.example\.co\.uk$

# @атрибут — метка для выборки части списка.
# В роутинге: "ext:geosite-custom.dat:example-proxy@ads" — только домены с @ads
domain:tracker.example.com @ads
domain:video.example.com @video @cdn

# include: — подключить другой файл (тег) целиком; файл должен существовать
include:example-direct
EOF

    put "$DOM_DIR/example-direct" <<'EOF'
# Второй пример: подключается в example-proxy через include:
# Этот файл -> "ext:geosite-custom.dat:example-direct"
domain:direct.example.com
full:static.example.com
EOF

    put "$IP_DIR/example-ip.txt" <<'EOF'
# ═══ Пример списка IP ═══
# Имя файла (без .txt) = тег -> "ext:geoip-custom.dat:example-ip"
# Имя файла: только a-z, 0-9, _ и -
# По одному адресу или подсети в строке, IPv4 и IPv6. # — комментарий.

# подсеть IPv4 (CIDR)
203.0.113.0/24
198.51.100.0/25

# одиночный IPv4 (станет /32)
192.0.2.10

# IPv6: подсеть и одиночный адрес
2001:db8::/32
2001:db8:1::5
EOF

    put "$SOURCES" <<'EOF'
# Внешние списки по URL. Содержимое ДОБАВЛЯЕТСЯ к локальному файлу с тем же тегом
# (если локального файла нет — тег создаётся из скачанного).
#
# Формат строки:  тип  тег  URL
#   тип: domain | ip
#   domain: v2fly-формат (domain:/full:/keyword:/regexp:/include:) либо просто
#           домены по одному в строке. Формат hosts (0.0.0.0 domain) НЕ поддерживается.
#   ip:     CIDR или одиночные IP, по одному в строке
#   тег:    domain — a-z 0-9 ! -   ip — a-z 0-9 _ -
#
# Примеры (раскомментируйте нужное):
# domain  antifilter-community  https://community.antifilter.download/list/domains.lst
# ip      antifilter-ip         https://antifilter.download/list/allyouneed.lst
EOF

    echo
    ok "Готово. Примеры лежат в $BASE/lists — удалите example-* после того, как сделаете свои списки."
    echo -e "Дальше: ${CYAN}bash $0 check${NC}, затем ${CYAN}bash $0${NC}"
}

# ── зависимости ──────────────────────────────────────────────────────────────
ensure_deps() {
    local need=() c
    for c in curl tar jq gzip; do command -v "$c" >/dev/null 2>&1 || need+=("$c"); done
    if [ ${#need[@]} -gt 0 ]; then
        info "Ставлю пакеты: ${need[*]}"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl tar jq gzip ca-certificates \
            || die "Не удалось установить зависимости"
    fi
}

# ── нормализация и валидация ─────────────────────────────────────────────────
# stdin -> stdout (нормализованный v2fly-формат); предупреждения в stderr
norm_domain() {  # $1 = метка источника для сообщений
    awk -v label="$1" '
    function bad(msg) { printf "  ⚠ %s:%d: %s -> пропущено\n", label, NR, msg > "/dev/stderr" }
    {
        sub(/\r$/, "")
        if (match($0, /[ \t]#/)) $0 = substr($0, 1, RSTART - 1)
        sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "")
        if ($0 == "" || substr($0, 1, 1) == "#") next
        line = $0
        if (match(line, /^(domain|full|keyword|regexp|include):/)) {
            t = substr(line, 1, RLENGTH - 1); rest = substr(line, RLENGTH + 1)
        } else { t = "domain"; rest = line }
        n = split(rest, p, /[ \t]+/)
        val = p[1]
        if (val == "") { bad("пустое значение"); next }
        if (t == "domain" || t == "full") {
            val = tolower(val); sub(/^\*\./, "", val); sub(/^\./, "", val)
            if (val !~ /^[a-z0-9.-]+$/ || val ~ /\.\./) { bad("недопустимый домен \"" p[1] "\""); next }
        } else if (t == "keyword") {
            val = tolower(val)
        } else if (t == "include") {
            val = tolower(val)
            if (val !~ /^[a-z0-9!-]+$/) { bad("недопустимое имя include \"" p[1] "\""); next }
        }
        attrs = ""; okattr = 1
        for (k = 2; k <= n; k++) {
            a = tolower(p[k])
            if (a == "") continue
            if (a !~ /^@[a-z0-9!-]+$/) { bad("недопустимый атрибут \"" p[k] "\""); okattr = 0; break }
            attrs = attrs " " a
        }
        if (!okattr) next
        print t ":" val attrs
    }'
}

norm_ip() {  # $1 = метка источника
    awk -v label="$1" '
    function bad(msg) { printf "  ⚠ %s:%d: %s -> пропущено\n", label, NR, msg > "/dev/stderr" }
    function v4(s,   a, n, i) {
        n = split(s, a, ".")
        if (n != 4) return 0
        for (i = 1; i <= 4; i++)
            if (a[i] !~ /^[0-9]+$/ || length(a[i]) > 3 || a[i] + 0 > 255) return 0
        return 1
    }
    {
        sub(/\r$/, ""); sub(/#.*/, "")
        sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "")
        if ($0 == "") next
        ip = $1; pre = ""; addr = ip
        if (index(ip, "/")) { split(ip, x, "/"); addr = x[1]; pre = x[2] }
        ok = 0
        if (addr ~ /^[0-9.]+$/) {
            if (v4(addr) && (pre == "" || (pre ~ /^[0-9]+$/ && pre + 0 <= 32))) ok = 1
        } else if (addr ~ /^[0-9a-fA-F:.]+$/ && index(addr, ":")) {
            if (pre == "" || (pre ~ /^[0-9]+$/ && pre + 0 <= 128)) ok = 1
        }
        if (!ok) { bad("недопустимый IP/CIDR \"" ip "\""); next }
        print tolower(ip)
    }'
}

# ── подготовка (stage) ───────────────────────────────────────────────────────
stage_lists() {
    [ -d "$DOM_DIR" ] && [ -d "$IP_DIR" ] || die "Нет $BASE/lists — сначала: bash $0 init"
    rm -rf "$STAGE"; mkdir -p "$STAGE/domains" "$STAGE/ip"
    local f tag

    for f in "$DOM_DIR"/*; do
        [ -f "$f" ] || continue
        tag=$(basename "$f")
        [[ "$tag" == *~ || "$tag" == *.bak || "$tag" == *.md ]] && continue
        [[ "$tag" =~ ^[a-z0-9!-]+$ ]] || { warn "Домены: имя файла '$tag' не подходит (a-z 0-9 ! -) — пропущен"; continue; }
        norm_domain "domains/$tag" < "$f" >> "$STAGE/domains/$tag"
    done

    for f in "$IP_DIR"/*.txt; do
        [ -f "$f" ] || continue
        tag=$(basename "$f" .txt)
        [[ "$tag" =~ ^[a-z0-9_-]+$ ]] || { warn "IP: имя файла '$tag.txt' не подходит (a-z 0-9 _ -) — пропущен"; continue; }
        norm_ip "ip/$tag.txt" < "$f" >> "$STAGE/ip/$tag"
    done

    # внешние списки
    if [ -f "$SOURCES" ]; then
        local kind url tmp re
        local nsrc=0
        while read -r kind tag url _ || [ -n "$kind" ]; do
            kind=${kind%$'\r'}; tag=${tag%$'\r'}; url=${url%$'\r'}
            [[ -z "$kind" || "$kind" == \#* ]] && continue
            nsrc=$((nsrc + 1))
            [ -n "$tag" ] && [ -n "$url" ] || die "sources.conf: неверная строка: $kind $tag $url"
            case "$kind" in
                domain) re='^[a-z0-9!-]+$' ;;
                ip)     re='^[a-z0-9_-]+$' ;;
                *) die "sources.conf: тип должен быть domain или ip, а не '$kind'" ;;
            esac
            [[ "$tag" =~ $re ]] || die "sources.conf: недопустимый тег '$tag' для типа $kind"
            info "Скачиваю [$kind/$tag] $url"
            tmp=$(mktemp)
            curl -fsSL --retry 2 --connect-timeout 15 --max-time 180 "$url" -o "$tmp" \
                || { rm -f "$tmp"; die "Не удалось скачать: $url"; }
            if [ "$kind" = domain ]; then norm_domain "$tag ($url)" < "$tmp" >> "$STAGE/domains/$tag"
            else norm_ip "$tag ($url)" < "$tmp" >> "$STAGE/ip/$tag"; fi
            rm -f "$tmp"
        done < "$SOURCES"
        [ "$nsrc" -gt 0 ] || info "sources.conf: активных строк нет (все закомментированы?)"
    fi

    # дедупликация, удаление пустых
    for f in "$STAGE"/domains/* "$STAGE"/ip/*; do
        [ -f "$f" ] || continue
        awk '!s[$0]++' "$f" > "$f.t" && mv "$f.t" "$f"
        [ -s "$f" ] || { warn "Пустой список '$(basename "$f")' — пропущен"; rm -f "$f"; }
    done

    # include: цели должны существовать
    local inc
    for f in "$STAGE"/domains/*; do
        while read -r inc; do
            [ -f "$STAGE/domains/$inc" ] || die "В списке '$(basename "$f")' include:$inc, но списка '$inc' нет"
        done < <(grep -o '^include:[^ ]*' "$f" | cut -d: -f2)
    done

    local nd ni
    nd=$(find "$STAGE/domains" -type f | wc -l); ni=$(find "$STAGE/ip" -type f | wc -l)
    [ "$nd" -gt 0 ] || die "Нет ни одного списка доменов в $DOM_DIR (и в sources.conf)"
    [ "$ni" -gt 0 ] || die "Нет ни одного списка IP в $IP_DIR (и в sources.conf)"
}

print_stats() {
    local f
    echo -e "\n${YEL}Списки (тег: записей):${NC}"
    echo -e "  geosite:"
    for f in "$STAGE"/domains/*; do printf '    %-28s %s\n' "$(basename "$f")" "$(wc -l < "$f")"; done
    echo -e "  geoip:"
    for f in "$STAGE"/ip/*; do printf '    %-28s %s\n' "$(basename "$f")" "$(wc -l < "$f")"; done
}

# ── Go и утилиты (ставятся один раз и остаются) ──────────────────────────────
ensure_go() {
    [ -x "$GO_ROOT/bin/go" ] && return 0
    local arch ver
    case "$(uname -m)" in
        x86_64)  arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *) die "Неподдерживаемая архитектура: $(uname -m)" ;;
    esac
    ver=$(curl -fsSL --max-time 20 'https://go.dev/VERSION?m=text' | head -n1)
    [[ "$ver" =~ ^go[0-9]+\.[0-9]+ ]] || die "Не удалось определить последнюю версию Go"
    info "Ставлю $ver в $GO_ROOT (один раз, дальше остаётся)"
    mkdir -p "$GO_ROOT"
    curl -fsSL "https://go.dev/dl/${ver}.linux-${arch}.tar.gz" | tar -C "$GO_ROOT" --strip-components=1 -xz \
        || die "Не удалось скачать/распаковать Go"
}

ensure_tools() {
    if [ "$REBUILD_TOOLS" = false ] && [ -x "$BIN/geoip" ] && [ -x "$BIN/domain-list-community" ]; then
        return 0
    fi
    ensure_go
    export PATH="$GO_ROOT/bin:$PATH" GOPATH="$BASE/gopath" GOBIN="$BIN" CGO_ENABLED=0
    mkdir -p "$BIN"

    info "Собираю geoip (Loyalsoldier/geoip)..."
    go install github.com/Loyalsoldier/geoip@latest || die "Не удалось собрать geoip"

    info "Собираю domain-list-community (v2fly)..."
    if ! go install github.com/v2fly/domain-list-community@latest; then
        warn "go install не сработал, собираю из архива исходников..."
        local src; src=$(mktemp -d)
        curl -fsSL https://github.com/v2fly/domain-list-community/archive/refs/heads/master.tar.gz \
            | tar -xz -C "$src" --strip-components=1 || die "Не удалось скачать исходники domain-list-community"
        (cd "$src" && go build -trimpath -ldflags="-s -w" -o "$BIN/domain-list-community" ./) \
            || { rm -rf "$src"; die "Не удалось собрать domain-list-community"; }
        rm -rf "$src"
    fi
    ok "Утилиты готовы: $BIN"
}

# ── сборка ───────────────────────────────────────────────────────────────────
build_dats() {
    rm -rf "$OUT"; mkdir -p "$OUT"
    info "Собираю $GEOSITE_NAME..."
    "$BIN/domain-list-community" --datapath="$STAGE/domains" --outputname="$GEOSITE_NAME" --outputdir="$OUT" \
        || die "Сборка geosite не удалась"

    info "Собираю $GEOIP_NAME..."
    cat > "$STAGE/geoip-config.json" <<EOF
{
  "input": [
    { "type": "text", "action": "add", "args": { "inputDir": "$STAGE/ip" } }
  ],
  "output": [
    {
      "type": "v2rayGeoIPDat",
      "action": "output",
      "args": { "outputDir": "$OUT", "outputName": "$GEOIP_NAME" }
    }
  ]
}
EOF
    if "$BIN/geoip" convert --help >/dev/null 2>&1; then
        (cd "$STAGE" && "$BIN/geoip" convert -c "$STAGE/geoip-config.json") || die "Сборка geoip не удалась"
    else
        (cd "$STAGE" && "$BIN/geoip" -c "$STAGE/geoip-config.json") || die "Сборка geoip не удалась"
    fi

    [ -s "$OUT/$GEOSITE_NAME" ] || die "Не получен $OUT/$GEOSITE_NAME"
    [ -s "$OUT/$GEOIP_NAME" ]   || die "Не получен $OUT/$GEOIP_NAME"
    ok "Собрано: $OUT"
}

# Проверка: Xray реально загружает все теги из собранных dat
verify_with_xray() {
    if ! command -v xray >/dev/null 2>&1; then
        warn "xray не найден — проверка загрузки dat пропущена"; return 0
    fi
    local d i cfg="$STAGE/xray-test.json"
    d=$(find "$STAGE/domains" -type f -printf '%f\n' | sort | jq -R . | jq -sc --arg f "$GEOSITE_NAME" 'map("ext:"+$f+":"+.)')
    i=$(find "$STAGE/ip" -type f -printf '%f\n' | sort | jq -R . | jq -sc --arg f "$GEOIP_NAME" 'map("ext:"+$f+":"+.)')
    jq -n --argjson d "$d" --argjson i "$i" '{
        inbounds: [{ port: 10999, listen: "127.0.0.1", protocol: "dokodemo-door", settings: { address: "127.0.0.1" } }],
        outbounds: [{ tag: "direct", protocol: "freedom" }],
        routing: { rules: [ { domain: $d, outboundTag: "direct" }, { ip: $i, outboundTag: "direct" } ] }
    }' > "$cfg"
    if XRAY_LOCATION_ASSET="$OUT" xray run -test -c "$cfg" > "$STAGE/xray-test.log" 2>&1; then
        ok "Xray успешно загрузил все теги из новых dat"
    else
        cat "$STAGE/xray-test.log" >&2
        die "Xray не смог загрузить собранные dat (лог выше), в $ASSET_DIR ничего не менял"
    fi
}

install_dats() {
    mkdir -p "$ASSET_DIR"
    local n
    for n in "$GEOSITE_NAME" "$GEOIP_NAME"; do
        [ -f "$ASSET_DIR/$n" ] && cp -f "$ASSET_DIR/$n" "$ASSET_DIR/$n.bak"
        install -m 644 "$OUT/$n" "$ASSET_DIR/$n"
    done
    ok "Установлено в $ASSET_DIR (прежние версии: *.bak)"

    if command -v xray >/dev/null 2>&1 && [ -f "$XRAY_CFG" ]; then
        if ! xray run -test -c "$XRAY_CFG" >/dev/null 2>&1; then
            for n in "$GEOSITE_NAME" "$GEOIP_NAME"; do
                if [ -f "$ASSET_DIR/$n.bak" ]; then mv -f "$ASSET_DIR/$n.bak" "$ASSET_DIR/$n"; else rm -f "$ASSET_DIR/$n"; fi
            done
            xray run -test -c "$XRAY_CFG" >&2 || true
            die "Конфиг Xray не прошёл проверку, dat откатаны (возможно, дело не в них — см. вывод выше)"
        fi
        ok "Конфиг Xray проходит проверку"
    fi

    if [ "$RESTART" = true ]; then
        systemctl restart xray && ok "Xray перезапущен" || warn "Не удалось перезапустить xray"
        systemctl is-active --quiet xray || warn "Xray не запущен! journalctl -u xray -e"
    else
        echo -e "${YEL}Xray читает dat при старте — примените: ${CYAN}systemctl restart xray${NC}"
    fi
}

print_summary() {
    local t1 t2
    t1=$(find "$STAGE/domains" -type f -printf '%f\n' | sort | head -n1)
    t2=$(find "$STAGE/ip" -type f -printf '%f\n' | sort | head -n1)
    print_stats
    echo -e "
${YEL}Файлы:${NC} $ASSET_DIR/$GEOSITE_NAME
       $ASSET_DIR/$GEOIP_NAME

${YEL}Пример для routing в config.json:${NC}
  { \"domain\": [ \"ext:$GEOSITE_NAME:$t1\" ], \"outboundTag\": \"direct\" },
  { \"ip\":     [ \"ext:$GEOIP_NAME:$t2\" ],   \"outboundTag\": \"direct\" }
  (с атрибутом: \"ext:$GEOSITE_NAME:$t1@ads\")
"
}

# ── main ─────────────────────────────────────────────────────────────────────
case "$CMD" in
    init)
        cmd_init
        ;;
    check)
        ensure_deps
        stage_lists
        print_stats
        ok "Списки корректны (нормализованные копии: $STAGE)"
        ;;
    build)
        ensure_deps
        stage_lists
        ensure_tools
        build_dats
        verify_with_xray
        install_dats
        print_summary
        ;;
esac