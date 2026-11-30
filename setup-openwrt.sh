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

log "SSClash-Go: собственная установка"
apk add kmod-nft-tproxy kmod-tun ca-bundle wget-ssl
. /etc/openwrt_release
case "${DISTRIB_ARCH:-}" in
    aarch64_*) arch=arm64 ;;
    x86_64) arch=amd64 ;;
    arm_*cortex-a*|arm_*neon-vfp*) arch=armv7 ;;
    arm_*neon*|arm_*vfp*) arch=armv6 ;;
    arm_*) arch=armv5 ;;
    mipsel_*hardfloat*) arch=mipsle-hardfloat ;;
    mipsel_*) arch=mipsle-softfloat ;;
    mips_*hardfloat*) arch=mips-hardfloat ;;
    mips_*) arch=mips-softfloat ;;
    *) die "Unsupported architecture: ${DISTRIB_ARCH:-unknown}" ;;
esac
LAN_IP=$(uci get network.lan.ipaddr | cut -d/ -f1)
case "$LAN_IP" in ''|*[!0-9.]*) die "No single LAN IPv4" ;; esac
bin=/opt/clash/bin
mkdir -p "$bin"
stage="$bin/.setup-stage"
mkdir "$stage" 2>/dev/null || die "Staging directory exists: $stage (remove only after confirming no installer is running)"
trap 'rm -rf "$stage" "$work"' EXIT
journal=/opt/clash/setup-install.log
checkpoint() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$journal"
    printf '%s\n' "$*"
    sync
}
release() {
    curl -fsSL --connect-timeout 10 --max-time 60 \
        "https://api.github.com/repos/$1/releases/latest" -o "$work/release.json"
    jsonfilter -i "$work/release.json" -e '@.tag_name'
}
download_asset() (
    repository="$1"; tag="$2"; asset="$3"; output="$4"
    digest=$(jsonfilter -i "$work/release.json" -e "@.assets[@.name=\"$asset\"].digest")
    case "$digest" in sha256:*) digest=${digest#sha256:} ;; *) exit 1 ;; esac
    case "$digest" in *[!0-9a-fA-F]*) exit 1 ;; esac
    [ "${#digest}" -eq 64 ] || exit 1
    url="https://github.com/$repository/releases/download/$tag/$asset"
    for prefix in direct https://gh-proxy.com/ https://ghfast.top/ https://ghproxy.net/; do
        [ "$prefix" != direct ] || prefix=''
        rm -f "$output"
        printf '[download] %s%s\n' "$prefix" "$url"
        if curl -fL --progress-bar --show-error --connect-timeout 10 \
            --speed-limit 1024 --speed-time 15 --max-time 300 \
            -o "$output" "$prefix$url" &&
            printf '%s  %s\n' "$digest" "$output" | sha256sum -c -; then
            exit 0
        fi
        printf 'Download or SHA-256 failed; trying next source\n' >&2
    done
    rm -f "$output"
    exit 1
)
command -v jsonfilter >/dev/null || die "jsonfilter missing"
checkpoint "Architecture: $arch; fetching SSClash release"
ss_tag=$(release zerolabnet/SSClash-Go) || die "SSClash API failed"
case "$ss_tag" in v[0-9]*) ;; *) die "Invalid SSClash tag" ;; esac
checkpoint "Downloading SSClash $ss_tag to flash"
download_asset zerolabnet/SSClash-Go "$ss_tag" "ssclash-linux-$arch" "$stage/ssclash" || die "SSClash download failed"
chmod 755 "$stage/ssclash"
"$stage/ssclash" version || die "SSClash binary failed"
checkpoint "SSClash verified; fetching Mihomo stable"
mi_tag=$(release MetaCubeX/mihomo) || die "Mihomo API failed"
case "$mi_tag" in v[0-9]*) ;; *) die "Invalid Mihomo tag" ;; esac
mi_arch="$arch"
[ "$arch" != amd64 ] || mi_arch=amd64-compatible
checkpoint "Downloading Mihomo $mi_tag to flash"
download_asset MetaCubeX/mihomo "$mi_tag" "mihomo-linux-$mi_arch-$mi_tag.gz" "$stage/mihomo.gz" || die "Mihomo download failed"
checkpoint "Extracting Mihomo to flash"
gunzip -c "$stage/mihomo.gz" > "$stage/clash" || die "Mihomo extraction failed"
rm -f "$stage/mihomo.gz"
chmod 755 "$stage/clash"
checkpoint "Testing Mihomo binary"
"$stage/clash" -v || die "Mihomo binary failed"
checkpoint "Downloading official init service"
curl -fsSL --connect-timeout 10 --max-time 60 \
    "https://raw.githubusercontent.com/zerolabnet/SSClash-Go/$ss_tag/packaging/openwrt/etc/init.d/ssclash" \
    -o "$work/init"
sed -i "s|^[[:space:]]*# procd_set_param env SSCLASH_ADDR=.*|    procd_set_param env SSCLASH_ADDR=\"$LAN_IP:9091\"|" "$work/init"
grep -Fq "SSCLASH_ADDR=\"$LAN_IP:9091\"" "$work/init" || die "Cannot configure service address"
sh -n "$work/init"
checkpoint "Installing verified binaries"
if [ -x /etc/init.d/ssclash ]; then
    /etc/init.d/ssclash stop
fi
mv -f "$stage/ssclash" "$bin/ssclash"
mv -f "$stage/clash" "$bin/clash"
mkdir -p /opt/clash/.ssclash /opt/clash/local-rules /opt/clash/rule-providers /opt/clash/proxy-providers /opt/clash/subscriptions /opt/clash/ui
cp "$work/init" /etc/init.d/ssclash
chmod 755 /etc/init.d/ssclash
sync
"$bin/ssclash" version
"$bin/clash" -v
checkpoint "Binaries installed; starting service"
/etc/init.d/ssclash start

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
set_option ENABLE_DNS_UPSTREAM true
set_option ENABLE_DNS_REDIRECT false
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
  "admin/setup-ssclash": {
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
chmod 644 /usr/share/luci/menu.d/setup-ssclash.json /www/luci-static/resources/view/setup-ssclash.js
rm -f /tmp/luci-indexcache*
rm -rf /tmp/luci-modulecache
/etc/init.d/rpcd restart
/etc/init.d/uhttpd restart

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
