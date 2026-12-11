#!/bin/bash
# autoXRAY bridge menu: управление RU-мостом после установки bridgeTLSxhttp
# (меню Tor через EU, свои outbounds, ключи в подписке, бэкапы)
# Использование:
#   bash bridge-menu.sh                      - интерактивное меню
#   bash bridge-menu.sh add "vless://"       - Tor: добавить / заменить
#   bash bridge-menu.sh remove | status      - Tor: убрать / статус
#   bash bridge-menu.sh restore              - восстановить из бэкапа
#   bash bridge-menu.sh addout "ключ" [имя]  - ключ в outbounds (vless raw/xhttp, hy2)
#   bash bridge-menu.sh addsub "ключ"...     - ключ(и) в подписку
#   bash bridge-menu.sh delsub [N...]        - удалить ключ(и) из подписки

GRN='\033[1;32m'; RED='\033[1;31m'; YEL='\033[1;33m'; CYAN='\033[1;36m'; NC='\033[0m'

CFG=/usr/local/etc/xray/config.json
NGX=/etc/nginx/conf.d/default.conf
EMAIL="tor-user@autoxray"
IN_TAG="RUbrEUtlsVISION"
OUT_TAG="tor-eu"
FLAG_ENC="%F0%9F%87%B7%F0%9F%87%BA%20"   # 🇷🇺
BAKDIR="$(dirname "$CFG")/autoxray-bak"   # рядом с конфигом xray

die() { echo -e "${RED}❌ $*${NC}"; exit 1; }

[[ $EUID -eq 0 ]] || die "Нужны root права"
for b in jq xray base64 systemctl; do command -v "$b" >/dev/null || die "Не найдено: $b"; done
[ -f "$CFG" ] || die "Нет $CFG"
[ -f "$NGX" ] || die "Нет $NGX"
jq -e --arg t "$IN_TAG" '.inbounds[]|select(.tag==$t)' "$CFG" >/dev/null 2>&1 \
    || die "Инбаунд $IN_TAG не найден в конфиге - это точно мост?"

# ---------- окружение из готовой установки ----------
DOMAIN=$(grep -oP '^\s*server_name\s+\K[^;]+' "$NGX" | awk '{print $1}' | grep -vx '_' | head -1)
[ -n "$DOMAIN" ] || die "Не удалось определить домен из $NGX"
WEB_PATH="/var/www/$DOMAIN"
PATH_SUB=$(awk '/location = \//{loc=$3} /default_type text\/plain/{sub("^/","",loc); print loc; exit}' "$NGX")
[ -n "$PATH_SUB" ] || die "Не удалось определить путь подписки в $NGX"
SUB="$WEB_PATH/$PATH_SUB"
[ -f "$SUB" ] || die "Файл подписки не найден: $SUB"
SUB_URL="https://$DOMAIN/$PATH_SUB"
mkdir -p "$BAKDIR" && chmod 700 "$BAKDIR"   # в бэкапах ключи, закрываем от остальных

new_stamp() { STAMP=$(date +%Y%m%d-%H%M%S); }
new_stamp
list_baks() { ls -1 "$BAKDIR" 2>/dev/null | grep -E '^config\.json\.[0-9]{8}-[0-9]{6}$' | sort -r; }
prune_bak() {   # оставить 10 последних
    local f s
    list_baks | tail -n +11 | while read -r f; do
        s="${f##*config.json.}"; rm -f "$BAKDIR/$f" "$BAKDIR/sub.$s"
    done
}

# ---------- парсер vless-ссылки ----------
urldecode() { printf '%b' "${1//%/\\x}"; }

