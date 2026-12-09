# Porting agent prompt: bring llm.asm up on a new phone (runs on the laptop)

Give this file to a coding agent (for example Claude Code) on a Linux machine
with the phone attached over USB. It is written as the agent's instructions.
The goal is a Zero-Android boot image for that phone: the phone's own Linux
kernel, plus `/init` and `llm-a64` from this directory, booted from RAM with
`fastboot boot`. The model then answers questions on the phone's screen,
typed on its touchscreen, and over USB.

---

## Your task

Bring llm.asm up on the attached phone. Detect what you can, build a device
profile, boot the image **without flashing anything**, read the phone's own
hardware report, and fix what does not work. Report what works, what does not,
and what you changed.

## Ground rules (do not break these)

1. **Never flash, wipe, format or write a partition** unless the owner says so
   for that exact command. `fastboot boot` runs from RAM; a reboot restores the
   phone. `fastboot flash`, `fastboot erase`, `dd of=/dev/block/...` and TWRP
   wipes are off limits.
2. **Read before you change.** Dump partitions to the laptop, never modify them on
   the phone. `/init` mounts userdata read-only (`ro,noload`); keep it that way.
3. **Tell the owner what to press.** You cannot press buttons. Ask for the exact
   key combination (usually Power + Volume down for fastboot) and wait.
4. **Keep it generic.** Device facts belong in `devices/<codename>.conf` or are
   detected at run time. Do not add device names to `init.S`.
5. **Prove it.** "Works" means you saw it in the USB log or the owner confirmed
   it on the screen.

## Step 1: identify the phone

With the phone in TWRP or another recovery with adb (or in Android with root):

```sh
adb shell getprop ro.product.device          # codename -> devices/<codename>.conf
adb shell getprop ro.product.model
adb shell uname -a                           # kernel version: 3.x/4.x/5.x
adb shell cat /proc/cpuinfo | grep -m1 -E 'Hardware|model name'
adb shell grep -E 'MemTotal' /proc/meminfo
adb shell cat /proc/cmdline                  # verifiedbootstate=orange -> unlocked
adb shell ls -l /dev/block/bootdevice/by-name/ /dev/block/by-name/ 2>/dev/null
adb shell ls /dev/graphics /dev/dri /sys/class/graphics 2>/dev/null
adb shell cat /proc/bus/input/devices | grep -E 'Name|Handlers'
adb shell ls /sys/class/android_usb /sys/kernel/config/usb_gadget 2>/dev/null
adb shell ls /data/local/tmp
fastboot getvar unlocked                     # in fastboot mode
```

Stop and report if the bootloader is locked: `fastboot boot` will be refused.

Decide from the answers:

| Finding | Meaning |
|---|---|
| `/dev/graphics/fb0` or `/sys/class/graphics/fb0` | supported (fbdev) |
| only `/dev/dri/card0` | DRM/KMS only: needs a dumb-buffer backend in `init.S` (not written yet) |
| `/sys/class/android_usb` | USB console through android_usb (supported) |
| configfs `usb_gadget` | USB console through configfs (supported, less tested) |
| touch device with `ABS_MT_POSITION_X` | on-screen keyboard works |
| userdata is ext4 | model can be read; f2fs needs `s_ext4` changed to try f2fs |
| `/data` encrypted (FBE/FDE) | the model must go to an unencrypted place, e.g. a separate partition or the initramfs |

## Step 2: dump a kernel

Prefer the **recovery** partition: a recovery kernel is known to drive the
display without Android. Use `boot` if recovery is missing (A/B phones).

```sh
adb shell dd if=/dev/block/bootdevice/by-name/recovery of=/data/local/tmp/recovery.img
adb pull /data/local/tmp/recovery.img devices-dumps/<codename>/
adb shell rm /data/local/tmp/recovery.img
unpack_bootimg --boot_img devices-dumps/<codename>/recovery.img --out /tmp/x --format mkbootimg
```

