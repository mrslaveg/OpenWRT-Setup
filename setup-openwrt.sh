#!/bin/sh
# Initial setup for freshly flashed OpenWrt (apk).
set -eu
umask 077
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '\n== %s ==\n' "$*"; }
[ "$(id -u)" = 0 ] || die "Run as root"
command -v apk >/dev/null || die "OpenWrt with apk required"
work=$(mktemp -d /tmp/openwrt-setup.XXXXXX)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

log "Пакеты и русский язык"
apk update
apk add luci-i18n-base-ru luci-ssl curl ca-bundle
uci set luci.main.lang=ru
uci commit luci

log "Москва и NTP"
uci set system.@system[0].zonename='Europe/Moscow'
uci set system.@system[0].timezone='MSK-3'
uci -q delete system.ntp.server || :
for host in ntp1.vniiftri.ru ntp2.vniiftri.ru 0.ru.pool.ntp.org 1.ru.pool.ntp.org; do
    uci add_list system.ntp.server="$host"
done
uci set system.ntp.enabled=1
uci set system.ntp.enable_server=0
uci set system.ntp.use_dhcp=0
uci commit system
/etc/init.d/system reload
/etc/init.d/sysntpd enable
/etc/init.d/sysntpd restart

log "Пароль администратора OpenWrt"
passwd root </dev/tty >/dev/tty

log "Удалённое управление LuCI (HTTPS TCP/7777)"
remote_ok=0
setup_remote() {
    # Close our WAN rule first, including on a repeat run.
    uci set firewall.setup_luci=rule || return 1
    uci set firewall.setup_luci.enabled=0 || return 1
    uci commit firewall || return 1
    /etc/init.d/firewall reload || return 1
    if ! uci -q get uhttpd.main.listen_https | tr ' ' '\n' | grep -Fxq '0.0.0.0:7777'; then
        uci add_list uhttpd.main.listen_https='0.0.0.0:7777' || return 1
    fi
    uci commit uhttpd || return 1
    /etc/init.d/uhttpd restart || return 1
    # uhttpd may generate its self-signed certificate asynchronously.
    # -k is used only for this local loopback TLS readiness probe.
    attempt=0
    until curl -ksS --noproxy '*' --connect-timeout 2 --max-time 3 \
        -o /dev/null https://127.0.0.1:7777/cgi-bin/luci/ 2>/dev/null; do
        attempt=$((attempt+1))
        [ "$attempt" -lt 30 ] || return 1
        sleep 1
    done
    uci set firewall.setup_luci.name='Remote LuCI HTTPS' || return 1
    uci set firewall.setup_luci.src=wan || return 1
    uci set firewall.setup_luci.proto=tcp || return 1
    uci set firewall.setup_luci.dest_port=7777 || return 1
    uci set firewall.setup_luci.family=ipv4 || return 1
    uci set firewall.setup_luci.target=ACCEPT || return 1
    uci set firewall.setup_luci.enabled=1 || return 1
    uci commit firewall || return 1
    /etc/init.d/firewall reload || return 1
}
if setup_remote; then
    remote_ok=1
    printf 'HTTPS 7777: OK\n'
else
    printf 'WARNING: HTTPS 7777 failed; WAN access disabled. Continuing setup.\n' >&2
    uci set firewall.setup_luci.enabled=0
    uci commit firewall
    /etc/init.d/firewall reload || die "Cannot safely disable WAN access"
    uci show uhttpd
    netstat -lntp || :
    ls -l /etc/uhttpd.* 2>/dev/null || :
    logread | grep -Ei 'uhttpd|certificate|tls' | tail -30 || :
fi

log "SSClash-Go"
base=https://raw.githubusercontent.com/zerolabnet/SSClash-Go/main/packaging/openwrt
# Scripts and release metadata are retrieved only from official hosts.
curl -fSL --connect-timeout 10 --max-time 90 "$base/install-openwrt.sh" -o "$work/upstream.sh"
mkdir -p "$work/etc/init.d"
curl -fSL --connect-timeout 10 --max-time 90 "$base/etc/init.d/ssclash" -o "$work/etc/init.d/ssclash"
sh -n "$work/etc/init.d/ssclash"