parse_vless() {
    local url="$1" body hp q pair k v
    local -a pairs
    local -A P=()
    [[ "$url" == vless://* ]] || return 1
    body="${url#vless://}"
    body="${body%%#*}"
    [[ "$body" == *@* ]] || return 1
    L_UUID="${body%%@*}"
    hp="${body#*@}"; hp="${hp%%\?*}"
    q=""; [[ "$body" == *\?* ]] && q="${body#*\?}"
    L_HOST="${hp%:*}"
    L_PORT="${hp##*:}"
    IFS='&' read -ra pairs <<< "$q"
    for pair in "${pairs[@]}"; do
        k="${pair%%=*}"; v="${pair#*=}"
        P[$k]="$(urldecode "$v")"
    done
    L_SEC="${P[security]:-none}"
    L_TYPE="${P[type]:-tcp}"
    L_FLOW="${P[flow]}"
    L_SNI="${P[sni]:-$L_HOST}"
    L_FP="${P[fp]:-firefox}"
    L_ALPN="${P[alpn]}"
    return 0
}

# ---------- jq-программы ----------
JQ_REMOVE='
  .inbounds |= map(if .tag==$in then (.settings.clients |= map(select(.email!=$email))) else . end)
  | .outbounds |= map(select(.tag!=$out))
  | .routing.rules |= map(select(.outboundTag!=$out))'

# правило ставится сразу после подряд идущих block-правил, но до WARP/direct/balancer
JQ_ADD='
  ({user:[$email], outboundTag:$out}) as $rule
  | .inbounds |= map(if .tag==$in then (.settings.clients += [{id:$bid, flow:"xtls-rprx-vision", email:$email}]) else . end)
  | .outbounds += [$ob]
  | .routing.rules |= ( (map(.outboundTag=="block") | index(false)) as $i
      | if $i==null then . + [$rule] else .[:$i] + [$rule] + .[$i:] end )'

get_bridge_id() {
    jq -r --arg in "$IN_TAG" --arg e "$EMAIL" \
        '[.inbounds[]|select(.tag==$in)|.settings.clients[]?|select(.email==$e)|.id][0] // empty' "$CFG"
}
get_eu_id() {
    jq -r --arg o "$OUT_TAG" \
        '[.outbounds[]|select(.tag==$o)|.settings.vnext[0].users[0].id][0] // empty' "$CFG"
}

# ---------- применение конфига с откатом ----------
apply_config() {   # $1 - новый json
    if ! xray run -test -format json -config "$1" >/dev/null 2>&1; then
        echo -e "${RED}Проверка конфига не прошла:${NC}"
        xray run -test -format json -config "$1" 2>&1 | tail -n 8
        return 1
    fi
    cp -a "$CFG" "$BAKDIR/config.json.$STAMP"
    cat "$1" > "$CFG"
    systemctl restart xray; sleep 2
    if ! systemctl is-active --quiet xray; then
        echo -e "${RED}Xray не стартовал, откатываю конфиг${NC}"
        cat "$BAKDIR/config.json.$STAMP" > "$CFG"
        systemctl restart xray
        return 1
    fi
    return 0
}

# ---------- подписка: убрать строки с UUID, добавить новые (stdin) ----------
sub_rewrite() {   # $@ - UUID, строки с которыми удалить
    local add cur id
    local -a gargs=()
    add=$(cat)
    cp -a "$SUB" "$BAKDIR/sub.$STAMP"
    cur=$(base64 -d "$SUB" 2>/dev/null)
    for id in "$@"; do [ -n "$id" ] && gargs+=(-e "$id"); done
    if [ ${#gargs[@]} -gt 0 ]; then
        cur=$(printf '%s\n' "$cur" | grep -vF "${gargs[@]}" || true)
    fi
    { printf '%s\n' "$cur"; [ -n "$add" ] && printf '%s\n' "$add"; } \
        | sed '/^[[:space:]]*$/d' | base64 -w0 > "$SUB.new" && mv "$SUB.new" "$SUB"
    chmod 644 "$SUB"
}

# ---------- действия ----------
do_add() {
    local link="$1" tmp ob new_b old_b old_e client_link direct
    new_stamp

    parse_vless "$link" || { echo -e "${RED}Неверная vless-ссылка${NC}"; return 1; }
    [[ "$L_UUID" =~ ^[0-9a-fA-F-]{36}$ ]] || { echo -e "${RED}Некорректный UUID в ссылке${NC}"; return 1; }
    [[ "$L_PORT" =~ ^[0-9]+$ ]]           || { echo -e "${RED}Некорректный порт в ссылке${NC}"; return 1; }
    [ -n "$L_HOST" ]                      || { echo -e "${RED}Нет адреса сервера в ссылке${NC}"; return 1; }
    [ "$L_SEC" = "tls" ]                  || { echo -e "${RED}Нужен security=tls (получено: $L_SEC)${NC}"; return 1; }
    [[ "$L_TYPE" == "tcp" || "$L_TYPE" == "raw" ]] \
        || { echo -e "${RED}Нужен RAW/tcp транспорт (получено: $L_TYPE)${NC}"; return 1; }

    old_b=$(get_bridge_id); old_e=$(get_eu_id)
    new_b=$(xray uuid)

    ob=$(jq -n --arg tag "$OUT_TAG" --arg h "$L_HOST" --argjson p "$L_PORT" --arg u "$L_UUID" \
        --arg f "$L_FLOW" --arg sni "$L_SNI" --arg fp "$L_FP" --arg alpn "$L_ALPN" '
        { tag:$tag, protocol:"vless", mux:{enabled:false},
          settings:{vnext:[{address:$h, port:$p,
              users:[({id:$u, encryption:"none"} + (if $f!="" then {flow:$f} else {} end))]}]},
          streamSettings:{network:"raw", security:"tls",
              tlsSettings:({serverName:$sni, fingerprint:$fp}
                  + (if $alpn!="" then {alpn:($alpn|split(","))} else {} end))} }') \
        || { echo -e "${RED}Не удалось собрать outbound${NC}"; return 1; }

    tmp=$(mktemp --suffix=.json)
    jq --arg in "$IN_TAG" --arg out "$OUT_TAG" --arg email "$EMAIL" --arg bid "$new_b" --argjson ob "$ob" \
        "($JQ_REMOVE) | ($JQ_ADD)" "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }

    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"

    client_link="vless://${new_b}@${DOMAIN}:443?security=tls&type=tcp&headerType=&path=&host=&flow=xtls-rprx-vision&sni=${DOMAIN}&fp=${L_FP}&spx=%2F#${FLAG_ENC}%3E%20Tor"

    read -r -p "$(echo -e "${YEL}Добавить исходную EU-ссылку в подписку как Direct EU (без моста)? (y/N): ${NC}")" direct
    if [[ "$direct" =~ ^[Yy]$ ]]; then
        printf '%s\n%s\n' "$client_link" "$link" | sub_rewrite "$old_b" "$old_e"
    else
        printf '%s\n' "$client_link" | sub_rewrite "$old_b" "$old_e"
    fi

    echo -e "\n${GRN}✅ Tor добавлен (EU: $L_HOST:$L_PORT)${NC}"
    echo -e "${YEL}Ссылка клиента (весь трафик через RU-мост -> EU -> Tor):${NC}\n${CYAN}$client_link${NC}"
    echo -e "\n${YEL}Подписка:${NC} $SUB_URL"
    prune_bak
    echo -e "Бэкапы: $BAKDIR"
}

do_remove() {
    local old_b old_e tmp
    new_stamp
    old_b=$(get_bridge_id); old_e=$(get_eu_id)
    if [ -z "$old_b" ] && [ -z "$old_e" ] \
       && ! jq -e --arg o "$OUT_TAG" '.outbounds[]|select(.tag==$o)' "$CFG" >/dev/null; then
        echo -e "${YEL}Tor не настроен, нечего удалять${NC}"; return 0
    fi
    tmp=$(mktemp --suffix=.json)
    jq --arg in "$IN_TAG" --arg out "$OUT_TAG" --arg email "$EMAIL" "$JQ_REMOVE" "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }
    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    printf '' | sub_rewrite "$old_b" "$old_e"
    prune_bak
    echo -e "${GRN}✅ Tor удалён из конфига и подписки${NC}"
}

do_status() {
    local bid eid
    bid=$(get_bridge_id); eid=$(get_eu_id)
    echo -e "${YEL}Домен:${NC} $DOMAIN   ${YEL}Подписка:${NC} $SUB_URL"
    if [ -n "$bid" ]; then echo -e "Клиент в RAW-инбаунде: ${GRN}есть${NC} ($bid)"; else echo -e "Клиент в RAW-инбаунде: ${RED}нет${NC}"; fi
    if [ -n "$eid" ]; then
        echo -e "Outbound $OUT_TAG: ${GRN}есть${NC} -> $(jq -r --arg o "$OUT_TAG" '.outbounds[]|select(.tag==$o)|.settings.vnext[0]|"\(.address):\(.port)"' "$CFG")"
    else echo -e "Outbound $OUT_TAG: ${RED}нет${NC}"; fi
    if jq -e --arg o "$OUT_TAG" '.routing.rules[]|select(.outboundTag==$o)' "$CFG" >/dev/null; then
        echo -e "Правило routing: ${GRN}есть${NC}"; else echo -e "Правило routing: ${RED}нет${NC}"; fi
    if [ -n "$bid" ] && base64 -d "$SUB" 2>/dev/null | grep -qF "$bid"; then
        echo -e "Ссылка в подписке: ${GRN}есть${NC}"; else echo -e "Ссылка в подписке: ${RED}нет${NC}"; fi
    if systemctl is-active --quiet xray; then echo -e "Xray: ${GRN}RUNNING${NC}"; else echo -e "Xray: ${RED}STOPPED${NC}"; fi
}

do_restore() {
    local -a files=()
    local f s i sel ans t note
    new_stamp
    mapfile -t files < <(list_baks)
    [ ${#files[@]} -gt 0 ] || { echo -e "${YEL}Бэкапов нет${NC}"; return 0; }
    echo -e "${YEL}Бэкапы (состояние ДО соответствующей операции):${NC}"
    i=1
    for f in "${files[@]}"; do
        s="${f##*config.json.}"
        note="конфиг"; [ -f "$BAKDIR/sub.$s" ] && note="конфиг + подписка"
        if jq -e --arg o "$OUT_TAG" '.outbounds[]|select(.tag==$o)' "$BAKDIR/$f" >/dev/null 2>&1; then t="Tor есть"; else t="Tor нет"; fi
        echo "  $i) ${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}  [$note]  $t"
        i=$((i+1))
    done
    read -r -p "Номер для восстановления (0 - отмена): " sel
    [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#files[@]} ] || { echo "Отмена"; return 0; }
    f="${files[$((sel-1))]}"; s="${f##*config.json.}"
    read -r -p "$(echo -e "${YEL}Восстановить состояние от $s? Текущее тоже сохранится в бэкап (y/N): ${NC}")" ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "Отмена"; return 0; }
    apply_config "$BAKDIR/$f" || return 1
    if [ -f "$BAKDIR/sub.$s" ]; then
        [ -f "$BAKDIR/sub.$STAMP" ] || cp -a "$SUB" "$BAKDIR/sub.$STAMP"
        cp -a "$BAKDIR/sub.$s" "$SUB"; chmod 644 "$SUB"
    fi
    prune_bak
    echo -e "${GRN}✅ Восстановлено состояние от $s${NC}"
}

# ---------- произвольный ключ -> outbounds (vless raw/xhttp, hy2) ----------
parse_link() {
    local url="$1" body hp q pair k v
    local -a pairs
    local -A P=()
    case "$url" in
        vless://*)            L_SCHEME=vless; body="${url#vless://}" ;;
        hy2://*|hysteria2://*) L_SCHEME=hy2;  body="${url#*://}" ;;
        *) return 1 ;;
    esac
    body="${body%%#*}"
    [[ "$body" == *@* ]] || return 1
    L_USER="${body%@*}"
    hp="${body##*@}"
    q=""; [[ "$hp" == *\?* ]] && q="${hp#*\?}"
    hp="${hp%%\?*}"; hp="${hp%%/*}"
    if [[ "$hp" == *:* ]]; then L_HOST="${hp%:*}"; L_PORT="${hp##*:}"; else L_HOST="$hp"; L_PORT=443; fi
    L_PORT="${L_PORT%%[,-]*}"
    [ "$L_SCHEME" = hy2 ] && L_USER="$(urldecode "$L_USER")"
    IFS='&' read -ra pairs <<< "$q"
    for pair in "${pairs[@]}"; do
        k="${pair%%=*}"; v="${pair#*=}"
        P[$k]="$(urldecode "$v")"
    done
    L_SEC="${P[security]:-none}"
    [ "$L_SCHEME" = hy2 ] && L_SEC=tls
    case "${P[type]:-tcp}" in
        tcp|raw) L_NET=raw ;;
        xhttp|splithttp) L_NET=xhttp ;;
        *) L_NET="${P[type]}" ;;
    esac
    L_FLOW="${P[flow]}"; L_ENC="${P[encryption]:-none}"
    L_SNI="${P[sni]:-$L_HOST}"; L_FP="${P[fp]:-firefox}"; L_ALPN="${P[alpn]}"
    L_PBK="${P[pbk]}"; L_SID="${P[sid]}"; L_SPX="${P[spx]}"
    L_PATH="${P[path]:-/}"; L_MODE="${P[mode]:-auto}"; L_EXTRA="${P[extra]}"; L_HOSTHDR="${P[host]}"
    L_INSECURE="${P[insecure]:-${P[allowInsecure]}}"
    return 0
}

validate_link() {
    [ -n "$L_HOST" ] || { echo "нет адреса сервера"; return 1; }
    [[ "$L_PORT" =~ ^[0-9]+$ ]] || { echo "некорректный порт"; return 1; }
    [ -n "$L_USER" ] || { echo "нет UUID/пароля"; return 1; }
    if [ "$L_SCHEME" = vless ]; then
        [[ "$L_USER" =~ ^[0-9a-fA-F-]{36}$ ]] || { echo "некорректный UUID"; return 1; }
        [[ "$L_NET" == raw || "$L_NET" == xhttp ]] || { echo "транспорт '$L_NET' не поддерживается (нужен raw/tcp или xhttp)"; return 1; }
        case "$L_SEC" in
            tls|none) ;;
            reality) [ -n "$L_PBK" ] || { echo "reality без pbk"; return 1; } ;;
            *) echo "security '$L_SEC' не поддерживается"; return 1 ;;
        esac
        if [ -n "$L_EXTRA" ] && ! printf '%s' "$L_EXTRA" | jq -e . >/dev/null 2>&1; then
            echo "extra не является корректным JSON"; return 1
        fi
    fi
    return 0
}

