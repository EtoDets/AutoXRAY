#!/usr/bin/env bash
# Домены, которые нужно исключать всегда:
DOMAINS=(
    example.com
)

set -euo pipefail
DIR=/opt/dnscrypt-proxy
BLOCK_FILE="$DIR/blocked-names.txt"
EXCLUDE_FILE="$DIR/unblocked-names.txt"

[[ $EUID -eq 0 ]] || { echo 'Запустите скрипт от root.' >&2; exit 1; }
[[ -f "$BLOCK_FILE" ]] || { echo "Файл не найден: $BLOCK_FILE" >&2; exit 1; }

if (( $# == 0 )) && [[ -t 0 ]]; then
    read -r -p 'Домены через пробел (Enter — только домены из скрипта): ' input
    read -r -a supplied <<< "$input"
    set -- "${supplied[@]}"
fi
DOMAINS+=("$@")
(( ${#DOMAINS[@]} )) || { echo 'Не указаны домены.' >&2; exit 1; }

for domain in "${DOMAINS[@]}"; do
    domain=${domain,,}
    [[ "$domain" =~ ^[a-z0-9_-]+(\.[a-z0-9_-]+)+$ ]] || { echo "Некорректный домен: $domain" >&2; exit 1; }
done

tmp=$(mktemp "$DIR/.unblock.XXXXXX")
trap 'rm -f "$tmp"' EXIT
{ [[ ! -f "$EXCLUDE_FILE" ]] || cat "$EXCLUDE_FILE"; for domain in "${DOMAINS[@]}"; do printf '%s\n' "${domain,,}"; done; } |
    awk '!seen[tolower($0)]++' > "$tmp"
cat "$tmp" > "$EXCLUDE_FILE"
awk 'NR == FNR { excluded[tolower($0)] = 1; next } !excluded[tolower($0)]' "$EXCLUDE_FILE" "$BLOCK_FILE" > "$tmp"
cat "$tmp" > "$BLOCK_FILE"
if systemctl is-active --quiet autoxray-dnscrypt; then
    systemctl restart autoxray-dnscrypt
fi
echo "Исключения сохранены в $EXCLUDE_FILE; список блокировки обновлён."
