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

## Zero-Android boot image (Mi MIX)

[`init.S`](init.S) is PID 1 on the phone's own Linux 3.18 kernel, with no
Android userspace at all. [`mkbootimg-lithium.sh`](mkbootimg-lithium.sh) packs
it with `llm-a64` and the kernel from a dump of the phone's recovery partition
into a 13 MB `boot.img`, started from RAM without flashing:

```sh
adb shell dd if=/dev/block/bootdevice/by-name/recovery of=/data/local/tmp/recovery.img
adb pull /data/local/tmp/recovery.img
./mkbootimg-lithium.sh recovery.img          # -> llm-lithium.img
adb reboot bootloader
fastboot boot llm-lithium.img
```

What `/init` does (4 KB of assembly):

- mounts `/proc`, `/sys`; creates device nodes from sysfs (the kernel has no devtmpfs)
- switches the Android USB gadget to one CDC-ACM port: the laptop gets `/dev/ttyACM0`
- draws a text console on `/dev/fb0` (8x8 font, 3x; `FBIOPAN_DISPLAY`, opaque
  pixels because the MDSS overlay honours alpha), mirrored to USB
- mounts userdata read-only (`ext4 ro,noload`, no journal replay) and runs
  `llm-a64` on `/data/local/tmp/llmasm/qwen3-0.6b-q8_0.asmbin`
- then answers one question per line from USB; `/fastboot` and `/reboot`
  restart the phone, any volume or power key reboots it

Measured on the Mi MIX with nothing else running: **17.8 tok/s decode**
(4 threads), 26 tok/s prefill, versus 14.1 tok/s under the TWRP recovery.

```
> What is the capital of Germany? Answer in one sentence.

The capital of Germany is Berlin.
[llm.asm/a64] prefill: 24 tok, 26.02 tok/s
[llm.asm/a64] decode : 7 tok, 17.50 tok/s (threads=4)
```

Talk to it from the laptop with any serial terminal (`picocom /dev/ttyACM0`,
or `screen`), in raw mode without local echo.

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

Options: `-m model`, `-p prompt`, `-n max_new_tokens` (64), `-t threads` (1..8),
`-c context` (2048, capped by the model), `--think` (Qwen3 reasoning on).
Decoding is greedy. The prompt goes through byte-level BPE without the
`--pretok` splitting of the x86 engine, matching `asm-llm` without `--pretok`.

## How it works

| Part | Implementation |
|---|---|
| Matmul | Activations quantized to Q8_0 per 32-value block (`fcvtns`, round to nearest even); int8 x int8 products with `smull`/`smlal2`, pairwise widening `saddlp`/`sadalp`, 4 blocks per step; FP16 block scales via `fcvtl` |
| Threads | `clone` threads, futex wake plus a short spin; rows split evenly, the main thread takes share 0 |
| Attention | Grouped-query attention over an FP32 KV cache, NEON dot products, softmax with a vector `exp` (Cody-Waite reduction, degree-6 polynomial) |
| RoPE | NeoX halves; inverse frequencies by repeated square roots of `theta` in double, `sin`/`cos` by Taylor series after reduction to `[-pi, pi]` |
| Norms | RMSNorm before attention and FFN, per-head QK RMSNorm (Qwen3) |
| FFN | SwiGLU with `x * sigmoid(x)` using the same vector `exp` |
| Tokenizer | Byte-level BPE on the pre-built Fibonacci-hashed merge table inside `.asmbin` |

## Roadmap

1. **Done:** native engine, threads, parity with x86-64.
2. **Done:** Zero-Android `boot.img` with framebuffer console and USB chat.
3. **Next:** on-screen keyboard on the touch panel, multi-turn chat with a kept KV cache.
4. **Later:** bare metal on Snapdragon, without a Linux kernel.