build_outbound() {   # $1 - tag
    jq -n --arg tag "$1" --arg scheme "$L_SCHEME" --arg h "$L_HOST" --argjson p "$L_PORT" \
        --arg u "$L_USER" --arg f "$L_FLOW" --arg enc "$L_ENC" --arg net "$L_NET" --arg sec "$L_SEC" \
        --arg sni "$L_SNI" --arg fp "$L_FP" --arg alpn "$L_ALPN" --arg pbk "$L_PBK" --arg sid "$L_SID" \
        --arg spx "$L_SPX" --arg path "$L_PATH" --arg mode "$L_MODE" --arg host "$L_HOSTHDR" \
        --arg extra "$L_EXTRA" --arg insecure "$L_INSECURE" '
        def tls: {serverName:$sni, fingerprint:$fp}
            + (if $alpn!="" then {alpn:($alpn|split(","))} else {} end)
            + (if ($insecure=="1" or $insecure=="true") then {allowInsecure:true} else {} end);
        if $scheme=="hy2" then
            { tag:$tag, protocol:"hysteria",
              settings:{address:$h, port:$p, version:2},
              streamSettings:{ network:"hysteria", security:"tls",
                tlsSettings:(tls + (if $alpn=="" then {alpn:["h3"]} else {} end)),
                hysteriaSettings:{version:2, auth:$u},
                finalmask:{quicParams:{congestion:"brutal", brutalUp:"100 mbps", brutalDown:"100 mbps"}} } }
        else
            { tag:$tag, protocol:"vless", mux:{enabled:false},
              settings:{vnext:[{address:$h, port:$p,
                  users:[({id:$u, encryption:$enc} + (if $f!="" then {flow:$f} else {} end))]}]},
              streamSettings:(
                  {network:$net}
                  + (if $net=="xhttp" then {xhttpSettings:(
                        {path:$path, mode:$mode}
                        + (if $host!="" then {host:$host} else {} end)
                        + (if $extra!="" then {extra:($extra|fromjson)} else {} end))} else {} end)
                  + (if $sec=="tls" then {security:"tls",
                        tlsSettings:(tls + (if ($alpn=="" and $net=="xhttp") then {alpn:["h2","http/1.1"]} else {} end))}
                     elif $sec=="reality" then {security:"reality",
                        realitySettings:{serverName:$sni, fingerprint:$fp, publicKey:$pbk, shortId:$sid, spiderX:$spx}}
                     else {security:"none"} end)) }
        end'
}

