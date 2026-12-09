#!/usr/bin/env python3
"""Chat with a phone running the llm.asm Zero-Android image over USB serial.

    tools/phone-chat.py [/dev/ttyACM0]

Lines you type go to the phone; everything the phone prints (answers, stats,
/hw and /cpu reports) is shown. The port is switched to raw mode the moment it
opens, so the host never echoes the phone's output back as input.
Commands: /hw /cpu /fastboot /reboot. Ctrl-D quits.
"""
import os, select, sys, termios, time

def open_raw(path):
    while True:
        try:
            fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
            break
        except OSError:
            time.sleep(0.05)
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0                      # iflag, oflag, lflag: raw, no echo
    a[2] |= termios.CLOCAL | termios.CREAD
    a[6][termios.VMIN], a[6][termios.VTIME] = 0, 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    termios.tcflush(fd, termios.TCIFLUSH)
    return fd

def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "/dev/ttyACM0"
    fd = open_raw(path)
    out = sys.stdout.buffer
    while True:
        try:
            r, _, _ = select.select([fd, sys.stdin], [], [], 1.0)
        except KeyboardInterrupt:
            return
        if fd in r:
            try:
                data = os.read(fd, 4096)
            except BlockingIOError:
                data = b""
            except OSError:                     # phone rebooted: wait for it again
                os.close(fd)
                out.write(b"\n[port closed, waiting for the phone]\n"); out.flush()
                time.sleep(1)
                fd = open_raw(path)
                continue
            out.write(data.replace(b"\x1e", b"")); out.flush()
        if sys.stdin in r:
            line = sys.stdin.buffer.readline()
            if not line:
                return
            os.write(fd, b"\x02" + line.rstrip(b"\r\n") + b"\n")   # STX: see tty_line in init.S

if __name__ == "__main__":
    main()
