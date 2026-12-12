#!/usr/bin/env python3
"""Run a terminal Emacs under a pty at phone size and click and drag its widgets.

usage: mouse.py EMACS ROOT   (prints one line per widget: name, log of changes)

Sends xterm SGR mouse reports (mode 1006) the way Termux does: press, motion, release.
"""
import os, pty, sys, time, tempfile, select, struct, fcntl, termios

emacs, root = sys.argv[1], sys.argv[2]
work = tempfile.mkdtemp(prefix="tty-mouse-")
out = os.path.join(work, "o")
COLS, ROWS = 50, 30

# a byte-compiled copy, as tests/bench/transcript-scroll.sh does: uncompiled, redraws lag the mouse
import shutil, subprocess
el = os.path.join(work, "el")
shutil.copytree(root + "/container/emacs", el, ignore=shutil.ignore_patterns("test", "bench"))
if os.environ.get("TTY_COMPILE"):
    subprocess.run([emacs, "-Q", "--batch", "-L", el + "/widgetry", "--eval", "(setq byte-compile-warnings nil)",
                    "-f", "batch-byte-compile"] + [os.path.join(el, "widgetry", f)
                                                   for f in os.listdir(el + "/widgetry") if f.endswith(".el")],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
seen = b""

pid, fd = pty.fork()
if pid == 0:
    os.environ.update(TERM="xterm-256color", HOME=work, COLUMNS=str(COLS), LINES=str(ROWS))
    os.execv(emacs, [emacs, "-Q", "-nw", "-L", el, "-L", el + "/widgetry",
                     "-l", root + "/tests/tty/widgets.el", "--eval", f'(tty-widgets-run "{out}")'])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))


def pump(seconds):
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            global seen
            try:
                seen = (seen + os.read(fd, 65536))[-4000:]
            except OSError:
                return


def wait_for(path, seconds=60):
    end = time.time() + seconds
    while not os.path.exists(path) and time.time() < end:
        pump(0.2)
    return os.path.exists(path)


def mouse(button, col, row, kind):
    # SGR: ESC [ < b ; x ; y M (press, motion) or m (release); cells count from 1
    code = button + (32 if kind == "move" else 0)
    os.write(fd, f"\x1b[<{code};{col + 1};{row + 1}{'m' if kind == 'up' else 'M'}".encode())
    pump(0.15)


def click(col, row, button=0):
    mouse(button, col, row, "down"); mouse(button, col, row, "up")


def drag(col, row, to_col, to_row):
    mouse(0, col, row, "down")
    step = 1 if to_col >= col else -1
    for c in range(col, to_col + step, step):
        mouse(0, c, to_row, "move")
    mouse(0, to_col, to_row, "up")


if not wait_for(out + ".pos"):
    print("FAIL emacs did not come up:", seen.decode(errors="replace")[-600:]); os.kill(pid, 9); sys.exit(1)
pos = {}
for line in open(out + ".pos"):
    n, c, r = line.split(); pos[n] = (int(c), int(r))


def log():
    return open(out + ".log").read().splitlines() if os.path.exists(out + ".log") else []


def settle():
    """Wait until Emacs has handled what was sent: its command log stops growing for 5 s."""
    size, quiet, end = -1, 0, time.time() + 120
    while quiet < 5 and time.time() < end:
        pump(1.0)
        now = os.path.getsize(out + ".cmds") if os.path.exists(out + ".cmds") else 0
        quiet = quiet + 1 if now == size else 0
        size = now


only = set(sys.argv[3:])


def check(name, action):
    if only and name.split()[0] not in only:
        return
    before = len(log())
    action(); settle()
    new = log()[before:]
    print(("ok   " if new else "FAIL ") + name, new, flush=True)


def dump():
    open(out + ".dump", "w").close()
    wait_for(out + ".screen", 5); pump(0.3)
    return open(out + ".screen").read()


bc, br = pos["button"]; check("button click", lambda: click(bc + 2, br))
tc, tr = pos["toggle"]; check("toggle click", lambda: click(tc + 2, tr))
check("toggle drag", lambda: drag(tc + 1, tr, tc + 9, tr))
# a tap on a slider changes nothing by design: its drag is relative (a meter's tap sets the cell hit)
sc, sr = pos["slider"]
check("slider drag", lambda: drag(sc + 2, sr, sc + 12, sr))
check("slider wheel", lambda: mouse(65, sc + 3, sr, "down"))  # a wheel step has no release
mc, mr = pos["meter"]; check("meter drag", lambda: drag(mc + 8, mr, mc + 14, mr))
check("meter click", lambda: click(mc + 10, mr))
lc, lr = pos["selector"]; check("selector click", lambda: click(lc + 2, lr))
check("selector drag", lambda: drag(lc + 1, lr, lc + 9, lr))
screen = dump()
print(screen)
os.kill(pid, 9)