do_addout() {
    local link="$1" name="$2" tag ob tmp err kind
    new_stamp
    parse_link "$link" || { echo -e "${RED}Нужна ссылка vless:// или hy2://${NC}"; return 1; }
    err=$(validate_link) || { echo -e "${RED}Ошибка ссылки: $err${NC}"; return 1; }

    [ -n "$name" ] || name="${L_HOST//[^A-Za-z0-9]/-}"
    name="${name//[^A-Za-z0-9_-]/-}"
    [[ "$name" == ext-* ]] && tag="$name" || tag="ext-$name"

    ob=$(build_outbound "$tag") || { echo -e "${RED}Не удалось собрать outbound${NC}"; return 1; }
    if jq -e --arg t "$tag" '.outbounds[]|select(.tag==$t)' "$CFG" >/dev/null; then
        echo -e "${YEL}Outbound $tag уже есть - заменяю${NC}"
    fi

    tmp=$(mktemp --suffix=.json)
    jq --arg tag "$tag" --argjson ob "$ob" \
        '.outbounds = ((.outbounds | map(select(.tag!=$tag))) + [$ob])' "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }
    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    prune_bak

    if [ "$L_SCHEME" = hy2 ]; then kind="hysteria2"; else kind="vless $L_NET/$L_SEC"; fi
    echo -e "${GRN}✅ Outbound добавлен: ${CYAN}$tag${NC} ($kind -> $L_HOST:$L_PORT)"
    echo -e "Он не участвует в маршрутизации, пока нет правила с \"outboundTag\": \"$tag\" в $CFG"
    [ "$L_SCHEME" = hy2 ] && echo -e "${YEL}Для hy2 стоит brutal 100 mbps (как в autoXRAY). Если сервер другой - поправьте в $CFG${NC}"
    echo -e "Бэкапы: $BAKDIR"
}

