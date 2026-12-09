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
.equ SYS_ppoll,      73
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
.equ S_TTY,     96
.equ S_EV0,     104
.equ S_EV1,     112
.equ S_RPUT,    120
.equ S_RPAN,    472
.equ S_KEYS_OK, 480
.equ S_WSTATUS, 488
.equ S_TERMIOS, 3584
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
    mov  x0, #-1
    str  x0, [x28, #S_TTY]
    bl   usb_setup
    mov  x19, #50               // 5 s for the laptop to open the port
2:  adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    subs x19, x19, #1
    b.ne 2b
    adr  x0, tr_fbinit
    bl   trace
    bl   fb_init
    adr  x0, tr_fbok
    bl   trace
    movn w0, #0                 // white
    str  w0, [x28, #S_FG]
    bl   fb_info
    adr  x0, tr_pattern
    bl   trace
    bl   test_pattern
    adr  x0, tr_patok
    bl   trace
    adr  x0, msg_pattern
    bl   con_puts_tty
    mov  x19, #150              // 15 s, keys still reboot
1:  bl   check_keys_early
    adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    subs x19, x19, #1
    b.ne 1b
    bl   fb_clear
    bl   fb_info
    adr  x0, msg_banner
    bl   con_puts
    // key devices (non-blocking), used to reboot at any time
    adr  x0, sys_event1
    adr  x1, dev_event1
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x0, sys_event0
    adr  x1, dev_event0
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x1, dev_event1
    bl   open_nb
    str  x0, [x28, #S_EV1]
    adr  x1, dev_event0
    bl   open_nb
    str  x0, [x28, #S_EV0]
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
    bl   run_llm
    ldr  x0, [x28, #S_TTY]
    cmp  x0, #0
    b.lt wait_key
    // chat loop over USB serial
2:  movz w0, #0xff00            // green
    movk w0, #0xff00, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, msg_ask
    bl   con_puts
    movn w0, #0
    str  w0, [x28, #S_FG]
    bl   fb_flush
    bl   read_line
    cbz  x0, 2b
    add  x0, x28, #S_PROMPT
    adr  x1, cmd_fastboot
    bl   streq
    cbnz x0, do_fastboot
    add  x0, x28, #S_PROMPT
    adr  x1, cmd_reboot
    bl   streq
    cbnz x0, do_reboot
    bl   run_llm
    b    2b

do_fastboot:
    movz w0, #0xdead
    movk w0, #0xfee1, lsl #16
    movz w1, #0x1969
    movk w1, #0x2812, lsl #16
    movz w2, #0xc3d4            // LINUX_REBOOT_CMD_RESTART2
    movk w2, #0xa1b2, lsl #16
    adr  x3, s_bootloader
    mov  x8, #SYS_reboot
    svc  #0
    b    do_reboot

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

wait_key:
    movz w0, #0xff00
    movk w0, #0xff00, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, msg_done
    bl   con_puts
    bl   fb_flush
1:  bl   check_keys
    adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    b    1b

// open_nb(x1 path) -> x0 fd (O_RDONLY|O_NONBLOCK) or negative
open_nb:
    mov  x0, #AT_FDCWD
    mov  x2, #0x800
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    ret

// check_keys_early: like check_keys, creating the key nodes on first use
check_keys_early:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    ldr  x0, [x28, #S_KEYS_OK]
    cbnz x0, 1f
    mov  x0, #1
    str  x0, [x28, #S_KEYS_OK]
    adr  x0, sys_event1
    adr  x1, dev_event1
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x0, sys_event0
    adr  x1, dev_event0
    mov  x2, #0x2180
    bl   mknod_sys
    adr  x1, dev_event1
    bl   open_nb
    str  x0, [x28, #S_EV1]
    adr  x1, dev_event0
    bl   open_nb
    str  x0, [x28, #S_EV0]
1:  bl   check_keys
    ldp  x29, x30, [sp], #16
    ret

// con_puts_tty(x0 cstr): USB only
con_puts_tty:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    bl   strlen
    mov  x2, x0
    ldr  x1, [sp, #16]
    ldr  x0, [x28, #S_TTY]
    cmp  x0, #0
    b.lt 1f
    mov  x8, #SYS_write
    svc  #0
1:  ldp  x29, x30, [sp], #32
    ret

// check_keys: reboot if a key press is queued on either input device
check_keys:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    ldr  x0, [x28, #S_EV1]
    bl   key_pressed
    cbnz x0, do_reboot
    ldr  x0, [x28, #S_EV0]
    bl   key_pressed
    cbnz x0, do_reboot
    ldp  x29, x30, [sp], #16
    ret

// run_llm: show the prompt in S_PROMPT, run /llm-a64 on it, stream output
run_llm:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    movz w0, #0xffff            // cyan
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
    add  x0, x28, #S_PIPE
    mov  x1, #0
    mov  x8, #SYS_pipe2
    svc  #0
    cbnz x0, 9f
    mov  x0, #17                // SIGCHLD
    mov  x1, #0
    mov  x2, #0
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_clone
    svc  #0
    cbz  x0, child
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
    bl   check_keys
    b    2b
3:  ldr  w0, [x28, #S_PIPE]
    mov  x8, #SYS_close
    svc  #0
    mov  x0, #-1
    add  x1, x28, #S_WSTATUS
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_wait4
    svc  #0
    ldr  w0, [x28, #S_WSTATUS]
    cbz  w0, 4f                 // clean exit: say nothing
    adr  x0, msg_status
    bl   con_puts
    ldr  w1, [x28, #S_WSTATUS]
    bl   con_int
    adr  x0, s_nl2
    bl   con_puts
4:  adr  x0, msg_klog_done
    bl   klog
9:  ldp  x29, x30, [sp], #16
    ret

// read_line -> x0 = length of the line read from the USB tty into S_PROMPT
// (0 for an empty line). Polls the keys while waiting.
read_line:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    ldr  x0, [x28, #S_TTY]
    mov  x1, #0x540b            // TCFLSH
    mov  x2, #0                 // TCIFLUSH
    mov  x8, #SYS_ioctl
    svc  #0
1:  ldr  x0, [x28, #S_TTY]
    str  w0, [sp, #16]          // struct pollfd { fd, events, revents }
    mov  w1, #1                 // POLLIN
    strh w1, [sp, #20]
    strh wzr, [sp, #22]
    add  x0, sp, #16
    mov  x1, #1
    adr  x2, ts_100ms
    mov  x3, #0
    mov  x4, #8
    mov  x8, #SYS_ppoll
    svc  #0
    cmp  x0, #0
    b.gt 2f
    bl   check_keys
    b    1b
2:  ldr  x0, [x28, #S_TTY]
    add  x1, x28, #S_PROMPT
    mov  x2, #1000
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 1b
    add  x1, x28, #S_PROMPT
    mov  x3, #0
3:  cmp  x3, x0
    b.hs 4f
    ldrb w4, [x1, x3]
    cmp  w4, #10
    b.eq 4f
    cmp  w4, #13
    b.eq 4f
    add  x3, x3, #1
    b    3b
4:  strb wzr, [x1, x3]
    mov  x0, x3
    ldp  x29, x30, [sp], #48
    ret

// usb_setup: switch the Android gadget to a single CDC-ACM serial port and
// open /dev/ttyGS0 (the laptop sees /dev/ttyACM0)
usb_setup:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    adr  x0, usb_enable
    adr  x1, s_0
    bl   write_file
    adr  x0, usb_pid
    adr  x1, s_pid
    bl   write_file
    adr  x0, usb_acm_tr
    adr  x1, s_tty
    bl   write_file
    adr  x0, usb_funcs
    adr  x1, s_acm
    bl   write_file
    adr  x0, usb_enable
    adr  x1, s_1
    bl   write_file
    mov  x19, #50               // wait up to 5 s for ttyGS0
1:  adr  x0, sys_ttygs0
    adr  x1, dev_ttygs0
    mov  x2, #0x2180
    bl   mknod_sys
    mov  x0, #AT_FDCWD
    adr  x1, dev_ttygs0
    movz x2, #0x0102            // O_RDWR | O_NOCTTY
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.ge 2f
    adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    subs x19, x19, #1
    b.ne 1b
    adr  x0, msg_nousb
    bl   con_puts
    b    9f
2:  str  x0, [x28, #S_TTY]
    mov  x1, #0x5401            // TCGETS
    add  x2, x28, #S_TERMIOS
    mov  x8, #SYS_ioctl
    svc  #0
    ldr  w1, [x28, #S_TERMIOS + 12]
    mov  w2, #0x8 | 0x10 | 0x20 | 0x40 | 0x200 | 0x800   // ECHO ECHOE ECHOK ECHONL ECHOCTL ECHOKE
    bic  w1, w1, w2
    str  w1, [x28, #S_TERMIOS + 12]
    ldr  x0, [x28, #S_TTY]
    mov  x1, #0x5402            // TCSETS
    add  x2, x28, #S_TERMIOS
    mov  x8, #SYS_ioctl
    svc  #0
    adr  x0, msg_usb
    bl   con_puts
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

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
    adrp x1, argv
    add  x1, x1, :lo12:argv
    add  x9, x28, #S_PROMPT
    str  x9, [x1, #32]          // argv[4] = prompt
    adrp x2, envp
    add  x2, x2, :lo12:envp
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
    movi v0.4s, #0xff, lsl #24  // opaque black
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

// fb_flush: show buffer 0 (FBIOPAN_DISPLAY, yoffset 0). FBIOPUT_VSCREENINFO
// hangs the MDSS driver of the Mi MIX recovery kernel, so it is not used.
fb_flush:
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    str  wzr, [x28, #S_VAR + 16]        // xoffset
    str  wzr, [x28, #S_VAR + 20]        // yoffset
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOPAN_DISPLAY
    add  x2, x28, #S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
    str  x0, [x28, #S_RPAN]
9:  ret

// trace(x0 cstr): step marker to USB and kmsg
trace:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    bl   con_puts_tty
    ldr  x0, [sp, #16]
    bl   klog
    ldp  x29, x30, [sp], #32
    ret

// fb_info: driver-reported geometry and format to the console (and USB)
fb_info:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    adr  x19, fbinfo_tab
1:  ldrh w1, [x19], #2              // offset into state, 0 ends
    cbz  w1, 9f
    ldrh w2, [x19], #2              // label offset from fbinfo_lbl
    adr  x0, fbinfo_lbl
    add  x0, x0, x2
    str  x1, [sp, #24]
    bl   con_puts
    ldr  x1, [sp, #24]
    ldrsw x1, [x28, x1]
    bl   con_int
    b    1b
9:  adr  x0, s_nl2
    bl   con_puts
    ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// con_int(x1 signed value): decimal to the console, then a space
con_int:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    add  x4, sp, #47
    mov  w5, #' '
    strb w5, [x4, #-1]!
    mov  x6, x1
    cmp  x1, #0
    cneg x1, x1, lt
    mov  x3, #10
1:  udiv x7, x1, x3
    msub x5, x7, x3, x1
    add  w5, w5, #'0'
    strb w5, [x4, #-1]!
    mov  x1, x7
    cbnz x1, 1b
    cmp  x6, #0
    b.ge 2f
    mov  w5, #'-'
    strb w5, [x4, #-1]!
2:  mov  x0, x4
    add  x1, sp, #47
    sub  x1, x1, x4
    bl   con_write
    ldp  x29, x30, [sp], #48
    ret

// test_pattern: four horizontal bands (red, green, blue, white) and a
// white frame, labelled, built from the driver's channel offsets
test_pattern:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    // colours from offsets (8-bit channels); alpha if transp.length > 0
    mov  w1, #0xff
    ldr  w2, [x28, #S_VAR + 32]
    lsl  w19, w1, w2                    // red
    ldr  w2, [x28, #S_VAR + 44]
    lsl  w20, w1, w2                    // green
    ldr  w2, [x28, #S_VAR + 56]
    lsl  w21, w1, w2                    // blue
    mov  w22, #0
    ldr  w3, [x28, #S_VAR + 72]         // transp.length
    cbz  w3, 1f
    ldr  w2, [x28, #S_VAR + 68]
    lsl  w22, w1, w2
1:  orr  w19, w19, w22
    orr  w20, w20, w22
    orr  w21, w21, w22
    str  w19, [sp, #48]
    str  w20, [sp, #52]
    str  w21, [sp, #56]
    orr  w0, w19, w20
    orr  w0, w0, w21
    str  w0, [sp, #60]                  // white
    // fill bands
    ldr  x2, [x28, #S_FB]
    ldr  x3, [x28, #S_LINE]
    ldr  x4, [x28, #S_YRES]
    ldr  x5, [x28, #S_XRES]
    mov  x6, #0                         // y
2:  cmp  x6, x4
    b.hs 6f
    lsl  x7, x6, #2
    udiv x7, x7, x4                     // band 0..3
    add  x8, sp, #48
    ldr  w9, [x8, x7, lsl #2]
    ldr  w10, [sp, #60]
    cmp  x6, #8
    csel w9, w10, w9, lo
    sub  x11, x4, #8
    cmp  x6, x11
    csel w9, w10, w9, hs
    mul  x12, x6, x3
    add  x12, x2, x12
    mov  x13, #0
3:  cmp  x13, x5
    b.hs 5f
    mov  w14, w9
    cmp  x13, #8
    csel w14, w10, w14, lo
    sub  x15, x5, #8
    cmp  x13, x15
    csel w14, w10, w14, hs
    str  w14, [x12, x13, lsl #2]
    add  x13, x13, #1
    b    3b
5:  add  x6, x6, #1
    b    2b
6:  // labels
    ldr  x19, [x28, #S_ROWS]
    mov  x20, #0
7:  cmp  x20, #4
    b.hs 8f
    mul  x0, x20, x19
    lsr  x0, x0, #2
    add  x0, x0, #1
    str  x0, [x28, #S_ROW]
    mov  x0, #1
    str  x0, [x28, #S_COL]
    adr  x0, band_lbl
    add  x0, x0, x20, lsl #4
    bl   con_puts
    add  x20, x20, #1
    b    7b
8:  str  xzr, [x28, #S_ROW]
    str  xzr, [x28, #S_COL]
    bl   fb_flush
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #64
    ret

// fb_clear: black screen, cursor home
fb_clear:
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    ldr  x1, [x28, #S_LINE]
    ldr  x2, [x28, #S_YRES]
    mul  x1, x1, x2
    movi v0.4s, #0xff, lsl #24  // opaque black
1:  stp  q0, q0, [x0], #32
    subs x1, x1, #32
    b.hi 1b
    str  xzr, [x28, #S_ROW]
    str  xzr, [x28, #S_COL]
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
    ldr  x2, [x28, #S_TTY]
    cmp  x2, #0
    b.lt 1f
    mov  x3, x1                 // mirror to the USB tty (best effort)
    mov  x1, x0
    mov  x0, x2
    mov  x2, x3
    mov  x8, #SYS_write
    svc  #0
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
    movi v0.4s, #0xff, lsl #24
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
    mov  w15, #0xff000000       // opaque black background
    mov  x7, #0                 // glyph row
1:  ldrb w8, [x1, x7]
    mov  x9, #0                 // sub row
2:  mov  x10, x2
    mov  x11, #0                // bit
3:  lsr  w12, w8, w11
    tst  w12, #1
    csel w13, w6, w15, ne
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
s_0:     .asciz "0"
s_1:     .asciz "1"
s_pid:   .asciz "d00d"
s_tty:   .asciz "tty"
s_acm:   .asciz "acm"
usb_enable: .asciz "/sys/class/android_usb/android0/enable"
usb_pid:    .asciz "/sys/class/android_usb/android0/idProduct"
usb_funcs:  .asciz "/sys/class/android_usb/android0/functions"
usb_acm_tr: .asciz "/sys/class/android_usb/android0/f_acm/acm_transports"
sys_ttygs0: .asciz "/sys/class/tty/ttyGS0/dev"
dev_ttygs0: .asciz "/dev/ttyGS0"
s_prompt_mark: .asciz "> "
s_nl2:   .asciz "\n\n"
msg_banner:
    .ascii "llm.asm on Xiaomi Mi MIX\n"
    .ascii "Zero Android: Linux 3.18 + pure AArch64 asm\n"
    .asciz "Qwen3-0.6B Q8_0, 4 threads\n\n"
msg_nomount: .asciz "error: cannot mount userdata (sda15) read-only\n"
msg_noexec:  .asciz "error: cannot start /llm-a64\n"
msg_done:    .asciz "\n[stopped] press a volume key to reboot\n"
msg_pattern: .asciz "test pattern on screen for 15 s: red, green, blue, white bands, white frame\n"
fbinfo_lbl:
fl_xres:  .asciz "fb: xres"
fl_yres:  .asciz " yres"
fl_xv:    .asciz " xvirt"
fl_yv:    .asciz " yvirt"
fl_bpp:   .asciz " bpp"
fl_r:     .asciz "\n rgba off"
fl_g:     .asciz ""
fl_b:     .asciz ""
fl_t:     .asciz ""
fl_tl:    .asciz " alpha_len"
fl_line:  .asciz "\n line"
fl_smem:  .asciz " smem"
fl_put:   .asciz "\n put"
fl_pan:   .asciz " pan"
    .align 1
fbinfo_tab:
    .hword S_VAR+0,  fl_xres-fbinfo_lbl
    .hword S_VAR+4,  fl_yres-fbinfo_lbl
    .hword S_VAR+8,  fl_xv-fbinfo_lbl
    .hword S_VAR+12, fl_yv-fbinfo_lbl
    .hword S_VAR+24, fl_bpp-fbinfo_lbl
    .hword S_VAR+32, fl_r-fbinfo_lbl
    .hword S_VAR+44, fl_g-fbinfo_lbl
    .hword S_VAR+56, fl_b-fbinfo_lbl
    .hword S_VAR+68, fl_t-fbinfo_lbl
    .hword S_VAR+72, fl_tl-fbinfo_lbl
    .hword S_FIX+48, fl_line-fbinfo_lbl
    .hword S_FIX+24, fl_smem-fbinfo_lbl
    .hword S_RPUT,   fl_put-fbinfo_lbl
    .hword S_RPAN,   fl_pan-fbinfo_lbl
    .hword 0
    .align 4
band_lbl:
    .asciz "TOP 1/4 RED    "
    .asciz "2/4 GREEN      "
    .asciz "3/4 BLUE       "
    .asciz "BOTTOM WHITE   "
tr_fbinit:  .asciz "[init] fb_init\n"
tr_fbok:    .asciz "[init] fb_init done\n"
tr_pattern: .asciz "[init] drawing test pattern\n"
tr_patok:   .asciz "[init] test pattern flushed\n"
msg_status: .asciz "\n[llm exit status] "
cmd_fastboot: .asciz "/fastboot"
cmd_reboot:   .asciz "/reboot"
s_bootloader: .asciz "bootloader"
msg_ask:     .asciz "\n\n> "
msg_usb:     .asciz "USB serial console on (laptop: /dev/ttyACM0)\n\n"
msg_nousb:   .asciz "no USB serial console\n\n"
msg_klog_start: .asciz "llm.asm: init started\n"
msg_klog_done:  .asciz "llm.asm: generation finished\n"
msg_klog_nofb:  .asciz "llm.asm: framebuffer setup failed\n"

    .align 3
font:
    .include "font8x8.inc"

    .data
    .align 3
argv:   // writable: argv[4] is set to the prompt at run time
    .quad s_llm, s_m, f_model, s_p, 0, s_n, s_n_val, s_t, s_t_val, s_c, s_c_val, 0
envp: .quad 0

    .bss
    .align 6
S:  .skip S_SIZE
