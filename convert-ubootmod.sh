#!/usr/bin/env bash
# Cudy WR3000S v1: non-destructive migration preparation on a Linux PC.
set -euo pipefail
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
host="${1:-192.168.1.1}"
[[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Use router IPv4"
for cmd in ssh curl sha256sum awk stat; do command -v "$cmd" >/dev/null || die "Missing $cmd"; done
version=25.12.6
base="https://downloads.openwrt.org/releases/$version/targets/mediatek/filogic"
prefix="openwrt-$version-mediatek-filogic-cudy_wr3000s-v1-ubootmod"
dest=$(mktemp -d "$PWD/wr3000s-$(date +%Y%m%d-%H%M%S).XXXXXX")
echo "Working directory: $dest"
remote="root@$host"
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
echo "No flash writes performed. Bootloader migration is not implemented yet."
