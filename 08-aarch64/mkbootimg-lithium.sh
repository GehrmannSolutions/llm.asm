#!/bin/bash
# Builds a Zero-Android boot image for the Xiaomi Mi MIX (lithium):
# the phone's own kernel (Image.gz + appended DTBs, taken from a dump of its
# boot or recovery partition) plus an initramfs holding only /init and
# /llm-a64. Try it without flashing:
#
#   adb reboot bootloader
#   fastboot boot llm-lithium.img
#
# The model and an optional prompt.txt must be in /data/local/tmp/llmasm/.
# /init mounts userdata read-only; any volume or power key reboots the phone.
#
# Usage: ./mkbootimg-lithium.sh <partition-dump.img> [out.img]
set -euo pipefail
here="$(dirname "$(readlink -f "$0")")"
src="${1:?usage: $0 <boot-or-recovery-dump.img> [out.img]}"
out="${2:-$here/llm-lithium.img}"
make -C "$here" llm-a64 init >/dev/null

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unpack_bootimg --boot_img "$src" --out "$work/src" >/dev/null

root="$work/root"
mkdir -p "$root"/{dev,proc,sys,data}
install -m 755 "$here/init" "$root/init"
install -m 755 "$here/llm-a64" "$root/llm-a64"
(cd "$root" && find . | sort | bsdtar --format newc --uid 0 --gid 0 -cf - -T - | gzip -9 > "$work/ramdisk")

# Kernel command line of the stock image, minus Android-only switches.
cmdline='console=ttyHSL0,115200,n8 androidboot.hardware=qcom user_debug=31 msm_rtb.filter=0x237 ehci-hcd.park=3 lpm_levels.sleep_disabled=1 cma=32M@0-0xffffffff'
mkbootimg --header_version 0 --kernel "$work/src/kernel" --ramdisk "$work/ramdisk" \
  --pagesize 4096 --base 0 --kernel_offset 0x80008000 --ramdisk_offset 0x81000000 \
  --second_offset 0x80f00000 --tags_offset 0x80000100 --cmdline "$cmdline" -o "$out"
ls -la "$out"
