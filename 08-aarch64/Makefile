# llm.asm for AArch64: one assembly file, no libc, static.
# Native on an AArch64 host, cross with aarch64-linux-gnu-binutils elsewhere.
ARCH := $(shell uname -m)
ifeq ($(ARCH),aarch64)
CROSS ?=
else
CROSS ?= aarch64-linux-gnu-
endif
AS := $(CROSS)as
LD := $(CROSS)ld

all: llm-a64 init

llm.o: llm.S
	$(AS) -o $@ $<

llm-a64: llm.o
	$(LD) -static -s -z noexecstack -o $@ $<

init.o: init.S font8x8.inc
	$(AS) -o $@ $<

init: init.o
	$(LD) -static -s -z noexecstack -o $@ $<

# Greedy-token parity against the x86-64 engine of 01-qwen3-inference.
# Needs ../build/asm-llm (make inference) and qemu-aarch64 on x86-64 hosts.
MODEL  ?= ../models/qwen3-0.6b-q8_0.asmbin
PROMPT ?= What is 17 * 23?
N      ?= 64
RUN    := $(if $(filter aarch64,$(ARCH)),,qemu-aarch64)
test: llm-a64
	../build/asm-llm -m $(MODEL) -p "$(PROMPT)" -n $(N) -t 1 2>/dev/null > x86.out
	$(RUN) ./llm-a64 -m $(MODEL) -p "$(PROMPT)" -n $(N) 2>/dev/null > a64.out
	cmp x86.out a64.out && echo "PASS: identical greedy output ($(N) tokens)"

clean:
	rm -f llm.o llm-a64 init.o init x86.out a64.out llm-lithium.img

.PHONY: all test clean
