#!/bin/bash
# xray-outbound: добавление outbounds в config.json Xray из ключа (vless raw/xhttp/reality, hy2)
# Работает на любом сервере (EU, RU-мост и др.): нужен только config.json, jq и xray.
# Конфиг с комментариями / лишними запятыми (JSONC) читает: предложит привести к чистому JSON.
# Использование:
#   bash xray-outbound.sh                          - интерактивное меню
#   bash xray-outbound.sh add "ключ" [имя]         - добавить outbound (тег ext-<имя>)
#   bash xray-outbound.sh list                     - список outbounds
#   bash xray-outbound.sh del <номер|тег>          - удалить outbound и его правила
#   bash xray-outbound.sh rule <тег> domain|user|inbound "знач1,знач2"
#   bash xray-outbound.sh restore                  - восстановить конфиг из бэкапа
# Путь к конфигу берётся из unit-файла xray (ExecStart), иначе /usr/local/etc/xray/config.json.
# Задать вручную: XRAY_CONFIG=/path/config.json bash xray-outbound.sh

GRN='\033[1;32m'; RED='\033[1;31m'; YEL='\033[1;33m'; CYAN='\033[1;36m'; NC='\033[0m'

SERVICE="${XRAY_SERVICE:-xray}"
PROTECTED="direct block api dns"          # эти outbounds не удаляем

die() { echo -e "${RED}❌ $*${NC}"; exit 1; }

[[ $EUID -eq 0 ]] || die "Нужны root права"
for b in jq xray systemctl; do command -v "$b" >/dev/null || die "Не найдено: $b"; done

# Путь к конфигу: XRAY_CONFIG -> -config/-c из ExecStart -> путь по умолчанию
CFG="${XRAY_CONFIG:-}"
EXEC_LINE=$(systemctl cat "$SERVICE" 2>/dev/null | grep -m1 '^ExecStart=')
if [ -z "$CFG" ]; then
    CFG=$(sed -nE 's/.*[[:space:]](-c|-config|--config)[ =]([^[:space:]]+).*/\2/p' <<< "$EXEC_LINE" | head -n1)
    [ -f "$CFG" ] || CFG=/usr/local/etc/xray/config.json
fi
[ -f "$CFG" ] || die "Нет $CFG (задайте XRAY_CONFIG=/путь/к/config.json)"
BAKDIR="$(dirname "$CFG")/autoxray-bak"   # рядом с конфигом xray
mkdir -p "$BAKDIR" && chmod 700 "$BAKDIR"   # в бэкапах ключи, закрываем от остальных

new_stamp() { STAMP=$(date +%Y%m%d-%H%M%S); }
new_stamp

# ---------- парсер ключа и сборка outbound ----------
urldecode() { printf '%b' "${1//%/\\x}"; }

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

apply_config() {   # $1 - новый json
    if ! xray run -test -format json -config "$1" >/dev/null 2>&1; then
        echo -e "${RED}Проверка конфига не прошла:${NC}"
        xray run -test -format json -config "$1" 2>&1 | tail -n 8
        return 1
    fi
    cp -a "$CFG" "$BAKDIR/config.json.$STAMP"
    cat "$1" > "$CFG"
    systemctl restart "$SERVICE"; sleep 2
    if ! systemctl is-active --quiet "$SERVICE"; then
        echo -e "${RED}Xray не стартовал, откатываю конфиг${NC}"
        cat "$BAKDIR/config.json.$STAMP" > "$CFG"
        systemctl restart "$SERVICE"
        return 1
    fi
    return 0
}

list_baks() { ls -1 "$BAKDIR" 2>/dev/null | grep -E '^config\.json\.[0-9]{8}-[0-9]{6}$' | sort -r; }

prune_bak() {   # оставить 10 последних
    local f s
    list_baks | tail -n +11 | while read -r f; do
        s="${f##*config.json.}"; rm -f "$BAKDIR/$f" "$BAKDIR/sub.$s"
    done
}

