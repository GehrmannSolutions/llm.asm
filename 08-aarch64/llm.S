// llm.asm for AArch64 (ARMv8.0-A + NEON): Qwen3 .asmbin v2 (Q8_0, FP16 scales)
// inference in pure assembly. No libc, static, Linux syscalls only.
//
// Target: phones such as the Xiaomi Mi MIX (Snapdragon 821, Kryo, ARMv8.0: no
// SDOT, no FP16 arithmetic), but runs on any AArch64 Linux.
//
// Same file format and chat template as 01-qwen3-inference (x86-64). The math
// is a fresh NEON implementation: activations are quantized to Q8_0 per
// 32-value block, matrices are int8 x int8 dot products with FP16 block scales.
//
// Register conventions: x28 always holds the address of the global block G.

    .arch armv8-a
    .text

// ---------------------------------------------------------------- syscalls
.equ SYS_openat,        56
.equ SYS_close,         57
.equ SYS_read,          63
.equ SYS_write,         64
.equ SYS_fstat,         80
.equ SYS_exit,          93
.equ SYS_exit_group,    94
.equ SYS_futex,         98
.equ SYS_clock_gettime, 113
.equ SYS_munmap,        215
.equ SYS_clone,         220
.equ SYS_mmap,          222
.equ AT_FDCWD,          -100

// ---------------------------------------------------------------- tokens
.equ TOK_ENDOFTEXT,   151643
.equ TOK_IM_START,    151644
.equ TOK_IM_END,      151645
.equ TOK_THINK_START, 151667
.equ TOK_THINK_END,   151668
.equ TOK_USER,        872
.equ TOK_ASSISTANT,   77091
.equ TOK_NL,          198
.equ TOK_NL2,         271
.equ MAX_PROMPT,      4096
.equ MAX_THREADS,     8

// ---------------------------------------------------------------- globals (x28)
.equ G_BASE,     0
.equ G_FSIZE,    8
.equ G_DIM,      16
.equ G_HID,      24
.equ G_NL,       32
.equ G_NH,       40
.equ G_NKV,      48
.equ G_HD,       56
.equ G_VOCAB,    64
.equ G_EPS,      72      // f32
.equ G_THETA,    76      // f32
.equ G_EOS1,     80      // u32
.equ G_EOS2,     84      // u32
.equ G_B2T,      88
.equ G_TOFF,     96
.equ G_TBYTES,   104
.equ G_HT,       112
.equ G_EMB,      120
.equ G_LAYERS,   128
.equ G_STRIDE,   136
.equ G_FNORM,    144
.equ G_HEAD,     152
.equ G_LO_QN,    160
.equ G_LO_KN,    168
.equ G_LO_FN,    176
.equ G_LO_QKV,   184
.equ G_LO_O,     192
.equ G_LO_GU,    200
.equ G_LO_DOWN,  208
.equ G_CTX,      216
.equ G_QDIM,     224
.equ G_KVDIM,    232
.equ G_X,        240
.equ G_XB,       248
.equ G_XB2,      256
.equ G_QKV,      264
.equ G_ATT,      272
.equ G_HB,       280
.equ G_XQ,       288
.equ G_XS,       296
.equ G_LOGITS,   304
.equ G_KC,       312
.equ G_VC,       320
.equ G_COS,      328
.equ G_SIN,      336
.equ G_INVF,     344
.equ G_TOKS,     352
.equ G_MAXK,     360
.equ G_OPT_MODEL,  368
.equ G_OPT_PROMPT, 376
.equ G_OPT_N,      384
.equ G_OPT_THINK,  392
.equ G_OPT_T,      400
.equ G_OPT_CTX,    408
.equ G_OPT_STATS,  416
.equ G_HT_MASK,    424
.equ G_ATT_STRIDE, 432
// thread pool
.equ G_NTHR,       440     // number of threads incl. main
.equ G_JOB_GEN,    448     // u32 futex word: job generation
.equ G_JOB_DONE,   452     // u32 futex word: workers finished
.equ G_JOB_OUT,    456
.equ G_JOB_W,      464
.equ G_JOB_ROWS,   472
.equ G_JOB_COLS,   480
.equ G_T_PREFILL0, 488
.equ G_T_PREFILL1, 496
.equ G_T_DEC1,     504
.equ G_NGEN,       512
.equ G_NPROMPT,    520
.equ G_STACKS,     528
.equ G_OPT_SYS,    536
.equ G_JOB_FN,     544
.equ G_JOB_LAYER,  552
.equ G_JOB_POS,    560
.equ G_OPT_CHAT,   568
.equ G_SYSLEN,     576
.equ G_LINE,       584
.equ G_LBUF,       592
.equ G_LBUFN,      600
.equ G_BX,         608     // prefill batch: residual stream, PB x dim
.equ G_BXB,        616     // PB x maxk
.equ G_BXB2,       624     // PB x dim
.equ G_BQKV,       632     // PB x (qdim + 2 kvdim)
.equ G_BHB,        640     // PB x 2 hid
.equ G_BXQ,        648     // PB x maxk int8
.equ G_BXS,        656     // PB x maxk/32 f32
.equ G_JOB_NB,     664
.equ G_JOB_OSTR,   672
.equ G_OPT_SFILE,  680
.equ G_ATTB,       688     // PB x nh score rows for batched attention
.equ G_JOB_NEXT,   696     // next work unit (atomic, dynamic scheduling)
.equ G_MM_FN,      704     // matmul_q8 kernel (v8.0 or dotprod)
.equ G_MMB_FN,     712     // mm_batch kernel
.equ G_OPT_NODP,   720
.equ MM_CHUNK,     16      // rows per work unit
.equ PB,           8       // prefill batch (tokens per weight pass), multiple of 4
.equ G_SIZE,       1024

.macro DUPC vreg, imm
    movz w9, #((\imm) & 0xffff)
    movk w9, #(((\imm) >> 16) & 0xffff), lsl #16
    dup  \vreg\().4s, w9
.endm