Keep dumps out of git (they are the vendor's binaries).

Check the kernel before you build: no `devtmpfs` is fine (`/init` creates nodes
from sysfs), but the kernel must have initramfs support and the display driver
built in.

## Step 3: put the model on the phone

```sh
make -C .. inference                         # x86 engine, only needed for `make test`
python3 ../scripts/export_gguf_qwen3.py --gguf Qwen3-0.6B-Q8_0.gguf --out qwen3-0.6b-q8_0.asmbin
adb shell mkdir -p /data/local/tmp/llmasm
adb push qwen3-0.6b-q8_0.asmbin /data/local/tmp/llmasm/
adb push llm-a64 /data/local/tmp/llmasm/
adb shell /data/local/tmp/llmasm/llm-a64 -m /data/local/tmp/llmasm/qwen3-0.6b-q8_0.asmbin -p "Hi" -n 16 -t 4
```

The last command proves the CPU path before any boot experiment.

## Step 4: device profile and image

```sh
cp devices/TEMPLATE.conf devices/<codename>.conf   # fill NAME; leave LLM_TOP/BOTTOM at 0
./mkbootimg.sh <codename> devices-dumps/<codename>/recovery.img
```

`DROP_CMDLINE` lists stock kernel arguments to remove; start with the
Android-only ones (`androidboot.selinux=...`, `buildvariant=...`,
`androidboot.verifiedbootstate=...`) only if the boot fails with them.

## Step 5: boot and read the report

Start a serial logger first, so nothing is lost (raw mode, no local echo; the
phone appears as `/dev/ttyACM0`, USB id `18d1:d00d`). On Linux, give the
logged-in user access once:

```sh
echo 'SUBSYSTEM=="tty", ATTRS{idVendor}=="18d1", ATTRS{idProduct}=="d00d", TAG+="uaccess"' \
  | sudo tee /etc/udev/rules.d/70-llmasm-phone.rules && sudo udevadm control --reload
```

Then ask the owner for fastboot mode and run `fastboot boot llm-<codename>.img`.
After about 20 s the phone prints a banner, its system prompt and the first
answer. Send `/hw` for the full report:

```
[hw] kernel: Linux version ...
[hw] display: <x> <y>  line bytes: ...
[hw] touchscreen: event<N> <name> x/y range: ...
[hw] key devices: <n>
[hw] userdata: <dev> model ok: 1
[hw] backlight: <path>
[hw] usb mode (1 android_usb, 2 configfs): <n>
```

From now on `/fastboot` (sent over USB) reboots into the bootloader, so you can
iterate without the owner's hands. `/reboot` restarts normally.

## Step 6: fix what is missing

Work through the report top to bottom. Typical problems:

| Symptom | Likely cause / fix |
|---|---|
| no `/dev/ttyACM0` | gadget path differs: check `usb_setup` against the phone's sysfs; on configfs, the UDC name |
| black screen, USB works | display needs a different flush; see `fb_flush` (`FBIOPAN_DISPLAY`; `FBIOPUT_VSCREENINFO` hung the Mi MIX) |
| stripes or noise where it should be black | pixel alpha: background must be opaque (`C_BLACK`) |
| wrong colours | channel offsets: `/hw` shows them through `fb_info` in older builds; adapt the `C_*` constants |
| text under a notch or cracked edge | `LLM_TOP` / `LLM_BOTTOM` in the profile |
| taps land on the wrong key | touch range differs from the screen or axes are swapped/mirrored; add a profile switch and handle it in `scale_coord` |
| `model ok: 0` | model path, or userdata not ext4 / encrypted |
| `[llm exit status] 11` etc. | `llm-a64` crashed: it prints `pc=`, `lr=`, `addr=`; map them with `llm-a64.dbg` (`aarch64-linux-gnu-addr2line` or `objdump -d`) |
| slow tokens | CPU governor: compare `/sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq` |

Never guess silently: add a trace line over USB (`tty_puts`) where you are not
sure, rebuild, `/fastboot`, `fastboot boot`, read the log.

## Step 7: hand over

Commit `devices/<codename>.conf` and any generic fix, with the measured
numbers (prefill/decode tok/s from the phone) and a photo or description of the
screen confirmed by the owner. Add the phone to the device table in
`README.md`.