ask_addout() {
    local l n
    read -r -p "$(echo -e "${YEL}Ключ (vless:// raw, xhttp или hy2://): ${NC}")" l
    read -r -p "Имя outbound (Enter - автоматически, префикс ext- добавится сам): " n
    do_addout "$l" "$n"
}

do_addsub() {   # аргументы - ключи (можно несколько)
    local k cur new="" added=0 skip=0 bad=0
    local -a keys=()
    new_stamp
    for k in "$@"; do
        for k in $k; do keys+=("$k"); done   # разбить по пробелам/переводам строк
    done
    [ ${#keys[@]} -gt 0 ] || { echo -e "${YEL}Ключи не введены${NC}"; return 0; }
    cur=$(base64 -d "$SUB" 2>/dev/null)
    for k in "${keys[@]}"; do
        case "$k" in
            vless://*|hy2://*|hysteria2://*|vmess://*|trojan://*|ss://*) ;;
            *) echo -e "${RED}Пропущено (не ключ): ${k:0:40}${NC}"; bad=$((bad+1)); continue ;;
        esac
        if printf '%s\n%s\n' "$cur" "$new" | grep -qxF -- "$k"; then
            echo -e "${YEL}Уже в подписке: ${k:0:50}...${NC}"; skip=$((skip+1)); continue
        fi
        new+="$k"$'\n'; added=$((added+1))
    done
    [ "$added" -gt 0 ] || { echo -e "${YEL}Нечего добавлять (пропущено: $skip, неверных: $bad)${NC}"; return 0; }
    printf '%s' "$new" | sub_rewrite
    echo -e "${GRN}✅ Добавлено в подписку: $added${NC} (дублей: $skip, неверных: $bad)"
    echo -e "${YEL}Подписка:${NC} $SUB_URL"
    prune_bak
}

ask_addsub() {
    local l keys=()
    echo -e "${YEL}Вставьте ключи (vless://, hy2://...), по одному в строке. Пустая строка - конец:${NC}"
    while IFS= read -r -p "> " l; do
        [ -z "$l" ] && break
        keys+=("$l")
    done
    do_addsub "${keys[@]}"
}

sub_label() {   # $1 - ключ -> "имя  схема host:port"
    local k="$1" name="" rest hp
    [[ "$k" == *"#"* ]] && name="$(urldecode "${k##*#}")"
    rest="${k#*://}"; rest="${rest%%#*}"; rest="${rest##*@}"
    hp="${rest%%[?/]*}"
    printf '%s  [%s %s]' "${name:-без имени}" "${k%%://*}" "$hp"
}

do_delsub() {   # аргументы - номера строк (необязательно)
    local -a lines=() sel=()
    local i n ans keep="" bid warn=0 total
    new_stamp
    mapfile -t lines < <(base64 -d "$SUB" 2>/dev/null | sed '/^[[:space:]]*$/d')
    total=${#lines[@]}
    [ "$total" -gt 0 ] || { echo -e "${YEL}Подписка пуста${NC}"; return 0; }
    bid=$(get_bridge_id)

    if [ $# -gt 0 ]; then
        for n in "$@"; do for n in ${n//,/ }; do sel+=("$n"); done; done
    else
        echo -e "${YEL}Ключи в подписке:${NC}"
        for i in "${!lines[@]}"; do
            printf '  %d) %s\n' "$((i+1))" "$(sub_label "${lines[$i]}")"
        done
        read -r -p "Номера для удаления (через пробел/запятую, Enter - отмена): " ans
        [ -n "$ans" ] || { echo "Отмена"; return 0; }
        for n in ${ans//,/ }; do sel+=("$n"); done
    fi

    local -A del=()
    for n in "${sel[@]}"; do
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "$total" ] \
            || { echo -e "${RED}Неверный номер: $n (всего $total)${NC}"; return 1; }
        del[$((n-1))]=1
    done
    [ ${#del[@]} -gt 0 ] || { echo "Отмена"; return 0; }

    echo -e "${YEL}Будут удалены:${NC}"
    for i in "${!lines[@]}"; do
        [ -n "${del[$i]}" ] || continue
        echo "  - $(sub_label "${lines[$i]}")"
        [ -n "$bid" ] && [[ "${lines[$i]}" == *"$bid"* ]] && warn=1
    done
    [ "$warn" = 1 ] && echo -e "${YEL}Это Tor-ссылка моста: клиент останется в config.json, убрать его полностью - меню Tor, «Убрать Tor».${NC}"
    if [ ${#del[@]} -ge "$total" ]; then
        echo -e "${RED}Будут удалены ВСЕ ключи, подписка станет пустой.${NC}"
    fi
    read -r -p "Подтвердить? (y/N): " ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "Отмена"; return 0; }

    cp -a "$SUB" "$BAKDIR/sub.$STAMP"
    for i in "${!lines[@]}"; do
        [ -n "${del[$i]}" ] || keep+="${lines[$i]}"$'\n'
    done
    printf '%s' "$keep" | base64 -w0 > "$SUB.new" && mv "$SUB.new" "$SUB"
    chmod 644 "$SUB"
    prune_bak
    echo -e "${GRN}✅ Удалено ключей: ${#del[@]}, осталось: $((total-${#del[@]}))${NC}"
    echo -e "${YEL}Подписка:${NC} $SUB_URL"
}

ask_add() {
    local l
    read -r -p "$(echo -e "${YEL}Вставьте vless RAW TLS VISION TOR ссылку с EU: ${NC}")" l
    do_add "$l"
}

# ---------- запуск ----------
case "$1" in
    add)    if [ -n "$2" ]; then do_add "$2"; else ask_add; fi; exit ;;
    remove) do_remove; exit ;;
    status) do_status; exit ;;
    restore) do_restore; exit ;;
    delsub) shift; do_delsub "$@"; exit ;;
    addsub) shift; if [ $# -gt 0 ]; then do_addsub "$@"; else ask_addsub; fi; exit ;;
    addout) if [ -n "$2" ]; then do_addout "$2" "$3"; else ask_addout; fi; exit ;;
esac

tor_menu() {
    local c
    while true; do
        echo -e "\n${CYAN}Tor${NC}\n${YEL}1)${NC} Добавить / заменить Tor\n${YEL}2)${NC} Убрать Tor\n${YEL}3)${NC} Статус\n${YEL}0)${NC} Назад"
        read -r -p "> " c
        case "$c" in
            1) ask_add ;;
            2) do_remove ;;
            3) do_status ;;
            0|q) return ;;
            *) echo "Неверный выбор" ;;
        esac
    done
}

echo -e "${GRN}autoXRAY bridge: меню${NC}  (домен: $DOMAIN)"
while true; do
    echo -e "\n${YEL}1)${NC} Tor (добавить / убрать / статус)\n${YEL}2)${NC} Добавить ключ в outbounds (vless raw/xhttp, hy2)\n${YEL}3)${NC} Добавить ключ(и) в подписку\n${YEL}4)${NC} Удалить ключ(и) из подписки\n${YEL}5)${NC} Восстановить из бэкапа\n${YEL}0)${NC} Выход"
    read -r -p "> " c
    case "$c" in
        1) tor_menu ;;
        2) ask_addout ;;
        3) ask_addsub ;;
        4) do_delsub ;;
        5) do_restore ;;
        0|q) exit 0 ;;
        *) echo "Неверный выбор" ;;
    esac
done