# Extend the upstream download function only for release assets.
# API metadata remains official; the upstream verifies both binary digests.
cat > "$work/fetch-function" <<'FETCH'
github_get_once() (
    url="$1"
    out="${2:-}"
    max="${GITHUB_GET_MAX_TIME:-120}"
    tmp=$(mktemp) || exit 1
    trap 'rm -f "$tmp"' EXIT
    case "$url" in
        https://github.com/*/releases/download/*)
            mirrors='https://gh-proxy.com/ https://ghfast.top/ https://ghproxy.net/' ;;
        *) mirrors='' ;;
    esac
    for prefix in direct $mirrors; do
        [ "$prefix" != direct ] || prefix=''
        printf '[download] %s%s\n' "$prefix" "$url" >&2
        if curl -fL --progress-bar --show-error --connect-timeout 10 --speed-limit 1024 --speed-time 15 --max-time "$max" -o "$tmp" "$prefix$url" && [ -s "$tmp" ]; then
            if [ -n "$out" ]; then cp "$tmp" "$out"; else cat "$tmp"; fi
            exit $?
        fi
        printf '[download] Failed: %s%s; trying next source\n' "$prefix" "$url" >&2
        printf 'Download failed or stalled: %s%s\n' "$prefix" "$url" > "$FETCH_ERR"
        rm -f "$tmp"
    done
    exit 1
)
FETCH
# Fail closed if the upstream changes the expected function layout.
awk -v replacement="$work/fetch-function" '
    /^github_get_once\(\) \{$/ {
        count++
        while ((getline line < replacement) > 0) print line
        close(replacement)
        skip=1; next
    }
    skip && /^}$/ {skip=0; next}
    !skip && /^prompt_tls_self_signed\(\) \{$/ {
        tls_count++; print; print "    return 0 # Local SSClash UI uses HTTP"; next
    }
    !skip {print}
    END {if(count != 1 || tls_count != 1 || skip) exit 1}
' "$work/upstream.sh" > "$work/install.sh" || die "Upstream installer layout changed"
sh -n "$work/install.sh"
LAN_IP=$(uci get network.lan.ipaddr | cut -d/ -f1)
[ -n "$LAN_IP" ] || die "No LAN IPv4"
sh "$work/install.sh" --bind "$LAN_IP" --port 9091 --kernel=mihomo-stable
[ -x /opt/clash/bin/ssclash ] && [ -x /opt/clash/bin/clash ] && [ -x /etc/init.d/ssclash ] ||
    die "SSClash installation incomplete"

log "Настройки SSClash-Go"
settings=/opt/clash/.ssclash/settings
i=0
while [ ! -s "$settings" ] && [ "$i" -lt 20 ]; do sleep 1; i=$((i+1)); done
/etc/init.d/ssclash stop
[ -s "$settings" ] || die "SSClash settings not created"
cp -p "$settings" "$work/settings.backup"
set_option() {
    if grep -q "^$1=" "$settings"; then
        sed -i "s/^$1=.*/$1=$2/" "$settings"
    else
        printf '%s=%s\n' "$1" "$2" >> "$settings"
    fi
}
set_option BLOCK_QUIC true
set_option BLOCK_IPV6_FORWARD true
set_option PROXY_ROUTER_TRAFFIC false
set_option BLOCK_KILL_SWITCH false
set_option USE_TMPFS_RULES true
set_option ENABLE_HWID true
set_option AUTO_UPDATE_SUBSCRIPTION true
set_option REMOTE_CONFIG_AUTO true
log "Пароль SSClash-Go (отдельный ввод)"
/opt/clash/bin/ssclash setpass </dev/tty >/dev/tty
/etc/init.d/ssclash enable
/etc/init.d/ssclash start

log "Пункт меню SSClash-Go в LuCI"
mkdir -p /usr/share/luci/menu.d /www/luci-static/resources/view
cat > /usr/share/luci/menu.d/setup-ssclash.json <<'JSON'
{
  "admin/services/setup-ssclash": {
    "title": "SSClash-Go",
    "order": 90,
    "action": { "type": "view", "path": "setup-ssclash" }
  }
}
JSON
cat > /www/luci-static/resources/view/setup-ssclash.js <<JS
'use strict';
'require view';
return view.extend({
    render: function() {
        return E('div', {}, [
            E('h2', {}, 'SSClash-Go'),
            E('a', { 'class': 'btn cbi-button cbi-button-action',
                     'href': 'http://$LAN_IP:9091/',
                     'target': '_blank', 'rel': 'noopener noreferrer' },
              'Открыть SSClash-Go')
        ]);
    },
    handleSave: null,
    handleSaveApply: null,
    handleReset: null
});
JS
rm -f /tmp/luci-indexcache
rm -rf /tmp/luci-modulecache

log "Wi-Fi: регион RU, штатные SSID и пароли"
for radio in $(uci show wireless | sed -n 's/^wireless\.\([^=]*\)=wifi-device$/\1/p'); do
    uci set "wireless.$radio.country=RU"
    uci set "wireless.$radio.disabled=0"
done
for iface in $(uci show wireless | sed -n 's/^wireless\.\([^=]*\)=wifi-iface$/\1/p'); do
    uci set "wireless.$iface.disabled=0"
    if [ "$(uci -q get "wireless.$iface.encryption" || :)" = none ] ||
       [ -z "$(uci -q get "wireless.$iface.encryption" || :)" ]; then
        printf 'WARNING: %s is an open Wi-Fi network; set a password on site.\n' "$iface" >&2
    fi
done
uci commit wireless
wifi reload

log "Готово"
printf 'LuCI: https://%s/\nSSClash-Go: http://%s:9091/\n' "$LAN_IP" "$LAN_IP"
if [ "$remote_ok" = 1 ]; then
    printf 'Удалённый LuCI: https://WAN-IP:7777/\n'
else
    printf 'Удалённый LuCI: не настроен (ошибка HTTPS).\n'
fi
printf 'Добавьте конфигурацию и нажмите Start в SSClash-Go.\n'
