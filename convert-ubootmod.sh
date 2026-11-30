#!/usr/bin/env bash
# Cudy WR3000S v1: bootloader migration and recovery on a Linux PC.
set -euo pipefail
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
resume=""
if [[ "${1:-}" == --resume ]]; then
 [[ $# -eq 2 ]] || die "Usage: $0 --resume BACKUP_DIRECTORY"
 resume=$(realpath "$2")
 shift 2
fi
host="${1:-192.168.1.1}"
[[ "$host" == 192.168.1.1 ]] || die "Recovery workflow requires 192.168.1.1"
iface="${2:-enp10s0}"
[[ "$iface" =~ ^[a-zA-Z0-9_.-]+$ ]] || die "Invalid interface"
[[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Use router IPv4"
for cmd in ssh curl sha256sum awk stat; do command -v "$cmd" >/dev/null || die "Missing $cmd"; done
version=25.12.6
base="https://downloads.openwrt.org/releases/$version/targets/mediatek/filogic"
prefix="openwrt-$version-mediatek-filogic-cudy_wr3000s-v1-ubootmod"
remote="root@$host"
if [[ -n "$resume" ]]; then
 dest="$resume"
 [[ -f "$dest/backup.sha256" ]] || die "Backup manifest missing"
 (cd "$dest"; sha256sum -c backup.sha256)
else
 dest=$(mktemp -d "$PWD/wr3000s-$(date +%Y%m%d-%H%M%S).XXXXXX")
echo "Working directory: $dest"
board=$(ssh "$remote" 'cat /tmp/sysinfo/board_name')
case "$board" in
 cudy,wr3000s-v1) ;;
 cudy,wr3000s-v1-ubootmod) echo "Already U-Boot layout; no conversion needed"; exit 0 ;;
 *) die "Unsupported board: $board" ;;
esac
ssh "$remote" 'cat /proc/mtd' > "$dest/mtd.txt"
expected='BL2:00100000 u-boot-env:00080000 Factory:00200000 bdinfo:00040000 FIP:00200000 ubi:04000000'
for pair in $expected; do
 name=${pair%:*}; size=${pair#*:}
 awk -v n="\"$name\"" -v s="$size" '$4==n && $2==s && $3=="00020000"{ok++} END{exit(ok!=1)}' "$dest/mtd.txt" || die "Unexpected partition: $name"
done
read -r -p 'Full backup including UBI? [y/N] ' answer
parts='BL2 u-boot-env Factory bdinfo FIP'
case "$answer" in y|Y) parts="$parts ubi";; esac
for name in $parts; do
 dev=$(awk -v n="\"$name\"" '$4==n{sub(/:$/,"",$1);print $1}' "$dest/mtd.txt")
 size=$(awk -v n="\"$name\"" '$4==n{print $2}' "$dest/mtd.txt")
 echo "Backing up $name"
 ssh "$remote" "dd if=/dev/$dev bs=131072" > "$dest/$name.bin"
 [[ $(stat -c %s "$dest/$name.bin") -eq $((16#$size)) ]] || die "Incomplete backup $name"
done
(cd "$dest"; sha256sum ./*.bin > backup.sha256)
fetch(){
 local suffix=$1 hash=$2 file="$prefix-$1"
 curl -fL --retry 2 --connect-timeout 15 --max-time 300 "$base/$file" -o "$dest/$file"
 printf '%s  %s\n' "$hash" "$dest/$file" | sha256sum -c -
}
fetch bl31-uboot.fip a3ae513f301adbb19f0a2563cda2916cfb4bfac3cd46d6da0d6841dbb047bbbd
fetch preloader.bin 524f588dabb7c23dcecf148e793721ad4e451041acf124694486312e86ada472
fetch initramfs-recovery.itb e9b85fbd67275add1ea66a4fdc4745c8a2562a9ddffc609d66c08de804c2550c
fetch squashfs-sysupgrade.itb f1fdb0f2fcafc9c82ac7c8d7f51ca6c8f5c04d552e686293cb42ba0721ca16ec
echo "Preparation complete: $dest"
(cd "$dest"; sha256sum -c backup.sha256)
[[ $(ssh "$remote" ' . /etc/openwrt_release; echo "$DISTRIB_RELEASE"') == 25.12.6 ]] || die "Install official stock OpenWrt 25.12.6 first"


# Prepare recovery BEFORE any destructive operation.
for cmd in dnsmasq curl ip sudo scp nmcli; do command -v "$cmd" >/dev/null || die "Missing $cmd (Fedora: sudo dnf install dnsmasq curl)"; done
curl --version | grep -E "^Protocols:.*[[:space:]]tftp([[:space:]]|$)" >/dev/null || die "curl lacks TFTP support"
sudo -v
ip -4 route get "$host" | grep -Fq "dev $iface " || die "Router is not reachable via $iface"
tftp_ip=192.168.1.254
tftp_name=openwrt-mediatek-filogic-cudy_wr3000s-v1-ubootmod-initramfs-recovery.itb
tftp_root=$(mktemp -d /tmp/cudy-tftp.XXXXXX)
chmod 755 "$tftp_root"
cp "$dest/$prefix-initramfs-recovery.itb" "$tftp_root/$tftp_name"
chmod 644 "$tftp_root/$tftp_name"
added=0
fw_added=0
zone=''
cleanup(){
 if [[ -f "$tftp_root/server.pid" ]]; then sudo kill "$(cat "$tftp_root/server.pid")" 2>/dev/null || :; fi
 if [[ "$fw_added" == 1 ]]; then sudo firewall-cmd --zone="$zone" --remove-service=tftp || :; fi
 if [[ "$added" == 1 ]]; then sudo nmcli connection modify uuid "$nm_uuid" -ipv4.addresses "$tftp_ip/24" || :; sudo nmcli device reapply "$iface" || :; fi
 rm -rf "$tftp_root"
}
trap cleanup EXIT
if ! ip -4 addr show dev "$iface" | grep -Fq "inet $tftp_ip/"; then
 nm_uuid=$(nmcli -g GENERAL.CON-UUID device show "$iface")
 [[ -n "$nm_uuid" && "$nm_uuid" != "--" ]] || die "Active NetworkManager profile required"
 sudo nmcli connection modify uuid "$nm_uuid" +ipv4.addresses "$tftp_ip/24"
 added=1
 sudo nmcli device reapply "$iface"
fi
if command -v firewall-cmd >/dev/null && sudo firewall-cmd --state >/dev/null 2>&1; then
 zone=$(sudo firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null || :)
 [[ -n "$zone" && "$zone" != "no zone" ]] || zone=$(sudo firewall-cmd --get-default-zone)
 if ! sudo firewall-cmd --zone="$zone" --query-service=tftp >/dev/null; then
  sudo firewall-cmd --zone="$zone" --add-service=tftp
  fw_added=1
 fi
fi
sudo dnsmasq --conf-file=/dev/null --port=0 --interface="$iface" --listen-address="$tftp_ip" --bind-interfaces --enable-tftp --tftp-root="$tftp_root" --pid-file="$tftp_root/server.pid" --log-facility="$tftp_root/tftp.log"
curl --fail --show-error --connect-timeout 10 --max-time 120 --output "$dest/recovery-test.itb" "tftp://$tftp_ip/$tftp_name"
printf '%s  %s\n' e9b85fbd67275add1ea66a4fdc4745c8a2562a9ddffc609d66c08de804c2550c "$dest/recovery-test.itb" | sha256sum -c -
rm -f "$dest/recovery-test.itb"
echo "TFTP local transfer verified. Keep this terminal open until recovery finishes."
ssh "$remote" 'apk update && apk add kmod-mtd-rw'
for suffix in preloader.bin bl31-uboot.fip; do
 scp -O "$dest/$prefix-$suffix" "$remote:/tmp/$suffix"
done
read -r -p 'Type FLASH-WR3000S-V1 to replace BL2/FIP (risk of brick): ' answer
[[ "$answer" == FLASH-WR3000S-V1 ]] || die "Cancelled"
ssh "$remote" 'set -eu
[ "$(cat /tmp/sysinfo/board_name)" = cudy,wr3000s-v1 ]
[ "$(cat /sys/class/mtd/mtd0/name)" = BL2 ]
[ "$(cat /sys/class/mtd/mtd4/name)" = FIP ]
printf "%s  %s\n" 524f588dabb7c23dcecf148e793721ad4e451041acf124694486312e86ada472 /tmp/preloader.bin a3ae513f301adbb19f0a2563cda2916cfb4bfac3cd46d6da0d6841dbb047bbbd /tmp/bl31-uboot.fip | sha256sum -c -
if [ $(( $(cat /sys/class/mtd/mtd0/flags) & 0x400 )) -eq 0 ]; then insmod mtd-rw i_want_a_brick=1; fi
for dev in mtd0 mtd4; do
 flags=$(cat /sys/class/mtd/$dev/flags)
 [ $((flags & 0x400)) -ne 0 ]
done
mtd -e BL2 write /tmp/preloader.bin BL2
mtd -e FIP write /tmp/bl31-uboot.fip FIP
sync
echo "FLASH SUCCESS"'
echo "Cold power cycle router now. TFTP remains running."
read -r -p "Press Enter after recovery has booted. "
fi
# Separate host key file for RAM recovery; do not change normal known_hosts.
recover=(ssh -o ConnectTimeout=10 -o UserKnownHostsFile="$dest/recovery-known_hosts" -o StrictHostKeyChecking=accept-new "$remote")
for i in {1..30}; do
 if "${recover[@]}" 'test "$(cat /tmp/sysinfo/board_name)" = cudy,wr3000s-v1-ubootmod' ; then break; fi
 sleep 2
done
"${recover[@]}" 'set -eu; test "$(cat /tmp/sysinfo/board_name)" = cudy,wr3000s-v1-ubootmod; grep -Eq "^mtd5: 07a40000 00020000 \"ubi\"$" /proc/mtd; awk '"'"'$2=="/" && ($3=="rootfs" || $3=="ramfs" || $3=="tmpfs"){ram=1} $2=="/" && ($3=="overlay" || $3=="overlayfs" || $3=="squashfs"){bad=1} $2=="/rom" || $2=="/overlay"{bad=1} END{exit !(ram && !bad)}'"'"' /proc/mounts; for x in ubidetach ubiformat ubiattach ubimkvol sysupgrade; do command -v "$x"; done'
printf '%s  %s\n' f1fdb0f2fcafc9c82ac7c8d7f51ca6c8f5c04d552e686293cb42ba0721ca16ec "$dest/$prefix-squashfs-sysupgrade.itb" | sha256sum -c -
scp -O -o UserKnownHostsFile="$dest/recovery-known_hosts" -o StrictHostKeyChecking=accept-new "$dest/$prefix-squashfs-sysupgrade.itb" "$remote:/tmp/final.itb"
"${recover[@]}" 'printf "%s  %s\n" f1fdb0f2fcafc9c82ac7c8d7f51ca6c8f5c04d552e686293cb42ba0721ca16ec /tmp/final.itb | sha256sum -c - && sysupgrade -T /tmp/final.itb'
read -r -p 'Type FORMAT-UBI to erase old firmware and install new layout: ' answer
[[ "$answer" == FORMAT-UBI ]] || die "Cancelled; router remains in recovery"
"${recover[@]}" 'set -eu
if [ -e /sys/class/ubi/ubi0/mtd_num ]; then
 [ "$(cat /sys/class/ubi/ubi0/mtd_num)" = 5 ]
 ubidetach -p /dev/mtd5
fi
ubiformat /dev/mtd5 -y
ubiattach -p /dev/mtd5
ubimkvol /dev/ubi0 -n 0 -N ubootenv -s 128KiB
ubimkvol /dev/ubi0 -n 1 -N ubootenv2 -s 128KiB
sync
echo UBI_READY'
# Upgrade may terminate SSH/ubus before returning a status. Never retry blindly.
upgrade_rc=0
"${recover[@]}" 'sysupgrade -n /tmp/final.itb' || upgrade_rc=$?
echo "sysupgrade SSH exit: $upgrade_rc; verifying installed system"
# Fresh host keys are expected on the directly connected router.
final=(ssh -o ConnectTimeout=5 -o BatchMode=yes -o UserKnownHostsFile="$dest/final-known_hosts" -o StrictHostKeyChecking=accept-new "$remote")
verified=0
for i in {1..60}; do
 if "${final[@]}" 'set -eu
 test "$(cat /tmp/sysinfo/board_name)" = cudy,wr3000s-v1-ubootmod
 . /etc/openwrt_release
 test "$DISTRIB_RELEASE" = 25.12.6
 grep -Eq "^mtd5: 07a40000 00020000 \"ubi\"$" /proc/mtd
 grep -q " /overlay " /proc/mounts
 for name in ubootenv ubootenv2 fit rootfs_data; do
  found=0
  for f in /sys/class/ubi/ubi0_*/name; do
   [ -f "$f" ] && [ "$(cat "$f")" = "$name" ] && found=1
  done
  [ "$found" = 1 ] || exit 1
 done
 df -h /overlay
 ubinfo -a' > "$dest/final-verification.log" 2>&1; then
  verified=1; break
 fi
 sleep 3
done
cat "$dest/final-verification.log"
[[ "$verified" == 1 ]] || die "Final boot not verified; inspect router manually. Do not repeat bootloader flash."
echo "SUCCESS: OpenWrt 25.12.6 U-Boot layout verified. Backups: $dest"
echo "Run setup-openwrt.sh separately."
