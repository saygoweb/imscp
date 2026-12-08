#!/usr/bin/env bash
#
# Check the tools' PHP pools on an installed i-MSCP. Run as root on the server:
#
#   test/tools-php-check.sh
#
# For each tool whose nginx file is present: its pool's socket exists, is served
# by the PHP version the tool declares, and its URL answers through nginx
# without a 502. The panel's own socket serves only the panel.

set -euo pipefail

log() { printf '\n\033[36m==>\033[0m %s\n' "$*"; }
die() { printf '%s: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }

conf() { sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" /etc/imscp/imscp.conf | head -1; }
HOST=$(conf BASE_SERVER_VHOST)
PORT=$(conf BASE_SERVER_VHOST_HTTP_PORT)
[ -n "$HOST" ] && [ -n "$PORT" ] || die "can't read the panel host/port from /etc/imscp/imscp.conf"

# tool  nginx file                 PHP   URL
TOOLS="
phpmyadmin /etc/nginx/imscp_pma.conf        8.4 /phpmyadmin/
monstaftp  /etc/nginx/imscp_monstaftp.conf  7.4 /monstaftp/
roundcube  /etc/nginx/imscp_roundcube.conf  7.4 /roundcube/
rainloop   /etc/nginx/imscp_rainloop.conf   7.4 /rainloop/
"

checked=0
while read -r tool file version url; do
    [ -n "$tool" ] || continue
    [ -f "$file" ] || { log "$tool not installed, skipped"; continue; }

    grep -q "fastcgi_pass unix:/run/imscp/tools/$tool.sock;" "$file" \
        || die "$file does not pass to /run/imscp/tools/$tool.sock"

    unit="php$version-fpm-imscp_tools"
    systemctl is-active --quiet "$unit" || die "$unit is not running"

    sock="/run/imscp/tools/$tool.sock"
    [ -S "$sock" ] || die "$sock is missing"

    pid=$(ss -xlpn | awk -v s="$sock" '$5 == s { print }' | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
    [ -n "$pid" ] || die "nothing listens on $sock"
    exe=$(readlink "/proc/$pid/exe")
    [ "$exe" = "/usr/sbin/php-fpm$version" ] || die "$sock is served by $exe, not php-fpm$version"

    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $HOST" "http://127.0.0.1:$PORT$url")
    case "$code" in
        5??) die "$url answered $code" ;;
        000) die "$url did not answer" ;;
    esac

    log "$tool: PHP $version, $sock, $url -> $code"
    checked=$((checked + 1))
done <<< "$TOOLS"

pools=$(sed -n 's/^\[\(.*\)\]$/\1/p' /usr/local/etc/imscp_panel/php-fpm.conf | grep -v '^global$' || true)
[ "$pools" = "imscp_panel" ] || die "the panel's master has pools other than imscp_panel: $pools"

log "tools checked: $checked"
