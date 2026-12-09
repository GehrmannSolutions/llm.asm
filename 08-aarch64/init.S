// llm.asm phone init: /init of a Zero-Android boot image.
//
// Runs as PID 1 on the phone's own Linux kernel (no Android userspace):
//   - mounts /proc and /sys, creates the device nodes it needs from sysfs
//     (the kernel has no devtmpfs),
//   - mounts the userdata partition READ-ONLY (ext4 ro,noload: no journal
//     replay, nothing is written),
//   - draws a text console on /dev/fb0 with an 8x8 font scaled 3x,
//   - runs /llm-a64 on the model in /data/local/tmp/llmasm and renders its
//     output live,
//   - reboots when a volume or power key is pressed.
//
// The prompt comes from /data/local/tmp/llmasm/prompt.txt (first line), or a
// built-in default.

    .arch armv8-a
    .text

.equ SYS_ioctl,      29
.equ SYS_mknodat,    33
.equ SYS_mkdirat,    34
.equ SYS_mount,      40
.equ SYS_openat,     56
.equ SYS_close,      57
.equ SYS_pipe2,      59
.equ SYS_read,       63
.equ SYS_write,      64
.equ SYS_nanosleep,  101
.equ SYS_reboot,     142
.equ SYS_clone,      220
.equ SYS_execve,     221
.equ SYS_mmap,       222
.equ SYS_wait4,      260
.equ SYS_dup3,       24
.equ AT_FDCWD,       -100

.equ FBIOGET_VSCREENINFO, 0x4600
.equ FBIOPUT_VSCREENINFO, 0x4601
.equ FBIOGET_FSCREENINFO, 0x4602
.equ FBIOPAN_DISPLAY,     0x4606
.equ FBIOBLANK,           0x4611

.equ CELL, 24                   // 8x8 glyph scaled 3x

// state block (x28)
.equ S_FBFD,    0
.equ S_FB,      8
.equ S_XRES,    16
.equ S_YRES,    24
.equ S_LINE,    32
.equ S_COLS,    40
.equ S_ROWS,    48
.equ S_COL,     56
.equ S_ROW,     64
.equ S_FG,      72
.equ S_PIPE,    80              // 2 x u32
.equ S_UTF8,    88
.equ S_VAR,     128             // fb_var_screeninfo (160 bytes)
.equ S_FIX,     320             // fb_fix_screeninfo (80 bytes)
.equ S_BUF,     512             // 1 KiB read buffer
.equ S_PROMPT,  1536            // 1 KiB prompt
.equ S_SIZE,    4096

    .global _start
