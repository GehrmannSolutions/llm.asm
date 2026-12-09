#!/bin/bash
# Builds a Zero-Android boot image for any phone whose bootloader takes an
# Android boot.img: the phone's own kernel (+ DTBs) from a dump of its boot or
# recovery partition, and an initramfs holding only /init and /llm-a64.
# Kernel offsets, page size and command line are taken from the dump itself.
#
#   ./mkbootimg.sh <device> <partition-dump.img> [out.img]
#   fastboot boot out.img          # runs from RAM, nothing is flashed
#
# <device> names devices/<device>.conf (see devices/TEMPLATE.conf).
set -euo pipefail
here="$(dirname "$(readlink -f "$0")")"
dev="${1:?usage: $0 <device> <boot-or-recovery-dump.img> [out.img]}"
src="${2:?usage: $0 <device> <boot-or-recovery-dump.img> [out.img]}"
out="${3:-$here/llm-$dev.img}"
conf="$here/devices/$dev.conf"
[ -f "$conf" ] || { echo "no $conf (copy devices/TEMPLATE.conf)"; exit 1; }
LLM_TOP=0 LLM_BOTTOM=0 DROP_CMDLINE=""
# shellcheck disable=SC1090
source "$conf"
make -C "$here" llm-a64 init >/dev/null

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
args="$(unpack_bootimg --boot_img "$src" --out "$work/src" --format mkbootimg)"
eval "set -- $args"
cmdline=""
declare -a keep=()
while [ $# -gt 0 ]; do
  case "$1" in
    --cmdline) cmdline="$2"; shift 2 ;;
    --ramdisk) shift 2 ;;                      # replaced by ours
    --os_version|--os_patch_level) shift 2 ;;
    *) keep+=("$1"); shift ;;
  esac
done
for w in $DROP_CMDLINE; do cmdline="$(echo " $cmdline " | sed "s# $w # #g")"; done
cmdline="$(echo $cmdline) llm.top=$LLM_TOP llm.bottom=$LLM_BOTTOM"

root="$work/root"
mkdir -p "$root"/{dev,proc,sys,data,config,agent}
install -m 644 "$here"/agent/*.txt "$root/agent/"
install -m 755 "$here/init" "$root/init"
install -m 755 "$here/llm-a64" "$root/llm-a64"
(cd "$root" && find . | sort | bsdtar --format newc --uid 0 --gid 0 -cf - -T - | gzip -9 > "$work/ramdisk")

mkbootimg "${keep[@]}" --ramdisk "$work/ramdisk" --cmdline "$cmdline" -o "$out"
echo "$out  ($(stat -c %s "$out") bytes)  cmdline: $cmdline"
