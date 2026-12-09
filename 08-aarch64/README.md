# 08-aarch64: llm.asm on ARM64 phones

A native AArch64 port of the Qwen3 CPU engine for Android phones and other
ARM64 Linux devices. One assembly file ([`llm.S`](llm.S)), no libc, a static
7 KB binary that talks to the kernel through syscalls only.

It reads the same `.asmbin` v2 files as [`01-qwen3-inference`](../01-qwen3-inference/)
and produces **byte-identical greedy output** to the x86-64 engine
(`make test`).

## Measured on a Xiaomi Mi MIX (2016)

Snapdragon 821 (4x Kryo, ARMv8.0-A: no SDOT, no FP16 arithmetic), 6 GB RAM,
Android 7 recovery kernel 3.18. `Qwen3-0.6B` Q8_0, prompt `What is 17 * 23?`:

| Engine | Threads | Prefill | Decode |
|---|---:|---:|---:|
| x86-64 `asm-llm` under `qemu-x86_64` user mode | 1 | 0.24 tok/s | 0.14 tok/s |
| **`llm-a64` native** | 1 | 8.64 tok/s | 7.00 tok/s |
| **`llm-a64` native** | 2 | 14.72 tok/s | 10.69 tok/s |
| **`llm-a64` native** | 4 | 18.53 tok/s | **14.13 tok/s** |

Output is identical for every thread count: each matrix row is computed by
exactly one thread in a fixed order.

## Zero-Android boot image (any phone, tested on the Mi MIX)

[`init.S`](init.S) is PID 1 on the phone's own Linux kernel, with no Android
userspace at all. It hard-codes nothing about the device; at boot it finds:

| Part | How it is found |
|---|---|
| display | `/sys/class/graphics/fb0` (fbdev), mode and stride from the driver |
| touchscreen | the input device with `ABS_MT_POSITION_X/Y`; ranges via `EVIOCGABS` |
| keys | every other input device; `KEY_POWER` reboots |
| userdata | the block device whose `uevent` has `PARTNAME=userdata`, mounted read-only (`ext4 ro,noload`) |
| backlight | `/sys/class/leds/lcd-backlight` or the first `/sys/class/backlight/*` |
| USB console | `android_usb` (older kernels) or configfs, one CDC-ACM port: `/dev/ttyACM0` on the host |
| CPU, RAM, SoC, model | `/sys/devices/system/cpu/possible`, `/proc/meminfo`, `/proc/cpuinfo`, device tree |

The screen shows a console, an input line and a 5-row on-screen keyboard.
Questions come from the touchscreen or, one per line, from USB. The detected
hardware becomes the model's system prompt (`llm-a64 -s`). USB commands:
`/hw` (hardware report), `/fastboot`, `/reboot`.

What cannot be detected lives in a small profile, [`devices/<codename>.conf`](devices/):
unusable rows at the screen edges and kernel arguments to drop.
[`mkbootimg.sh`](mkbootimg.sh) takes kernel, offsets and command line from a dump
of the phone's own boot or recovery partition:

```sh
./mkbootimg.sh lithium recovery.img     # -> llm-lithium.img
fastboot boot llm-lithium.img           # from RAM, nothing is flashed
```

**The phone manages itself.** The model runs as an agent: [`agent/system.txt`](agent/system.txt)
gives it three tools in Qwen3's native format (`list_dir`, `read_file`, `write_file`),
and at boot it gets the exploration task in [`agent/init.txt`](agent/init.txt). `/init`
executes every `<tool_call>` and answers with `<tool_response>` until the model replies
without one; every later question goes through the same loop, so the model can also
change settings when asked. It may read and write anything except battery, charging and
thermal protection (fire risk). [`tools/agent-proto.py`](tools/agent-proto.py) runs the
same loop from a laptop over adb, for prompt work. First boot on the Mi MIX:

```
  [tool] read_file /proc/cpuinfo
  [tool] read_file /proc/meminfo
  [tool] list_dir /sys/class/power_supply
  [tool] list_dir /sys/class/graphics
  [tool] list_dir /sys/class/input
CPU: Qualcomm Technologies, Inc MSM8996pro
Memory: 5850468 kB
Battery: unknown
```

**New phone?** [`PORTING_AGENT_PROMPT.md`](PORTING_AGENT_PROMPT.md) is the porting prompt for a laptop-side agent: hand it to a
coding agent with the phone attached, and it walks through identification,
kernel dump, profile, boot, the `/hw` report and the usual fixes.

