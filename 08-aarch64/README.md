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
2. **Next:** a bootable `boot.img` for the Mi MIX: the phone's Linux kernel plus an
   initramfs whose `/init` is `llm-a64`, with output on the framebuffer. Testable
   without flashing via `fastboot boot`.
3. **Later:** bare metal on Snapdragon, without a Linux kernel.