_start:
    adrp x28, S
    add  x28, x28, :lo12:S
    // mount proc and sysfs
    adr  x0, s_proc
    adr  x1, d_proc
    adr  x2, s_proc
    bl   do_mount
    adr  x0, s_sysfs
    adr  x1, d_sys
    adr  x2, s_sysfs
    bl   do_mount
    // device nodes
    adr  x0, sys_kmsg
    adr  x1, dev_kmsg
    mov  x2, #0x2180            // S_IFCHR | 0600
    bl   mknod_sys
    adr  x0, sys_fb0
    adr  x1, dev_fb0
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x0, msg_klog_start
    bl   klog
    // backlight on
    adr  x0, sys_backlight
    adr  x1, s_bright
    bl   write_file
    bl   fb_init
    movn w0, #0                 // white
    str  w0, [x28, #S_FG]
    adr  x0, msg_banner
    bl   con_puts
    // userdata, read-only
    adr  x0, sys_sda15
    adr  x1, dev_data
    mov  x2, #0x6180            // S_IFBLK | 0600
    bl   mknod_sys
    adr  x0, dev_data
    adr  x1, d_data
    adr  x2, s_ext4
    mov  x3, #1                 // MS_RDONLY
    adr  x4, s_noload
    mov  x8, #SYS_mount
    svc  #0
    cbz  x0, 1f
    adr  x0, msg_nomount
    bl   con_puts
    b    wait_key
1:  bl   load_prompt
    movz w0, #0xffff            // cyan-ish highlight for the prompt
    movk w0, #0xff00, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, s_prompt_mark
    bl   con_puts
    add  x0, x28, #S_PROMPT
    bl   con_puts
    adr  x0, s_nl2
    bl   con_puts
    movn w0, #0
    str  w0, [x28, #S_FG]
    bl   fb_flush
    // pipe + fork + exec llm
    add  x0, x28, #S_PIPE
    mov  x1, #0
    mov  x8, #SYS_pipe2
    svc  #0
    cbnz x0, wait_key
    mov  x0, #17                // SIGCHLD
    mov  x1, #0
    mov  x2, #0
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_clone
    svc  #0
    cbz  x0, child
    // parent: render the child's output
    ldr  w0, [x28, #S_PIPE + 4]
    mov  x8, #SYS_close
    svc  #0
2:  ldr  w0, [x28, #S_PIPE]
    add  x1, x28, #S_BUF
    mov  x2, #1024
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 3f
    mov  x1, x0
    add  x0, x28, #S_BUF
    bl   con_write
    bl   fb_flush
    b    2b
3:  mov  x0, #-1
    mov  x1, #0
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_wait4
    svc  #0
    movz w0, #0xff00            // green
    movk w0, #0xff00, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, msg_done
    bl   con_puts
    adr  x0, msg_klog_done
    bl   klog

wait_key:
    bl   fb_flush
    adr  x0, sys_event1
    adr  x1, dev_event1
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x0, sys_event0
    adr  x1, dev_event0
    mov  x2, #0x2180
    bl   mknod_sys
    // poll both key devices without blocking: open O_RDONLY|O_NONBLOCK
    mov  x0, #AT_FDCWD
    adr  x1, dev_event1
    mov  x2, #0x800
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    mov  x19, x0
    mov  x0, #AT_FDCWD
    adr  x1, dev_event0
    mov  x2, #0x800
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    mov  x20, x0
1:  mov  x0, x19
    bl   key_pressed
    cbnz x0, do_reboot
    mov  x0, x20
    bl   key_pressed
    cbnz x0, do_reboot
    adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    b    1b

do_reboot:
    movz w0, #0xdead
    movk w0, #0xfee1, lsl #16
    movz w1, #0x1969            // 672274793 = 0x28121969
    movk w1, #0x2812, lsl #16
    movz w2, #0x4567            // LINUX_REBOOT_CMD_RESTART
    movk w2, #0x0123, lsl #16
    mov  x3, #0
    mov  x8, #SYS_reboot
    svc  #0
    b    do_reboot

// key_pressed(x0 fd) -> x0 = 1 if an EV_KEY press is queued
key_pressed:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, x0
    cmp  x19, #0
    b.lt 9f
1:  mov  x0, x19
    add  x1, sp, #24
    mov  x2, #24                // struct input_event (64-bit)
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #24
    b.ne 9f
    ldrh w1, [sp, #24 + 16]     // type
    ldr  w2, [sp, #24 + 20]     // value
    cmp  w1, #1
    b.ne 1b
    cmp  w2, #1
    b.ne 1b
    mov  x0, #1
    b    8f
9:  mov  x0, #0
8:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

child:
    ldr  w0, [x28, #S_PIPE + 4]
    mov  x1, #1
    mov  x2, #0
    mov  x8, #SYS_dup3
    svc  #0
    ldr  w0, [x28, #S_PIPE + 4]
    mov  x1, #2
    mov  x2, #0
    mov  x8, #SYS_dup3
    svc  #0
    adr  x0, s_llm
    adr  x1, argv
    add  x9, x28, #S_PROMPT
    str  x9, [x1, #32]          // argv[4] = prompt
    adr  x2, envp
    mov  x8, #SYS_execve
    svc  #0
    adr  x0, msg_noexec
    bl   con_puts
    mov  x0, #127
    mov  x8, #93
    svc  #0

// load_prompt: first line of prompt.txt into S_PROMPT, else the default
load_prompt:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x0, #AT_FDCWD
    adr  x1, f_prompt
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 5f
    mov  x19, x0
    add  x1, x28, #S_PROMPT
    mov  x2, #1000
    mov  x8, #SYS_read
    svc  #0
    mov  x2, x0
    mov  x0, x19
    mov  x8, #SYS_close
    svc  #0
    cmp  x2, #0
    b.le 5f
    add  x1, x28, #S_PROMPT
    mov  x3, #0
1:  cmp  x3, x2
    b.hs 2f
    ldrb w4, [x1, x3]
    cmp  w4, #10
    b.eq 2f
    cmp  w4, #13
    b.eq 2f
    add  x3, x3, #1
    b    1b
2:  strb wzr, [x1, x3]
    cbz  x3, 5f
    b    9f
5:  adr  x0, s_default_prompt
    add  x1, x28, #S_PROMPT
6:  ldrb w2, [x0], #1
    strb w2, [x1], #1
    cbnz w2, 6b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// do_mount(x0 source, x1 target, x2 fstype)
do_mount:
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_mount
    svc  #0
    ret

// mknod_sys(x0 sysfs dev file, x1 node path, x2 mode): reads "MAJ:MIN"
mknod_sys:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x19, x1
    mov  x20, x2
    mov  x1, x0
    mov  x0, #AT_FDCWD
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 9f
    str  x0, [sp, #32]
    add  x1, sp, #40
    mov  x2, #20
    mov  x8, #SYS_read
    svc  #0
    mov  x5, x0
    ldr  x0, [sp, #32]
    mov  x8, #SYS_close
    svc  #0
    // parse major:minor
    add  x1, sp, #40
    add  x5, x1, x5
    mov  x2, #0                 // major
    mov  x3, #0                 // minor
    mov  x6, #10
1:  cmp  x1, x5
    b.hs 3f
    ldrb w4, [x1], #1
    cmp  w4, #':'
    b.eq 2f
    sub  w4, w4, #'0'
    madd x2, x2, x6, x4
    b    1b
2:  cmp  x1, x5
    b.hs 3f
    ldrb w4, [x1], #1
    sub  w4, w4, #'0'
    cmp  w4, #9
    b.hi 3f
    madd x3, x3, x6, x4
    b    2b
3:  // dev = (minor & 0xff) | (major << 8) | ((minor & ~0xff) << 12)
    and  x4, x3, #0xff
    orr  x4, x4, x2, lsl #8
    and  x3, x3, #~0xff
    orr  x4, x4, x3, lsl #12
    mov  x0, #AT_FDCWD
    mov  x1, x19
    mov  x2, x20
    mov  x3, x4
    mov  x8, #SYS_mknodat
    svc  #0
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #64
    ret

// write_file(x0 path, x1 cstr)
write_file:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x20, x1
    mov  x1, x0
    mov  x0, #AT_FDCWD
    mov  x2, #1                 // O_WRONLY
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 9f
    mov  x19, x0
    mov  x0, x20
    bl   strlen
    mov  x2, x0
    mov  x0, x19
    mov  x1, x20
    mov  x8, #SYS_write
    svc  #0
    mov  x0, x19
    mov  x8, #SYS_close
    svc  #0
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// klog(x0 cstr): line to /dev/kmsg (shows up in last_kmsg / pstore)
klog:
    mov  x1, x0
    adr  x0, dev_kmsg
    b    write_file

strlen:
    mov  x1, x0
1:  ldrb w2, [x1], #1
    cbnz w2, 1b
    sub  x0, x1, x0
    sub  x0, x0, #1
    ret

// ---------------------------------------------------------------- framebuffer
fb_init:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x0, #AT_FDCWD
    adr  x1, dev_fb0
    mov  x2, #2                 // O_RDWR
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt .Lfb_fail
    str  x0, [x28, #S_FBFD]
    mov  x1, #FBIOBLANK
    mov  x2, #0                 // FB_BLANK_UNBLANK
    mov  x8, #SYS_ioctl
    svc  #0
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOGET_VSCREENINFO
    add  x2, x28, #S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
    cbnz x0, .Lfb_fail
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOGET_FSCREENINFO
    add  x2, x28, #S_FIX
    mov  x8, #SYS_ioctl
    svc  #0
    cbnz x0, .Lfb_fail
    ldr  w0, [x28, #S_VAR + 0]
    str  x0, [x28, #S_XRES]
    ldr  w1, [x28, #S_VAR + 4]
    str  x1, [x28, #S_YRES]
    ldr  w2, [x28, #S_FIX + 48]
    str  x2, [x28, #S_LINE]
    mov  x3, #CELL
    udiv x4, x0, x3
    str  x4, [x28, #S_COLS]
    udiv x4, x1, x3
    str  x4, [x28, #S_ROWS]
    ldr  w3, [x28, #S_VAR + 12] // yres_virtual
    mul  x1, x2, x3
    mov  x0, #0
    mov  x2, #3
    mov  x3, #1                 // MAP_SHARED
    ldr  x4, [x28, #S_FBFD]
    mov  x5, #0
    mov  x8, #SYS_mmap
    svc  #0
    cmn  x0, #4095
    b.hs .Lfb_fail
    str  x0, [x28, #S_FB]
    // clear the visible screen
    ldr  x1, [x28, #S_LINE]
    ldr  x2, [x28, #S_YRES]
    mul  x1, x1, x2
    movi v0.16b, #0
1:  stp  q0, q0, [x0], #32
    subs x1, x1, #32
    b.hi 1b
    // show buffer 0
    str  wzr, [x28, #S_VAR + 16]
    str  wzr, [x28, #S_VAR + 20]
    bl   fb_flush
    ldp  x29, x30, [sp], #16
    ret
.Lfb_fail:
    adr  x0, msg_klog_nofb
    bl   klog
    ldp  x29, x30, [sp], #16
    ret

// fb_flush: ask the display driver to scan out buffer 0
fb_flush:
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOPAN_DISPLAY
    add  x2, x28, #S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
    cbz  x0, 9f
    ldr  x0, [x28, #S_FBFD]
    mov  w1, #0x90              // FB_ACTIVATE_VBL | FB_ACTIVATE_FORCE
    str  w1, [x28, #S_VAR + 84]  // activate field
    mov  x1, #FBIOPUT_VSCREENINFO
    add  x2, x28, #S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
9:  ret

// con_puts(x0 cstr)
con_puts:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    bl   strlen
    mov  x1, x0
    ldr  x0, [sp, #16]
    bl   con_write
    ldp  x29, x30, [sp], #32
    ret

// con_write(x0 buf, x1 len)
con_write:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x19, x0
    add  x20, x0, x1
1:  cmp  x19, x20
    b.hs 9f
    ldrb w0, [x19], #1
    bl   con_putc
    b    1b
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// con_putc(w0 byte)
con_putc:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    ldr  x1, [x28, #S_FB]
    cbz  x1, 9f
    cmp  w0, #10
    b.eq 5f
    cmp  w0, #9
    b.ne 1f
    mov  w0, #' '
1:  cmp  w0, #0x80
    b.lo 2f
    and  w1, w0, #0xc0
    cmp  w1, #0x80
    b.eq 9f                     // UTF-8 continuation byte: skip
    mov  w0, #'?'
2:  cmp  w0, #0x20
    b.lo 9f
    cmp  w0, #0x7f
    b.hs 9f
    ldr  x1, [x28, #S_COL]
    ldr  x2, [x28, #S_COLS]
    cmp  x1, x2
    b.lo 3f
    str  w0, [sp, #-16]!
    bl   con_newline
    ldr  w0, [sp], #16
3:  bl   draw_glyph
    ldr  x1, [x28, #S_COL]
    add  x1, x1, #1
    str  x1, [x28, #S_COL]
    b    9f
5:  bl   con_newline
9:  ldp  x29, x30, [sp], #16
    ret

con_newline:
    str  xzr, [x28, #S_COL]
    ldr  x0, [x28, #S_ROW]
    add  x0, x0, #1
    ldr  x1, [x28, #S_ROWS]
    cmp  x0, x1
    b.lo 1f
    // scroll up one text row
    ldr  x2, [x28, #S_FB]
    ldr  x3, [x28, #S_LINE]
    mov  x4, #CELL
    mul  x4, x3, x4             // bytes per text row
    add  x5, x2, x4             // src
    sub  x6, x1, #1
    mul  x6, x6, x4             // bytes to move
2:  ldp  q0, q1, [x5], #32
    stp  q0, q1, [x2], #32
    subs x6, x6, #32
    b.hi 2b
    movi v0.16b, #0
3:  stp  q0, q0, [x2], #32
    subs x4, x4, #32
    b.hi 3b
    sub  x0, x1, #1
1:  str  x0, [x28, #S_ROW]
    ret

// draw_glyph(w0 char) at (S_COL, S_ROW)
draw_glyph:
    adr  x1, font
    sub  w0, w0, #0x20
    add  x1, x1, x0, lsl #3     // glyph rows
    ldr  x2, [x28, #S_FB]
    ldr  x3, [x28, #S_LINE]
    ldr  x4, [x28, #S_ROW]
    mov  x5, #CELL
    mul  x4, x4, x5
    mul  x4, x4, x3
    add  x2, x2, x4             // top-left row
    ldr  x4, [x28, #S_COL]
    mov  x5, #(CELL * 4)
    madd x2, x4, x5, x2         // top-left pixel
    ldr  w6, [x28, #S_FG]
    mov  x7, #0                 // glyph row
1:  ldrb w8, [x1, x7]
    mov  x9, #0                 // sub row
2:  mov  x10, x2
    mov  x11, #0                // bit
3:  lsr  w12, w8, w11
    tst  w12, #1
    csel w13, w6, wzr, ne
    str  w13, [x10]
    str  w13, [x10, #4]
    str  w13, [x10, #8]
    add  x10, x10, #12
    add  x11, x11, #1
    cmp  x11, #8
    b.lo 3b
    add  x2, x2, x3
    add  x9, x9, #1
    cmp  x9, #3
    b.lo 2b
    add  x7, x7, #1
    cmp  x7, #8
    b.lo 1b
    ret

// ---------------------------------------------------------------- data
    .align 3
ts_100ms: .quad 0, 100000000
argv:
    .quad s_llm, s_m, f_model, s_p, 0, s_n, s_n_val, s_t, s_t_val, s_c, s_c_val, 0
envp: .quad 0

s_llm:   .asciz "/llm-a64"
s_m:     .asciz "-m"
s_p:     .asciz "-p"
s_n:     .asciz "-n"
s_n_val: .asciz "400"
s_t:     .asciz "-t"
s_t_val: .asciz "4"
s_c:     .asciz "-c"
s_c_val: .asciz "1024"
f_model: .asciz "/data/local/tmp/llmasm/qwen3-0.6b-q8_0.asmbin"
f_prompt: .asciz "/data/local/tmp/llmasm/prompt.txt"
s_default_prompt: .asciz "Introduce yourself in three sentences."
s_proc:  .asciz "proc"
s_sysfs: .asciz "sysfs"
s_ext4:  .asciz "ext4"
s_noload: .asciz "noload"
d_proc:  .asciz "/proc"
d_sys:   .asciz "/sys"
d_data:  .asciz "/data"
sys_kmsg: .asciz "/sys/class/mem/kmsg/dev"
dev_kmsg: .asciz "/dev/kmsg"
sys_fb0: .asciz "/sys/class/graphics/fb0/dev"
dev_fb0: .asciz "/dev/fb0"
sys_sda15: .asciz "/sys/class/block/sda15/dev"
dev_data: .asciz "/dev/userdata"
sys_event0: .asciz "/sys/class/input/event0/dev"
dev_event0: .asciz "/dev/event0"
sys_event1: .asciz "/sys/class/input/event1/dev"
dev_event1: .asciz "/dev/event1"
sys_backlight: .asciz "/sys/class/leds/lcd-backlight/brightness"
s_bright: .asciz "160"
s_prompt_mark: .asciz "> "
s_nl2:   .asciz "\n\n"
msg_banner:
    .ascii "llm.asm on Xiaomi Mi MIX\n"
    .ascii "Zero Android: Linux 3.18 + pure AArch64 asm\n"
    .asciz "Qwen3-0.6B Q8_0, 4 threads\n\n"
msg_nomount: .asciz "error: cannot mount userdata (sda15) read-only\n"
msg_noexec:  .asciz "error: cannot start /llm-a64\n"
msg_done:    .asciz "\n\n[done] press a volume key to reboot\n"
msg_klog_start: .asciz "llm.asm: init started\n"
msg_klog_done:  .asciz "llm.asm: generation finished\n"
msg_klog_nofb:  .asciz "llm.asm: framebuffer setup failed\n"

    .align 3
font:
    .include "font8x8.inc"

    .bss
    .align 6
S:  .skip S_SIZE