# ---------- действия ----------
JQ_RULE='
  ($rule) as $r
  | .routing.rules = ( (.routing.rules // []) as $R
      | ($R | map(.outboundTag=="block" or .outboundTag=="api") | index(false)) as $i
      | if $i==null then $R + [$r] else $R[:$i] + [$r] + $R[$i:] end )'

tag_by_ref() {   # номер или тег -> тег (пусто, если нет)
    local ref="$1"
    if [[ "$ref" =~ ^[0-9]+$ ]]; then
        jq -r --argjson n "$ref" '(.outbounds // [])[$n-1].tag // empty' "$CFG"
    else
        jq -r --arg t "$ref" '[(.outbounds // [])[]|select(.tag==$t)|.tag][0] // empty' "$CFG"
    fi
}

do_list() {
    local n tag proto net hp cnt
    echo -e "${YEL}Outbounds в $CFG:${NC}"
    jq -r '. as $c | (.outbounds // []) | to_entries[] | .value as $o
        | ($o.settings.vnext[0] // $o.settings.servers[0] // $o.settings // {}) as $s
        | [(.key+1), ($o.tag // "-"), $o.protocol,
           (($o.streamSettings.network // "-") + "/" + ($o.streamSettings.security // "none")),
           (if $s.address then "\($s.address):\($s.port)" else "-" end),
           (($c.routing.rules // []) | map(select(.outboundTag==$o.tag)) | length)] | @tsv' "$CFG" \
    | while IFS=$'\t' read -r n tag proto net hp cnt; do
        printf '  %2s) %-22s %-12s %-16s %-28s правил: %s\n' "$n" "$tag" "$proto" "$net" "$hp" "$cnt"
    done
}

do_add() {
    local link="$1" name="$2" tag ob tmp err kind
    new_stamp
    parse_link "$link" || { echo -e "${RED}Нужна ссылка vless:// или hy2://${NC}"; return 1; }
    err=$(validate_link) || { echo -e "${RED}Ошибка ссылки: $err${NC}"; return 1; }

    [ -n "$name" ] || name="${L_HOST//[^A-Za-z0-9]/-}"
    name="${name//[^A-Za-z0-9_-]/-}"
    [[ "$name" == ext-* ]] && tag="$name" || tag="ext-$name"

    ob=$(build_outbound "$tag") || { echo -e "${RED}Не удалось собрать outbound${NC}"; return 1; }
    if jq -e --arg t "$tag" '(.outbounds // [])[]|select(.tag==$t)' "$CFG" >/dev/null; then
        echo -e "${YEL}Outbound $tag уже есть - заменяю${NC}"
    fi

    tmp=$(mktemp --suffix=.json)
    jq --arg tag "$tag" --argjson ob "$ob" \
        '.outbounds = ( ((.outbounds // []) | map(select(.tag!=$tag))) as $o
            | (if ($o|length)==0 then [{tag:"direct", protocol:"freedom"}] else $o end) + [$ob] )' "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }
    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    prune_bak

    if [ "$L_SCHEME" = hy2 ]; then kind="hysteria2"; else kind="vless $L_NET/$L_SEC"; fi
    echo -e "${GRN}✅ Outbound добавлен: ${CYAN}$tag${NC} ($kind -> $L_HOST:$L_PORT)"
    echo -e "Пока нет правила с \"outboundTag\": \"$tag\", трафик на него не пойдёт (меню: добавить правило)"
    [ "$L_SCHEME" = hy2 ] && echo -e "${YEL}Для hy2 стоит brutal 100 mbps. Если сервер другой - поправьте в $CFG${NC}"
    echo -e "Бэкапы: $BAKDIR"
}

ask_add() {
    local l n
    read -r -p "$(echo -e "${YEL}Ключ (vless:// raw, xhttp, reality или hy2://): ${NC}")" l
    read -r -p "Имя outbound (Enter - автоматически, префикс ext- добавится сам): " n
    do_add "$l" "$n"
}

do_del() {   # $1 - номер или тег (если пусто - спросит)
    local ref="$1" tag ans tmp rules
    new_stamp
    if [ -z "$ref" ]; then
        do_list
        read -r -p "Номер или тег для удаления (Enter - отмена): " ref
        [ -n "$ref" ] || { echo "Отмена"; return 0; }
    fi
    tag=$(tag_by_ref "$ref")
    [ -n "$tag" ] || { echo -e "${RED}Outbound не найден: $ref${NC}"; return 1; }
    for p in $PROTECTED; do
        [ "$tag" = "$p" ] && { echo -e "${RED}$tag - служебный outbound, не удаляю${NC}"; return 1; }
    done
    rules=$(jq -r --arg t "$tag" '(.routing.rules // []) | map(select(.outboundTag==$t)) | length' "$CFG")
    echo -e "${YEL}Будет удалён outbound $tag и правил routing на него: $rules${NC}"
    [[ "$tag" == ext-* ]] || echo -e "${RED}Это НЕ ext- outbound (создан не этим скриптом).${NC}"
    read -r -p "Подтвердить? (y/N): " ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "Отмена"; return 0; }

    tmp=$(mktemp --suffix=.json)
    jq --arg t "$tag" '.outbounds |= ((. // []) | map(select(.tag!=$t)))
        | if .routing.rules then .routing.rules |= map(select(.outboundTag!=$t)) else . end' "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }
    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    prune_bak
    echo -e "${GRN}✅ Удалён: $tag${NC}"
}

do_rule() {   # $1 тег, $2 domain|user|inbound, $3 значения через запятую
    local tag="$1" kind="$2" val="$3" arr rule tmp key
    new_stamp
    [ -n "$(tag_by_ref "$tag")" ] || { echo -e "${RED}Outbound не найден: $tag${NC}"; return 1; }
    tag=$(tag_by_ref "$tag")
    case "$kind" in
        domain)  key=domain ;;
        user)    key=user ;;
        inbound) key=inboundTag ;;
        *) echo -e "${RED}Тип правила: domain, user или inbound${NC}"; return 1 ;;
    esac
    arr=$(jq -nc --arg v "$val" '$v | split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(length>0))')
    [ "$arr" != "[]" ] || { echo -e "${RED}Пустое значение${NC}"; return 1; }
    if [ "$kind" = inbound ]; then
        local t
        for t in $(jq -r '.[]' <<< "$arr"); do
            jq -e --arg t "$t" '(.inbounds // [])[]|select(.tag==$t)' "$CFG" >/dev/null \
                || echo -e "${YEL}Внимание: inbound с тегом $t в конфиге не найден${NC}"
        done
    fi
    rule=$(jq -nc --arg k "$key" --argjson a "$arr" --arg o "$tag" '{($k):$a, outboundTag:$o}')
    if jq -e --argjson r "$rule" '(.routing.rules // [])|any(.==$r)' "$CFG" >/dev/null; then
        echo -e "${YEL}Такое правило уже есть${NC}"; return 0
    fi
    tmp=$(mktemp --suffix=.json)
    jq --argjson rule "$rule" "$JQ_RULE" "$CFG" > "$tmp" \
        || { echo -e "${RED}Ошибка jq${NC}"; rm -f "$tmp"; return 1; }
    apply_config "$tmp" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    prune_bak
    echo -e "${GRN}✅ Правило добавлено:${NC} $rule"
    echo -e "Оно стоит после блокирующих (block/api) правил и раньше остальных. Порядок можно поправить в $CFG"
}

ask_rule() {
    local ref tag k v
    do_list
    read -r -p "Номер или тег outbound (Enter - отмена): " ref
    [ -n "$ref" ] || { echo "Отмена"; return 0; }
    tag=$(tag_by_ref "$ref"); [ -n "$tag" ] || { echo -e "${RED}Не найден: $ref${NC}"; return 1; }
    echo -e "Куда направлять трафик на ${CYAN}$tag${NC}:\n  1) по доменам (domain:x.com, full:x.com, geosite:netflix, keyword:...)\n  2) по пользователю (email клиента из inbound)\n  3) по inbound-тегу"
    read -r -p "> " k
    case "$k" in
        1) k=domain; read -r -p "Домены через запятую: " v ;;
        2) k=user;   read -r -p "Email пользователей через запятую: " v ;;
        3) k=inbound; read -r -p "Теги inbound через запятую: " v ;;
        *) echo "Отмена"; return 0 ;;
    esac
    do_rule "$tag" "$k" "$v"
}

