// llm.asm phone init: /init of a Zero-Android boot image, for any phone.
//
// Runs as PID 1 on the phone's own Linux kernel with no Android userspace.
// Nothing about the device is hard-coded; everything is discovered at boot:
//
//   display     /sys/class/graphics/fb0 (fbdev; mode and pixel format from the driver)
//   touchscreen the input device whose abs capabilities include ABS_MT_POSITION_X/Y,
//               ranges from EVIOCGABS
//   keys        every other input device; KEY_POWER reboots
//   userdata    the block device whose uevent says PARTNAME=userdata, mounted
//               READ-ONLY (ext4 ro,noload: no journal replay, nothing written)
//   backlight   /sys/class/leds/lcd-backlight or the first /sys/class/backlight/*
//   USB         android_usb (older kernels) or configfs (newer kernels):
//               one CDC-ACM serial port, the host sees /dev/ttyACM0
//
// What cannot be detected comes from the kernel command line, set per device
// by mkbootimg.sh from devices/<codename>.conf:
//   llm.top=<px> llm.bottom=<px>   unusable rows at the top / bottom (notch, damage)
//
// The screen shows a scrolling console, an input line and an on-screen
// keyboard. Questions come from the keyboard or, one per line, from USB.
// USB commands: /hw (hardware report), /fastboot, /reboot.
// The model gets the detected hardware as its system prompt.

    .arch armv8-a
    .text

.equ SYS_getcwd,     17
.equ SYS_dup3,       24
.equ SYS_ioctl,      29
.equ SYS_mknodat,    33
.equ SYS_mkdirat,    34
.equ SYS_symlinkat,  36
.equ SYS_mount,      40
.equ SYS_openat,     56
.equ SYS_close,      57
.equ SYS_pipe2,      59
.equ SYS_getdents64, 61
.equ SYS_read,       63
.equ SYS_write,      64
.equ SYS_ppoll,      73
.equ SYS_exit,       93
.equ SYS_nanosleep,  101
.equ SYS_reboot,     142
.equ SYS_clone,      220
.equ SYS_execve,     221
.equ SYS_mmap,       222
.equ SYS_wait4,      260
.equ AT_FDCWD,       -100

.equ FBIOGET_VSCREENINFO, 0x4600
.equ FBIOGET_FSCREENINFO, 0x4602
.equ FBIOPAN_DISPLAY,     0x4606
.equ FBIOBLANK,           0x4611

.equ CELL, 24                   // console glyph: 8x8 font scaled 3x
.equ NKEYFD, 12                 // max. key input devices
.equ NKEYS, 43                  // on-screen keyboard entries

// colours: byte order R,G,B,A in memory (alpha must be opaque on MDSS)
.equ C_BLACK,  0xff000000
.equ C_WHITE,  0xffffffff
.equ C_YELLOW, 0xff00ffff
.equ C_GREEN,  0xff00ff00
.equ C_GREY,   0xffa0a0a0
.equ C_KEY,    0xff383838
.equ C_KEYDN,  0xff808080
.equ C_BAR,    0xff202020

// ---------------------------------------------------------------- state (x28)
.equ S_FBFD,     0
.equ S_FB,       8
.equ S_XRES,     16
.equ S_YRES,     24
.equ S_LINE,     32
.equ S_COLS,     40
.equ S_ROWS,     48
.equ S_COL,      56
.equ S_ROW,      64
.equ S_FG,       72
.equ S_PIPE,     80
.equ S_TTY,      88
.equ S_WSTATUS,  96
.equ S_TOP,      104            // console top (px)
.equ S_BOTTOM,   112            // reserved rows at the bottom (px)
.equ S_KB_Y,     120
.equ S_KEY_W,    128
.equ S_KEY_H,    136
.equ S_IN_Y,     144
.equ S_INLEN,    152
.equ S_TOUCHFD,  160
.equ S_TMINX,    168
.equ S_TMAXX,    176
.equ S_TMINY,    184
.equ S_TMAXY,    192
.equ S_TX,       200
.equ S_TY,       208
.equ S_TDOWN,    216
.equ S_NKFD,     224
.equ S_PRESSED,  232
.equ S_USBMODE,  240            // 0 none, 1 android_usb, 2 configfs
.equ S_SRC,      248            // 1 = line came from USB, 2 = keyboard
.equ S_DATAOK,   256
.equ S_NCPU,     264
.equ S_MEMMB,    272
.equ S_TOUCHEV,  280            // event number of the touchscreen
.equ S_LLMPID,   472
.equ S_PIPE2,    480
.equ S_KEYFDS,   288            // NKEYFD x 8
.equ S_VAR,      512            // fb_var_screeninfo (160)
.equ S_FIX,      704            // fb_fix_screeninfo (80)
.equ S_TERMIOS,  800            // 60
.equ S_ABS,      864            // input_absinfo scratch (24)
.equ S_POLL,     896            // pollfd x 16 (128)
.equ S_EV,       1024           // input_event batch (24 x 32 = 768)
.equ S_BUF,      2048           // 1 KiB pipe buffer
.equ S_PROMPT,   16384          // 8 KiB prompt / tool responses
.equ S_INPUT,    4096           // 512 B keyboard line
.equ S_PATH,     4608           // 256 B path scratch
.equ S_PATH2,    4864           // 256 B path scratch
.equ S_NUM,      5120           // 64 B number scratch
.equ S_DATADEV,  5184           // 64 B userdata block device name
.equ S_TNAME,    5248           // 128 B touchscreen name
.equ S_BLPATH,   5376           // 256 B backlight brightness path
.equ S_TMP,      8192           // 4 KiB file / dirent scratch
.equ S_SYS,      12288          // 2 KiB system prompt for the model
.equ S_ANS,      24576          // 8 KiB captured model answer
.equ S_ESC,      32768          // 16 KiB escaped line for the model
.equ S_TOOLOUT,  49152          // 2 KiB tool result
.equ S_JNAME,    51200          // 64 B
.equ S_JPATH,    51264          // 256 B
.equ S_JVAL,     51520          // 256 B
.equ S_SIZE,     53248
.equ S_ANSLEN,   488
.equ S_QUIET,    496
.equ S_NCALLS,   504
.equ S_NUDGES,   464


// SADDR rd, off: rd = x28 + off for any off below 16 MiB
.macro SADDR rd, off
.if (\off) < 4096
    add  \rd, x28, #(\off)
.else
    add  \rd, x28, #((\off) & ~0xfff)
.if ((\off) & 0xfff)
    add  \rd, \rd, #((\off) & 0xfff)
.endif
.endif
.endm

// ================================================================ entry
    .global _start