| Device | Codename | SoC | Kernel | Status | Decode |
|---|---|---|---|---|---|
| Xiaomi Mi MIX | `lithium` | MSM8996 Pro | 3.18 | display, touch keyboard, USB chat | 10.3–17.8 tok/s |

```
[hw] display: 1080 2040  line bytes: 4352
[hw] touchscreen: event2 ft5x46 x/y range: 0 1080 0 2040
[hw] key devices: 2
[hw] userdata: sda15 model ok: 1
[hw] backlight: /sys/class/leds/lcd-backlight/brightness
[hw] usb mode (1 android_usb, 2 configfs): 1

> hello my name is marius. i am a human.        <- typed on the touch keyboard
```

## Build and run

```sh
cd 08-aarch64
make                      # cross-assembles with aarch64-linux-gnu-binutils on x86-64
make test                 # parity vs ../build/asm-llm (needs qemu-aarch64 on x86-64)

# Model: see 01-qwen3-inference (export_gguf_qwen3.py -> qwen3-0.6b-q8_0.asmbin)
adb push llm-a64 models/qwen3-0.6b-q8_0.asmbin /data/local/tmp/
adb shell /data/local/tmp/llm-a64 -m /data/local/tmp/qwen3-0.6b-q8_0.asmbin \
    -p "What is 17 * 23?" -n 64 -t 4
```

Options: `-m model`, `-p prompt` or `--chat`, `-s system`, `-n max_new_tokens` (64), `-t threads` (1..8),
`-c context` (2048, capped by the model), `--think` (Qwen3 reasoning on).
`--chat` keeps the model loaded: one stdin line per user turn, the answer on
stdout ended by a `0x1e` byte; the KV cache and the prefilled system prompt
survive between turns (when the context fills up, the history is dropped and the
system prefix kept). Decoding is greedy. The prompt goes through byte-level BPE without the
`--pretok` splitting of the x86 engine, matching `asm-llm` without `--pretok`.

## How it works

| Part | Implementation |
|---|---|
| Matmul | Activations quantized to Q8_0 per 32-value block (`fcvtns`, round to nearest even); int8 x int8 products with `smull`/`smlal2`, pairwise widening `saddlp`/`sadalp`, 4 blocks per step; FP16 block scales via `fcvtl` |
| Prefill | Prompt tokens in batches of 8: one pass over each weight matrix serves 8 tokens (`mm_batch`); per token the arithmetic is identical, so the output stays byte-identical |
| Attention | GQA head pairs share one pass over the cache; head-major FP32 KV cache `[layer][kv head][pos][hd]`; value sums kept in registers; in batched prefill every K/V row is read once for the whole batch. All lossless |
| Threads | `clone` threads, futex wake plus a short spin; matrix rows and attention heads split evenly, the main thread takes share 0 |
| Attention | Grouped-query attention over an FP32 KV cache, NEON dot products, softmax with a vector `exp` (Cody-Waite reduction, degree-6 polynomial) |
| RoPE | NeoX halves; inverse frequencies by repeated square roots of `theta` in double, `sin`/`cos` by Taylor series after reduction to `[-pi, pi]` |
| Norms | RMSNorm before attention and FFN, per-head QK RMSNorm (Qwen3) |
| FFN | SwiGLU with `x * sigmoid(x)` using the same vector `exp` |
| Tokenizer | Byte-level BPE on the pre-built Fibonacci-hashed merge table inside `.asmbin` |

## Roadmap

1. **Done:** native engine, threads, parity with x86-64.
2. **Done:** Zero-Android `boot.img` with framebuffer console and USB chat.
3. **Done:** generic hardware detection, touchscreen and on-screen keyboard, bring-up prompt.
4. **Done:** chat mode with a kept KV cache, attention on all cores, `performance` governor,
   batched prefill, GQA pair attention, head-major KV cache. All lossless (byte-identical).
   Agent's first tool round (739 tokens of tool results): prefill 6.5 -> 15.1 tok/s;
   911-token prompt: prefill ~25 tok/s, decode 9-10 tok/s (Mi MIX, back cover off, on a cold pack).
5. **Next:** on-device initialization prompt (the phone's own model explores its hardware
   through tools), DRM/KMS displays for newer phones.
6. **Later:** bare metal on Snapdragon, without a Linux kernel.