do_restore() {
    local -a files=()
    local f s i sel ans n ext
    new_stamp
    mapfile -t files < <(list_baks)
    [ ${#files[@]} -gt 0 ] || { echo -e "${YEL}Бэкапов нет${NC}"; return 0; }
    echo -e "${YEL}Бэкапы конфига (состояние ДО соответствующей операции):${NC}"
    i=1
    for f in "${files[@]}"; do
        s="${f##*config.json.}"
        n=$(jq -r '(.outbounds // [])|length' "$BAKDIR/$f" 2>/dev/null || echo "?")
        ext=$(jq -r '[(.outbounds // [])[].tag // empty|select(startswith("ext-"))]|join(", ")' "$BAKDIR/$f" 2>/dev/null)
        echo "  $i) ${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}  outbounds: $n  ext: ${ext:--}"
        i=$((i+1))
    done
    read -r -p "Номер для восстановления (0 - отмена): " sel
    [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#files[@]} ] || { echo "Отмена"; return 0; }
    f="${files[$((sel-1))]}"; s="${f##*config.json.}"
    [ -f "$BAKDIR/sub.$s" ] && echo -e "${YEL}У этого бэкапа есть копия подписки (из bridge-menu). Здесь восстанавливается только конфиг.${NC}"
    read -r -p "$(echo -e "${YEL}Восстановить конфиг от $s? Текущий тоже сохранится в бэкап (y/N): ${NC}")" ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "Отмена"; return 0; }
    apply_config "$BAKDIR/$f" || return 1
    prune_bak
    echo -e "${GRN}✅ Восстановлен конфиг от $s${NC}"
}

# ---------- чтение конфига: JSONC и диагностика ----------
# Xray понимает комментарии (// и /* */) и лишние запятые, jq - нет.
# Регулярки учитывают строки: "https://..." и "a,}" внутри кавычек не трогаются.
strip_jsonc() {
    perl -0777 -pe '
        s/^\xEF\xBB\xBF//;
        s~("(?:\\.|[^"\\])*")|/\*.*?\*/|//[^\n]*~defined $1 ? $1 : ""~gse;
        s~("(?:\\.|[^"\\])*")|,(?=\s*[}\]])~defined $1 ? $1 : ""~gse;
    '
}