_start:
    adrp x28, S
    add  x28, x28, :lo12:S
    mov  x0, #-1
    str  x0, [x28, #S_TTY]
    str  x0, [x28, #S_TOUCHFD]
    str  x0, [x28, #S_PRESSED]
    adr  x0, s_proc
    adr  x1, d_proc
    adr  x2, s_proc
    bl   do_mount
    adr  x0, s_sysfs
    adr  x1, d_sys
    adr  x2, s_sysfs
    bl   do_mount
    adr  x0, sys_kmsg
    adr  x1, dev_kmsg
    mov  x2, #0x2180            // S_IFCHR | 0600
    bl   mknod_sys
    adr  x0, msg_klog_start
    bl   klog
    bl   parse_cmdline
    bl   backlight_on
    bl   usb_setup
    bl   fb_init
    bl   layout
    bl   input_setup
    bl   probe_system
    bl   cpu_setup
    bl   kb_draw
    bl   in_draw
    mov  w0, #C_WHITE & 0xffff
    movk w0, #C_WHITE >> 16, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, msg_banner
    bl   con_puts
    bl   hw_report_short
    bl   mount_userdata
    ldr  x0, [x28, #S_DATAOK]
    cbz  x0, .Lmain_loop
    bl   llm_start
    bl   load_prompt
    mov  x0, #1
    str  x0, [x28, #S_NUDGES]
    bl   agent_turn
.Lmain_loop:
    bl   show_ask
    bl   wait_line                  // S_PROMPT filled, x0 = length
    cbz  x0, .Lmain_loop
    SADDR x0, S_PROMPT
    adr  x1, cmd_fastboot
    bl   streq
    cbnz x0, do_fastboot
    SADDR x0, S_PROMPT
    adr  x1, cmd_reboot
    bl   streq
    cbnz x0, do_reboot
    SADDR x0, S_PROMPT
    adr  x1, cmd_cpu
    bl   streq
    cbz  x0, 3f
    bl   cpu_report
    b    .Lmain_loop
3:  SADDR x0, S_PROMPT
    adr  x1, cmd_hw
    bl   streq
    cbz  x0, 1f
    bl   hw_report
    b    .Lmain_loop
1:  ldr  x0, [x28, #S_DATAOK]
    cbnz x0, 2f
    adr  x0, msg_nodata
    bl   con_puts
    b    .Lmain_loop
2:  bl   agent_turn
    b    .Lmain_loop

show_ask:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  w0, #C_GREEN & 0xffff
    movk w0, #C_GREEN >> 16, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, msg_ask
    bl   con_puts
    bl   set_white
    bl   fb_flush
    ldp  x29, x30, [sp], #16
    ret

set_white:
    mov  w0, #C_WHITE & 0xffff
    movk w0, #C_WHITE >> 16, lsl #16
    str  w0, [x28, #S_FG]
    ret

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
do_reboot:
    movz w0, #0xdead
    movk w0, #0xfee1, lsl #16
    movz w1, #0x1969
    movk w1, #0x2812, lsl #16
    movz w2, #0x4567            // LINUX_REBOOT_CMD_RESTART
    movk w2, #0x0123, lsl #16
    mov  x3, #0
    mov  x8, #SYS_reboot
    svc  #0
    b    do_reboot

// ================================================================ string / file helpers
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

// starts_with(x0 str, x1 prefix) -> x0 = pointer after prefix, or 0
starts_with:
1:  ldrb w3, [x1], #1
    cbz  w3, 2f
    ldrb w2, [x0], #1
    cmp  w2, w3
    b.eq 1b
    mov  x0, #0
2:  ret

strlen:
    mov  x1, x0
1:  ldrb w2, [x1], #1
    cbnz w2, 1b
    sub  x0, x1, x0
    sub  x0, x0, #1
    ret

// strcpy(x0 dst, x1 src) -> x0 = pointer to the terminating NUL in dst
strcpy:
1:  ldrb w2, [x1], #1
    strb w2, [x0], #1
    cbnz w2, 1b
    sub  x0, x0, #1
    ret

// path3(x0 dst, x1 a, x2 b, x3 c): dst = a + b + c (b, c may be 0)
path3:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x2, x3, [sp, #16]
    bl   strcpy
    ldr  x1, [sp, #16]
    cbz  x1, 1f
    bl   strcpy
1:  ldr  x1, [sp, #24]
    cbz  x1, 2f
    bl   strcpy
2:  ldp  x29, x30, [sp], #32
    ret

// utoa(x0 dst, x1 value) -> x0 = end (NUL written)
utoa:
    sub  sp, sp, #32
    add  x4, sp, #31
    mov  x5, #10
1:  udiv x6, x1, x5
    msub x7, x6, x5, x1
    add  w7, w7, #'0'
    strb w7, [x4, #-1]!
    mov  x1, x6
    cbnz x1, 1b
    add  x5, sp, #31
2:  ldrb w7, [x4], #1
    strb w7, [x0], #1
    cmp  x4, x5
    b.lo 2b
    strb wzr, [x0]
    add  sp, sp, #32
    ret

// parse_dec(x0 str) -> x0 value (stops at the first non-digit)
parse_dec:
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

// read_file(x0 path, x1 buf, x2 max) -> x0 bytes read (NUL-terminated), <0 on error
read_file:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    mov  x19, x1
    sub  x20, x2, #1
    mov  x1, x0
    mov  x0, #AT_FDCWD
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 9f
    mov  x21, x0
    mov  x1, x19
    mov  x2, x20
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    csel x0, x0, xzr, ge
    strb wzr, [x19, x0]
    str  x0, [sp, #40]
    mov  x0, x21
    mov  x8, #SYS_close
    svc  #0
    ldr  x0, [sp, #40]
9:  ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// write_file(x0 path, x1 cstr) -> x0 = write result or <0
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
    str  x0, [sp, #-16]!
    mov  x0, x19
    mov  x8, #SYS_close
    svc  #0
    ldr  x0, [sp], #16
9:  ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// trim_nl(x0 str): cut at the first newline
trim_nl:
1:  ldrb w1, [x0]
    cbz  w1, 2f
    cmp  w1, #10
    b.eq 3f
    add  x0, x0, #1
    b    1b
3:  strb wzr, [x0]
2:  ret

klog:
    mov  x1, x0
    adr  x0, dev_kmsg
    b    write_file

do_mount:
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_mount
    svc  #0
    ret

sleep_100ms:
    adr  x0, ts_100ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    ret

// mknod_sys(x0 sysfs "dev" file, x1 node path, x2 mode): reads "MAJ:MIN"
mknod_sys:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x19, x1
    mov  x20, x2
    add  x1, sp, #32
    mov  x2, #24
    bl   read_file
    cmp  x0, #0
    b.le 9f
    add  x0, sp, #32
    bl   parse_dec
    str  x0, [sp, #56]          // major
    add  x1, sp, #32
1:  ldrb w2, [x1], #1
    cbz  w2, 9f
    cmp  w2, #':'
    b.ne 1b
    mov  x0, x1
    bl   parse_dec
    ldr  x2, [sp, #56]
    // dev = (minor & 0xff) | (major << 8) | ((minor & ~0xff) << 12)
    and  x4, x0, #0xff
    orr  x4, x4, x2, lsl #8
    and  x3, x0, #~0xff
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

// dir_iter(x0 dir path, x1 callback): callback(x0 name) for each entry not
// starting with '.', stops when it returns nonzero. -> x0 = last callback result
dir_iter:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    str  x23, [sp, #48]
    mov  x20, x1
    mov  x22, #0
    mov  x1, x0
    mov  x0, #AT_FDCWD
    movz x2, #0x4000            // O_DIRECTORY (aarch64)
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 9f
    mov  x19, x0
    // read all entries into a private 2 KiB stack buffer (callbacks use S_TMP)
    sub  sp, sp, #2048
1:  mov  x0, x19
    mov  x1, sp
    mov  x2, #2048
    mov  x8, #SYS_getdents64
    svc  #0
    cmp  x0, #0
    b.le 8f
    mov  x21, sp
    add  x23, sp, x0
2:  cmp  x21, x23
    b.hs 1b
    ldrh w3, [x21, #16]         // d_reclen
    add  x0, x21, #19           // d_name
    ldrb w4, [x0]
    cmp  w4, #'.'
    b.eq 3f
    stp  x21, x23, [sp, #-16]!
    blr  x20
    ldp  x21, x23, [sp], #16
    mov  x22, x0
    cbnz x0, 8f
    ldrh w3, [x21, #16]
3:  add  x21, x21, x3
    b    2b
8:  add  sp, sp, #2048
    mov  x0, x19
    mov  x8, #SYS_close
    svc  #0
9:  mov  x0, x22
    ldr  x23, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #64
    ret

// ================================================================ device profile
// parse_cmdline: llm.top=<px> llm.bottom=<px> from /proc/cmdline
parse_cmdline:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    adr  x0, f_cmdline
    SADDR x1, S_TMP
    mov  x2, #4096
    bl   read_file
    SADDR x19, S_TMP
1:  ldrb w0, [x19]
    cbz  w0, 9f
    mov  x0, x19
    adr  x1, s_llm_top
    bl   starts_with
    cbz  x0, 2f
    bl   parse_dec
    str  x0, [x28, #S_TOP]
2:  mov  x0, x19
    adr  x1, s_llm_bottom
    bl   starts_with
    cbz  x0, 3f
    bl   parse_dec
    str  x0, [x28, #S_BOTTOM]
3:  add  x19, x19, #1
    b    1b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// ================================================================ backlight
backlight_on:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, f_led_bl_max
    SADDR x1, S_NUM
    mov  x2, #32
    bl   read_file
    cmp  x0, #0
    b.le 1f
    adr  x0, f_led_bl
    SADDR x1, S_BLPATH
    bl   strcpy_swap
    b    2f
1:  adr  x0, d_backlight
    adr  x1, cb_backlight
    bl   dir_iter
    cbz  x0, 9f
2:  // brightness = max * 5 / 8
    SADDR x0, S_NUM
    bl   parse_dec
    mov  x1, #5
    mul  x1, x0, x1
    lsr  x1, x1, #3
    cmp  x1, #1
    csinc x1, x1, xzr, hs
    SADDR x0, S_NUM
    bl   utoa
    SADDR x0, S_BLPATH
    SADDR x1, S_NUM
    bl   write_file
9:  ldp  x29, x30, [sp], #16
    ret

// strcpy_swap(x0 src, x1 dst)
strcpy_swap:
    mov  x2, x0
    mov  x0, x1
    mov  x1, x2
    b    strcpy

// cb_backlight(x0 name): use /sys/class/backlight/<name>
cb_backlight:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    mov  x2, x0
    SADDR x0, S_PATH
    adr  x1, d_backlight_s
    adr  x3, s_max_brightness
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_NUM
    mov  x2, #32
    bl   read_file
    cmp  x0, #0
    b.le 8f
    SADDR x0, S_BLPATH
    adr  x1, d_backlight_s
    ldr  x2, [sp, #16]
    adr  x3, s_brightness
    bl   path3
    mov  x0, #1
    b    9f
8:  mov  x0, #0
9:  ldp  x29, x30, [sp], #32
    ret

// ================================================================ USB serial console
usb_setup:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    adr  x0, usb_enable
    adr  x1, s_0
    bl   write_file
    cmp  x0, #0
    b.lt 5f
    // android_usb gadget (older vendor kernels)
    mov  x0, #1
    str  x0, [x28, #S_USBMODE]
    adr  x0, usb_vid
    adr  x1, s_vid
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
    b    6f
5:  // configfs gadget (newer kernels)
    bl   usb_configfs
    cbz  x0, 9f
    mov  x0, #2
    str  x0, [x28, #S_USBMODE]
6:  mov  x19, #50               // wait up to 5 s for ttyGS0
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
    bl   sleep_100ms
    subs x19, x19, #1
    b.ne 1b
    b    9f
2:  str  x0, [x28, #S_TTY]
    mov  x1, #0x5401            // TCGETS
    SADDR x2, S_TERMIOS
    mov  x8, #SYS_ioctl
    svc  #0
    ldr  w1, [x28, #S_TERMIOS + 12]
    mov  w2, #0x8 | 0x10 | 0x20 | 0x40 | 0x200 | 0x800   // no echo of any kind
    bic  w1, w1, w2
    str  w1, [x28, #S_TERMIOS + 12]
    ldr  x0, [x28, #S_TTY]
    mov  x1, #0x5402            // TCSETS
    SADDR x2, S_TERMIOS
    mov  x8, #SYS_ioctl
    svc  #0
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// usb_configfs -> x0 = 1 if a gadget was bound to a UDC
usb_configfs:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, s_configfs
    adr  x1, d_config
    adr  x2, s_configfs
    bl   do_mount
    adr  x1, cfs_g
    bl   mkdir_p
    adr  x1, cfs_str
    bl   mkdir_p
    adr  x1, cfs_cfg
    bl   mkdir_p
    adr  x1, cfs_fn
    bl   mkdir_p
    adr  x0, cfs_vid
    adr  x1, s_vid0x
    bl   write_file
    adr  x0, cfs_pid
    adr  x1, s_pid0x
    bl   write_file
    adr  x0, cfs_serial
    adr  x1, s_serial
    bl   write_file
    adr  x0, cfs_product
    adr  x1, s_product
    bl   write_file
    adr  x0, cfs_fn
    mov  x1, #AT_FDCWD
    adr  x2, cfs_link
    mov  x8, #SYS_symlinkat
    svc  #0
    // UDC = first entry of /sys/class/udc
    adr  x0, d_udc
    adr  x1, cb_udc
    bl   dir_iter
    cbz  x0, 9f
    adr  x0, cfs_udc
    SADDR x1, S_NUM
    bl   write_file
    mov  x0, #1
    b    8f
9:  mov  x0, #0
8:  ldp  x29, x30, [sp], #16
    ret

cb_udc:
    mov  x1, x0
    SADDR x0, S_NUM
    stp  x29, x30, [sp, #-16]!
    bl   strcpy
    ldp  x29, x30, [sp], #16
    mov  x0, #1
    ret

// mkdir_p(x1 path): mkdirat, errors ignored
mkdir_p:
    mov  x0, #AT_FDCWD
    mov  x2, #0755
    mov  x8, #SYS_mkdirat
    svc  #0
    ret

// ================================================================ userdata
mount_userdata:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, d_block
    adr  x1, cb_userdata
    bl   dir_iter
    cbz  x0, 8f
    SADDR x0, S_PATH
    adr  x1, d_block_s
    SADDR x2, S_DATADEV
    adr  x3, s_slash_dev
    bl   path3
    SADDR x0, S_PATH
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
    cbnz x0, 8f
    mov  x0, #AT_FDCWD          // model present?
    adr  x1, f_model
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 7f
    mov  x8, #SYS_close
    svc  #0
    mov  x0, #1
    str  x0, [x28, #S_DATAOK]
    b    9f
7:  adr  x0, msg_nomodel
    bl   con_puts
    b    9f
8:  adr  x0, msg_nomount
    bl   con_puts
9:  ldp  x29, x30, [sp], #16
    ret

// cb_userdata(x0 name): uevent contains PARTNAME=userdata?
cb_userdata:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    mov  x2, x0
    SADDR x0, S_PATH
    adr  x1, d_block_s
    adr  x3, s_slash_uevent
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_TMP
    mov  x2, #1024
    bl   read_file
    SADDR x3, S_TMP
1:  ldrb w4, [x3]
    cbz  w4, 8f
    mov  x0, x3
    adr  x1, s_partname_userdata
    stp  x3, xzr, [sp, #-16]!
    bl   starts_with
    ldp  x3, xzr, [sp], #16
    cbz  x0, 2f
    ldrb w4, [x0]
    cmp  w4, #10
    b.eq 3f
    cbz  w4, 3f
2:  add  x3, x3, #1
    b    1b
3:  SADDR x0, S_DATADEV
    ldr  x1, [sp, #16]
    bl   strcpy
    mov  x0, #1
    b    9f
8:  mov  x0, #0
9:  ldp  x29, x30, [sp], #32
    ret

// ================================================================ input
// input_setup: classify /sys/class/input/event0..31
input_setup:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    mov  x19, #0
1:  cmp  x19, #32
    b.hs 9f
    // /sys/class/input/eventN/dev -> /dev/eventN
    SADDR x0, S_NUM
    mov  x1, x19
    bl   utoa
    SADDR x0, S_PATH
    adr  x1, d_input_ev
    SADDR x2, S_NUM
    adr  x3, s_slash_dev
    bl   path3
    SADDR x0, S_PATH2
    adr  x1, d_dev_ev
    SADDR x2, S_NUM
    mov  x3, #0
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_PATH2
    mov  x2, #0x2180
    bl   mknod_sys
    mov  x0, #AT_FDCWD
    SADDR x1, S_PATH2
    mov  x2, #0x800             // O_RDONLY | O_NONBLOCK
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 8f
    mov  x20, x0
    // abs capabilities: ABS_MT_POSITION_X (53) and _Y (54) in the last word
    SADDR x0, S_PATH
    adr  x1, d_input_ev
    SADDR x2, S_NUM
    adr  x3, s_caps_abs
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_TMP
    mov  x2, #512
    bl   read_file
    SADDR x0, S_TMP
    bl   last_hex_word
    mov  x1, #(3 << 53)
    and  x2, x0, x1
    cmp  x2, x1
    b.ne 5f
    ldr  x2, [x28, #S_TOUCHFD]
    cmp  x2, #0
    b.ge 5f
    // touchscreen
    str  x20, [x28, #S_TOUCHFD]
    str  x19, [x28, #S_TOUCHEV]
    mov  x0, x20
    mov  x1, #53
    bl   abs_range
    str  x0, [x28, #S_TMINX]
    str  x1, [x28, #S_TMAXX]
    mov  x0, x20
    mov  x1, #54
    bl   abs_range
    str  x0, [x28, #S_TMINY]
    str  x1, [x28, #S_TMAXY]
    SADDR x0, S_PATH
    adr  x1, d_input_ev
    SADDR x2, S_NUM
    adr  x3, s_dev_name
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_TNAME
    mov  x2, #120
    bl   read_file
    SADDR x0, S_TNAME
    bl   trim_nl
    b    8f
5:  // everything else: key device
    ldr  x2, [x28, #S_NKFD]
    cmp  x2, #NKEYFD
    b.hs 8f
    SADDR x3, S_KEYFDS
    str  x20, [x3, x2, lsl #3]
    add  x2, x2, #1
    str  x2, [x28, #S_NKFD]
8:  add  x19, x19, #1
    b    1b
9:  ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// last_hex_word(x0 str "a b c\n") -> x0 = value of the last hex token
last_hex_word:
    mov  x1, #0
    mov  x2, #0
1:  ldrb w3, [x0], #1
    cbz  w3, 9f
    cmp  w3, #' '
    b.eq 2f
    cmp  w3, #10
    b.eq 1b
    sub  w4, w3, #'0'
    cmp  w4, #9
    b.ls 3f
    orr  w3, w3, #0x20
    sub  w4, w3, #('a' - 10)
3:  lsl  x1, x1, #4
    orr  x1, x1, x4
    b    1b
2:  mov  x1, #0
    b    1b
9:  mov  x0, x1
    ret

// abs_range(x0 fd, x1 code) -> x0 min, x1 max
abs_range:
    movz x9, #0x4540
    movk x9, #0x8018, lsl #16   // EVIOCGABS(0) = 0x80184540
    add  x1, x9, x1
    SADDR x2, S_ABS
    mov  x8, #SYS_ioctl
    svc  #0
    ldrsw x0, [x28, #S_ABS + 4]
    ldrsw x1, [x28, #S_ABS + 8]
    ret

// ================================================================ framebuffer
fb_init:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, sys_fb0
    adr  x1, dev_fb0
    mov  x2, #0x2180
    bl   mknod_sys
    mov  x0, #AT_FDCWD
    adr  x1, dev_fb0
    mov  x2, #2                 // O_RDWR
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 9f
    str  x0, [x28, #S_FBFD]
    mov  x1, #FBIOBLANK
    mov  x2, #0
    mov  x8, #SYS_ioctl
    svc  #0
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOGET_VSCREENINFO
    SADDR x2, S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
    cbnz x0, 9f
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOGET_FSCREENINFO
    SADDR x2, S_FIX
    mov  x8, #SYS_ioctl
    svc  #0
    cbnz x0, 9f
    ldr  w0, [x28, #S_VAR + 24]
    cmp  w0, #32                // only 32 bpp is supported for now
    b.ne 9f
    ldr  w0, [x28, #S_VAR + 0]
    str  x0, [x28, #S_XRES]
    ldr  w1, [x28, #S_VAR + 4]
    str  x1, [x28, #S_YRES]
    ldr  w2, [x28, #S_FIX + 48]
    str  x2, [x28, #S_LINE]
    ldr  w3, [x28, #S_VAR + 12]
    cmp  w3, w1
    csel w3, w3, w1, hs
    mul  x1, x2, x3
    mov  x0, #0
    mov  x2, #3
    mov  x3, #1                 // MAP_SHARED
    ldr  x4, [x28, #S_FBFD]
    mov  x5, #0
    mov  x8, #SYS_mmap
    svc  #0
    cmn  x0, #4095
    b.hs 9f
    str  x0, [x28, #S_FB]
    // whole screen opaque black
    mov  x1, #0
    mov  x2, #0
    ldr  x3, [x28, #S_XRES]
    ldr  x4, [x28, #S_YRES]
    mov  w5, #C_BLACK & 0xffff
    movk w5, #C_BLACK >> 16, lsl #16
    bl   fill_rect
    bl   fb_flush
9:  ldp  x29, x30, [sp], #16
    ret

fb_flush:
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    str  wzr, [x28, #S_VAR + 16]
    str  wzr, [x28, #S_VAR + 20]
    ldr  x0, [x28, #S_FBFD]
    mov  x1, #FBIOPAN_DISPLAY
    SADDR x2, S_VAR
    mov  x8, #SYS_ioctl
    svc  #0
9:  ret

// fill_rect(x1 x, x2 y, x3 w, x4 h, w5 colour)
fill_rect:
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    ldr  x6, [x28, #S_LINE]
    madd x0, x2, x6, x0
    add  x0, x0, x1, lsl #2
1:  cbz  x4, 9f
    mov  x7, x0
    mov  x8, x3
2:  cbz  x8, 3f
    str  w5, [x7], #4
    sub  x8, x8, #1
    b    2b
3:  add  x0, x0, x6
    sub  x4, x4, #1
    b    1b
9:  ret

// glyph(w0 char, x1 px, x2 py, w3 fg, w4 bg, x5 scale)
glyph:
    ldr  x6, [x28, #S_FB]
    cbz  x6, 9f
    cmp  w0, #0x20
    b.lo 9f
    cmp  w0, #0x7f
    b.hs 9f
    stp  x19, x20, [sp, #-16]!
    adr  x7, font
    sub  w0, w0, #0x20
    add  x7, x7, x0, lsl #3
    ldr  x8, [x28, #S_LINE]
    madd x6, x2, x8, x6
    add  x6, x6, x1, lsl #2
    mov  x9, #0                 // glyph row
1:  ldrb w10, [x7, x9]
    mov  x11, #0                // sub row
2:  mov  x12, x6
    mov  x13, #0                // bit
3:  lsr  w14, w10, w13
    tst  w14, #1
    csel w15, w3, w4, ne
    mov  x19, x5
4:  str  w15, [x12], #4
    subs x19, x19, #1
    b.ne 4b
    add  x13, x13, #1
    cmp  x13, #8
    b.lo 3b
    add  x6, x6, x8
    add  x11, x11, #1
    cmp  x11, x5
    b.lo 2b
    add  x9, x9, #1
    cmp  x9, #8
    b.lo 1b
    ldp  x19, x20, [sp], #16
9:  ret

// ================================================================ screen layout
// layout: keyboard at the bottom, input line above it, console above that
layout:
    ldr  x0, [x28, #S_XRES]
    cbz  x0, 9f
    mov  x1, #10
    udiv x2, x0, x1
    str  x2, [x28, #S_KEY_W]
    mov  x3, #12                // key height = 12 % of the screen width
    mul  x3, x0, x3
    mov  x4, #100
    udiv x3, x3, x4
    str  x3, [x28, #S_KEY_H]
    ldr  x5, [x28, #S_YRES]
    ldr  x6, [x28, #S_BOTTOM]
    sub  x5, x5, x6
    mov  x7, #5
    msub x5, x3, x7, x5         // keyboard top
    str  x5, [x28, #S_KB_Y]
    sub  x5, x5, #(CELL + 16)
    str  x5, [x28, #S_IN_Y]
    ldr  x6, [x28, #S_TOP]
    sub  x5, x5, #8
    sub  x5, x5, x6
    mov  x7, #CELL
    udiv x5, x5, x7
    str  x5, [x28, #S_ROWS]
    udiv x0, x0, x7
    str  x0, [x28, #S_COLS]
9:  ret

// ================================================================ console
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

// con_write(x0 buf, x1 len): screen + USB
con_write:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x19, x0
    add  x20, x0, x1
    ldr  x2, [x28, #S_TTY]
    cmp  x2, #0
    b.lt 1f
    mov  x3, x1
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

// tty_puts(x0 cstr): USB only
tty_puts:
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
    b.eq 9f                     // UTF-8 continuation byte
    mov  w0, #'?'
2:  cmp  w0, #0x20
    b.lo 9f
    ldr  x1, [x28, #S_COL]
    ldr  x2, [x28, #S_COLS]
    cmp  x1, x2
    b.lo 3f
    str  w0, [sp, #-16]!
    bl   con_newline
    ldr  w0, [sp], #16
3:  ldr  x1, [x28, #S_COL]
    mov  x3, #CELL
    mul  x1, x1, x3
    ldr  x2, [x28, #S_ROW]
    mul  x2, x2, x3
    ldr  x3, [x28, #S_TOP]
    add  x2, x2, x3
    ldr  w3, [x28, #S_FG]
    mov  w4, #C_BLACK & 0xffff
    movk w4, #C_BLACK >> 16, lsl #16
    mov  x5, #3
    bl   glyph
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
    // scroll the console region up by one text row
    ldr  x2, [x28, #S_FB]
    ldr  x3, [x28, #S_LINE]
    ldr  x4, [x28, #S_TOP]
    madd x2, x4, x3, x2         // region start
    mov  x4, #CELL
    mul  x4, x3, x4             // bytes per text row
    add  x5, x2, x4
    sub  x6, x1, #1
    mul  x6, x6, x4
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

// con_int(x1 signed): decimal + space
con_int:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    mov  x6, x1
    cmp  x1, #0
    cneg x1, x1, lt
    add  x0, sp, #17
    bl   utoa
    mov  w1, #' '
    strb w1, [x0], #1
    strb wzr, [x0]
    add  x0, sp, #16
    mov  w1, #'-'
    strb w1, [x0]
    cmp  x6, #0
    b.lt 1f
    add  x0, sp, #17
1:  bl   con_puts
    ldp  x29, x30, [sp], #48
    ret

// ================================================================ on-screen keyboard
// key_at(x0 index) -> x0 row, x1 first column, x2 width (columns), w3 code
key_at:
    adr  x4, kb_keys
    mov  x5, #0                 // row
    mov  x6, #0                 // column
    mov  x7, #0                 // entry
1:  add  x8, x4, x7, lsl #1
    ldrb w3, [x8]
    ldrb w2, [x8, #1]
    cmp  x7, x0
    b.eq 2f
    add  x6, x6, x2
    cmp  x6, #10
    b.lo 3f
    mov  x6, #0
    add  x5, x5, #1
3:  add  x7, x7, #1
    b    1b
2:  mov  x0, x5
    mov  x1, x6
    ret

// kb_draw_key(x0 index, x1 pressed)
kb_draw_key:
    stp  x29, x30, [sp, #-64]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    stp  x21, x22, [sp, #32]
    str  x23, [sp, #48]
    mov  x23, x1
    bl   key_at
    mov  w22, w3                // code
    ldr  x9, [x28, #S_KEY_W]
    ldr  x10, [x28, #S_KEY_H]
    mul  x19, x1, x9            // x
    ldr  x11, [x28, #S_KB_Y]
    madd x20, x0, x10, x11      // y
    mul  x21, x2, x9            // w
    add  x1, x19, #3
    add  x2, x20, #3
    sub  x3, x21, #6
    sub  x4, x10, #6
    mov  w5, #C_KEY & 0xffff
    movk w5, #C_KEY >> 16, lsl #16
    mov  w6, #C_KEYDN & 0xffff
    movk w6, #C_KEYDN >> 16, lsl #16
    cmp  x23, #0
    csel w5, w6, w5, ne
    str  w5, [sp, #56]
    bl   fill_rect
    // label: the character itself, or a name for special keys
    adr  x0, lbl_space
    cmp  w22, #' '
    b.eq 1f
    adr  x0, lbl_bs
    cmp  w22, #8
    b.eq 1f
    adr  x0, lbl_enter
    cmp  w22, #10
    b.eq 1f
    add  x0, sp, #60
    strb w22, [x0]
    strb wzr, [x0, #1]
1:  str  x0, [sp, #-16]!
    bl   strlen
    ldr  x12, [sp], #16
    // centre: x + (w - len*24)/2, y + (h - 24)/2
    mov  x13, #CELL
    mul  x13, x0, x13
    sub  x13, x21, x13
    asr  x13, x13, #1
    add  x19, x19, x13
    ldr  x10, [x28, #S_KEY_H]
    sub  x10, x10, #CELL
    asr  x10, x10, #1
    add  x20, x20, x10
2:  ldrb w0, [x12], #1
    cbz  w0, 9f
    mov  x1, x19
    mov  x2, x20
    mov  w3, #C_WHITE & 0xffff
    movk w3, #C_WHITE >> 16, lsl #16
    ldr  w4, [sp, #56]
    mov  x5, #3
    stp  x12, xzr, [sp, #-16]!
    bl   glyph
    ldp  x12, xzr, [sp], #16
    add  x19, x19, #CELL
    b    2b
9:  ldr  x23, [sp, #48]
    ldp  x21, x22, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #64
    ret

kb_draw:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    mov  x19, #0
1:  cmp  x19, #NKEYS
    b.hs 9f
    mov  x0, x19
    mov  x1, #0
    bl   kb_draw_key
    add  x19, x19, #1
    b    1b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// kb_hit(x0 screen x, x1 screen y) -> x0 key index or -1
kb_hit:
    ldr  x2, [x28, #S_KB_Y]
    subs x1, x1, x2
    b.lt 8f
    ldr  x3, [x28, #S_KEY_H]
    udiv x1, x1, x3             // row
    cmp  x1, #5
    b.hs 8f
    ldr  x3, [x28, #S_KEY_W]
    udiv x0, x0, x3             // column
    cmp  x0, #10
    b.hs 8f
    adr  x4, kb_keys
    mov  x5, #0                 // row
    mov  x6, #0                 // column
    mov  x7, #0                 // entry
1:  cmp  x7, #NKEYS
    b.hs 8f
    add  x8, x4, x7, lsl #1
    ldrb w9, [x8, #1]           // width
    cmp  x5, x1
    b.ne 2f
    cmp  x0, x6
    b.lo 2f
    add  x10, x6, x9
    cmp  x0, x10
    b.hs 2f
    mov  x0, x7
    ret
2:  add  x6, x6, x9
    cmp  x6, #10
    b.lo 3f
    mov  x6, #0
    add  x5, x5, #1
3:  add  x7, x7, #1
    b    1b
8:  mov  x0, #-1
    ret

// in_draw: input line "> text_" (tail that fits)
in_draw:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    ldr  x0, [x28, #S_FB]
    cbz  x0, 9f
    mov  x1, #0
    ldr  x2, [x28, #S_IN_Y]
    ldr  x3, [x28, #S_XRES]
    mov  x4, #(CELL + 12)
    mov  w5, #C_BAR & 0xffff
    movk w5, #C_BAR >> 16, lsl #16
    bl   fill_rect
    ldr  x19, [x28, #S_COLS]
    sub  x19, x19, #3           // room for text
    ldr  x20, [x28, #S_INLEN]
    SADDR x21, S_INPUT
    subs x0, x20, x19
    b.ls 1f
    add  x21, x21, x0           // show the tail
    mov  x20, x19
1:  mov  w0, #'>'
    mov  x1, #0
    bl   in_glyph
    mov  x19, #2
2:  cbz  x20, 3f
    ldrb w0, [x21], #1
    mov  x1, x19
    bl   in_glyph
    add  x19, x19, #1
    sub  x20, x20, #1
    b    2b
3:  mov  w0, #'_'
    mov  x1, x19
    bl   in_glyph
9:  ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// in_glyph(w0 char, x1 column) in the input line
in_glyph:
    mov  x3, #CELL
    mul  x1, x1, x3
    ldr  x2, [x28, #S_IN_Y]
    add  x2, x2, #6
    mov  w3, #C_YELLOW & 0xffff
    movk w3, #C_YELLOW >> 16, lsl #16
    mov  w4, #C_BAR & 0xffff
    movk w4, #C_BAR >> 16, lsl #16
    mov  x5, #3
    b    glyph

// ================================================================ input loop
// wait_line: wait for a line from USB or the on-screen keyboard.
// -> S_PROMPT filled, x0 = length (0: nothing / empty)
wait_line:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    // drop input that queued up while the model was busy
    ldr  x0, [x28, #S_TTY]
    cmp  x0, #0
    b.lt 1f
    mov  x1, #0x540b            // TCFLSH
    mov  x2, #0                 // TCIFLUSH
    mov  x8, #SYS_ioctl
    svc  #0
1:  bl   touch_drain
.Lwl_poll:
    // pollfds: [tty, touch, keys...]
    SADDR x19, S_POLL
    mov  x20, #0
    ldr  x0, [x28, #S_TTY]
    bl   .Lwl_add
    ldr  x0, [x28, #S_TOUCHFD]
    bl   .Lwl_add
    ldr  x3, [x28, #S_NKFD]
    mov  x4, #0
2:  cmp  x4, x3
    b.hs 3f
    SADDR x5, S_KEYFDS
    ldr  x0, [x5, x4, lsl #3]
    stp  x3, x4, [sp, #32]
    bl   .Lwl_add
    ldp  x3, x4, [sp, #32]
    add  x4, x4, #1
    b    2b
3:  mov  x0, x19
    mov  x1, x20
    mov  x2, #0                 // no timeout
    mov  x3, #0
    mov  x4, #8
    mov  x8, #SYS_ppoll
    svc  #0
    cmp  x0, #0
    b.le .Lwl_poll
    // USB line?
    ldr  x0, [x28, #S_TTY]
    cmp  x0, #0
    b.lt 4f
    ldrh w1, [x19, #6]
    cbz  w1, 4f
    tst  w1, #1                 // POLLIN? (only HUP/ERR: host closed the port)
    b.ne 5f
    bl   sleep_100ms
    b    4f
5:  bl   tty_line
    cbz  x0, .Lwl_poll
    mov  x1, #1
    str  x1, [x28, #S_SRC]
    b    .Lwl_done
4:  // keys: power reboots
    bl   keys_check
    // touch
    bl   touch_events
    cbz  x0, .Lwl_poll
    mov  x1, #2
    str  x1, [x28, #S_SRC]
.Lwl_done:
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret
.Lwl_add:                       // x0 fd (skip if < 0)
    cmp  x0, #0
    b.lt 1f
    add  x1, x19, x20, lsl #3
    str  w0, [x1]
    mov  w2, #1                 // POLLIN
    strh w2, [x1, #4]
    strh wzr, [x1, #6]
    add  x20, x20, #1
1:  ret

// tty_line -> x0 length of the line read into S_PROMPT
tty_line:
    ldr  x0, [x28, #S_TTY]
    SADDR x1, S_PROMPT
    mov  x2, #8000
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 8f
    SADDR x1, S_PROMPT
    mov  x3, #0
1:  cmp  x3, x0
    b.hs 2f
    ldrb w4, [x1, x3]
    cmp  w4, #10
    b.eq 2f
    cmp  w4, #13
    b.eq 2f
    add  x3, x3, #1
    b    1b
2:  strb wzr, [x1, x3]
    // host tools start each line with STX (0x02): keep only what follows the
    // last one, so bytes the host tty echoed back before it went raw are dropped
    mov  x4, #-1
    mov  x5, #0
3:  cmp  x5, x3
    b.hs 4f
    ldrb w6, [x1, x5]
    cmp  w6, #2
    csel x4, x5, x4, eq
    add  x5, x5, #1
    b    3b
4:  cmn  x4, #1
    b.eq 7f
    add  x4, x4, #1             // first byte after STX
    mov  x5, #0
5:  ldrb w6, [x1, x4]
    strb w6, [x1, x5]
    cbz  w6, 6f
    add  x4, x4, #1
    add  x5, x5, #1
    b    5b
6:  mov  x3, x5
7:  mov  x0, x3
    ret
8:  mov  x0, #0
    ret

// keys_check: read queued events of all key devices; KEY_POWER press reboots
keys_check:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, #0
1:  ldr  x3, [x28, #S_NKFD]
    cmp  x19, x3
    b.hs 9f
    SADDR x5, S_KEYFDS
    ldr  x0, [x5, x19, lsl #3]
2:  str  x0, [sp, #24]
    SADDR x1, S_EV
    mov  x2, #24
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #24
    b.ne 3f
    SADDR x1, S_EV
    ldrh w2, [x1, #16]          // type
    ldrh w3, [x1, #18]          // code
    ldr  w4, [x1, #20]          // value
    cmp  w2, #1
    b.ne 4f
    cmp  w3, #116               // KEY_POWER
    b.ne 4f
    cmp  w4, #1
    b.eq do_reboot
4:  ldr  x0, [sp, #24]
    b    2b
3:  add  x19, x19, #1
    b    1b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// touch_drain: discard queued touch events
touch_drain:
    ldr  x0, [x28, #S_TOUCHFD]
    cmp  x0, #0
    b.lt 9f
    str  x0, [sp, #-16]!
1:  ldr  x0, [sp]
    SADDR x1, S_EV
    mov  x2, #768
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.gt 1b
    add  sp, sp, #16
    str  xzr, [x28, #S_TDOWN]
9:  ret

// touch_events -> x0 = length of a finished keyboard line in S_PROMPT, or 0
touch_events:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    mov  x21, #0                // result
    ldr  x0, [x28, #S_TOUCHFD]
    cmp  x0, #0
    b.lt 9f
.Lte_read:
    ldr  x0, [x28, #S_TOUCHFD]
    SADDR x1, S_EV
    mov  x2, #768
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #24
    b.lt 9f
    SADDR x19, S_EV
    add  x20, x19, x0
1:  cmp  x19, x20
    b.hs .Lte_read
    ldrh w2, [x19, #16]
    ldrh w3, [x19, #18]
    ldr  w4, [x19, #20]
    add  x19, x19, #24
    cmp  w2, #3                 // EV_ABS
    b.ne 2f
    cmp  w3, #0x35
    b.ne 3f
    sxtw x4, w4
    str  x4, [x28, #S_TX]
    b    1b
3:  cmp  w3, #0x36
    b.ne 4f
    sxtw x4, w4
    str  x4, [x28, #S_TY]
    b    1b
4:  cmp  w3, #0x39              // ABS_MT_TRACKING_ID
    b.ne 1b
    cmn  w4, #1
    b.eq .Lte_up
    mov  x5, #1
    str  x5, [x28, #S_TDOWN]
    b    .Lte_down
2:  cmp  w2, #1                 // EV_KEY
    b.ne 1b
    cmp  w3, #330               // BTN_TOUCH
    b.ne 1b
    cbz  w4, .Lte_up
    mov  x5, #1
    str  x5, [x28, #S_TDOWN]
    b    1b
.Lte_down:
    b    1b
.Lte_up:
    ldr  x5, [x28, #S_TDOWN]
    cbz  x5, 1b
    str  xzr, [x28, #S_TDOWN]
    bl   touch_tap
    cbz  x0, 1b
    mov  x21, x0
    b    1b
9:  mov  x0, x21
    ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// touch_tap: key at the last touch position -> x0 line length if Enter
touch_tap:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    // scale panel coordinates to the screen
    ldr  x0, [x28, #S_TX]
    ldr  x1, [x28, #S_TMINX]
    ldr  x2, [x28, #S_TMAXX]
    ldr  x3, [x28, #S_XRES]
    bl   scale_coord
    mov  x19, x0
    ldr  x0, [x28, #S_TY]
    ldr  x1, [x28, #S_TMINY]
    ldr  x2, [x28, #S_TMAXY]
    ldr  x3, [x28, #S_YRES]
    bl   scale_coord
    mov  x1, x0
    mov  x0, x19
    bl   kb_hit
    cmn  x0, #1
    b.eq 8f
    mov  x19, x0
    // visual feedback: draw pressed, then normal
    mov  x1, #1
    bl   kb_draw_key
    bl   fb_flush
    adr  x0, ts_60ms
    mov  x1, #0
    mov  x8, #SYS_nanosleep
    svc  #0
    mov  x0, x19
    mov  x1, #0
    bl   kb_draw_key
    mov  x0, x19
    bl   key_at
    ldr  x4, [x28, #S_INLEN]
    SADDR x5, S_INPUT
    cmp  w3, #8
    b.ne 1f
    cbz  x4, 7f                 // backspace
    sub  x4, x4, #1
    str  x4, [x28, #S_INLEN]
    b    7f
1:  cmp  w3, #10
    b.ne 2f
    // enter: line -> S_PROMPT
    strb wzr, [x5, x4]
    SADDR x0, S_PROMPT
    mov  x1, x5
    bl   strcpy
    ldr  x19, [x28, #S_INLEN]
    str  xzr, [x28, #S_INLEN]
    bl   in_draw
    bl   fb_flush
    mov  x0, x19
    b    9f
2:  cmp  x4, #500
    b.hs 7f
    strb w3, [x5, x4]
    add  x4, x4, #1
    str  x4, [x28, #S_INLEN]
7:  bl   in_draw
    bl   fb_flush
8:  mov  x0, #0
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// scale_coord(x0 v, x1 min, x2 max, x3 screen) -> x0 = (v-min)*screen/(max-min+1)
scale_coord:
    sub  x0, x0, x1
    sub  x2, x2, x1
    add  x2, x2, #1
    cmp  x2, #1
    b.le 9f
    cmp  x0, #0
    csel x0, x0, xzr, ge
    mul  x0, x0, x3
    udiv x0, x0, x2
9:  ret

// ================================================================ hardware probe
// probe_system: CPUs, memory, SoC/model; builds the model's system prompt
probe_system:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    // CPUs: "0-7" -> 8
    adr  x0, f_cpu_possible
    SADDR x1, S_NUM
    mov  x2, #32
    bl   read_file
    SADDR x0, S_NUM
1:  ldrb w1, [x0]
    cbz  w1, 2f
    cmp  w1, #'-'
    add  x0, x0, #1
    b.ne 1b
2:  bl   parse_dec
    add  x0, x0, #1
    str  x0, [x28, #S_NCPU]
    // memory: "MemTotal:  5850468 kB"
    adr  x0, f_meminfo
    SADDR x1, S_TMP
    mov  x2, #256
    bl   read_file
    SADDR x0, S_TMP
3:  ldrb w1, [x0]
    cbz  w1, 4f
    sub  w2, w1, #'0'
    cmp  w2, #9
    b.ls 4f
    add  x0, x0, #1
    b    3b
4:  bl   parse_dec
    lsr  x0, x0, #10
    str  x0, [x28, #S_MEMMB]
    // system prompt
    SADDR x19, S_SYS
    mov  x0, x19
    adr  x1, sp_a
    bl   strcpy
    mov  x19, x0
    bl   device_model           // x0 = model string or 0
    cbz  x0, 5f
    mov  x1, x0
    mov  x0, x19
    bl   strcpy
    mov  x19, x0
    adr  x1, sp_comma
    bl   strcpy
    mov  x19, x0
5:  bl   soc_name
    cbz  x0, 6f
    mov  x1, x0
    mov  x0, x19
    bl   strcpy
    mov  x19, x0
    adr  x1, sp_comma
    bl   strcpy
    mov  x19, x0
6:  ldr  x1, [x28, #S_NCPU]
    mov  x0, x19
    bl   utoa
    adr  x1, sp_cores
    bl   strcpy
    ldr  x1, [x28, #S_MEMMB]
    bl   utoa
    adr  x1, sp_mb
    bl   strcpy
    ldr  x1, [x28, #S_XRES]
    bl   utoa
    adr  x1, sp_x
    bl   strcpy
    ldr  x1, [x28, #S_YRES]
    bl   utoa
    adr  x1, sp_tail
    bl   strcpy
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// device_model -> x0 = device-tree model (in S_PATH2) or 0
device_model:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, f_dt_model
    SADDR x1, S_PATH2
    mov  x2, #120
    bl   read_file
    cmp  x0, #0
    b.le 8f
    SADDR x0, S_PATH2
    bl   trim_nl
    SADDR x0, S_PATH2
    b    9f
8:  mov  x0, #0
9:  ldp  x29, x30, [sp], #16
    ret

// soc_name -> x0 = "Hardware" line of /proc/cpuinfo (in S_PATH) or 0
soc_name:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    adr  x0, f_cpuinfo
    SADDR x1, S_TMP
    mov  x2, #4096
    bl   read_file
    SADDR x19, S_TMP
1:  ldrb w0, [x19]
    cbz  w0, 8f
    mov  x0, x19
    adr  x1, s_hardware
    bl   starts_with
    cbnz x0, 2f
    add  x19, x19, #1
    b    1b
2:  ldrb w1, [x0]               // skip "\t: "
    cmp  w1, #' '
    b.eq 3f
    cmp  w1, #9
    b.eq 3f
    cmp  w1, #':'
    b.ne 4f
3:  add  x0, x0, #1
    b    2b
4:  mov  x1, x0
    SADDR x0, S_PATH
    bl   strcpy
    SADDR x0, S_PATH
    bl   trim_nl
    SADDR x0, S_PATH
    b    9f
8:  mov  x0, #0
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// hw_report_short: one line on screen at boot
hw_report_short:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    SADDR x0, S_SYS
    bl   con_puts
    adr  x0, s_nl2
    bl   con_puts
    ldp  x29, x30, [sp], #16
    ret

// hw_report: everything that was detected (screen + USB)
hw_report:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, hw_kernel
    bl   con_puts
    adr  x0, f_version
    SADDR x1, S_TMP
    mov  x2, #256
    bl   read_file
    SADDR x0, S_TMP
    bl   con_puts
    adr  x0, hw_sys
    bl   con_puts
    SADDR x0, S_SYS
    bl   con_puts
    adr  x0, hw_fb
    bl   con_puts
    ldr  x1, [x28, #S_XRES]
    bl   con_int
    ldr  x1, [x28, #S_YRES]
    bl   con_int
    adr  x0, hw_line
    bl   con_puts
    ldr  x1, [x28, #S_LINE]
    bl   con_int
    adr  x0, hw_top
    bl   con_puts
    ldr  x1, [x28, #S_TOP]
    bl   con_int
    ldr  x1, [x28, #S_BOTTOM]
    bl   con_int
    adr  x0, hw_touch
    bl   con_puts
    ldr  x0, [x28, #S_TOUCHFD]
    cmp  x0, #0
    b.lt 1f
    ldr  x1, [x28, #S_TOUCHEV]
    bl   con_int
    SADDR x0, S_TNAME
    bl   con_puts
    adr  x0, hw_range
    bl   con_puts
    ldr  x1, [x28, #S_TMINX]
    bl   con_int
    ldr  x1, [x28, #S_TMAXX]
    bl   con_int
    ldr  x1, [x28, #S_TMINY]
    bl   con_int
    ldr  x1, [x28, #S_TMAXY]
    bl   con_int
    b    2f
1:  adr  x0, hw_none
    bl   con_puts
2:  adr  x0, hw_keys
    bl   con_puts
    ldr  x1, [x28, #S_NKFD]
    bl   con_int
    adr  x0, hw_data
    bl   con_puts
    SADDR x0, S_DATADEV
    bl   con_puts
    adr  x0, hw_model
    bl   con_puts
    ldr  x1, [x28, #S_DATAOK]
    bl   con_int
    adr  x0, hw_bl
    bl   con_puts
    SADDR x0, S_BLPATH
    bl   con_puts
    adr  x0, hw_usb
    bl   con_puts
    ldr  x1, [x28, #S_USBMODE]
    bl   con_int
    adr  x0, s_nl2
    bl   con_puts
    ldp  x29, x30, [sp], #16
    ret


// ================================================================ CPU
// cpu_path(x0 cpu number, x1 suffix) -> S_PATH = /sys/devices/system/cpu/cpu<N><suffix>
cpu_path:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x1, [sp, #16]
    mov  x1, x0
    SADDR x0, S_NUM
    bl   utoa
    SADDR x0, S_PATH
    adr  x1, d_cpu
    SADDR x2, S_NUM
    ldr  x3, [sp, #16]
    bl   path3
    ldp  x29, x30, [sp], #32
    ret

// cpu_setup: every possible core online, cpufreq governor "performance"
// (without Android nobody manages the cores; the boot default may idle them)
cpu_setup:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, #1                // cpu0 cannot go offline
1:  ldr  x0, [x28, #S_NCPU]
    cmp  x19, x0
    b.hs 2f
    mov  x0, x19
    adr  x1, s_online
    bl   cpu_path
    SADDR x0, S_PATH
    adr  x1, s_1
    bl   write_file
    add  x19, x19, #1
    b    1b
2:  mov  x19, #0
3:  ldr  x0, [x28, #S_NCPU]
    cmp  x19, x0
    b.hs 9f
    mov  x0, x19
    adr  x1, s_governor
    bl   cpu_path
    SADDR x0, S_PATH
    adr  x1, s_performance
    bl   write_file
    add  x19, x19, #1
    b    3b
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// cpu_print(x0 cpu, x1 suffix, x2 label): "<label><file content>"
cpu_print:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x2, [sp, #16]
    bl   cpu_path
    ldr  x0, [sp, #16]
    bl   con_puts
    SADDR x0, S_PATH
    SADDR x1, S_NUM
    mov  x2, #48
    bl   read_file
    cmp  x0, #0
    b.gt 1f
    adr  x1, s_dash
    SADDR x0, S_NUM
    bl   strcpy
1:  SADDR x0, S_NUM
    bl   trim_nl
    SADDR x0, S_NUM
    bl   con_puts
    ldp  x29, x30, [sp], #32
    ret

// cpu_report: per core online / governor / current and max kHz, then temperatures
cpu_report:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  x19, #0
1:  ldr  x0, [x28, #S_NCPU]
    cmp  x19, x0
    b.hs 2f
    adr  x0, cr_cpu
    bl   con_puts
    mov  x1, x19
    bl   con_int
    mov  x0, x19
    adr  x1, s_online
    adr  x2, cr_on
    bl   cpu_print
    mov  x0, x19
    adr  x1, s_governor
    adr  x2, cr_gov
    bl   cpu_print
    mov  x0, x19
    adr  x1, s_curfreq
    adr  x2, cr_cur
    bl   cpu_print
    mov  x0, x19
    adr  x1, s_maxfreq
    adr  x2, cr_max
    bl   cpu_print
    add  x19, x19, #1
    b    1b
2:  adr  x0, cr_temp
    bl   con_puts
    mov  x19, #0
3:  cmp  x19, #24
    b.hs 9f
    SADDR x0, S_NUM
    mov  x1, x19
    bl   utoa
    SADDR x0, S_PATH
    adr  x1, d_tz
    SADDR x2, S_NUM
    adr  x3, s_tz_temp
    bl   path3
    SADDR x0, S_PATH
    SADDR x1, S_PATH2
    mov  x2, #32
    bl   read_file
    cmp  x0, #0
    b.le 4f
    SADDR x0, S_PATH2
    bl   trim_nl
    SADDR x0, S_PATH2
    bl   con_puts
    adr  x0, s_space
    bl   con_puts
4:  add  x19, x19, #1
    b    3b
9:  adr  x0, s_nl2
    bl   con_puts
    ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// ================================================================ model run
load_prompt:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adr  x0, f_agent_init
    SADDR x1, S_PROMPT
    mov  x2, #8000
    bl   read_file
    cmp  x0, #0
    b.gt 8f
    adr  x0, f_prompt
    SADDR x1, S_PROMPT
    mov  x2, #1000
    bl   read_file
    SADDR x0, S_PROMPT
    bl   trim_nl
    SADDR x0, S_PROMPT
    ldrb w0, [x0]
    cbnz w0, 9f
    SADDR x0, S_PROMPT
    adr  x1, s_default_prompt
    bl   strcpy
    b    9f
8:  SADDR x0, S_PROMPT          // strip trailing newlines
    bl   strlen
    SADDR x1, S_PROMPT
1:  cbz  x0, 9f
    sub  x2, x0, #1
    ldrb w3, [x1, x2]
    cmp  w3, #10
    b.ne 9f
    strb wzr, [x1, x2]
    mov  x0, x2
    b    1b
9:  ldp  x29, x30, [sp], #16
    ret

// llm_start: fork /llm-a64 --chat with pipes: S_PIPE (init -> model stdin),
// S_PIPE2 (model stdout/stderr -> init). The model loads once and keeps its KV cache.
llm_start:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    SADDR x0, S_PIPE
    mov  x1, #0
    mov  x8, #SYS_pipe2
    svc  #0
    cbnz x0, 9f
    SADDR x0, S_PIPE2
    mov  x1, #0
    mov  x8, #SYS_pipe2
    svc  #0
    cbnz x0, 9f
    mov  x0, #17                // SIGCHLD: fork
    mov  x1, #0
    mov  x2, #0
    mov  x3, #0
    mov  x4, #0
    mov  x8, #SYS_clone
    svc  #0
    cbz  x0, child
    str  x0, [x28, #S_LLMPID]
    ldr  w0, [x28, #S_PIPE]     // model's ends
    mov  x8, #SYS_close
    svc  #0
    ldr  w0, [x28, #S_PIPE2 + 4]
    mov  x8, #SYS_close
    svc  #0
9:  ldp  x29, x30, [sp], #16
    ret

// run_llm: show S_PROMPT, send it to the model, stream the answer until 0x1e
run_llm:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    ldr  x0, [x28, #S_LLMPID]
    cbnz x0, 1f
    bl   llm_start
1:  ldr  x0, [x28, #S_QUIET]
    cbnz x0, 7f
    mov  w0, #C_YELLOW & 0xffff
    movk w0, #C_YELLOW >> 16, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, s_prompt_mark
    bl   con_puts
    SADDR x0, S_PROMPT
    bl   con_puts
    adr  x0, s_nl2
    bl   con_puts
    bl   set_white
    bl   fb_flush
7:  // escaped prompt + newline to the model (one line per turn)
    bl   escape_prompt              // -> x0 length in S_ESC
    SADDR x1, S_ESC
    mov  x2, x0
    ldr  w0, [x28, #S_PIPE + 4]
    bl   write_fd_all
    str  xzr, [x28, #S_ANSLEN]
2:  ldr  w0, [x28, #S_PIPE2]
    SADDR x1, S_BUF
    mov  x2, #1024
    mov  x8, #SYS_read
    svc  #0
    cmp  x0, #0
    b.le 5f
    mov  x19, x0
    // end-of-turn marker?
    SADDR x1, S_BUF
    mov  x2, #0
3:  cmp  x2, x19
    b.hs 4f
    ldrb w3, [x1, x2]
    cmp  w3, #0x1e
    b.eq 6f
    add  x2, x2, #1
    b    3b
4:  SADDR x0, S_BUF
    mov  x1, x19
    bl   ans_append
    SADDR x0, S_BUF
    mov  x1, x19
    bl   con_write
    bl   fb_flush
    bl   keys_check
    b    2b
6:  str  x2, [sp, #24]          // write what came before the marker, done
    SADDR x0, S_BUF
    mov  x1, x2
    bl   ans_append
    SADDR x0, S_BUF
    ldr  x1, [sp, #24]
    bl   con_write
    bl   fb_flush
    b    9f
5:  // the model exited: report, restart it with the next question
    ldr  w0, [x28, #S_PIPE + 4]
    mov  x8, #SYS_close
    svc  #0
    ldr  w0, [x28, #S_PIPE2]
    mov  x8, #SYS_close
    svc  #0
    mov  x0, #-1
    SADDR x1, S_WSTATUS
    mov  x2, #0
    mov  x3, #0
    mov  x8, #SYS_wait4
    svc  #0
    str  xzr, [x28, #S_LLMPID]
    adr  x0, msg_status
    bl   con_puts
    ldr  w1, [x28, #S_WSTATUS]
    bl   con_int
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

child:
    ldr  w0, [x28, #S_PIPE]     // stdin <- init
    mov  x1, #0
    mov  x2, #0
    mov  x8, #SYS_dup3
    svc  #0
    ldr  w0, [x28, #S_PIPE2 + 4]
    mov  x1, #1
    mov  x2, #0
    mov  x8, #SYS_dup3
    svc  #0
    ldr  w0, [x28, #S_PIPE2 + 4]
    mov  x1, #2
    mov  x2, #0
    mov  x8, #SYS_dup3
    svc  #0
    ldr  w0, [x28, #S_PIPE + 4] // init's ends
    mov  x8, #SYS_close
    svc  #0
    ldr  w0, [x28, #S_PIPE2]
    mov  x8, #SYS_close
    svc  #0
    // threads = number of CPUs (max 8)
    ldr  x2, [x28, #S_NCPU]
    cmp  x2, #8
    mov  x3, #8
    csel x2, x2, x3, ls
    add  w2, w2, #'0'
    adrp x3, t_val
    add  x3, x3, :lo12:t_val
    strb w2, [x3]
    adrp x1, argv
    add  x1, x1, :lo12:argv
    adr  x0, s_llm
    adrp x2, envp
    add  x2, x2, :lo12:envp
    mov  x8, #SYS_execve
    svc  #0
    adr  x0, msg_noexec
    bl   con_puts
    mov  x0, #127
    mov  x8, #SYS_exit
    svc  #0


// ================================================================ agent
// Every turn may contain Qwen3 tool calls:
//   <tool_call>{"name": "...", "arguments": {"path": "...", "value": "..."}}</tool_call>
// They are executed here and answered with <tool_response>...</tool_response>
// until the model replies without a tool call (at most 8 rounds per turn).
// Tools: list_dir, read_file (forgiving: a directory is listed, a file is
// read), write_file. The model may change anything, with one hard limit:
// battery, charging and thermal protection stay as they are (fire risk).

// agent_turn: S_PROMPT is the user's message
agent_turn:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    mov  x19, #8                // rounds left
    ldr  x20, [x28, #S_NUDGES]  // nudges left (only the boot exploration has one)
    str  xzr, [x28, #S_NUDGES]
    str  xzr, [x28, #S_QUIET]
1:  bl   run_llm
    ldr  x0, [x28, #S_LLMPID]
    cbz  x0, 9f                 // the model exited
    bl   tool_calls             // builds the responses in S_PROMPT -> x0 count
    cbnz x0, 3f
    // final answer: one nudge if it still says "unknown"
    cbz  x20, 9f
    SADDR x0, S_ANS
    adr  x1, s_unknown
    bl   strstr
    cbz  x0, 9f
    sub  x20, x20, #1
    SADDR x0, S_PROMPT
    adr  x1, s_nudge
    bl   strcpy
    b    4f
3:  subs x19, x19, #1
    b.eq 9f
4:  mov  x0, #1
    str  x0, [x28, #S_QUIET]
    b    1b
9:  str  xzr, [x28, #S_QUIET]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// ans_append(x0 buf, x1 len): add to S_ANS (NUL-terminated, bounded)
ans_append:
    ldr  x2, [x28, #S_ANSLEN]
    SADDR x3, S_ANS
1:  cbz  x1, 9f
    mov  x4, #8000
    cmp  x2, x4
    b.hs 9f
    ldrb w4, [x0], #1
    strb w4, [x3, x2]
    add  x2, x2, #1
    sub  x1, x1, #1
    b    1b
9:  strb wzr, [x3, x2]
    str  x2, [x28, #S_ANSLEN]
    ret

// escape_prompt -> x0 length: S_PROMPT with \ -> \\ and newline -> \n, plus a
// final newline, into S_ESC
escape_prompt:
    SADDR x1, S_PROMPT
    SADDR x2, S_ESC
    mov  x3, x2
1:  ldrb w4, [x1], #1
    cbz  w4, 9f
    cmp  w4, #13
    b.eq 1b
    cmp  w4, #10
    b.ne 2f
    mov  w5, #'\\'
    strb w5, [x3], #1
    mov  w4, #'n'
    b    3f
2:  cmp  w4, #'\\'
    b.ne 3f
    strb w4, [x3], #1
3:  strb w4, [x3], #1
    b    1b
9:  mov  w4, #10
    strb w4, [x3], #1
    sub  x0, x3, x2
    ret

// write_fd_all(w0 fd, x1 buf, x2 len)
write_fd_all:
    mov  x3, x0
1:  cbz  x2, 9f
    mov  x0, x3
    mov  x8, #SYS_write
    svc  #0
    cmp  x0, #0
    b.le 9f
    add  x1, x1, x0
    sub  x2, x2, x0
    b    1b
9:  ret

// strstr(x0 hay, x1 needle) -> x0 match or 0
strstr:
1:  ldrb w2, [x0]
    cbz  w2, 8f
    mov  x3, x0
    mov  x4, x1
2:  ldrb w5, [x4], #1
    cbz  w5, 7f
    ldrb w6, [x3], #1
    cmp  w5, w6
    b.eq 2b
    add  x0, x0, #1
    b    1b
7:  ret
8:  mov  x0, #0
    ret

// json_str(x0 text, x1 key "\"path\"", x2 dst, x3 max) -> x0 = 1 if found.
// Finds key, then the next quoted string, copies it unescaped.
json_str:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x2, x3, [sp, #16]
    bl   strstr
    cbz  x0, 8f
    ldr  x2, [sp, #16]
1:  ldrb w4, [x0], #1           // skip the key and up to the opening quote
    cbz  w4, 8f
    cmp  w4, #':'
    b.ne 1b
2:  ldrb w4, [x0]
    cbz  w4, 8f
    cmp  w4, #' '
    b.ne 10f
    add  x0, x0, #1
    b    2b
10: cmp  w4, #'"'
    b.eq 11f
    // bare value (number, true, ...): copy up to , } or space
    ldr  x3, [sp, #24]
    sub  x3, x3, #1
12: ldrb w4, [x0], #1
    cbz  w4, 6f
    cmp  w4, #','
    b.eq 6f
    cmp  w4, #'}'
    b.eq 6f
    cmp  w4, #' '
    b.eq 6f
    cbz  x3, 12b
    strb w4, [x2], #1
    sub  x3, x3, #1
    b    12b
11: add  x0, x0, #1
    ldr  x3, [sp, #24]
    sub  x3, x3, #1
3:  ldrb w4, [x0], #1
    cbz  w4, 6f
    cmp  w4, #'"'
    b.eq 6f
    cmp  w4, #'\\'
    b.ne 5f
    ldrb w4, [x0], #1
    cbz  w4, 6f
    cmp  w4, #'n'
    b.ne 5f
    mov  w4, #10
5:  cbz  x3, 3b
    strb w4, [x2], #1
    sub  x3, x3, #1
    b    3b
6:  strb wzr, [x2]
    mov  x0, #1
    b    9f
8:  ldr  x2, [sp, #16]
    strb wzr, [x2]
    mov  x0, #0
9:  ldp  x29, x30, [sp], #48
    ret

// tool_calls -> x0 number of calls found in S_ANS; their responses go to S_PROMPT
tool_calls:
    stp  x29, x30, [sp, #-48]!
    mov  x29, sp
    stp  x19, x20, [sp, #16]
    str  x21, [sp, #32]
    SADDR x19, S_ANS            // scan position
    SADDR x20, S_PROMPT         // response write position
    strb wzr, [x20]
    mov  x21, #0
1:  mov  x0, x19
    adr  x1, s_tc_open
    bl   strstr
    cbz  x0, 9f
    add  x19, x0, #11           // after "<tool_call>"
    mov  x0, x19
    adr  x1, s_tc_close
    bl   strstr
    cbz  x0, 9f
    strb wzr, [x0]              // isolate this call's JSON
    str  x0, [sp, #40]
    mov  x0, x19
    adr  x1, s_k_name
    SADDR x2, S_JNAME
    mov  x3, #64
    bl   json_str
    mov  x0, x19
    adr  x1, s_k_path
    SADDR x2, S_JPATH
    mov  x3, #256
    bl   json_str
    mov  x0, x19
    adr  x1, s_k_value
    SADDR x2, S_JVAL
    mov  x3, #256
    bl   json_str
    ldr  x0, [sp, #40]
    mov  w1, #'<'
    strb w1, [x0]               // restore
    add  x19, x0, #12
    bl   tool_exec              // -> S_TOOLOUT
    // "<tool_response>\n" + out + "\n</tool_response>\n"
    mov  x0, x20
    adr  x1, s_tr_open
    bl   strcpy
    SADDR x1, S_TOOLOUT
    bl   strcpy
    adr  x1, s_tr_close
    bl   strcpy
    mov  x20, x0
    add  x21, x21, #1
    cmp  x21, #6
    b.lo 1b
9:  mov  x0, x21
    ldr  x21, [sp, #32]
    ldp  x19, x20, [sp, #16]
    ldp  x29, x30, [sp], #48
    ret

// tool_exec: S_JNAME / S_JPATH / S_JVAL -> S_TOOLOUT; shows the call in grey
tool_exec:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x19, [sp, #16]
    mov  w0, #C_GREY & 0xffff
    movk w0, #C_GREY >> 16, lsl #16
    str  w0, [x28, #S_FG]
    adr  x0, s_tool_mark
    bl   con_puts
    SADDR x0, S_JNAME
    bl   con_puts
    adr  x0, s_space
    bl   con_puts
    SADDR x0, S_JPATH
    bl   con_puts
    adr  x0, s_nl
    bl   con_puts
    bl   set_white
    SADDR x0, S_TOOLOUT
    strb wzr, [x0]
    SADDR x0, S_JNAME
    adr  x1, s_write_file
    bl   streq
    cbnz x0, 5f
    // list_dir / read_file: a directory is listed, a file is read
    str  xzr, [sp, #24]
    SADDR x0, S_JPATH
    adr  x1, cb_tool_ls
    bl   dir_iter_opened        // x0 = 1 if it was a directory
    cbnz x0, 9f
    SADDR x0, S_JPATH
    SADDR x1, S_TOOLOUT
    mov  x2, #900
    bl   read_file
    cmp  x0, #0
    b.ge 9f
    SADDR x0, S_TOOLOUT
    adr  x1, s_err_open
    bl   strcpy
    b    9f
5:  // write_file, except the protection paths
    adr  x19, guard_list
6:  ldr  x1, [x19], #8
    cbz  x1, 7f
    SADDR x0, S_JPATH
    bl   strstr
    cbz  x0, 6b
    SADDR x0, S_TOOLOUT
    adr  x1, s_err_guard
    bl   strcpy
    b    9f
7:  SADDR x0, S_JPATH
    SADDR x1, S_JVAL
    bl   write_file
    cmp  x0, #0
    adr  x1, s_ok
    adr  x2, s_err_write
    csel x1, x1, x2, ge
    SADDR x0, S_TOOLOUT
    bl   strcpy
9:  ldr  x19, [sp, #16]
    ldp  x29, x30, [sp], #32
    ret

// dir_iter_opened(x0 path, x1 cb) -> x0 = 1 if path is a directory (entries
// passed to cb), 0 otherwise
dir_iter_opened:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    stp  x0, x1, [sp, #16]
    mov  x1, x0
    mov  x0, #AT_FDCWD
    movz x2, #0x4000            // O_DIRECTORY
    mov  x3, #0
    mov  x8, #SYS_openat
    svc  #0
    cmp  x0, #0
    b.lt 8f
    mov  x8, #SYS_close
    svc  #0
    ldp  x0, x1, [sp, #16]
    bl   dir_iter
    mov  x0, #1
    b    9f
8:  mov  x0, #0
9:  ldp  x29, x30, [sp], #32
    ret

// cb_tool_ls(x0 name): append "name " to S_TOOLOUT (up to ~1500 bytes)
cb_tool_ls:
    stp  x29, x30, [sp, #-32]!
    mov  x29, sp
    str  x0, [sp, #16]
    SADDR x0, S_TOOLOUT
    bl   strlen
    cmp  x0, #1500
    b.hs 8f
    SADDR x1, S_TOOLOUT
    add  x0, x1, x0
    ldr  x1, [sp, #16]
    bl   strcpy
    adr  x1, s_space
    bl   strcpy
8:  mov  x0, #0
    ldp  x29, x30, [sp], #32
    ret

// ================================================================ data
    .align 3
ts_100ms: .quad 0, 100000000
ts_60ms:  .quad 0, 60000000

// keyboard: (code, width) per key, rows of 10 columns
kb_keys:
    .byte '1',1, '2',1, '3',1, '4',1, '5',1, '6',1, '7',1, '8',1, '9',1, '0',1
    .byte 'q',1, 'w',1, 'e',1, 'r',1, 't',1, 'y',1, 'u',1, 'i',1, 'o',1, 'p',1
    .byte 'a',1, 's',1, 'd',1, 'f',1, 'g',1, 'h',1, 'j',1, 'k',1, 'l',1, '-',1
    .byte 'z',1, 'x',1, 'c',1, 'v',1, 'b',1, 'n',1, 'm',1, ',',1, '.',1, '?',1
    .byte 8,2, ' ',6, 10,2
lbl_space: .asciz "space"
lbl_bs:    .asciz "<-"
lbl_enter: .asciz "enter"

s_llm:   .asciz "/llm-a64"
s_m:     .asciz "-m"
s_p:     .asciz "-p"
s_s:     .asciz "-s"
s_s_file: .asciz "-S"
s_chat:  .asciz "--chat"
s_n:     .asciz "-n"
s_n_val: .asciz "400"
s_t:     .asciz "-t"
s_c:     .asciz "-c"
s_c_val: .asciz "4096"
f_model: .asciz "/data/local/tmp/llmasm/qwen3-0.6b-q8_0.asmbin"
f_prompt: .asciz "/data/local/tmp/llmasm/prompt.txt"
s_default_prompt: .asciz "Introduce yourself in two sentences."
f_cmdline: .asciz "/proc/cmdline"
f_version: .asciz "/proc/version"
f_meminfo: .asciz "/proc/meminfo"
f_cpuinfo: .asciz "/proc/cpuinfo"
f_cpu_possible: .asciz "/sys/devices/system/cpu/possible"
f_dt_model: .asciz "/proc/device-tree/model"
s_hardware: .asciz "Hardware"
s_llm_top: .asciz "llm.top="
s_llm_bottom: .asciz "llm.bottom="
s_proc:  .asciz "proc"
s_sysfs: .asciz "sysfs"
s_configfs: .asciz "configfs"
s_ext4:  .asciz "ext4"
s_noload: .asciz "noload"
d_proc:  .asciz "/proc"
d_sys:   .asciz "/sys"
d_data:  .asciz "/data"
d_config: .asciz "/config"
d_block: .asciz "/sys/class/block"
d_block_s: .asciz "/sys/class/block/"
d_input_ev: .asciz "/sys/class/input/event"
d_dev_ev: .asciz "/dev/event"
d_backlight: .asciz "/sys/class/backlight"
d_backlight_s: .asciz "/sys/class/backlight/"
d_udc:   .asciz "/sys/class/udc"
s_slash_dev: .asciz "/dev"
s_slash_uevent: .asciz "/uevent"
s_caps_abs: .asciz "/device/capabilities/abs"
s_dev_name: .asciz "/device/name"
s_partname_userdata: .asciz "PARTNAME=userdata"
s_max_brightness: .asciz "/max_brightness"
s_brightness: .asciz "/brightness"
f_led_bl: .asciz "/sys/class/leds/lcd-backlight/brightness"
f_led_bl_max: .asciz "/sys/class/leds/lcd-backlight/max_brightness"
sys_kmsg: .asciz "/sys/class/mem/kmsg/dev"
dev_kmsg: .asciz "/dev/kmsg"
sys_fb0: .asciz "/sys/class/graphics/fb0/dev"
dev_fb0: .asciz "/dev/fb0"
dev_data: .asciz "/dev/userdata"
s_0:     .asciz "0"
s_1:     .asciz "1"
s_vid:   .asciz "18d1"
s_pid:   .asciz "d00d"
s_vid0x: .asciz "0x18d1"
s_pid0x: .asciz "0xd00d"
s_serial: .asciz "llmasm"
s_product: .asciz "llm.asm"
s_tty:   .asciz "tty"
s_acm:   .asciz "acm"
usb_enable: .asciz "/sys/class/android_usb/android0/enable"
usb_vid:    .asciz "/sys/class/android_usb/android0/idVendor"
usb_pid:    .asciz "/sys/class/android_usb/android0/idProduct"
usb_funcs:  .asciz "/sys/class/android_usb/android0/functions"
usb_acm_tr: .asciz "/sys/class/android_usb/android0/f_acm/acm_transports"
cfs_g:      .asciz "/config/usb_gadget/g1"
cfs_str:    .asciz "/config/usb_gadget/g1/strings/0x409"
cfs_cfg:    .asciz "/config/usb_gadget/g1/configs/c.1"
cfs_fn:     .asciz "/config/usb_gadget/g1/functions/acm.gs0"
cfs_link:   .asciz "/config/usb_gadget/g1/configs/c.1/acm.gs0"
cfs_vid:    .asciz "/config/usb_gadget/g1/idVendor"
cfs_pid:    .asciz "/config/usb_gadget/g1/idProduct"
cfs_serial: .asciz "/config/usb_gadget/g1/strings/0x409/serialnumber"
cfs_product: .asciz "/config/usb_gadget/g1/strings/0x409/product"
cfs_udc:    .asciz "/config/usb_gadget/g1/UDC"
sys_ttygs0: .asciz "/sys/class/tty/ttyGS0/dev"
dev_ttygs0: .asciz "/dev/ttyGS0"
cmd_fastboot: .asciz "/fastboot"
cmd_reboot:   .asciz "/reboot"
cmd_hw:       .asciz "/hw"
f_agent_init: .asciz "/agent/init.txt"
f_agent_sys:  .asciz "/agent/system.txt"
s_unknown:    .asciz "nknown"
s_nudge:      .asciz "Some items are still unknown. Use more tools to find them, then give the updated profile."
s_tc_open:    .asciz "<tool_call>"
s_tc_close:   .asciz "</tool_call>"
s_tr_open:    .asciz "<tool_response>\n"
s_tr_close:   .asciz "\n</tool_response>\n"
s_k_name:     .asciz "\"name\""
s_k_path:     .asciz "\"path\""
s_k_value:    .asciz "\"value\""
s_write_file: .asciz "write_file"
s_tool_mark:  .asciz "  [tool] "
s_nl:         .asciz "\n"
s_ok:         .asciz "ok"
s_err_open:   .asciz "error: cannot open"
s_err_write:  .asciz "error: write failed"
s_err_guard:  .asciz "refused: battery, charging and thermal protection stay unchanged"
g_ps:  .asciz "power_supply"
g_th:  .asciz "thermal"
g_ch:  .asciz "charg"
g_bat: .asciz "batt"
    .align 3
guard_list: .quad g_ps, g_th, g_ch, g_bat, 0
cmd_cpu:      .asciz "/cpu"
d_cpu:        .asciz "/sys/devices/system/cpu/cpu"
s_online:     .asciz "/online"
s_governor:   .asciz "/cpufreq/scaling_governor"
s_curfreq:    .asciz "/cpufreq/scaling_cur_freq"
s_maxfreq:    .asciz "/cpufreq/cpuinfo_max_freq"
s_performance: .asciz "performance"
d_tz:         .asciz "/sys/class/thermal/thermal_zone"
s_tz_temp:    .asciz "/temp"
s_dash:       .asciz "-"
s_space:      .asciz " "
cr_cpu:  .asciz "\n[cpu] "
cr_on:   .asciz "online="
cr_gov:  .asciz " gov="
cr_cur:  .asciz " cur="
cr_max:  .asciz " max="
cr_temp: .asciz "\n[temp] "
s_bootloader: .asciz "bootloader"
s_prompt_mark: .asciz "> "
s_nl2:   .asciz "\n\n"
sp_a:     .asciz "You are an assistant running directly on a smartphone without Android: "
sp_comma: .asciz ", "
sp_cores: .asciz " CPU cores, "
sp_mb:    .asciz " MB RAM, a "
sp_x:     .asciz "x"
sp_tail:  .asciz " screen. You are Qwen3-0.6B inside llm.asm, written in pure ARM64 assembly. Answer briefly."
msg_banner:  .asciz "llm.asm - Zero Android\n"
msg_ask:     .asciz "\n> "
msg_status:  .asciz "\n[llm exit status] "
msg_nomount: .asciz "no userdata partition found or mount failed\n"
msg_nomodel: .asciz "model missing: /data/local/tmp/llmasm/qwen3-0.6b-q8_0.asmbin\n"
msg_nodata:  .asciz "no model available, see /hw\n"
msg_noexec:  .asciz "error: cannot start /llm-a64\n"
msg_klog_start: .asciz "llm.asm: init started\n"
hw_kernel: .asciz "[hw] kernel: "
hw_sys:    .asciz "[hw] "
hw_fb:     .asciz "\n[hw] display: "
hw_line:   .asciz " line bytes: "
hw_top:    .asciz "\n[hw] reserved top/bottom px: "
hw_touch:  .asciz "\n[hw] touchscreen: event"
hw_range:  .asciz " x/y range: "
hw_none:   .asciz "none"
hw_keys:   .asciz "\n[hw] key devices: "
hw_data:   .asciz "\n[hw] userdata: "
hw_model:  .asciz " model ok: "
hw_bl:     .asciz "\n[hw] backlight: "
hw_usb:    .asciz "\n[hw] usb mode (1 android_usb, 2 configfs): "

    .align 3
font:
    .include "font8x8.inc"

    .data
    .align 3
argv:   // writable: [5] system prompt is set at run time
    .quad s_llm, s_m, f_model, s_chat, s_s_file, f_agent_sys, s_n, s_n_val, s_t, t_val, s_c, s_c_val, 0
envp: .quad 0
t_val: .asciz "4"

    .bss
    .align 6
S:  .skip S_SIZE