// per-token helper: x = base + t * stride
.macro TPTR rd, gslot, t, stride
    ldr  x15, [x28, #\gslot]
    madd \rd, \t, \stride, x15
.endm

.macro FMOVC sreg, imm
    movz w9, #((\imm) & 0xffff)
    movk w9, #(((\imm) >> 16) & 0xffff), lsl #16
    fmov \sreg, w9
.endm

// ================================================================ entry
    .global _start
_start:
    adrp x28, G
    add  x28, x28, :lo12:G
    ldr  x19, [sp]              // argc
    add  x20, sp, #8            // argv
    bl   install_fault_handler
    // kernels: dotprod (SDOT) if the CPU has it (AT_HWCAP bit 20), else ARMv8.0
    adr  x0, matmul_q8_v80
    str  x0, [x28, #G_MM_FN]
    adr  x0, mm_batch_v80
    str  x0, [x28, #G_MMB_FN]
    add  x0, x20, x19, lsl #3
    add  x0, x0, #8             // envp
1:  ldr  x1, [x0], #8
    cbnz x1, 1b
2:  ldp  x1, x2, [x0], #16      // auxv
    cbz  x1, 3f
    cmp  x1, #16                // AT_HWCAP
    b.ne 2b
    tbz  x2, #20, 3f            // HWCAP_ASIMDDP
    adr  x0, matmul_q8_dp
    str  x0, [x28, #G_MM_FN]
    adr  x0, mm_batch_dp
    str  x0, [x28, #G_MMB_FN]
3:
    // defaults
    mov  x0, #64
    str  x0, [x28, #G_OPT_N]
    mov  x0, #1
    str  x0, [x28, #G_OPT_T]
    mov  x0, #2048
    str  x0, [x28, #G_OPT_CTX]
    mov  x21, #1
.Larg:
    cmp  x21, x19
    b.hs .Largs_done
    ldr  x22, [x20, x21, lsl #3]
    add  x23, x21, #1
    cmp  x23, x19
    b.hs .Lflag_noarg
    ldr  x24, [x20, x23, lsl #3]        // next arg
    mov  x0, x22
    adr  x1, s_m
    bl   streq
    cbz  x0, 1f
    str  x24, [x28, #G_OPT_MODEL]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_p
    bl   streq
    cbz  x0, 1f
    str  x24, [x28, #G_OPT_PROMPT]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_s
    bl   streq
    cbz  x0, 1f
    str  x24, [x28, #G_OPT_SYS]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_sfile
    bl   streq
    cbz  x0, 1f
    str  x24, [x28, #G_OPT_SFILE]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_n
    bl   streq
    cbz  x0, 1f
    mov  x0, x24
    bl   parse_u64
    str  x0, [x28, #G_OPT_N]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_t
    bl   streq
    cbz  x0, 1f
    mov  x0, x24
    bl   parse_u64
    cmp  x0, #1
    csinc x0, x0, xzr, hs
    cmp  x0, #MAX_THREADS
    mov  x1, #MAX_THREADS
    csel x0, x0, x1, ls
    str  x0, [x28, #G_OPT_T]
    add  x21, x21, #2
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_c
    bl   streq
    cbz  x0, .Lflag_noarg
    mov  x0, x24
    bl   parse_u64
    cmp  x0, #16
    mov  x1, #16
    csel x0, x0, x1, hs
    str  x0, [x28, #G_OPT_CTX]
    add  x21, x21, #2
    b    .Larg
.Lflag_noarg:
    mov  x0, x22
    adr  x1, s_think
    bl   streq
    cbz  x0, 1f
    mov  x0, #1
    str  x0, [x28, #G_OPT_THINK]
    add  x21, x21, #1
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_nodp
    bl   streq
    cbz  x0, 1f
    adr  x0, matmul_q8_v80
    str  x0, [x28, #G_MM_FN]
    adr  x0, mm_batch_v80
    str  x0, [x28, #G_MMB_FN]
    add  x21, x21, #1
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_chat
    bl   streq
    cbz  x0, 1f
    mov  x0, #1
    str  x0, [x28, #G_OPT_CHAT]
    add  x21, x21, #1
    b    .Larg
1:  mov  x0, x22
    adr  x1, s_stats
    bl   streq
    cbz  x0, .Lusage
    mov  x0, #1
    str  x0, [x28, #G_OPT_STATS]
    add  x21, x21, #1
    b    .Larg
.Largs_done:
    ldr  x0, [x28, #G_OPT_MODEL]
    cbz  x0, .Lusage
    ldr  x0, [x28, #G_OPT_CHAT]
    cbnz x0, 1f
    ldr  x0, [x28, #G_OPT_PROMPT]
    cbz  x0, .Lusage
1:  ldr  x0, [x28, #G_OPT_SFILE]
    cbz  x0, 1f
    bl   load_sys_file
1:
    bl   model_load
    bl   alloc_buffers
    bl   threads_start
    ldr  x0, [x28, #G_OPT_CHAT]
    cbz  x0, 2f
    bl   run_chat
    b    3f
2:  bl   run_prompt
3:
    mov  x0, #0
    mov  x8, #SYS_exit_group
    svc  #0
.Lusage:
    adr  x0, msg_usage
    b    die

// ================================================================ fault report
// SIGSEGV/SIGBUS/SIGILL: print signal, pc and fault address, exit 128+sig
install_fault_handler:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    adr  x0, fault_handler
    str  x0, [sp, #16]          // sa_handler
    mov  x0, #4                 // SA_SIGINFO
    str  x0, [sp, #24]          // sa_flags
    str  xzr, [sp, #32]         // sa_restorer
    str  xzr, [sp, #40]         // sa_mask
    mov  x0, #11
    bl   1f
    mov  x0, #7
    bl   1f
    mov  x0, #4
    bl   1f
    ldp  x29, x30, [sp], #48
    ret
1:  add  x1, x29, #16
    mov  x2, #0
    mov  x3, #8
    mov  x8, #134               // rt_sigaction
    svc  #0
    ret

// handler(x0 sig, x1 siginfo, x2 ucontext)
fault_handler:
    mov  x19, x0
    add  x20, x2, #176          // uc_mcontext: fault_address, regs[31], sp, pc
    adr  x1, s_fault
    mov  x0, #2
    bl   write_str
    mov  x0, #2
    mov  x1, x19
    bl   write_u64
    adr  x1, s_fault_pc
    mov  x0, #2
    bl   write_str
    ldr  x1, [x20, #264]
    bl   write_hex
    adr  x1, s_fault_addr
    mov  x0, #2
    bl   write_str
    ldr  x1, [x20]
    bl   write_hex
    adr  x1, s_fault_lr
    mov  x0, #2
    bl   write_str
    ldr  x1, [x20, #8 + 30*8]
    bl   write_hex
    adr  x1, s_nl
    mov  x0, #2
    bl   write_str
    add  x0, x19, #128
    mov  x8, #SYS_exit_group
    svc  #0

// write_hex(x1 value) to stderr
write_hex:
    sub  sp, sp, #32
    mov  x2, #16
    add  x3, sp, #18
1:  and  x4, x1, #15
    cmp  x4, #10
    add  x5, x4, #'0'
    add  x6, x4, #('a' - 10)
    csel x5, x5, x6, lo
    strb w5, [x3, #-1]!
    lsr  x1, x1, #4
    subs x2, x2, #1
    b.ne 1b
    mov  w5, #'x'
    strb w5, [x3, #-1]!
    mov  w5, #'0'
    strb w5, [x3, #-1]!
    mov  x0, #2
    mov  x1, x3
    mov  x2, #18
    mov  x8, #SYS_write
    svc  #0
    add  sp, sp, #32
    ret

// ================================================================ helpers
// x0 = cstr, x1 = cstr -> x0 = 1 if equal
streq:
1:  ldrb w2, [x0], #1
    ldrb w3, [x1], #1
    cmp  w2, w3
    b.ne 2f
    cbnz w2, 1b
    mov  x0, #1
    ret
2:  mov  x0, #0
    ret

// x0 = cstr -> x0 = value (decimal)
parse_u64:
    mov  x1, #0
    mov  x3, #10
1:  ldrb w2, [x0], #1
    sub  w2, w2, #'0'
    cmp  w2, #9
    b.hi 2f
    madd x1, x1, x3, x2
    b    1b
2:  mov  x0, x1
    ret

// x0 = cstr -> x0 = length
strlen:
    mov  x1, x0
1:  ldrb w2, [x1], #1
    cbnz w2, 1b
    sub  x0, x1, x0
    sub  x0, x0, #1
    ret

// x0 = fd, x1 = buf, x2 = len (writes all)
write_all:
    mov  x3, x0
1:  cbz  x2, 2f
    mov  x0, x3
    mov  x8, #SYS_write
    svc  #0
    cmp  x0, #0
    b.le 2f
    add  x1, x1, x0
    sub  x2, x2, x0
    b    1b
2:  ret

// x0 = fd, x1 = cstr
write_str:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x0, x1, [sp, #16]
    mov  x0, x1
    bl   strlen
    mov  x2, x0
    ldp  x0, x1, [sp, #16]
    bl   write_all
    ldp  x29, x30, [sp], #32
    ret

// x0 = fd, x1 = unsigned value
write_u64:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    add  x4, sp, #63            // buffer end
    mov  x5, x4
    mov  x6, #10
1:  udiv x7, x1, x6
    msub x3, x7, x6, x1
    add  w3, w3, #'0'
    strb w3, [x5, #-1]!
    mov  x1, x7
    cbnz x1, 1b
    mov  x1, x5
    sub  x2, x4, x5
    bl   write_all
    ldp  x29, x30, [sp], #64
    ret

// x0 = fd, s0 = value >= 0: prints with 2 decimals
write_f2:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, x0
    FMOVC s1, 0x42c80000        // 100.0
    fmul s0, s0, s1
    fcvtnu x2, s0
    mov  x3, #100
    udiv x1, x2, x3
    msub x2, x1, x3, x2
    str  x2, [sp, #24]
    mov  x0, x19
    bl   write_u64
    mov  x0, x19
    adr  x1, s_dot
    bl   write_str
    ldr  x2, [sp, #24]
    cmp  x2, #10
    b.hs 1f
    mov  x0, x19
    adr  x1, s_zero
    bl   write_str
    ldr  x2, [sp, #24]
1:  mov  x0, x19
    mov  x1, x2
    bl   write_u64
    ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// x0 = message (cstr): print to stderr and exit(1)
die:
    mov  x1, x0
    mov  x0, #2
    bl   write_str
    mov  x0, #1
    mov  x8, #SYS_exit_group
    svc  #0

// x0 = size -> x0 = zeroed anonymous mapping
alloc:
    mov  x1, x0
    mov  x0, #0
    mov  x2, #3                 // PROT_READ | PROT_WRITE
    mov  x3, #0x22              // MAP_PRIVATE | MAP_ANONYMOUS
    mov  x4, #-1
    mov  x5, #0
    mov  x8, #SYS_mmap
    svc  #0
    cmn  x0, #4095
    b.hs 1f
    ret
1:  adr  x0, msg_oom
    b    die

// -> x0 = monotonic time in ns
now_ns:
    sub  sp, sp, #16
    mov  x0, #1                 // CLOCK_MONOTONIC
    mov  x1, sp
    mov  x8, #SYS_clock_gettime
    svc  #0
    ldp  x0, x1, [sp]
    movz x2, #0xca00
    movk x2, #0x3b9a, lsl #16
    madd x0, x0, x2, x1
    add  sp, sp, #16
    ret

// x0 = value -> x0 = align up to 64
.macro ALIGN64 reg
    add  \reg, \reg, #63
    and  \reg, \reg, #~63
.endm

// ================================================================ model load
model_load:
    stp  x29, x30, [sp, #-176]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    // open
    mov  x0, #AT_FDCWD
    ldr  x1, [x28, #G_OPT_MODEL]
    mov  x2, #0                 // O_RDONLY
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt .Lml_open
    mov  x19, x0
    // fstat -> st_size at offset 48 (aarch64 struct stat)
    mov  x0, x19
    add  x1, sp, #48
    mov  x8, #SYS_fstat
    svc  #0
    ldr  x20, [sp, #48 + 48]
    str  x20, [x28, #G_FSIZE]
    cmp  x20, #128
    b.lo .Lml_bad
    // mmap(0, size, PROT_READ, MAP_PRIVATE, fd, 0)
    mov  x0, #0
    mov  x1, x20
    mov  x2, #1
    mov  x3, #2
    mov  x4, x19
    mov  x5, #0
    mov  x8, #SYS_mmap
    svc  #0
    cmn  x0, #4095
    b.hs .Lml_bad
    mov  x21, x0
    str  x21, [x28, #G_BASE]
    mov  x0, x19
    mov  x8, #SYS_close
    svc  #0
    // header
    ldr  w0, [x21]
    movz w1, #0x5341            // "ASML"
    movk w1, #0x4c4d, lsl #16
    cmp  w0, w1
    b.ne .Lml_bad
    ldr  w0, [x21, #4]
    cmp  w0, #2
    b.ne .Lml_ver
    ldr  w0, [x21, #60]         // flags
    tst  w0, #4                 // FP16 scales
    b.eq .Lml_ver
    tst  w0, #2                 // QK norm
    b.eq .Lml_ver
    ldr  w1, [x21, #8]
    str  x1, [x28, #G_DIM]
    ldr  w1, [x21, #12]
    str  x1, [x28, #G_HID]
    ldr  w1, [x21, #16]
    str  x1, [x28, #G_NL]
    ldr  w1, [x21, #20]
    str  x1, [x28, #G_NH]
    ldr  w1, [x21, #24]
    str  x1, [x28, #G_NKV]
    ldr  w1, [x21, #28]
    str  x1, [x28, #G_HD]
    ldr  w1, [x21, #32]
    str  x1, [x28, #G_VOCAB]
    ldr  w1, [x21, #40]
    str  w1, [x28, #G_EPS]
    ldr  w1, [x21, #44]
    str  w1, [x28, #G_THETA]
    ldr  w1, [x21, #48]
    str  w1, [x28, #G_EOS1]
    ldr  w1, [x21, #52]
    str  w1, [x28, #G_EOS2]
    ldr  w1, [x21, #56]
    str  x1, [x28, #G_HT_MASK]
    // context length: min(option, header max_seq)
    ldr  w1, [x21, #36]
    ldr  x2, [x28, #G_OPT_CTX]
    cmp  x2, x1
    csel x2, x2, x1, ls
    str  x2, [x28, #G_CTX]
    // tokenizer
    ldr  x1, [x21, #64]
    add  x1, x21, x1            // blob
    ldp  x2, x3, [x1]
    add  x2, x1, x2
    str  x2, [x28, #G_B2T]
    add  x3, x1, x3
    str  x3, [x28, #G_TOFF]
    ldp  x2, x3, [x1, #16]
    add  x2, x1, x2
    str  x2, [x28, #G_TBYTES]
    add  x3, x1, x3
    str  x3, [x28, #G_HT]
    // tensors
    ldr  x1, [x21, #72]
    add  x1, x21, x1
    str  x1, [x28, #G_EMB]
    ldr  x1, [x21, #80]
    add  x1, x21, x1
    str  x1, [x28, #G_LAYERS]
    ldr  x1, [x21, #88]
    str  x1, [x28, #G_STRIDE]
    ldr  x1, [x21, #96]
    add  x1, x21, x1
    str  x1, [x28, #G_FNORM]
    ldr  x1, [x21, #112]
    ldr  x2, [x28, #G_EMB]
    add  x1, x21, x1
    ldr  x3, [x21, #112]
    cmp  x3, #0
    csel x1, x2, x1, eq         // tied: head = embeddings
    str  x1, [x28, #G_HEAD]
    ldr  w1, [x21, #104]        // declared file size
    ldr  x1, [x21, #104]
    cmp  x1, x20
    b.hi .Lml_trunc
    // geometry checks: dim, hid, qdim multiples of 128; head_dim power of two
    ldr  x1, [x28, #G_DIM]
    ldr  x2, [x28, #G_HID]
    ldr  x3, [x28, #G_NH]
    ldr  x4, [x28, #G_HD]
    ldr  x5, [x28, #G_NKV]
    mul  x6, x3, x4             // qdim
    str  x6, [x28, #G_QDIM]
    mul  x7, x5, x4             // kvdim
    str  x7, [x28, #G_KVDIM]
    orr  x8, x1, x2
    orr  x8, x8, x6
    orr  x8, x8, x7
    tst  x8, #127
    b.ne .Lml_geom
    sub  x8, x4, #1
    tst  x8, x4
    b.ne .Lml_geom
    udiv x8, x3, x5
    msub x8, x8, x5, x3
    cbnz x8, .Lml_geom
    // max K
    cmp  x1, x2
    csel x8, x1, x2, hs
    cmp  x8, x6
    csel x8, x8, x6, hs
    str  x8, [x28, #G_MAXK]
    // layer offsets
    lsl  x9, x1, #2             // dim*4
    str  x9, [x28, #G_LO_QN]
    add  x9, x9, x4, lsl #2
    str  x9, [x28, #G_LO_KN]
    add  x9, x9, x4, lsl #2
    str  x9, [x28, #G_LO_FN]
    add  x9, x9, x1, lsl #2
    ALIGN64 x9
    str  x9, [x28, #G_LO_QKV]
    add  x10, x1, x1, lsr #4    // rowbytes(dim)
    add  x11, x6, x7, lsl #1    // qdim + 2 kvdim rows
    madd x9, x10, x11, x9
    ALIGN64 x9
    str  x9, [x28, #G_LO_O]
    add  x11, x6, x6, lsr #4    // rowbytes(qdim)
    madd x9, x11, x1, x9
    ALIGN64 x9
    str  x9, [x28, #G_LO_GU]
    lsl  x11, x2, #1
    madd x9, x10, x11, x9
    ALIGN64 x9
    str  x9, [x28, #G_LO_DOWN]
    add  x11, x2, x2, lsr #4    // rowbytes(hid)
    madd x9, x11, x1, x9
    ALIGN64 x9
    ldr  x10, [x28, #G_STRIDE]
    cmp  x9, x10
    b.hi .Lml_geom
    ldp  x19, x20, [sp, #16]
    ldp  x21, x22, [sp, #32]
    ldp  x29, x30, [sp], #176
    ret
.Lml_open:
    adr  x0, msg_open
    b    die
.Lml_bad:
    adr  x0, msg_bad
    b    die
.Lml_ver:
    adr  x0, msg_ver
    b    die
.Lml_trunc:
    adr  x0, msg_trunc
    b    die
.Lml_geom:
    adr  x0, msg_geom
    b    die

// ================================================================ buffers
alloc_buffers:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    ldr  x19, [x28, #G_MAXK]
    lsl  x0, x19, #2
    bl   alloc
    str  x0, [x28, #G_X]
    lsl  x0, x19, #2
    bl   alloc
    str  x0, [x28, #G_XB]
    lsl  x0, x19, #2
    bl   alloc
    str  x0, [x28, #G_XB2]
    ldr  x1, [x28, #G_QDIM]
    ldr  x2, [x28, #G_KVDIM]
    add  x0, x1, x2, lsl #1
    lsl  x0, x0, #2
    bl   alloc
    str  x0, [x28, #G_QKV]
    ldr  x1, [x28, #G_CTX]
    add  x1, x1, #8
    lsl  x2, x1, #2
    str  x2, [x28, #G_ATT_STRIDE]
    ldr  x3, [x28, #G_NH]
    mul  x0, x2, x3
    bl   alloc
    str  x0, [x28, #G_ATT]
    ldr  x0, [x28, #G_HID]
    lsl  x0, x0, #3             // 2*hid floats
    bl   alloc
    str  x0, [x28, #G_HB]
    mov  x0, x19
    bl   alloc
    str  x0, [x28, #G_XQ]
    mov  x0, x19                // maxk/32 floats = maxk/8 bytes; be generous
    bl   alloc
    str  x0, [x28, #G_XS]
    ldr  x0, [x28, #G_VOCAB]
    lsl  x0, x0, #2
    bl   alloc
    str  x0, [x28, #G_LOGITS]
    ldr  x1, [x28, #G_NL]
    ldr  x2, [x28, #G_CTX]
    ldr  x3, [x28, #G_KVDIM]
    mul  x0, x1, x2
    mul  x0, x0, x3
    lsl  x0, x0, #2
    str  x0, [sp, #24]
    bl   alloc
    str  x0, [x28, #G_KC]
    ldr  x0, [sp, #24]
    bl   alloc
    str  x0, [x28, #G_VC]
    ldr  x0, [x28, #G_HD]
    lsl  x0, x0, #2
    bl   alloc
    str  x0, [x28, #G_COS]
    ldr  x0, [x28, #G_HD]
    lsl  x0, x0, #2
    bl   alloc
    str  x0, [x28, #G_SIN]
    ldr  x0, [x28, #G_HD]
    lsl  x0, x0, #3
    bl   alloc
    str  x0, [x28, #G_INVF]
    mov  x0, #(MAX_PROMPT * 4 + 64)
    bl   alloc
    str  x0, [x28, #G_TOKS]
    // prefill batch buffers
    ldr  x0, [x28, #G_DIM]
    mov  x1, #(PB * 4)
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BX]
    ldr  x0, [x28, #G_MAXK]
    mov  x1, #(PB * 4)
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BXB]
    ldr  x0, [x28, #G_DIM]
    mov  x1, #(PB * 4)
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BXB2]
    ldr  x0, [x28, #G_QDIM]
    ldr  x1, [x28, #G_KVDIM]
    add  x0, x0, x1, lsl #1
    mov  x1, #(PB * 4)
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BQKV]
    ldr  x0, [x28, #G_HID]
    mov  x1, #(PB * 8)
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BHB]
    ldr  x0, [x28, #G_MAXK]
    mov  x1, #PB
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_BXQ]
    ldr  x0, [x28, #G_MAXK]
    mov  x1, #PB
    mul  x0, x0, x1
    lsr  x0, x0, #3
    bl   alloc
    str  x0, [x28, #G_BXS]
    ldr  x0, [x28, #G_ATT_STRIDE]
    ldr  x1, [x28, #G_NH]
    mul  x0, x0, x1
    mov  x1, #PB
    mul  x0, x0, x1
    bl   alloc
    str  x0, [x28, #G_ATTB]
    // RoPE inverse frequencies: invf[i] = theta^(-2i/hd), in double.
    // theta^(2/hd) = theta^(1/(hd/2)) by repeated square roots (hd is 2^k).
    ldr  s0, [x28, #G_THETA]
    fcvt d0, s0
    ldr  x1, [x28, #G_HD]
    lsr  x1, x1, #1             // half
    mov  x2, x1
1:  cmp  x2, #1
    b.ls 2f
    fsqrt d0, d0
    lsr  x2, x2, #1
    b    1b
2:  fmov d1, #1.0
    fdiv d0, d1, d0             // base = theta^(-2/hd)
    ldr  x3, [x28, #G_INVF]
3:  str  d1, [x3], #8
    fmul d1, d1, d0
    subs x1, x1, #1
    b.ne 3b
    ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// ================================================================ math kernels
// rmsnorm(x0 out, x1 x, x2 w, x3 n, s0 eps); n multiple of 4
rmsnorm:
    movi v1.16b, #0
    movi v4.16b, #0
    mov  x4, x1
    mov  x5, x3
1:  ld1  {v2.4s, v3.4s}, [x4], #32
    fmla v1.4s, v2.4s, v2.4s
    fmla v4.4s, v3.4s, v3.4s
    subs x5, x5, #8
    b.hi 1b
    fadd v1.4s, v1.4s, v4.4s
    faddp v1.4s, v1.4s, v1.4s
    faddp s1, v1.2s
    ucvtf s2, x3
    fdiv s1, s1, s2
    fadd s1, s1, s0
    fsqrt s1, s1
    fmov s2, #1.0
    fdiv s1, s2, s1
    dup  v1.4s, v1.s[0]
2:  ld1  {v2.4s}, [x1], #16
    ld1  {v3.4s}, [x2], #16
    fmul v2.4s, v2.4s, v1.4s
    fmul v2.4s, v2.4s, v3.4s
    st1  {v2.4s}, [x0], #16
    subs x3, x3, #4
    b.ne 2b
    ret

// quantize_q8(x0 xq int8*, x1 xs f32*, x2 x f32*, x3 n): per 32-value block
quantize_q8:
    FMOVC s30, 0x42fe0000       // 127.0
1:  ld1  {v0.4s-v3.4s}, [x2], #64
    ld1  {v4.4s-v7.4s}, [x2], #64
    fabs v16.4s, v0.4s
    fabs v17.4s, v1.4s
    fabs v18.4s, v2.4s
    fabs v19.4s, v3.4s
    fmax v16.4s, v16.4s, v17.4s
    fmax v18.4s, v18.4s, v19.4s
    fabs v17.4s, v4.4s
    fabs v19.4s, v5.4s
    fmax v16.4s, v16.4s, v18.4s
    fmax v17.4s, v17.4s, v19.4s
    fabs v18.4s, v6.4s
    fabs v19.4s, v7.4s
    fmax v18.4s, v18.4s, v19.4s
    fmax v16.4s, v16.4s, v17.4s
    fmax v16.4s, v16.4s, v18.4s
    fmaxv s16, v16.4s           // amax
    fdiv s17, s16, s30          // d = amax / 127
    str  s17, [x1], #4
    movi v18.16b, #0
    fcmp s16, #0.0
    b.eq 2f
    fdiv s18, s30, s16          // id = 127 / amax
2:  dup  v18.4s, v18.s[0]
    fmul v0.4s, v0.4s, v18.4s
    fmul v1.4s, v1.4s, v18.4s
    fmul v2.4s, v2.4s, v18.4s
    fmul v3.4s, v3.4s, v18.4s
    fmul v4.4s, v4.4s, v18.4s
    fmul v5.4s, v5.4s, v18.4s
    fmul v6.4s, v6.4s, v18.4s
    fmul v7.4s, v7.4s, v18.4s
    fcvtns v0.4s, v0.4s
    fcvtns v1.4s, v1.4s
    fcvtns v2.4s, v2.4s
    fcvtns v3.4s, v3.4s
    fcvtns v4.4s, v4.4s
    fcvtns v5.4s, v5.4s
    fcvtns v6.4s, v6.4s
    fcvtns v7.4s, v7.4s
    sqxtn  v0.4h, v0.4s
    sqxtn2 v0.8h, v1.4s
    sqxtn  v2.4h, v2.4s
    sqxtn2 v2.8h, v3.4s
    sqxtn  v4.4h, v4.4s
    sqxtn2 v4.8h, v5.4s
    sqxtn  v6.4h, v6.4s
    sqxtn2 v6.8h, v7.4s
    sqxtn  v0.8b, v0.8h
    sqxtn2 v0.16b, v2.8h
    sqxtn  v1.8b, v4.8h
    sqxtn2 v1.16b, v6.8h
    st1  {v0.16b, v1.16b}, [x0], #32
    subs x3, x3, #32
    b.ne 1b
    ret

// One 32-value block dot product: w in wa,wb (16B each), x in xa,xb
// -> acc.4s partial sums (4 lanes), uses t
.macro BLK acc, t, wa, wb, xa, xb
    smull  \acc\().8h, \wa\().8b, \xa\().8b
    smull2 \t\().8h, \wa\().16b, \xa\().16b
    smlal  \acc\().8h, \wb\().8b, \xb\().8b
    smlal2 \t\().8h, \wb\().16b, \xb\().16b
    saddlp \acc\().4s, \acc\().8h
    sadalp \acc\().4s, \t\().8h
.endm

// matmul_q8 / mm_batch dispatch to the kernel chosen at start (same results:
// the dotprod kernel sums the same int8 products exactly, only faster)
matmul_q8:
    ldr  x9, [x28, #G_MM_FN]
    br   x9
mm_batch:
    ldr  x9, [x28, #G_MMB_FN]
    br   x9

// matmul_q8(x0 out f32*, x1 W, x2 xq, x3 xs, x4 r0, x5 r1, x6 cols)
// out[r] = sum_b (w_scale[r][b] * xs[b]) * dot(w[r][b], xq[b]),  r in [r0, r1)
// cols must be a multiple of 128.
matmul_q8_v80:
    add  x7, x6, x6, lsr #4     // row bytes
    madd x8, x4, x7, x1         // row pointer
    add  x0, x0, x4, lsl #2
1:  cmp  x4, x5
    b.hs 9f
    mov  x9, x8                 // codes
    add  x10, x8, x6            // fp16 scales
    mov  x11, x2
    mov  x12, x3
    mov  x13, x6
    movi v31.16b, #0
    prfm pldl1keep, [x8, x7]
2:  ld1  {v0.16b-v3.16b}, [x9], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    BLK  v16, v17, v0, v1, v4, v5
    BLK  v18, v19, v2, v3, v6, v7
    ld1  {v0.16b-v3.16b}, [x9], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    BLK  v20, v21, v0, v1, v4, v5
    BLK  v22, v23, v2, v3, v6, v7
    addp v16.4s, v16.4s, v18.4s
    addp v20.4s, v20.4s, v22.4s
    addp v16.4s, v16.4s, v20.4s // [b0, b1, b2, b3]
    scvtf v16.4s, v16.4s
    ld1  {v24.4h}, [x10], #8
    fcvtl v24.4s, v24.4h
    ld1  {v25.4s}, [x12], #16
    fmul v24.4s, v24.4s, v25.4s
    fmla v31.4s, v16.4s, v24.4s
    subs x13, x13, #128
    b.ne 2b
    faddp v31.4s, v31.4s, v31.4s
    faddp s31, v31.2s
    str  s31, [x0], #4
    add  x8, x8, x7
    add  x4, x4, #1
    b    1b
9:  ret

    .arch armv8.2-a+dotprod
// One 32-value block with SDOT (ARMv8.2 dotprod): 4 int32 lanes of partial
// sums; their total is the exact integer the BLK macro computes.
.macro BLKDP acc, t, wa, wb, xa, xb
    movi \acc\().16b, #0
    sdot \acc\().4s, \wa\().16b, \xa\().16b
    sdot \acc\().4s, \wb\().16b, \xb\().16b
.endm

// matmul_q8(x0 out f32*, x1 W, x2 xq, x3 xs, x4 r0, x5 r1, x6 cols)
// out[r] = sum_b (w_scale[r][b] * xs[b]) * dot(w[r][b], xq[b]),  r in [r0, r1)
// cols must be a multiple of 128.
matmul_q8_dp:
    add  x7, x6, x6, lsr #4     // row bytes
    madd x8, x4, x7, x1         // row pointer
    add  x0, x0, x4, lsl #2
1:  cmp  x4, x5
    b.hs 9f
    mov  x9, x8                 // codes
    add  x10, x8, x6            // fp16 scales
    mov  x11, x2
    mov  x12, x3
    mov  x13, x6
    movi v31.16b, #0
    prfm pldl1keep, [x8, x7]
2:  ld1  {v0.16b-v3.16b}, [x9], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    BLKDP v16, v17, v0, v1, v4, v5
    BLKDP v18, v19, v2, v3, v6, v7
    ld1  {v0.16b-v3.16b}, [x9], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    BLKDP v20, v21, v0, v1, v4, v5
    BLKDP v22, v23, v2, v3, v6, v7
    addp v16.4s, v16.4s, v18.4s
    addp v20.4s, v20.4s, v22.4s
    addp v16.4s, v16.4s, v20.4s // [b0, b1, b2, b3]
    scvtf v16.4s, v16.4s
    ld1  {v24.4h}, [x10], #8
    fcvtl v24.4s, v24.4h
    ld1  {v25.4s}, [x12], #16
    fmul v24.4s, v24.4s, v25.4s
    fmla v31.4s, v16.4s, v24.4s
    subs x13, x13, #128
    b.ne 2b
    faddp v31.4s, v31.4s, v31.4s
    faddp s31, v31.2s
    str  s31, [x0], #4
    add  x8, x8, x7
    add  x4, x4, #1
    b    1b
9:  ret

    .arch armv8-a

// embed_row(x0 out f32*, x1 W, x2 row, x3 cols): dequantize one Q8_0 row
embed_row:
    add  x7, x3, x3, lsr #4
    madd x1, x2, x7, x1
    add  x4, x1, x3             // scales
1:  ld1  {v0.16b, v1.16b}, [x1], #32
    ld1  {v2.h}[0], [x4], #2
    fcvtl v2.4s, v2.4h
    dup  v2.4s, v2.s[0]
    sxtl  v3.8h, v0.8b
    sxtl2 v4.8h, v0.16b
    sxtl  v5.8h, v1.8b
    sxtl2 v6.8h, v1.16b
    sxtl  v16.4s, v3.4h
    sxtl2 v17.4s, v3.8h
    sxtl  v18.4s, v4.4h
    sxtl2 v19.4s, v4.8h
    sxtl  v20.4s, v5.4h
    sxtl2 v21.4s, v5.8h
    sxtl  v22.4s, v6.4h
    sxtl2 v23.4s, v6.8h
    scvtf v16.4s, v16.4s
    scvtf v17.4s, v17.4s
    scvtf v18.4s, v18.4s
    scvtf v19.4s, v19.4s
    scvtf v20.4s, v20.4s
    scvtf v21.4s, v21.4s
    scvtf v22.4s, v22.4s
    scvtf v23.4s, v23.4s
    fmul v16.4s, v16.4s, v2.4s
    fmul v17.4s, v17.4s, v2.4s
    fmul v18.4s, v18.4s, v2.4s
    fmul v19.4s, v19.4s, v2.4s
    fmul v20.4s, v20.4s, v2.4s
    fmul v21.4s, v21.4s, v2.4s
    fmul v22.4s, v22.4s, v2.4s
    fmul v23.4s, v23.4s, v2.4s
    st1  {v16.4s-v19.4s}, [x0], #64
    st1  {v20.4s-v23.4s}, [x0], #64
    subs x3, x3, #32
    b.ne 1b
    ret

// exp constants in v21..v31 (caller of EXPV must load them first)
exp_consts:
    DUPC v21, 0x3f800000        // 1.0
    DUPC v22, 0x42b00000        // 88.0
    DUPC v23, 0xc2ae0000        // -87.0
    DUPC v24, 0x3fb8aa3b        // log2(e)
    DUPC v25, 0x3f318000        // ln2 hi
    DUPC v26, 0xb95e8083        // ln2 lo
    DUPC v27, 0x3ab60b61        // 1/720
    DUPC v28, 0x3c088889        // 1/120
    DUPC v29, 0x3d2aaaab        // 1/24
    DUPC v30, 0x3e2aaaab        // 1/6
    DUPC v31, 0x3f000000        // 1/2
    ret

// d = exp(s) (4 lanes); clobbers t1, t2
.macro EXPV d, s, t1, t2
    fmax  \d\().4s, \s\().4s, v23.4s
    fmin  \d\().4s, \d\().4s, v22.4s
    fmul  \t1\().4s, \d\().4s, v24.4s
    frintn \t1\().4s, \t1\().4s
    fmls  \d\().4s, \t1\().4s, v25.4s
    fmls  \d\().4s, \t1\().4s, v26.4s
    mov   \t2\().16b, v27.16b
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v28.4s
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v29.4s
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v30.4s
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v31.4s
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v21.4s
    fmul  \t2\().4s, \t2\().4s, \d\().4s
    fadd  \t2\().4s, \t2\().4s, v21.4s
    fcvtzs \t1\().4s, \t1\().4s
    shl   \t1\().4s, \t1\().4s, #23
    add   \d\().4s, \t2\().4s, \t1\().4s
.endm

// silu_mul(x0 g, x1 u, x2 n): g = g * sigmoid(g) * u
silu_mul:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    bl   exp_consts
1:  ld1  {v0.4s}, [x0]
    ld1  {v1.4s}, [x1], #16
    fneg v2.4s, v0.4s
    EXPV v3, v2, v4, v5
    fadd v3.4s, v3.4s, v21.4s
    fdiv v0.4s, v0.4s, v3.4s
    fmul v0.4s, v0.4s, v1.4s
    st1  {v0.4s}, [x0], #16
    subs x2, x2, #4
    b.ne 1b
    ldp  x29, x30, [sp], #16
    ret

// vadd(x0 dst, x1 src, x2 n): dst += src
vadd:
1:  ld1  {v0.4s}, [x0]
    ld1  {v1.4s}, [x1], #16
    fadd v0.4s, v0.4s, v1.4s
    st1  {v0.4s}, [x0], #16
    subs x2, x2, #4
    b.ne 1b
    ret

// sincos(d0 angle) -> d0 = sin, d1 = cos (double, Taylor after reduction)
sincos:
    ldr  d2, c_2pi_hi
    ldr  d3, c_2pi_lo
    fdiv d4, d0, d2
    frintn d4, d4
    fmsub d0, d4, d2, d0
    fmsub d0, d4, d3, d0        // r in [-pi, pi]
    fmul d5, d0, d0             // r^2
    fmov d6, d0                 // sin term
    fmov d7, d0                 // sin sum
    fmov d16, #1.0              // cos term
    fmov d17, #1.0              // cos sum
    fmov d18, #1.0              // k
    mov  x9, #14
1:  fadd d19, d18, d18          // 2k
    fmov d20, #1.0
    fadd d20, d19, d20          // 2k+1
    fmov d21, #1.0
    fsub d21, d19, d21          // 2k-1
    fmul d22, d19, d20
    fdiv d22, d5, d22
    fnmul d6, d6, d22
    fadd d7, d7, d6
    fmul d22, d21, d19
    fdiv d22, d5, d22
    fnmul d16, d16, d22
    fadd d17, d17, d16
    fmov d22, #1.0
    fadd d18, d18, d22
    subs x9, x9, #1
    b.ne 1b
    fmov d0, d7
    fmov d1, d17
    ret

// rope_tables(x0 pos): cos/sin for the half head dimension
rope_tables:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    str  d8, [sp, #48]
    ucvtf d8, x0
    ldr  x19, [x28, #G_INVF]
    ldr  x20, [x28, #G_COS]
    ldr  x21, [x28, #G_SIN]
    ldr  x22, [x28, #G_HD]
    lsr  x22, x22, #1
1:  ldr  d0, [x19], #8
    fmul d0, d0, d8
    bl   sincos
    fcvt s0, d0
    fcvt s1, d1
    str  s1, [x20], #4
    str  s0, [x21], #4
    subs x22, x22, #1
    b.ne 1b
    ldr  d8, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #64
    ret

// rope_apply(x0 vec, x1 n_heads): NeoX rotation of halves, in place
rope_apply:
    ldr  x2, [x28, #G_HD]
    lsr  x3, x2, #1             // half
    lsl  x6, x3, #2             // half bytes
1:  cbz  x1, 9f
    ldr  x4, [x28, #G_COS]
    ldr  x5, [x28, #G_SIN]
    mov  x7, x0
    add  x8, x0, x6
    mov  x10, x3
2:  ld1  {v0.4s}, [x7]          // a
    ld1  {v1.4s}, [x8]          // b
    ld1  {v2.4s}, [x4], #16     // cos
    ld1  {v3.4s}, [x5], #16     // sin
    fmul v4.4s, v0.4s, v2.4s
    fmls v4.4s, v1.4s, v3.4s    // a c - b s
    fmul v5.4s, v0.4s, v3.4s
    fmla v5.4s, v1.4s, v2.4s    // a s + b c
    st1  {v4.4s}, [x7], #16
    st1  {v5.4s}, [x8], #16
    subs x10, x10, #4
    b.ne 2b
    add  x0, x0, x2, lsl #2
    sub  x1, x1, #1
    b    1b
9:  ret

// attention(x0 layer, x1 pos, x2 first head, x3 end head): q in QKV, caches
// filled up to pos; out -> XB
attention:
    stp  x29, x30, [sp, #-112]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    stp  x27, x0, [sp, #80]
    str  d8, [sp, #96]
    str  x3, [sp, #104]         // head end
    stp  d9, d10, [sp, #-16]!   // callee-saved halves used below
    sub  sp, sp, #32            // pair path locals: [0] max B, [8] 1/sum A, [16] 1/sum B
    mov  x19, x0                // layer
    add  x20, x1, #1            // n = pos + 1
    ldr  x21, [x28, #G_HD]
    ldr  x22, [x28, #G_KVDIM]
    ldr  x0, [x28, #G_CTX]
    mul  x0, x0, x19
    mul  x0, x0, x22
    lsl  x0, x0, #2
    ldr  x23, [x28, #G_KC]
    add  x23, x23, x0           // layer K base
    ldr  x24, [x28, #G_VC]
    add  x24, x24, x0           // layer V base
    // scale = 1/sqrt(hd)
    ucvtf s8, x21
    fsqrt s8, s8
    fmov s0, #1.0
    fdiv s8, s0, s8
    mov  x25, x2                // first head
.Lat_head:
    ldr  x1, [sp, #48 + 104]
    cmp  x25, x1
    b.hs .Lat_done
    // pair path: heads h, h+1 share one KV head (GQA group even, h even)
    ldr  x0, [x28, #G_NH]
    ldr  x2, [x28, #G_NKV]
    udiv x2, x0, x2
    tst  x2, #1
    b.ne .Lat_single
    tst  x25, #1
    b.ne .Lat_single
    add  x3, x25, #1
    cmp  x3, x1
    b.hs .Lat_single
    bl   attn_pair
    add  x25, x25, #2
    b    .Lat_head
.Lat_single:
    ldr  x0, [x28, #G_NH]
    ldr  x1, [x28, #G_NKV]
    udiv x2, x0, x1             // group
    udiv x26, x25, x2           // kv head
    mul  x26, x26, x21
    ldr  x10, [x28, #G_CTX]     // head-major cache: [layer][kv head][pos][hd]
    mul  x26, x26, x10
    lsl  x26, x26, #2           // kv head byte offset
    ldr  x3, [x28, #G_QKV]
    mul  x4, x25, x21
    add  x3, x3, x4, lsl #2     // q
    ldr  x5, [x28, #G_ATT]
    ldr  x6, [x28, #G_ATT_STRIDE]
    madd x27, x25, x6, x5       // scores
    // scores
    mov  x7, #0
    add  x8, x23, x26
    lsl  x9, x21, #2            // row stride bytes
    movz w10, #0xf149           // -1e30 initial max
    movk w10, #0xff7f, lsl #16  // approx -FLT_MAX
    fmov s9, w10
1:  cmp  x7, x20
    b.hs 3f
    mov  x10, x3
    mov  x11, x8
    mov  x12, x21
    movi v0.16b, #0
    movi v1.16b, #0
2:  ld1  {v2.4s, v3.4s}, [x10], #32
    ld1  {v4.4s, v5.4s}, [x11], #32
    fmla v0.4s, v2.4s, v4.4s
    fmla v1.4s, v3.4s, v5.4s
    subs x12, x12, #8
    b.ne 2b
    fadd v0.4s, v0.4s, v1.4s
    faddp v0.4s, v0.4s, v0.4s
    faddp s0, v0.2s
    fmul s0, s0, s8
    str  s0, [x27, x7, lsl #2]
    fmax s9, s9, s0
    add  x8, x8, x9
    add  x7, x7, #1
    b    1b
3:  // pad to a multiple of 4 with a very negative score
    FMOVC s0, 0xc2f00000        // -120
    fadd s0, s9, s0
4:  tst  x7, #3
    b.eq 5f
    str  s0, [x27, x7, lsl #2]
    add  x7, x7, #1
    b    4b
5:  // softmax
    bl   exp_consts
    dup  v9.4s, v9.s[0]
    movi v10.16b, #0
    mov  x10, x27
    mov  x12, x7
6:  ld1  {v0.4s}, [x10]
    fsub v0.4s, v0.4s, v9.4s
    EXPV v1, v0, v2, v3
    st1  {v1.4s}, [x10], #16
    fadd v10.4s, v10.4s, v1.4s
    subs x12, x12, #4
    b.ne 6b
    faddp v10.4s, v10.4s, v10.4s
    faddp s10, v10.2s
    fmov s0, #1.0
    fdiv s10, s0, s10
    // out = sum_t p_t v_t
    ldr  x13, [x28, #G_XB]
    mul  x4, x25, x21
    add  x13, x13, x4, lsl #2
    mov  x0, x13
    mov  x1, x21
7:  stp  xzr, xzr, [x0], #16
    subs x1, x1, #4
    b.ne 7b
    mov  x7, #0
    add  x8, x24, x26
    lsl  x9, x21, #2            // row stride (w9 was clobbered by constants)
8:  cmp  x7, x20
    b.hs 11f
    ldr  s0, [x27, x7, lsl #2]
    fmul s0, s0, s10
    dup  v0.4s, v0.s[0]
    mov  x10, x13
    mov  x11, x8
    mov  x12, x21
10: ld1  {v1.4s, v2.4s}, [x10]
    ld1  {v3.4s, v4.4s}, [x11], #32
    fmla v1.4s, v3.4s, v0.4s
    fmla v2.4s, v4.4s, v0.4s
    st1  {v1.4s, v2.4s}, [x10], #32
    subs x12, x12, #8
    b.ne 10b
    add  x8, x8, x9
    add  x7, x7, #1
    b    8b
11: add  x25, x25, #1
    b    .Lat_head
.Lat_done:
    add  sp, sp, #32
    ldp  d9, d10, [sp], #16
    ldr  d8, [sp, #96]
    ldp  x27, x0, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #112
    ret


// attn_pair: heads x25 and x25+1 of attention() (shares its registers and
// locals: x20 n, x21 hd, x22 kvdim, x23 K base, x24 V base, s8 scale, sp+0..23).
// Each K/V row is read once for both heads; per head the arithmetic is the
// same instruction sequence as the single-head path, so results are identical.
attn_pair:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    ldr  x0, [x28, #G_NH]
    ldr  x1, [x28, #G_NKV]
    udiv x2, x0, x1
    udiv x26, x25, x2           // kv head
    mul  x26, x26, x21
    ldr  x10, [x28, #G_CTX]     // head-major cache: [layer][kv head][pos][hd]
    mul  x26, x26, x10
    lsl  x26, x26, #2
    ldr  x3, [x28, #G_QKV]
    mul  x4, x25, x21
    add  x3, x3, x4, lsl #2     // q A
    add  x13, x3, x21, lsl #2   // q B
    ldr  x5, [x28, #G_ATT]
    ldr  x6, [x28, #G_ATT_STRIDE]
    madd x27, x25, x6, x5       // scores A
    add  x14, x27, x6           // scores B
    mov  x7, #0
    add  x8, x23, x26
    lsl  x9, x21, #2
    movz w10, #0xf149
    movk w10, #0xff7f, lsl #16
    fmov s9, w10                // max A
    fmov s20, w10               // max B
1:  cmp  x7, x20
    b.hs 3f
    mov  x10, x3
    mov  x15, x13
    mov  x11, x8
    mov  x12, x21
    movi v0.16b, #0
    movi v1.16b, #0
    movi v16.16b, #0
    movi v17.16b, #0
2:  ld1  {v4.4s, v5.4s}, [x11], #32
    ld1  {v2.4s, v3.4s}, [x10], #32
    ld1  {v18.4s, v19.4s}, [x15], #32
    fmla v0.4s, v2.4s, v4.4s
    fmla v1.4s, v3.4s, v5.4s
    fmla v16.4s, v18.4s, v4.4s
    fmla v17.4s, v19.4s, v5.4s
    subs x12, x12, #8
    b.ne 2b
    fadd v0.4s, v0.4s, v1.4s
    faddp v0.4s, v0.4s, v0.4s
    faddp s0, v0.2s
    fmul s0, s0, s8
    str  s0, [x27, x7, lsl #2]
    fmax s9, s9, s0
    fadd v16.4s, v16.4s, v17.4s
    faddp v16.4s, v16.4s, v16.4s
    faddp s16, v16.2s
    fmul s16, s16, s8
    str  s16, [x14, x7, lsl #2]
    fmax s20, s20, s16
    add  x8, x8, x9
    add  x7, x7, #1
    b    1b
3:  str  s20, [sp, #16]         // max B (caller's sp+0)
    stp  x13, x14, [sp, #-16]!
    mov  x0, x27
    mov  x1, x20
    fmov s0, s9
    bl   att_softmax
    ldp  x13, x14, [sp], #16
    str  s0, [sp, #24]          // 1/sum A
    stp  x13, x14, [sp, #-16]!
    mov  x0, x14
    mov  x1, x20
    ldr  s0, [sp, #32]
    bl   att_softmax
    ldp  x13, x14, [sp], #16
    str  s0, [sp, #32]          // 1/sum B
    // p_t = score_t * (1/sum) in place (the value the single path computes inline)
    ldr  s20, [sp, #24]
    ldr  s21, [sp, #32]
    mov  x7, #0
4:  cmp  x7, x20
    b.hs 5f
    ldr  s0, [x27, x7, lsl #2]
    fmul s0, s0, s20
    str  s0, [x27, x7, lsl #2]
    ldr  s0, [x14, x7, lsl #2]
    fmul s0, s0, s21
    str  s0, [x14, x7, lsl #2]
    add  x7, x7, #1
    b    4b
5:  // out = sum_t p_t v_t, 32 dimensions at a time kept in registers:
    // per element the same fmla sequence over t as the single path
    ldr  x10, [x28, #G_XB]
    mul  x4, x25, x21
    add  x10, x10, x4, lsl #2   // out A
    add  x15, x10, x21, lsl #2  // out B
    add  x8, x24, x26           // V row of this kv head, t = 0
    lsl  x9, x21, #2            // row stride
    mov  x12, #0                // dimension offset (floats)
6:  cmp  x12, x21
    b.hs 9f
    movi v16.16b, #0
    movi v17.16b, #0
    movi v18.16b, #0
    movi v19.16b, #0
    movi v20.16b, #0
    movi v21.16b, #0
    movi v22.16b, #0
    movi v23.16b, #0
    movi v24.16b, #0
    movi v25.16b, #0
    movi v26.16b, #0
    movi v27.16b, #0
    movi v28.16b, #0
    movi v29.16b, #0
    movi v30.16b, #0
    movi v31.16b, #0
    add  x11, x8, x12, lsl #2
    mov  x2, x27
    mov  x3, x14
    mov  x7, x20
7:  ld1r {v9.4s}, [x2], #4
    ld1r {v10.4s}, [x3], #4
    ld1  {v0.4s-v3.4s}, [x11]
    add  x13, x11, #64
    ld1  {v4.4s-v7.4s}, [x13]
    fmla v16.4s, v0.4s, v9.4s
    fmla v17.4s, v1.4s, v9.4s
    fmla v18.4s, v2.4s, v9.4s
    fmla v19.4s, v3.4s, v9.4s
    fmla v20.4s, v4.4s, v9.4s
    fmla v21.4s, v5.4s, v9.4s
    fmla v22.4s, v6.4s, v9.4s
    fmla v23.4s, v7.4s, v9.4s
    fmla v24.4s, v0.4s, v10.4s
    fmla v25.4s, v1.4s, v10.4s
    fmla v26.4s, v2.4s, v10.4s
    fmla v27.4s, v3.4s, v10.4s
    fmla v28.4s, v4.4s, v10.4s
    fmla v29.4s, v5.4s, v10.4s
    fmla v30.4s, v6.4s, v10.4s
    fmla v31.4s, v7.4s, v10.4s
    add  x11, x11, x9
    subs x7, x7, #1
    b.ne 7b
    add  x13, x10, x12, lsl #2
    st1  {v16.4s-v19.4s}, [x13], #64
    st1  {v20.4s-v23.4s}, [x13]
    add  x13, x15, x12, lsl #2
    st1  {v24.4s-v27.4s}, [x13], #64
    st1  {v28.4s-v31.4s}, [x13]
    add  x12, x12, #32
    b    6b
9:  ldp  x29, x30, [sp], #16
    ret

// att_softmax(x0 scores, x1 n, s0 max) -> s0 = 1/sum; pads the row to a
// multiple of 4 with max-120 and replaces scores by exp(score - max).
// Same steps as the single-head path in attention().
att_softmax:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    FMOVC s1, 0xc2f00000        // -120
    fadd s1, s0, s1
    mov  x2, x1
1:  tst  x2, #3
    b.eq 2f
    str  s1, [x0, x2, lsl #2]
    add  x2, x2, #1
    b    1b
2:  fmov s6, s0
    stp  x0, x2, [sp, #-16]!
    bl   exp_consts
    ldp  x0, x2, [sp], #16
    dup  v6.4s, v6.s[0]
    movi v7.16b, #0
3:  ld1  {v0.4s}, [x0]
    fsub v0.4s, v0.4s, v6.4s
    EXPV v1, v0, v2, v3
    st1  {v1.4s}, [x0], #16
    fadd v7.4s, v7.4s, v1.4s
    subs x2, x2, #4
    b.ne 3b
    faddp v7.4s, v7.4s, v7.4s
    faddp s7, v7.2s
    fmov s0, #1.0
    fdiv s0, s0, s7
    ldp  x29, x30, [sp], #16
    ret

// argmax(x0 f32*, x1 n) -> x0 index
argmax:
    ldr  s0, [x0]
    mov  x2, #0
    mov  x3, #1
1:  cmp  x3, x1
    b.hs 2f
    ldr  s1, [x0, x3, lsl #2]
    fcmp s1, s0
    b.le 3f
    fmov s0, s1
    mov  x2, x3
3:  add  x3, x3, #1
    b    1b
2:  mov  x0, x2
    ret

// ================================================================ threads
// Workers wait on JOB_GEN (futex), run their share of the current matmul
// job, then bump JOB_DONE. The main thread takes share 0 and spins/futex-
// waits for JOB_DONE == nthreads - 1.

// mm_parallel(x0 out, x1 W, x4 rows, x6 cols); xq/xs from globals
mm_parallel:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    ldr  x19, [x28, #G_NTHR]
    cmp  x19, #1
    b.hi 1f
    // single thread
    ldr  x2, [x28, #G_XQ]
    ldr  x3, [x28, #G_XS]
    mov  x5, x4
    mov  x4, #0
    bl   matmul_q8
    b    9f
1:  str  x0, [x28, #G_JOB_OUT]
    str  x1, [x28, #G_JOB_W]
    str  x4, [x28, #G_JOB_ROWS]
    str  x6, [x28, #G_JOB_COLS]
    adr  x0, mm_share
    bl   run_parallel
9:  ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// run_parallel(x0 fn): fn(i) on every thread i (main thread is 0), then wait
run_parallel:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    str  x0, [x28, #G_JOB_FN]
    str  xzr, [x28, #G_JOB_NEXT] // published by the release store of JOB_GEN
    ldr  x19, [x28, #G_NTHR]
    add  x20, x28, #G_JOB_DONE
    stlr wzr, [x20]
    add  x0, x28, #G_JOB_GEN
    ldr  w1, [x0]
    add  w1, w1, #1
    stlr w1, [x0]
    mov  x1, #1                 // FUTEX_WAKE
    orr  x1, x1, #128           // PRIVATE
    mov  x2, #MAX_THREADS
    mov  x3, #0
    mov  x8, #SYS_futex
    svc  #0
    mov  x0, #0
    ldr  x9, [x28, #G_JOB_FN]
    blr  x9
    sub  x21, x19, #1
2:  ldar w1, [x20]
    cmp  w1, w21
    b.hs 9f
    yield
    b    2b
9:  ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// attn_parallel(x0 layer, x1 pos): attention heads split across the threads
attn_parallel:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    ldr  x9, [x28, #G_NTHR]
    cmp  x9, #1
    b.hi 1f
    mov  x2, #0
    ldr  x3, [x28, #G_NH]
    bl   attention
    b    9f
1:  str  x0, [x28, #G_JOB_LAYER]
    str  x1, [x28, #G_JOB_POS]
    adr  x0, attn_share
    bl   run_parallel
9:  ldp  x29, x30, [sp], #16
    ret

// attn_share(x0 index): heads [i*H/n, (i+1)*H/n)
attn_share:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    ldr  x10, [x28, #G_NH]
    ldr  x11, [x28, #G_NKV]
    udiv x11, x10, x11
    and  x11, x11, #1           // odd GQA group: units are heads
    eor  x19, x11, #1           // even: units are head pairs (shift 1)
1:  mov  x1, #1
    bl   job_grab
    ldr  x10, [x28, #G_NH]
    lsr  x10, x10, x19
    cmp  x0, x10
    b.hs 9f
    lsl  x2, x0, x19
    mov  x3, #1
    lsl  x3, x3, x19
    add  x3, x2, x3
    ldr  x0, [x28, #G_JOB_LAYER]
    ldr  x1, [x28, #G_JOB_POS]
    bl   attention
    b    1b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// job_grab(x1 step) -> x0 = previous G_JOB_NEXT (atomic fetch-add)
job_grab:
    add  x2, x28, #G_JOB_NEXT
1:  ldaxr x0, [x2]
    add  x3, x0, x1
    stlxr w4, x3, [x2]
    cbnz w4, 1b
    ret

// mm_share: take MM_CHUNK-row units until the job is done (fast cores take
// more units; every row is still computed by exactly one thread)
mm_share:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
1:  mov  x1, #MM_CHUNK
    bl   job_grab
    ldr  x10, [x28, #G_JOB_ROWS]
    cmp  x0, x10
    b.hs 9f
    mov  x4, x0
    add  x5, x0, #MM_CHUNK
    cmp  x5, x10
    csel x5, x5, x10, ls
    ldr  x0, [x28, #G_JOB_OUT]
    ldr  x1, [x28, #G_JOB_W]
    ldr  x2, [x28, #G_XQ]
    ldr  x3, [x28, #G_XS]
    ldr  x6, [x28, #G_JOB_COLS]
    bl   matmul_q8
    b    1b
9:  ldp  x29, x30, [sp], #16
    ret

threads_start:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    ldr  x0, [x28, #G_OPT_T]
    str  x0, [x28, #G_NTHR]
    mov  x19, #1
1:  ldr  x0, [x28, #G_NTHR]
    cmp  x19, x0
    b.hs 9f
    mov  x0, #(256 * 1024)
    bl   alloc
    add  x1, x0, #(256 * 1024)  // stack top
    stp  x19, x28, [x1, #-16]!  // index, G for the child
    // clone(flags, stack, ptid, tls, ctid)
    movz x0, #0x0f00            // CLONE_VM|FS|FILES|SIGHAND
    movk x0, #0x0001, lsl #16   // | CLONE_THREAD (0x10000)
    orr  x0, x0, #0x40000       // | CLONE_SYSVSEM
    mov  x2, #0
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_clone
    svc  #0
    cbz  x0, worker_entry
    add  x19, x19, #1
    b    1b
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

worker_entry:
    ldp  x19, x28, [sp], #16
    mov  w20, #0                // last seen generation
1:  add  x0, x28, #G_JOB_GEN
    ldar w1, [x0]
    cmp  w1, w20
    b.ne 3f
    // spin a little, then futex wait
    mov  x21, #2000
2:  yield
    ldar w1, [x0]
    cmp  w1, w20
    b.ne 3f
    subs x21, x21, #1
    b.ne 2b
    mov  w2, w20                // expected value
    mov  x1, #0                 // FUTEX_WAIT
    orr  x1, x1, #128
    mov  x3, #0
    mov  x8, #SYS_futex
    svc  #0
    b    1b
3:  mov  w20, w1
    mov  x0, x19
    ldr  x9, [x28, #G_JOB_FN]
    blr  x9
    add  x0, x28, #G_JOB_DONE
4:  ldaxr w1, [x0]
    add  w1, w1, #1
    stlxr w2, w1, [x0]
    cbnz w2, 4b
    b    1b


// attn_block(x0 layer, x1 pos): QK norm, RoPE (tables for pos must be set),
// K/V into the cache at pos, attention on all threads. In: G_QKV. Out: G_XB.
attn_block:
    stp  x29, x30, [sp, #-80]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    str  x25, [sp, #64]
    str  x2, [sp, #72]          // 0: prepare only (batched prefill)
    mov  x19, x0
    mov  x20, x1
    ldr  x22, [x28, #G_LAYERS]
    ldr  x0, [x28, #G_STRIDE]
    madd x22, x19, x0, x22      // layer base
    // per-head RMSNorm of q and k
    ldr  x23, [x28, #G_QKV]
    ldr  x24, [x28, #G_NH]
1:  mov  x0, x23
    mov  x1, x23
    ldr  x2, [x28, #G_LO_QN]
    add  x2, x22, x2
    ldr  x3, [x28, #G_HD]
    ldr  s0, [x28, #G_EPS]
    bl   rmsnorm
    ldr  x3, [x28, #G_HD]
    add  x23, x23, x3, lsl #2
    subs x24, x24, #1
    b.ne 1b
    ldr  x24, [x28, #G_NKV]     // x23 now points at k
    mov  x25, x23
2:  mov  x0, x23
    mov  x1, x23
    ldr  x2, [x28, #G_LO_KN]
    add  x2, x22, x2
    ldr  x3, [x28, #G_HD]
    ldr  s0, [x28, #G_EPS]
    bl   rmsnorm
    ldr  x3, [x28, #G_HD]
    add  x23, x23, x3, lsl #2
    subs x24, x24, #1
    b.ne 2b
    // RoPE on q and k
    ldr  x0, [x28, #G_QKV]
    ldr  x1, [x28, #G_NH]
    bl   rope_apply
    mov  x0, x25
    ldr  x1, [x28, #G_NKV]
    bl   rope_apply
    // store k, v at pos; head-major cache [layer][kv head][pos][hd]
    ldr  x2, [x28, #G_KVDIM]
    ldr  x3, [x28, #G_CTX]
    mul  x4, x19, x3
    mul  x4, x4, x2
    lsl  x4, x4, #2             // layer base
    ldr  x10, [x28, #G_HD]
    mul  x11, x20, x10
    add  x4, x4, x11, lsl #2    // + pos * hd
    mul  x11, x3, x10
    lsl  x11, x11, #2           // bytes per kv head region (ctx * hd * 4)
    ldr  x5, [x28, #G_KC]
    add  x5, x5, x4
    ldr  x6, [x28, #G_VC]
    add  x6, x6, x4
    add  x7, x25, x2, lsl #2    // v source
    ldr  x12, [x28, #G_NKV]
4:  mov  x13, x5
    mov  x14, x6
    mov  x8, x10
3:  ld1  {v0.4s}, [x25], #16
    st1  {v0.4s}, [x13], #16
    ld1  {v1.4s}, [x7], #16
    st1  {v1.4s}, [x14], #16
    subs x8, x8, #4
    b.ne 3b
    add  x5, x5, x11
    add  x6, x6, x11
    subs x12, x12, #1
    b.ne 4b
    // attention -> XB
    ldr  x0, [sp, #72]
    cbz  x0, 8f
    mov  x0, x19
    mov  x1, x20
    bl   attn_parallel
8:  ldr  x25, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #80
    ret


// ================================================================ batched attention
// attnb_parallel(x0 layer, x1 pos0, x2 nb): attention of nb prompt tokens at
// pos0.. (their K/V already in the cache). Token b sees positions <= pos0+b.
// q from G_BQKV, out to G_BXB, score rows in G_ATTB. Each token/head runs the
// same instruction sequence as attention()/attn_pair over positions in the same
// order, so results are bit-identical; only the K/V rows are shared, so they
// come from memory once per batch instead of once per token.
attnb_parallel:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    ldr  x9, [x28, #G_NH]
    ldr  x10, [x28, #G_NKV]
    udiv x9, x9, x10
    tbz  x9, #0, 5f
    // odd GQA group: one token at a time through attention()
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    mov  x19, x0
    mov  x20, x1
    mov  x21, x2
    mov  x22, #0
1:  cmp  x22, x21
    b.hs 2f
    ldr  x0, [x28, #G_QDIM]
    ldr  x1, [x28, #G_KVDIM]
    add  x0, x0, x1, lsl #1
    lsl  x0, x0, #2
    TPTR x0, G_BQKV, x22, x0
    str  x0, [x28, #G_QKV]
    ldr  x0, [x28, #G_MAXK]
    lsl  x0, x0, #2
    TPTR x0, G_BXB, x22, x0
    str  x0, [x28, #G_XB]
    mov  x0, x19
    add  x1, x20, x22
    bl   attn_parallel
    add  x22, x22, #1
    b    1b
2:  ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    b    9f
5:  str  x0, [x28, #G_JOB_LAYER]
    str  x1, [x28, #G_JOB_POS]
    str  x2, [x28, #G_JOB_NB]
    ldr  x9, [x28, #G_NTHR]
    cmp  x9, #1
    b.hi 1f
    mov  x3, #0
    ldr  x4, [x28, #G_NH]
    bl   attnb_heads
    b    9f
1:  adr  x0, attnb_share
    bl   run_parallel
9:  ldp  x29, x30, [sp], #48
    ret

// attnb_share(x0 index): head range by pairs, like attn_share
attnb_share:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
1:  mov  x1, #1
    bl   job_grab
    ldr  x10, [x28, #G_NH]
    lsr  x10, x10, #1
    cmp  x0, x10
    b.hs 9f
    lsl  x3, x0, #1
    add  x4, x3, #2
    ldr  x0, [x28, #G_JOB_LAYER]
    ldr  x1, [x28, #G_JOB_POS]
    ldr  x2, [x28, #G_JOB_NB]
    bl   attnb_heads
    b    1b
9:  ldp  x29, x30, [sp], #16
    ret

// attnb_heads(x0 layer, x1 pos0, x2 nb, x3 first head, x4 end head): head pairs
// (GQA group even; forward_batch checks). Registers:
//   x19 pos0, x20 nb, x21 hd, x22 kv row stride (bytes), x23 K base, x24 V base,
//   x25 head, x26 kv head offset, x27 q/out/row stride table on the stack
attnb_heads:
    stp  x29, x30, [sp, #-176]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    stp  x27, x4, [sp, #80]     // [88] end head
    stp  d8, d9, [sp, #96]
    stp  d10, d11, [sp, #112]
    // [128] q stride, [136] out stride, [144] att row stride, [152] maxima base
    mov  x19, x1
    mov  x20, x2
    mov  x25, x3
    ldr  x21, [x28, #G_HD]
    ldr  x22, [x28, #G_KVDIM]
    ldr  x5, [x28, #G_CTX]
    mul  x5, x5, x0
    mul  x5, x5, x22
    lsl  x5, x5, #2
    ldr  x23, [x28, #G_KC]
    add  x23, x23, x5
    ldr  x24, [x28, #G_VC]
    add  x24, x24, x5
    lsl  x22, x21, #2           // row stride bytes (head-major: one head's row)
    ldr  x0, [x28, #G_QDIM]
    ldr  x1, [x28, #G_KVDIM]
    add  x0, x0, x1, lsl #1
    lsl  x0, x0, #2
    str  x0, [sp, #128]
    ldr  x0, [x28, #G_MAXK]
    lsl  x0, x0, #2
    str  x0, [sp, #136]
    ldr  x0, [x28, #G_ATT_STRIDE]
    str  x0, [sp, #144]
    ucvtf s8, x21
    fsqrt s8, s8
    fmov s0, #1.0
    fdiv s8, s0, s8
    sub  sp, sp, #(PB * 8 * 2)  // per token: max A, max B, 1/sum A, 1/sum B (4 x f32)
.Lab_pair:
    ldr  x0, [sp, #(PB * 16) + 88]
    cmp  x25, x0
    b.hs .Lab_done
    ldr  x0, [x28, #G_NH]
    ldr  x1, [x28, #G_NKV]
    udiv x2, x0, x1
    udiv x26, x25, x2
    mul  x26, x26, x21
    ldr  x10, [x28, #G_CTX]     // head-major cache: [layer][kv head][pos][hd]
    mul  x26, x26, x10
    lsl  x26, x26, #2           // kv head byte offset
    // maxima = -FLT_MAX
    movz w10, #0xf149
    movk w10, #0xff7f, lsl #16
    mov  x0, #0
1:  cmp  x0, x20
    b.hs 2f
    add  x1, sp, x0, lsl #4
    str  w10, [x1]
    str  w10, [x1, #4]
    add  x0, x0, #1
    b    1b
2:  // scores: t over all positions the batch needs
    mov  x27, #0                // t
3:  add  x0, x19, x20
    cmp  x27, x0
    b.hs 10f
    add  x8, x23, x26
    madd x8, x27, x22, x8       // K row
    // first token that sees t: b >= t - pos0
    subs x9, x27, x19
    csel x9, x9, xzr, gt
4:  cmp  x9, x20
    b.hs 9f
    // q A / q B of token b, score rows A / B
    ldr  x10, [x28, #G_BQKV]
    ldr  x11, [sp, #(PB * 16) + 128]
    madd x10, x9, x11, x10
    mul  x11, x25, x21
    add  x10, x10, x11, lsl #2  // q A
    add  x13, x10, x21, lsl #2  // q B
    mov  x11, x8
    mov  x12, x21
    movi v0.16b, #0
    movi v1.16b, #0
    movi v16.16b, #0
    movi v17.16b, #0
5:  ld1  {v4.4s, v5.4s}, [x11], #32
    ld1  {v2.4s, v3.4s}, [x10], #32
    ld1  {v18.4s, v19.4s}, [x13], #32
    fmla v0.4s, v2.4s, v4.4s
    fmla v1.4s, v3.4s, v5.4s
    fmla v16.4s, v18.4s, v4.4s
    fmla v17.4s, v19.4s, v5.4s
    subs x12, x12, #8
    b.ne 5b
    fadd v0.4s, v0.4s, v1.4s
    faddp v0.4s, v0.4s, v0.4s
    faddp s0, v0.2s
    fmul s0, s0, s8
    fadd v16.4s, v16.4s, v17.4s
    faddp v16.4s, v16.4s, v16.4s
    faddp s16, v16.2s
    fmul s16, s16, s8
    bl   .Lab_rows              // x14 row A, x15 row B of token x9
    str  s0, [x14, x27, lsl #2]
    str  s16, [x15, x27, lsl #2]
    add  x1, sp, x9, lsl #4
    ldr  s1, [x1]
    fmax s1, s1, s0
    str  s1, [x1]
    ldr  s1, [x1, #4]
    fmax s1, s1, s16
    str  s1, [x1, #4]
    add  x9, x9, #1
    b    4b
9:  add  x27, x27, #1
    b    3b
10: // softmax per token and head, then p = score * (1/sum) in place
    mov  x9, #0
11: cmp  x9, x20
    b.hs 14f
    bl   .Lab_rows
    add  x1, x19, x9
    add  x1, x1, #1             // n = pos0 + b + 1
    stp  x9, x14, [sp, #-32]!
    stp  x15, x1, [sp, #16]
    mov  x0, x14
    add  x2, sp, #32
    add  x2, x2, x9, lsl #4
    ldr  s0, [x2]
    bl   att_softmax
    ldp  x15, x1, [sp, #16]
    ldp  x9, x14, [sp]
    add  x2, sp, #32
    add  x2, x2, x9, lsl #4
    str  s0, [x2, #8]
    mov  x0, x15
    ldr  s0, [x2, #4]
    bl   att_softmax
    ldp  x15, x1, [sp, #16]
    ldp  x9, x14, [sp], #32
    add  x2, sp, x9, lsl #4
    str  s0, [x2, #12]
    ldr  s20, [x2, #8]
    ldr  s21, [x2, #12]
    mov  x7, #0
12: cmp  x7, x1
    b.hs 13f
    ldr  s0, [x14, x7, lsl #2]
    fmul s0, s0, s20
    str  s0, [x14, x7, lsl #2]
    ldr  s0, [x15, x7, lsl #2]
    fmul s0, s0, s21
    str  s0, [x15, x7, lsl #2]
    add  x7, x7, #1
    b    12b
13: add  x9, x9, #1
    b    11b
14: // out = 0
    mov  x9, #0
15: cmp  x9, x20
    b.hs 17f
    bl   .Lab_out               // x10 out A of token x9
    lsl  x1, x21, #1
16: stp  xzr, xzr, [x10], #16
    subs x1, x1, #4
    b.ne 16b
    add  x9, x9, #1
    b    15b
17: // out_b += p_b(t) * V_t, t ascending; each V row once for the batch
    mov  x27, #0
18: add  x0, x19, x20
    cmp  x27, x0
    b.hs 23f
    add  x8, x24, x26
    madd x8, x27, x22, x8       // V row
    subs x9, x27, x19
    csel x9, x9, xzr, gt
19: cmp  x9, x20
    b.hs 22f
    bl   .Lab_rows
    ldr  s0, [x14, x27, lsl #2]
    dup  v0.4s, v0.s[0]
    ldr  s16, [x15, x27, lsl #2]
    dup  v16.4s, v16.s[0]
    bl   .Lab_out
    add  x13, x10, x21, lsl #2  // out B
    mov  x11, x8
    mov  x12, x21
20: ld1  {v3.4s, v4.4s}, [x11], #32
    ld1  {v1.4s, v2.4s}, [x10]
    fmla v1.4s, v3.4s, v0.4s
    fmla v2.4s, v4.4s, v0.4s
    st1  {v1.4s, v2.4s}, [x10], #32
    ld1  {v5.4s, v6.4s}, [x13]
    fmla v5.4s, v3.4s, v16.4s
    fmla v6.4s, v4.4s, v16.4s
    st1  {v5.4s, v6.4s}, [x13], #32
    subs x12, x12, #8
    b.ne 20b
    add  x9, x9, #1
    b    19b
22: add  x27, x27, #1
    b    18b
23: add  x25, x25, #2
    b    .Lab_pair
.Lab_done:
    add  sp, sp, #(PB * 8 * 2)
    ldp  d10, d11, [sp, #112]
    ldp  d8, d9, [sp, #96]
    ldp  x27, x4, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #176
    ret
// .Lab_rows: x14/x15 = score rows A/B of token x9, head x25 (uses x0, x1)
.Lab_rows:
    ldr  x14, [x28, #G_ATTB]
    ldr  x0, [x28, #G_NH]
    mul  x0, x0, x9
    add  x0, x0, x25            // row index = b * nh + head
    ldr  x1, [x28, #G_ATT_STRIDE]
    madd x14, x0, x1, x14
    add  x15, x14, x1
    ret
// .Lab_out: x10 = out A of token x9, head x25 (uses x0, x1)
.Lab_out:
    ldr  x10, [x28, #G_BXB]
    ldr  x0, [x28, #G_MAXK]
    lsl  x0, x0, #2
    madd x10, x9, x0, x10
    mul  x1, x25, x21
    add  x10, x10, x1, lsl #2
    ret

// ================================================================ forward
// forward(x0 token, x1 pos, x2 want_logits)
forward:
    stp  x29, x30, [sp, #-96]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    str  x27, [sp, #80]
    mov  x20, x1                // pos
    mov  x21, x2                // want logits
    // x = embedding row
    mov  x2, x0
    ldr  x0, [x28, #G_X]
    ldr  x1, [x28, #G_EMB]
    ldr  x3, [x28, #G_DIM]
    bl   embed_row
    mov  x0, x20
    bl   rope_tables
    mov  x19, #0                // layer
.Lfw_layer:
    ldr  x0, [x28, #G_NL]
    cmp  x19, x0
    b.hs .Lfw_head
    ldr  x22, [x28, #G_LAYERS]
    ldr  x0, [x28, #G_STRIDE]
    madd x22, x19, x0, x22      // layer base
    ldr  s0, [x28, #G_EPS]
    // xb = rmsnorm(x) * attn_norm
    ldr  x0, [x28, #G_XB]
    ldr  x1, [x28, #G_X]
    mov  x2, x22
    ldr  x3, [x28, #G_DIM]
    bl   rmsnorm
    ldr  x0, [x28, #G_XQ]
    ldr  x1, [x28, #G_XS]
    ldr  x2, [x28, #G_XB]
    ldr  x3, [x28, #G_DIM]
    bl   quantize_q8
    // qkv = [Wq; Wk; Wv] xb
    ldr  x0, [x28, #G_QKV]
    ldr  x1, [x28, #G_LO_QKV]
    add  x1, x22, x1
    ldr  x2, [x28, #G_QDIM]
    ldr  x3, [x28, #G_KVDIM]
    add  x4, x2, x3, lsl #1
    ldr  x6, [x28, #G_DIM]
    bl   mm_parallel
    mov  x0, x19
    mov  x1, x20
    mov  x2, #1
    bl   attn_block
    // o projection
    ldr  x0, [x28, #G_XQ]
    ldr  x1, [x28, #G_XS]
    ldr  x2, [x28, #G_XB]
    ldr  x3, [x28, #G_QDIM]
    bl   quantize_q8
    ldr  x0, [x28, #G_XB2]
    ldr  x1, [x28, #G_LO_O]
    add  x1, x22, x1
    ldr  x4, [x28, #G_DIM]
    ldr  x6, [x28, #G_QDIM]
    bl   mm_parallel
    ldr  x0, [x28, #G_X]
    ldr  x1, [x28, #G_XB2]
    ldr  x2, [x28, #G_DIM]
    bl   vadd
    // FFN
    ldr  x0, [x28, #G_XB]
    ldr  x1, [x28, #G_X]
    ldr  x2, [x28, #G_LO_FN]
    add  x2, x22, x2
    ldr  x3, [x28, #G_DIM]
    ldr  s0, [x28, #G_EPS]
    bl   rmsnorm
    ldr  x0, [x28, #G_XQ]
    ldr  x1, [x28, #G_XS]
    ldr  x2, [x28, #G_XB]
    ldr  x3, [x28, #G_DIM]
    bl   quantize_q8
    ldr  x0, [x28, #G_HB]
    ldr  x1, [x28, #G_LO_GU]
    add  x1, x22, x1
    ldr  x4, [x28, #G_HID]
    lsl  x4, x4, #1
    ldr  x6, [x28, #G_DIM]
    bl   mm_parallel
    ldr  x0, [x28, #G_HB]
    ldr  x2, [x28, #G_HID]
    add  x1, x0, x2, lsl #2
    bl   silu_mul
    ldr  x0, [x28, #G_XQ]
    ldr  x1, [x28, #G_XS]
    ldr  x2, [x28, #G_HB]
    ldr  x3, [x28, #G_HID]
    bl   quantize_q8
    ldr  x0, [x28, #G_XB2]
    ldr  x1, [x28, #G_LO_DOWN]
    add  x1, x22, x1
    ldr  x4, [x28, #G_DIM]
    ldr  x6, [x28, #G_HID]
    bl   mm_parallel
    ldr  x0, [x28, #G_X]
    ldr  x1, [x28, #G_XB2]
    ldr  x2, [x28, #G_DIM]
    bl   vadd
    add  x19, x19, #1
    b    .Lfw_layer
.Lfw_head:
    cbz  x21, .Lfw_ret
    ldr  x0, [x28, #G_XB]
    ldr  x1, [x28, #G_X]
    ldr  x2, [x28, #G_FNORM]
    ldr  x3, [x28, #G_DIM]
    ldr  s0, [x28, #G_EPS]
    bl   rmsnorm
    ldr  x0, [x28, #G_XQ]
    ldr  x1, [x28, #G_XS]
    ldr  x2, [x28, #G_XB]
    ldr  x3, [x28, #G_DIM]
    bl   quantize_q8
    ldr  x0, [x28, #G_LOGITS]
    ldr  x1, [x28, #G_HEAD]
    ldr  x4, [x28, #G_VOCAB]
    ldr  x6, [x28, #G_DIM]
    bl   mm_parallel
.Lfw_ret:
    ldr  x27, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #96
    ret


// ================================================================ batched matmul
// One pass over the weights for several tokens. Per token the arithmetic is
// exactly that of matmul_q8 (same block sums, same scale product ws*xs, same
// fmla order and final reduction), so results are bit-identical.

// TOKB P, S, A: one token's 4 blocks against the weights in v0..v7, scales v30
.macro TOKB P, S, A
    ld1  {v16.16b-v19.16b}, [\P], #64
    BLK  v20, v21, v0, v1, v16, v17
    BLK  v22, v21, v2, v3, v18, v19
    ld1  {v16.16b-v19.16b}, [\P], #64
    BLK  v24, v21, v4, v5, v16, v17
    BLK  v25, v21, v6, v7, v18, v19
    addp v20.4s, v20.4s, v22.4s
    addp v24.4s, v24.4s, v25.4s
    addp v20.4s, v20.4s, v24.4s
    scvtf v20.4s, v20.4s
    ld1  {v26.4s}, [\S], #16
    fmul v26.4s, v30.4s, v26.4s
    fmla \A\().4s, v20.4s, v26.4s
.endm

// mm_batch(x0 out, x1 W, x4 r0, x5 r1, x6 cols, x7 nb): token t's activations
// at G_BXQ + t*maxk / G_BXS + t*maxk/8, its output at out + t*G_JOB_OSTR
mm_batch_v80:
    stp  x29, x30, [sp, #-112]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    stp  x27, x0, [sp, #80]
    stp  x1, x7, [sp, #96]
    add  x9, x6, x6, lsr #4     // row bytes
    madd x10, x4, x9, x1        // row pointer
    ldr  x24, [x28, #G_MAXK]    // xq stride
    lsr  x25, x24, #3           // xs stride
    ldr  x26, [x28, #G_JOB_OSTR]
1:  cmp  x4, x5
    b.hs 9f
    mov  x22, #0                // token group start
2:  ldr  x7, [sp, #104]
    cmp  x22, x7
    b.hs 8f
    ldr  x13, [x28, #G_BXQ]
    madd x13, x22, x24, x13
    add  x14, x13, x24
    add  x15, x14, x24
    add  x16, x15, x24
    ldr  x17, [x28, #G_BXS]
    madd x17, x22, x25, x17
    add  x18, x17, x25
    add  x19, x18, x25
    add  x20, x19, x25
    mov  x11, x10               // codes
    add  x12, x10, x6           // fp16 scales
    mov  x21, x6
    movi v27.16b, #0
    movi v28.16b, #0
    movi v29.16b, #0
    movi v31.16b, #0
3:  ld1  {v0.16b-v3.16b}, [x11], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    ld1  {v30.4h}, [x12], #8
    fcvtl v30.4s, v30.4h
    TOKB x13, x17, v27
    TOKB x14, x18, v28
    TOKB x15, x19, v29
    TOKB x16, x20, v31
    subs x21, x21, #128
    b.ne 3b
    // reduce and store the 4 tokens' outputs for this row
    ldr  x0, [sp, #88]
    add  x0, x0, x4, lsl #2
    madd x0, x22, x26, x0
    faddp v27.4s, v27.4s, v27.4s
    faddp s27, v27.2s
    str  s27, [x0]
    add  x0, x0, x26
    faddp v28.4s, v28.4s, v28.4s
    faddp s28, v28.2s
    str  s28, [x0]
    add  x0, x0, x26
    faddp v29.4s, v29.4s, v29.4s
    faddp s29, v29.2s
    str  s29, [x0]
    add  x0, x0, x26
    faddp v31.4s, v31.4s, v31.4s
    faddp s31, v31.2s
    str  s31, [x0]
    add  x22, x22, #4
    b    2b
8:  add  x10, x10, x9
    add  x4, x4, #1
    b    1b
9:  ldp  x27, x0, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #112
    ret

    .arch armv8.2-a+dotprod
.macro TOKBDP P, S, A
    ld1  {v16.16b-v19.16b}, [\P], #64
    BLKDP v20, v21, v0, v1, v16, v17
    BLKDP v22, v21, v2, v3, v18, v19
    ld1  {v16.16b-v19.16b}, [\P], #64
    BLKDP v24, v21, v4, v5, v16, v17
    BLKDP v25, v21, v6, v7, v18, v19
    addp v20.4s, v20.4s, v22.4s
    addp v24.4s, v24.4s, v25.4s
    addp v20.4s, v20.4s, v24.4s
    scvtf v20.4s, v20.4s
    ld1  {v26.4s}, [\S], #16
    fmul v26.4s, v30.4s, v26.4s
    fmla \A\().4s, v20.4s, v26.4s
.endm

// mm_batch(x0 out, x1 W, x4 r0, x5 r1, x6 cols, x7 nb): token t's activations
// at G_BXQ + t*maxk / G_BXS + t*maxk/8, its output at out + t*G_JOB_OSTR
mm_batch_dp:
    stp  x29, x30, [sp, #-112]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    stp  x27, x0, [sp, #80]
    stp  x1, x7, [sp, #96]
    add  x9, x6, x6, lsr #4     // row bytes
    madd x10, x4, x9, x1        // row pointer
    ldr  x24, [x28, #G_MAXK]    // xq stride
    lsr  x25, x24, #3           // xs stride
    ldr  x26, [x28, #G_JOB_OSTR]
1:  cmp  x4, x5
    b.hs 9f
    mov  x22, #0                // token group start
2:  ldr  x7, [sp, #104]
    cmp  x22, x7
    b.hs 8f
    ldr  x13, [x28, #G_BXQ]
    madd x13, x22, x24, x13
    add  x14, x13, x24
    add  x15, x14, x24
    add  x16, x15, x24
    ldr  x17, [x28, #G_BXS]
    madd x17, x22, x25, x17
    add  x18, x17, x25
    add  x19, x18, x25
    add  x20, x19, x25
    mov  x11, x10               // codes
    add  x12, x10, x6           // fp16 scales
    mov  x21, x6
    movi v27.16b, #0
    movi v28.16b, #0
    movi v29.16b, #0
    movi v31.16b, #0
3:  ld1  {v0.16b-v3.16b}, [x11], #64
    ld1  {v4.16b-v7.16b}, [x11], #64
    ld1  {v30.4h}, [x12], #8
    fcvtl v30.4s, v30.4h
    TOKBDP x13, x17, v27
    TOKBDP x14, x18, v28
    TOKBDP x15, x19, v29
    TOKBDP x16, x20, v31
    subs x21, x21, #128
    b.ne 3b
    // reduce and store the 4 tokens' outputs for this row
    ldr  x0, [sp, #88]
    add  x0, x0, x4, lsl #2
    madd x0, x22, x26, x0
    faddp v27.4s, v27.4s, v27.4s
    faddp s27, v27.2s
    str  s27, [x0]
    add  x0, x0, x26
    faddp v28.4s, v28.4s, v28.4s
    faddp s28, v28.2s
    str  s28, [x0]
    add  x0, x0, x26
    faddp v29.4s, v29.4s, v29.4s
    faddp s29, v29.2s
    str  s29, [x0]
    add  x0, x0, x26
    faddp v31.4s, v31.4s, v31.4s
    faddp s31, v31.2s
    str  s31, [x0]
    add  x22, x22, #4
    b    2b
8:  add  x10, x10, x9
    add  x4, x4, #1
    b    1b
9:  ldp  x27, x0, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #112
    ret

    .arch armv8-a

// mmb_share: dynamic MM_CHUNK-row units of the current batch job
mmb_share:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
1:  mov  x1, #MM_CHUNK
    bl   job_grab
    ldr  x10, [x28, #G_JOB_ROWS]
    cmp  x0, x10
    b.hs 9f
    mov  x4, x0
    add  x5, x0, #MM_CHUNK
    cmp  x5, x10
    csel x5, x5, x10, ls
    ldr  x0, [x28, #G_JOB_OUT]
    ldr  x1, [x28, #G_JOB_W]
    ldr  x6, [x28, #G_JOB_COLS]
    ldr  x7, [x28, #G_JOB_NB]
    bl   mm_batch
    b    1b
9:  ldp  x29, x30, [sp], #16
    ret

// mmb_parallel(x0 out, x1 W, x4 rows, x6 cols, x7 nb, x5 out stride bytes)
mmb_parallel:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x0, [x28, #G_JOB_OUT]
    str  x1, [x28, #G_JOB_W]
    str  x4, [x28, #G_JOB_ROWS]
    str  x6, [x28, #G_JOB_COLS]
    str  x7, [x28, #G_JOB_NB]
    str  x5, [x28, #G_JOB_OSTR]
    ldr  x9, [x28, #G_NTHR]
    cmp  x9, #1
    b.hi 1f
    mov  x5, x4
    mov  x4, #0
    bl   mm_batch
    b    9f
1:  adr  x0, mmb_share
    bl   run_parallel
9:  ldp  x29, x30, [sp], #16
    ret

// ================================================================ batched forward
// forward_batch(x0 tokens u32*, x1 pos0, x2 nb): runs nb (multiple of 4, <= PB)
// prompt tokens through all layers with one weight pass per matrix. No logits.
// Every per-token step is the same code as forward, so the KV cache ends up
// bit-identical to nb calls of forward.


forward_batch:
    stp  x29, x30, [sp, #-128]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    str  x27, [sp, #80]
    mov  x23, x0                // tokens
    mov  x20, x1                // pos0
    mov  x21, x2                // nb
    ldr  x0, [x28, #G_QKV]
    ldr  x1, [x28, #G_XB]
    stp  x0, x1, [sp, #96]      // saved single-token buffers
    // strides (bytes)
    ldr  x0, [x28, #G_DIM]
    lsl  x0, x0, #2
    str  x0, [sp, #112]         // dim*4
    // embeddings
    mov  x24, #0
1:  cmp  x24, x21
    b.hs 2f
    ldr  x0, [sp, #112]
    TPTR x0, G_BX, x24, x0
    ldr  x1, [x28, #G_EMB]
    ldr  w2, [x23, x24, lsl #2]
    ldr  x3, [x28, #G_DIM]
    bl   embed_row
    add  x24, x24, #1
    b    1b
2:  mov  x19, #0                // layer
.Lfb_layer:
    ldr  x0, [x28, #G_NL]
    cmp  x19, x0
    b.hs .Lfb_done
    ldr  x22, [x28, #G_LAYERS]
    ldr  x0, [x28, #G_STRIDE]
    madd x22, x19, x0, x22
    // attention input: rmsnorm + quantize per token
    mov  x24, #0
3:  cmp  x24, x21
    b.hs 4f
    mov  x0, x22                // weights: attn_norm
    mov  x1, #0
    bl   fb_norm_quant_bx
    add  x24, x24, #1
    b    3b
4:  ldr  x0, [x28, #G_QDIM]
    ldr  x1, [x28, #G_KVDIM]
    add  x4, x0, x1, lsl #1     // rows
    lsl  x5, x4, #2             // out stride
    ldr  x0, [x28, #G_BQKV]
    ldr  x1, [x28, #G_LO_QKV]
    add  x1, x22, x1
    ldr  x6, [x28, #G_DIM]
    mov  x7, x21
    bl   mmb_parallel
    // QK norm, RoPE and K/V for every token of the batch, in position order
    mov  x24, #0
5:  cmp  x24, x21
    b.hs 51f
    ldr  x0, [x28, #G_QDIM]
    ldr  x1, [x28, #G_KVDIM]
    add  x0, x0, x1, lsl #1
    lsl  x0, x0, #2
    TPTR x0, G_BQKV, x24, x0
    str  x0, [x28, #G_QKV]
    add  x0, x20, x24
    bl   rope_tables
    mov  x0, x19
    add  x1, x20, x24
    mov  x2, #0
    bl   attn_block
    add  x24, x24, #1
    b    5b
51: // attention for all tokens: each K/V row is read once for the whole batch
    mov  x0, x19
    mov  x1, x20
    mov  x2, x21
    bl   attnb_parallel
    mov  x24, #0
52: cmp  x24, x21
    b.hs 6f
    ldr  x1, [x28, #G_MAXK]
    lsl  x1, x1, #2
    TPTR x1, G_BXB, x24, x1
    mov  x0, x24
    ldr  x2, [x28, #G_QDIM]
    bl   fb_quant_tok
    add  x24, x24, #1
    b    52b
6:  ldp  x0, x1, [sp, #96]
    str  x0, [x28, #G_QKV]
    str  x1, [x28, #G_XB]
    // o projection, residual
    ldr  x4, [x28, #G_DIM]
    ldr  x5, [sp, #112]
    ldr  x0, [x28, #G_BXB2]
    ldr  x1, [x28, #G_LO_O]
    add  x1, x22, x1
    ldr  x6, [x28, #G_QDIM]
    mov  x7, x21
    bl   mmb_parallel
    bl   fb_residual
    // FFN input
    mov  x24, #0
7:  cmp  x24, x21
    b.hs 8f
    ldr  x0, [x28, #G_LO_FN]
    add  x0, x22, x0
    mov  x1, #0
    bl   fb_norm_quant_bx
    add  x24, x24, #1
    b    7b
8:  ldr  x4, [x28, #G_HID]
    lsl  x4, x4, #1
    lsl  x5, x4, #2
    ldr  x0, [x28, #G_BHB]
    ldr  x1, [x28, #G_LO_GU]
    add  x1, x22, x1
    ldr  x6, [x28, #G_DIM]
    mov  x7, x21
    bl   mmb_parallel
    mov  x24, #0
10: cmp  x24, x21
    b.hs 11f
    ldr  x0, [x28, #G_HID]
    lsl  x0, x0, #3
    TPTR x0, G_BHB, x24, x0
    str  x0, [sp, #120]
    ldr  x2, [x28, #G_HID]
    add  x1, x0, x2, lsl #2
    bl   silu_mul
    mov  x0, x24
    ldr  x1, [sp, #120]
    ldr  x2, [x28, #G_HID]
    bl   fb_quant_tok
    add  x24, x24, #1
    b    10b
11: ldr  x4, [x28, #G_DIM]
    ldr  x5, [sp, #112]
    ldr  x0, [x28, #G_BXB2]
    ldr  x1, [x28, #G_LO_DOWN]
    add  x1, x22, x1
    ldr  x6, [x28, #G_HID]
    mov  x7, x21
    bl   mmb_parallel
    bl   fb_residual
    add  x19, x19, #1
    b    .Lfb_layer
.Lfb_done:
    ldr  x27, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #128
    ret

// fb_norm_quant_bx(x0 norm weights) for token x24 (caller's register):
// BXB[t] = rmsnorm(BX[t]) * w ; quantized into BXQ[t]/BXS[t]
fb_norm_quant_bx:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    ldr  x0, [x28, #G_MAXK]
    lsl  x0, x0, #2
    TPTR x0, G_BXB, x24, x0
    str  x0, [sp, #24]
    ldr  x1, [x28, #G_DIM]
    lsl  x1, x1, #2
    TPTR x1, G_BX, x24, x1
    ldr  x2, [sp, #16]
    ldr  x3, [x28, #G_DIM]
    ldr  s0, [x28, #G_EPS]
    bl   rmsnorm
    mov  x0, x24
    ldr  x1, [sp, #24]
    ldr  x2, [x28, #G_DIM]
    bl   fb_quant_tok
    ldp  x29, x30, [sp], #32
    ret

// fb_quant_tok(x0 token, x1 src f32*, x2 n): quantize into BXQ[t]/BXS[t]
fb_quant_tok:
    mov  x9, x2
    mov  x10, x1
    ldr  x3, [x28, #G_MAXK]
    TPTR x11, G_BXQ, x0, x3
    lsr  x3, x3, #3
    TPTR x12, G_BXS, x0, x3
    mov  x0, x11
    mov  x1, x12
    mov  x2, x10
    mov  x3, x9
    b    quantize_q8

// fb_residual: BX[t] += BXB2[t] for t < x21 (caller's register)
fb_residual:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, #0
1:  cmp  x19, x21
    b.hs 9f
    ldr  x2, [x28, #G_DIM]
    lsl  x3, x2, #2
    TPTR x0, G_BX, x19, x3
    TPTR x1, G_BXB2, x19, x3
    bl   vadd
    add  x19, x19, #1
    b    1b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// prefill(x0 tokens u32*, x1 count, x2 pos0): all but the last token in
// batches where possible, the last one through forward with logits.
prefill:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    mov  x19, x0
    mov  x20, x1
    mov  x21, x2
    mov  x22, #0                // done
1:  sub  x3, x20, #1            // keep the last token for forward
    sub  x3, x3, x22
    cmp  x3, #PB
    b.lo 2f
    mov  x2, #PB
    b    3f
2:  cmp  x3, #4
    b.lo 4f
    mov  x2, #4
3:  add  x0, x19, x22, lsl #2
    add  x1, x21, x22
    str  x2, [sp, #-16]!
    bl   forward_batch
    ldr  x2, [sp], #16
    add  x22, x22, x2
    b    1b
4:  cmp  x22, x20
    b.hs 9f
    ldr  w0, [x19, x22, lsl #2]
    add  x1, x21, x22
    sub  x2, x20, #1
    cmp  x22, x2
    cset x2, eq
    bl   forward
    add  x22, x22, #1
    b    4b
9:  ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// ================================================================ tokenizer
// bpe(x0 text, x1 len, x2 out u32*) -> x0 count (out must hold len entries)
bpe:
    cbz  x1, 9f
    ldr  x3, [x28, #G_B2T]
    mov  x4, #0
1:  ldrb w5, [x0, x4]
    ldr  w5, [x3, x5, lsl #2]
    str  w5, [x2, x4, lsl #2]
    add  x4, x4, #1
    cmp  x4, x1
    b.lo 1b
    mov  x0, x1                 // n
    ldr  x3, [x28, #G_HT]
    ldr  x4, [x28, #G_HT_MASK]
    movz x5, #0x7c15            // 0x9E3779B97F4A7C15
    movk x5, #0x7f4a, lsl #16
    movk x5, #0x79b9, lsl #32
    movk x5, #0x9e37, lsl #48
2:  cmp  x0, #2
    b.lo 8f
    mov  w6, #-1                // best rank
    mov  x7, #-1                // best idx
    mov  w8, #0                 // best merged
    mov  x9, #0                 // i
    sub  x10, x0, #1
3:  cmp  x9, x10
    b.hs 6f
    ldr  w11, [x2, x9, lsl #2]
    add  x12, x9, #1
    ldr  w12, [x2, x12, lsl #2]
    orr  x11, x12, x11, lsl #32 // key
    mul  x12, x11, x5
    lsr  x12, x12, #45          // 64 - 19
4:  add  x13, x3, x12, lsl #4
    ldr  w14, [x13, #12]        // rank
    cmn  w14, #1
    b.eq 5f
    ldr  x15, [x13]
    cmp  x15, x11
    b.eq 7f
    add  x12, x12, #1
    and  x12, x12, x4
    b    4b
7:  cmp  w14, w6
    b.hs 5f
    mov  w6, w14
    mov  x7, x9
    ldr  w8, [x13, #8]
5:  add  x9, x9, #1
    b    3b
6:  cmn  x7, #1
    b.eq 8f
    str  w8, [x2, x7, lsl #2]
    add  x9, x7, #1
10: cmp  x9, x10
    b.hs 11f
    add  x12, x9, #1
    ldr  w13, [x2, x12, lsl #2]
    str  w13, [x2, x9, lsl #2]
    mov  x9, x12
    b    10b
11: sub  x0, x0, #1
    b    2b
8:  ret
9:  mov  x0, #0
    ret

// write_token(x0 id): raw bytes of the token to stdout
write_token:
    ldr  x1, [x28, #G_VOCAB]
    cmp  x0, x1
    b.hs 1f
    ldr  x1, [x28, #G_TOFF]
    add  x1, x1, x0, lsl #2
    ldp  w2, w3, [x1]
    sub  w3, w3, w2
    cbz  w3, 1f
    ldr  x1, [x28, #G_TBYTES]
    add  x1, x1, x2
    mov  x2, x3
    mov  x0, #1
    b    write_all
1:  ret



// read_line -> x0 = length of the next stdin line in G_LINE (NUL-terminated),
// -1 at end of input. Bytes after the newline stay buffered in G_LBUF.
read_line:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    ldr  x19, [x28, #G_LBUF]
    cbnz x19, 1f
    mov  x0, #8192
    bl   alloc
    str  x0, [x28, #G_LBUF]
    mov  x19, x0
1:  ldr  x20, [x28, #G_LBUFN]
    // newline in the buffer?
    mov  x3, #0
2:  cmp  x3, x20
    b.hs 5f
    ldrb w4, [x19, x3]
    cmp  w4, #10
    b.eq 3f
    add  x3, x3, #1
    b    2b
3:  // copy line, drop a trailing \r, shift the rest down
    ldr  x5, [x28, #G_LINE]
    mov  x6, #0
4:  cmp  x6, x3
    b.hs 6f
    ldrb w7, [x19, x6]
    strb w7, [x5, x6]
    add  x6, x6, #1
    b    4b
6:  mov  x0, x3
    cbz  x0, 7f
    sub  x7, x0, #1
    ldrb w8, [x5, x7]
    cmp  w8, #13
    csel x0, x7, x0, eq
7:  strb wzr, [x5, x0]
    add  x3, x3, #1             // skip the newline
    sub  x20, x20, x3
    mov  x6, #0
8:  cmp  x6, x20
    b.hs 9f
    ldrb w7, [x19, x3]
    strb w7, [x19, x6]
    add  x3, x3, #1
    add  x6, x6, #1
    b    8b
9:  str  x20, [x28, #G_LBUFN]
    b    20f
5:  // need more input (a line longer than the buffer is cut)
    mov  x0, #8000
    cmp  x20, x0
    b.lo 10f
    mov  w4, #10
    strb w4, [x19, x20]
    add  x20, x20, #1
    str  x20, [x28, #G_LBUFN]
    b    1b
10: mov  x0, #0
    add  x1, x19, x20
    mov  x2, #8000
    sub  x2, x2, x20
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 11f
    add  x20, x20, x0
    str  x20, [x28, #G_LBUFN]
    b    1b
11: cbz  x20, 12f               // EOF: a last line without newline
    mov  w4, #10
    strb w4, [x19, x20]
    add  x20, x20, #1
    str  x20, [x28, #G_LBUFN]
    b    1b
12: mov  x0, #-1
20: ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret


// load_sys_file: system prompt from the -S file (up to 64 KiB)
load_sys_file:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x0, #65536
    bl   alloc
    mov  x19, x0
    mov  x0, #AT_FDCWD
    ldr  x1, [x28, #G_OPT_SFILE]
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 8f
    mov  x20, x0
    mov  x1, x19
    mov  x2, #65535
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 8f
    strb wzr, [x19, x0]
    str  x19, [x28, #G_OPT_SYS]
    mov  x0, x20
    mov  x8, #SYS_close
    svc  #0
    b    9f
8:  adr  x0, msg_sfile
    b    die
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// unescape(x0 str): "\n" -> newline, "\\" -> "\" in place -> x0 new length
unescape:
    mov  x1, x0                 // read
    mov  x2, x0                 // write
1:  ldrb w3, [x1], #1
    cbz  w3, 9f
    cmp  w3, #'\\'
    b.ne 2f
    ldrb w4, [x1]
    cmp  w4, #'n'
    b.ne 3f
    mov  w3, #10
    add  x1, x1, #1
    b    2f
3:  cmp  w4, #'\\'
    b.ne 2f
    add  x1, x1, #1
2:  strb w3, [x2], #1
    b    1b
9:  strb wzr, [x2]
    sub  x0, x2, x0
    ret

// special_at(x0 text, x1 bytes left) -> x0 token id of a special/added token
// whose text starts here (ids from TOK_ENDOFTEXT up), x1 its length; x0 = -1 if none
special_at:
    ldrb w2, [x0]
    cmp  w2, #'<'
    b.ne 8f
    ldr  x3, [x28, #G_TOFF]
    ldr  x4, [x28, #G_TBYTES]
    ldr  x5, [x28, #G_VOCAB]
    movz x6, #(TOK_ENDOFTEXT & 0xffff)
    movk x6, #(TOK_ENDOFTEXT >> 16), lsl #16
1:  cmp  x6, x5
    b.hs 8f
    add  x7, x3, x6, lsl #2
    ldp  w8, w9, [x7]
    sub  w9, w9, w8             // length
    cbz  w9, 4f
    cmp  x9, x1
    b.hi 4f
    add  x10, x4, x8            // token bytes
    mov  x11, #0
2:  cmp  x11, x9
    b.hs 3f
    ldrb w12, [x10, x11]
    ldrb w13, [x0, x11]
    cmp  w12, w13
    b.ne 4f
    add  x11, x11, #1
    b    2b
3:  mov  x0, x6
    mov  x1, x9
    ret
4:  add  x6, x6, #1
    b    1b
8:  mov  x0, #-1
    ret

// bpe_special(x0 text, x1 len, x2 out u32*) -> x0 count: byte-level BPE on the
// plain stretches, special tokens (<|im_start|>, <tool_call>, ...) by their id
bpe_special:
    stp  x29, x30, [sp, #-80]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    mov  x19, x0                // segment start
    add  x20, x0, x1            // end
    mov  x21, x2                // out
    mov  x22, #0                // count
    mov  x23, x0                // scan
1:  cmp  x23, x20
    b.hs 7f
    mov  x0, x23
    sub  x1, x20, x23
    bl   special_at
    cmn  x0, #1
    b.ne 2f
    add  x23, x23, #1
    b    1b
2:  stp  x0, x1, [sp, #64]
    // plain text before it
    mov  x0, x19
    sub  x1, x23, x19
    add  x2, x21, x22, lsl #2
    bl   bpe
    add  x22, x22, x0
    ldp  x0, x1, [sp, #64]
    str  w0, [x21, x22, lsl #2]
    add  x22, x22, #1
    add  x23, x23, x1
    mov  x19, x23
    b    1b
7:  mov  x0, x19
    sub  x1, x20, x19
    add  x2, x21, x22, lsl #2
    bl   bpe
    add  x0, x22, x0
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #80
    ret

// ================================================================ chat mode
// --chat: the model stays loaded and keeps its KV cache. The system prompt
// (-s) is prefilled once. Each stdin line is one user turn; the answer goes
// to stdout followed by a 0x1e byte (end of turn), stats go to stderr. When
// the context is full, the history is dropped but the system prefix is kept.

// tok_push(w0 token): G_TOKS[x20++] (x19 = G_TOKS base, kept by the caller)
.macro TOKPUSH imm
    movz w0, #((\imm) & 0xffff)
    movk w0, #((\imm) >> 16), lsl #16
    str  w0, [x19, x20, lsl #2]
    add  x20, x20, #1
.endm

// prefill_toks(x0 count, x1 want logits of the last): G_TOKS at positions
// G_POS.. (x21 holds the position across calls in run_chat)
run_chat:
    stp  x29, x30, [sp, #-96]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    str  x27, [sp, #80]
    ldr  x19, [x28, #G_TOKS]
    mov  x21, #0                // position
    mov  x0, #4096
    bl   alloc
    str  x0, [x28, #G_LINE]
    // system prefix
    mov  x20, #0
    ldr  x0, [x28, #G_OPT_SYS]
    cbz  x0, 2f
    TOKPUSH TOK_IM_START
    adr  x0, s_system
    mov  x1, #6
    add  x2, x19, x20, lsl #2
    bl   bpe
    add  x20, x20, x0
    TOKPUSH TOK_NL
    ldr  x0, [x28, #G_OPT_SYS]
    bl   strlen
    cmp  x0, #(MAX_PROMPT - 512)
    b.hs .Lrc_long
    mov  x1, x0
    ldr  x0, [x28, #G_OPT_SYS]
    add  x2, x19, x20, lsl #2
    bl   bpe_special
    add  x20, x20, x0
    TOKPUSH TOK_IM_END
    TOKPUSH TOK_NL
    ldr  x0, [x28, #G_CTX]
    sub  x0, x0, #64
    cmp  x20, x0
    b.hs .Lrc_long
    mov  x0, x19
    mov  x1, x20
    mov  x2, x21
    bl   prefill
    add  x21, x21, x20
2:  str  x21, [x28, #G_SYSLEN]
.Lrc_turn:
    bl   read_line
    cmp  x0, #0
    b.lt .Lrc_exit
    ldr  x1, [x28, #G_LINE]
    mov  x3, x0
    mov  x23, x3                // line length
    cbz  x23, .Lrc_end_turn
    // user turn tokens
    mov  x20, #0
    TOKPUSH TOK_IM_START
    TOKPUSH TOK_USER
    TOKPUSH TOK_NL
    cmp  x23, #(MAX_PROMPT - 64)
    b.hs .Lrc_skip
    ldr  x0, [x28, #G_LINE]
    bl   unescape
    mov  x1, x0
    ldr  x0, [x28, #G_LINE]
    add  x2, x19, x20, lsl #2
    bl   bpe_special
    add  x20, x20, x0
    TOKPUSH TOK_IM_END
    TOKPUSH TOK_NL
    TOKPUSH TOK_IM_START
    TOKPUSH TOK_ASSISTANT
    TOKPUSH TOK_NL
    ldr  x0, [x28, #G_OPT_THINK]
    cbnz x0, 5f
    TOKPUSH TOK_THINK_START
    TOKPUSH TOK_NL2
    TOKPUSH TOK_THINK_END
    TOKPUSH TOK_NL2
5:  str  x20, [x28, #G_NPROMPT]
    // room for the turn + answer + closing tokens? else drop the history
    ldr  x24, [x28, #G_CTX]
    ldr  x0, [x28, #G_OPT_N]
    add  x1, x21, x20
    add  x1, x1, x0
    add  x1, x1, #4
    cmp  x1, x24
    b.ls 6f
    ldr  x21, [x28, #G_SYSLEN]
    add  x1, x21, x20
    add  x1, x1, x0
    add  x1, x1, #4
    cmp  x1, x24
    b.hi .Lrc_skip              // a single turn larger than the context
6:  bl   now_ns
    str  x0, [x28, #G_T_PREFILL0]
    mov  x0, x19
    mov  x1, x20
    mov  x2, x21
    bl   prefill
    add  x21, x21, x20
8:  bl   now_ns
    str  x0, [x28, #G_T_PREFILL1]
    // generate
    mov  x22, #0                // generated
    ldr  x23, [x28, #G_OPT_N]
10: cmp  x22, x23
    b.hs 12f
    ldr  x0, [x28, #G_LOGITS]
    ldr  x1, [x28, #G_VOCAB]
    bl   argmax
    mov  x25, x0
    ldr  w1, [x28, #G_EOS1]
    cmp  w25, w1
    b.eq 12f
    ldr  w1, [x28, #G_EOS2]
    cmp  w25, w1
    b.eq 12f
    mov  x0, x25
    bl   write_token
    add  x22, x22, #1
    mov  x0, x25
    mov  x1, x21
    mov  x2, #1
    bl   forward
    add  x21, x21, #1
    b    10b
12: bl   now_ns
    str  x0, [x28, #G_T_DEC1]
    str  x22, [x28, #G_NGEN]
    // close the assistant turn in the cache: <|im_end|> \n
    mov  w0, #(TOK_IM_END & 0xffff)
    movk w0, #(TOK_IM_END >> 16), lsl #16
    mov  x1, x21
    mov  x2, #0
    bl   forward
    add  x21, x21, #1
    mov  w0, #TOK_NL
    mov  x1, x21
    mov  x2, #0
    bl   forward
    add  x21, x21, #1
    mov  x0, #1
    adr  x1, s_nl
    bl   write_str
    bl   print_stats
    b    .Lrc_end_turn
.Lrc_skip:
    mov  x0, #1
    adr  x1, msg_turn_long
    bl   write_str
.Lrc_end_turn:
    mov  x0, #1
    adr  x1, s_eot
    mov  x2, #1
    bl   write_all
    b    .Lrc_turn
.Lrc_exit:
    ldr  x27, [sp, #80]
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #96
    ret
.Lrc_long:
    adr  x0, msg_long
    b    die

// ================================================================ driver
run_prompt:
    stp  x29, x30, [sp, #-96]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    stp  x23, x24, [sp, #48]
    stp  x25, x26, [sp, #64]
    // chat template: [<|im_start|>system\n{sys}<|im_end|>\n] <|im_start|>user\n{prompt}...
    ldr  x19, [x28, #G_TOKS]
    mov  x20, #0                // tokens so far
    ldr  x0, [x28, #G_OPT_SYS]
    cbz  x0, 5f
    bl   strlen
    cmp  x0, #(MAX_PROMPT / 2)
    b.hs .Lrp_long
    mov  w1, #(TOK_IM_START & 0xffff)
    movk w1, #(TOK_IM_START >> 16), lsl #16
    str  w1, [x19]
    adr  x0, s_system
    mov  x1, #6
    add  x2, x19, #4
    bl   bpe                    // "system" through the tokenizer, no hard-coded id
    add  x20, x0, #1
    mov  w1, #TOK_NL
    str  w1, [x19, x20, lsl #2]
    add  x20, x20, #1
    ldr  x0, [x28, #G_OPT_SYS]
    bl   strlen
    mov  x1, x0
    ldr  x0, [x28, #G_OPT_SYS]
    add  x2, x19, x20, lsl #2
    bl   bpe
    add  x20, x20, x0
    mov  w1, #(TOK_IM_END & 0xffff)
    movk w1, #(TOK_IM_END >> 16), lsl #16
    str  w1, [x19, x20, lsl #2]
    add  x20, x20, #1
    mov  w1, #TOK_NL
    str  w1, [x19, x20, lsl #2]
    add  x20, x20, #1
5:  add  x1, x19, x20, lsl #2
    mov  w0, #(TOK_IM_START & 0xffff)
    movk w0, #(TOK_IM_START >> 16), lsl #16
    str  w0, [x1]
    mov  w0, #TOK_USER
    str  w0, [x1, #4]
    mov  w0, #TOK_NL
    str  w0, [x1, #8]
    add  x20, x20, #3
    ldr  x0, [x28, #G_OPT_PROMPT]
    bl   strlen
    add  x2, x0, x20
    cmp  x2, #(MAX_PROMPT - 32)
    b.hs .Lrp_long
    mov  x1, x0
    ldr  x0, [x28, #G_OPT_PROMPT]
    add  x2, x19, x20, lsl #2
    bl   bpe
    add  x20, x20, x0           // count
    add  x1, x19, x20, lsl #2
    mov  w0, #(TOK_IM_END & 0xffff)
    movk w0, #(TOK_IM_END >> 16), lsl #16
    str  w0, [x1], #4
    mov  w0, #TOK_NL
    str  w0, [x1], #4
    mov  w0, #(TOK_IM_START & 0xffff)
    movk w0, #(TOK_IM_START >> 16), lsl #16
    str  w0, [x1], #4
    mov  w0, #(TOK_ASSISTANT & 0xffff)
    movk w0, #(TOK_ASSISTANT >> 16), lsl #16
    str  w0, [x1], #4
    mov  w0, #TOK_NL
    str  w0, [x1], #4
    add  x20, x20, #5
    ldr  x0, [x28, #G_OPT_THINK]
    cbnz x0, 1f
    mov  w0, #(TOK_THINK_START & 0xffff)
    movk w0, #(TOK_THINK_START >> 16), lsl #16
    str  w0, [x1], #4
    mov  w0, #TOK_NL2
    str  w0, [x1], #4
    mov  w0, #(TOK_THINK_END & 0xffff)
    movk w0, #(TOK_THINK_END >> 16), lsl #16
    str  w0, [x1], #4
    mov  w0, #TOK_NL2
    str  w0, [x1], #4
    add  x20, x20, #4
1:  str  x20, [x28, #G_NPROMPT]
    ldr  x0, [x28, #G_CTX]
    cmp  x20, x0
    b.hs .Lrp_long
    bl   now_ns
    str  x0, [x28, #G_T_PREFILL0]
    // prefill
    mov  x0, x19
    mov  x1, x20
    mov  x2, #0
    bl   prefill
    mov  x21, x20
3:  bl   now_ns
    str  x0, [x28, #G_T_PREFILL1]
    // decode
    mov  x22, #0                // generated
    ldr  x23, [x28, #G_OPT_N]
    ldr  x24, [x28, #G_CTX]
4:  cmp  x22, x23
    b.hs 6f
    ldr  x0, [x28, #G_LOGITS]
    ldr  x1, [x28, #G_VOCAB]
    bl   argmax
    mov  x25, x0
    ldr  w1, [x28, #G_EOS1]
    cmp  w25, w1
    b.eq 6f
    ldr  w1, [x28, #G_EOS2]
    cmp  w25, w1
    b.eq 6f
    mov  x0, x25
    bl   write_token
    add  x22, x22, #1
    cmp  x21, x24
    b.hs 6f
    cmp  x22, x23
    b.hs 6f
    mov  x0, x25
    mov  x1, x21
    mov  x2, #1
    bl   forward
    add  x21, x21, #1
    b    4b
6:  bl   now_ns
    str  x0, [x28, #G_T_DEC1]
    str  x22, [x28, #G_NGEN]
    mov  x0, #1
    adr  x1, s_nl
    bl   write_str
    bl   print_stats
    ldp  x25, x26, [sp, #64]
    ldp  x23, x24, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #96
    ret
.Lrp_long:
    adr  x0, msg_long
    b    die

print_stats:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x0, #2
    adr  x1, s_pre
    bl   write_str
    mov  x0, #2
    ldr  x1, [x28, #G_NPROMPT]
    bl   write_u64
    mov  x0, #2
    adr  x1, s_tokin
    bl   write_str
    ldr  x0, [x28, #G_T_PREFILL0]
    ldr  x1, [x28, #G_T_PREFILL1]
    sub  x1, x1, x0
    ldr  x2, [x28, #G_NPROMPT]
    bl   rate
    mov  x0, #2
    bl   write_f2
    mov  x0, #2
    adr  x1, s_toks
    bl   write_str
    mov  x0, #2
    adr  x1, s_dec
    bl   write_str
    mov  x0, #2
    ldr  x1, [x28, #G_NGEN]
    bl   write_u64
    mov  x0, #2
    adr  x1, s_tokin
    bl   write_str
    ldr  x0, [x28, #G_T_PREFILL1]
    ldr  x1, [x28, #G_T_DEC1]
    sub  x1, x1, x0
    ldr  x2, [x28, #G_NGEN]
    sub  x2, x2, #1             // first token comes from prefill
    cmp  x2, #1
    csinc x2, x2, xzr, ge
    bl   rate
    mov  x0, #2
    bl   write_f2
    mov  x0, #2
    adr  x1, s_toks_thr
    bl   write_str
    mov  x0, #2
    ldr  x1, [x28, #G_NTHR]
    bl   write_u64
    mov  x0, #2
    adr  x1, s_close
    bl   write_str
    ldp  x29, x30, [sp], #16
    ret

// rate(x1 ns, x2 count) -> s0 = count / seconds
rate:
    ucvtf s0, x2
    ucvtf s1, x1
    FMOVC s2, 0x4e6e6b28        // 1e9
    fdiv s1, s1, s2
    fdiv s0, s0, s1
    ret

    .align 3
c_2pi_hi: .double 6.283185307179586
c_2pi_lo: .double 2.4492935982947064e-16

s_fault: .asciz "\n[llm-a64] fatal signal "
s_fault_pc: .asciz " pc="
s_fault_addr: .asciz " addr="
s_fault_lr: .asciz " lr="
s_s:     .asciz "-s"
s_system: .ascii "system"
s_m:     .asciz "-m"
s_p:     .asciz "-p"
s_n:     .asciz "-n"
s_t:     .asciz "-t"
s_c:     .asciz "-c"
s_think: .asciz "--think"
s_stats: .asciz "--stats"
s_chat:  .asciz "--chat"
s_nodp:  .asciz "--no-dotprod"
s_sfile: .asciz "-S"
msg_sfile: .asciz "error: cannot read the -S system prompt file\n"
s_eot:   .byte 0x1e
msg_turn_long: .asciz "[turn too long for the context]\n"
s_dot:   .asciz "."
s_zero:  .asciz "0"
s_nl:    .asciz "\n"
s_pre:   .asciz "[llm.asm/a64] prefill: "
s_dec:   .asciz "[llm.asm/a64] decode : "
s_tokin: .asciz " tok, "
s_toks:  .asciz " tok/s\n"
s_toks_thr: .asciz " tok/s (threads="
s_close: .asciz ")\n"
msg_usage:
    .ascii "usage: llm-a64 -m model.asmbin (-p prompt | --chat) [-s system] [-n tokens] [-t threads] [-c ctx] [--think]\n"
    .asciz "Qwen3 .asmbin v2 (Q8_0, FP16 scales), greedy decoding\n"
msg_oom:   .asciz "error: out of memory\n"
msg_open:  .asciz "error: cannot open model file\n"
msg_bad:   .asciz "error: not an .asmbin model file\n"
msg_ver:   .asciz "error: need .asmbin v2 with FP16 scales and QK norm (Qwen3 Q8_0)\n"
msg_trunc: .asciz "error: model file is truncated\n"
msg_geom:  .asciz "error: unsupported model geometry\n"
msg_long:  .asciz "error: prompt too long for the context\n"

    .bss
    .align 6
G:  .skip G_SIZE