load_cfg() {
    local err norm ans others
    if jq -e 'type=="object"' "$CFG" >/dev/null 2>&1; then
        :
    else
        err=$(jq . "$CFG" 2>&1 >/dev/null | head -n 2)
        norm=$(mktemp --suffix=.json)
        if command -v perl >/dev/null && strip_jsonc < "$CFG" > "$norm" 2>/dev/null \
           && jq -e 'type=="object"' "$norm" >/dev/null 2>&1; then
            echo -e "${YEL}В $CFG есть комментарии или лишние запятые: Xray их понимает, jq нет.${NC}"
            read -r -p "Привести конфиг к чистому JSON? Комментарии пропадут, бэкап сохранится (y/N): " ans
            [[ "$ans" =~ ^[Yy]$ ]] || { rm -f "$norm"; die "Без этого скрипт конфиг не прочитает"; }
            jq . "$norm" > "$norm.pretty" && mv "$norm.pretty" "$norm"
            new_stamp
            apply_config "$norm" || { rm -f "$norm"; die "Не удалось применить очищенный конфиг (текущий не тронут)"; }
            rm -f "$norm"
            echo -e "${GRN}✅ Конфиг приведён к чистому JSON (оригинал в $BAKDIR)${NC}"
        else
            rm -f "$norm"
            echo -e "${RED}Не удалось прочитать $CFG как JSON:${NC}\n$err"
            echo -e "${YEL}Что говорит сам Xray:${NC}"
            xray run -test -c "$CFG" 2>&1 | tail -n 4
            die "Исправьте конфиг (или укажите другой: XRAY_CONFIG=/путь/config.json)"
        fi
    fi
    jq -e '(.outbounds|type)=="array"' "$CFG" >/dev/null 2>&1 \
        || echo -e "${YEL}В конфиге нет outbounds: Xray использует freedom по умолчанию. При добавлении первым будет создан direct (freedom).${NC}"
    if grep -qE -- '(^|[[:space:]])(-confdir|-d)[ =]' <<< "$EXEC_LINE"; then
        others=$(ls "$(dirname "$CFG")"/*.json 2>/dev/null | grep -vxF "$CFG" | tr '\n' ' ')
        [ -z "$others" ] || echo -e "${YEL}Внимание: Xray читает каталог целиком, кроме $CFG там есть: $others${NC}"
    fi
}

# ---------- запуск ----------
load_cfg
case "$1" in
    add)     if [ -n "$2" ]; then do_add "$2" "$3"; else ask_add; fi; exit ;;
    list)    do_list; exit ;;
    del)     do_del "$2"; exit ;;
    rule)    if [ $# -ge 4 ]; then do_rule "$2" "$3" "$4"; else ask_rule; fi; exit ;;
    restore) do_restore; exit ;;
esac

echo -e "${GRN}xray-outbound${NC}  ($CFG)"
while true; do
    echo -e "\n${YEL}1)${NC} Добавить outbound из ключа (vless raw/xhttp/reality, hy2)\n${YEL}2)${NC} Список outbounds\n${YEL}3)${NC} Удалить outbound\n${YEL}4)${NC} Добавить правило routing на outbound\n${YEL}5)${NC} Восстановить из бэкапа\n${YEL}0)${NC} Выход"
    read -r -p "> " c
    case "$c" in
        1) ask_add ;;
        2) do_list ;;
        3) do_del ;;
        4) ask_rule ;;
        5) do_restore ;;
        0|q) exit 0 ;;
        *) echo "Неверный выбор" ;;
    esac
done
