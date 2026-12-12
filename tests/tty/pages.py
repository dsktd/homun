#!/usr/bin/env python3
"""Open the real pages in a 50x30 terminal Emacs under a pty and tap a button in each.

usage: pages.py EMACS ROOT [page]...   (prints one block per page; exit 1 on any FAIL line)

The Elisp side is tests/tty/pages.el and pages-fixtures.el.  Per page it checks: no errors, no
GUI-only call, no font or face message, no line wider than the window, and that a tap on the first
button runs a command (logged in OUT.cmds) without an error.
"""
import os, pty, sys, time, tempfile, select, struct, fcntl, termios, shutil

emacs, root = sys.argv[1], sys.argv[2]
work = tempfile.mkdtemp(prefix="tty-pages-")
out = os.path.join(work, "o")
COLS, ROWS = 50, 30
el = os.path.join(work, "el")
shutil.copytree(root + "/container/emacs", el, ignore=shutil.ignore_patterns("test", "bench"))
os.makedirs(os.path.join(work, "claude"))

pid, fd = pty.fork()
if pid == 0:
    os.environ.update(TERM="xterm-256color", HOME=work, NEOMOON_ROOT=os.path.join(work, "claude"),
                      COLUMNS=str(COLS), LINES=str(ROWS))
    os.execv(emacs, [emacs, "-Q", "-nw", "-L", el, "-L", el + "/widgetry",
                     "-l", root + "/tests/tty/pages.el", "-l", root + "/tests/tty/pages-fixtures.el",
                     "--eval", f'(tty-pages-run "{out}")'])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
seen = b""
try:
    import pyte
    screen_state = pyte.Screen(COLS, ROWS)
    stream = pyte.ByteStream(screen_state)
except ImportError:  # no terminal emulator: the page's own text stands in for the screen
    stream = None


def pump(seconds):
    global seen
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try:
                data = os.read(fd, 65536)
                seen = (seen + data)[-4000:]
                if stream:
                    stream.feed(data)
            except OSError:
                return


def wait_for(path, seconds=90):
    end = time.time() + seconds
    while not os.path.exists(path) and time.time() < end:
        pump(0.2)
    return os.path.exists(path)


def tap(col, row):
    for kind in "Mm":  # SGR press, release; cells count from 1
        os.write(fd, f"\x1b[<0;{col + 1};{row + 1}{kind}".encode())
        pump(0.15)


def read(path):
    return open(path).read() if os.path.exists(path) else ""


if not wait_for(out + ".up"):
    print("FAIL emacs did not come up:", seen.decode(errors="replace")[-600:]); os.kill(pid, 9); sys.exit(1)

pages = sys.argv[3:] or ["board", "transcript", "compose", "for-you", "updates"]
failed = False
for page in pages:
    for ext in (".report", ".page-done"):
        if os.path.exists(out + ext): os.remove(out + ext)
    open(out + ".page", "w").write(page)
    if not wait_for(out + ".page-done", 120):
        print(f"FAIL {page}: no answer"); failed = True; continue
    pump(0.5)
    report = read(out + ".report")
    head, _, screen = report.partition("\nscreen\n")
    lines = head.splitlines()
    bad = [l for l in lines if l.split(" ", 1)[0] in ("error", "gui", "face", "overflow")]
    shot = list(screen_state.display) if stream else screen.splitlines()  # before the tap changes it
    if stream:
        # a row ending in the truncation or wrap mark, or scrolled so it starts with one, does not fit
        for n, l in enumerate(shot):
            if l[-1:] in ("$", "\\") or l[:1] == "$":
                lines.append(f"overflow row {n}: {l.rstrip()}")
                bad.append(lines[-1])
    print(f"== {page}: " + ("ok" if not bad else "FAIL"))
    for l in lines:
        print("  " + l)
    failed |= bool(bad)
    button = next((l.split(" ", 3) for l in lines if l.startswith("button ")), None)
    pump(1.5)
    print("  later:", [l for l in read(out + ".cmds").splitlines() if l.startswith("windows later")][-1:])
    if page == "board" and stream:
        # the approval card is selected when it opens: its Deny, a line of its own, must act on one tap
        rows = [n for n, l in enumerate(screen_state.display) if l.strip() == "Deny"]
        if not rows:
            print("FAIL no Deny button of its own in the approval card"); failed = True
        else:
            cmds = len(read(out + ".cmds").splitlines())
            tap(screen_state.display[rows[-1]].find("Deny") + 1, rows[-1])
            pump(1.5)
            new = read(out + ".cmds").splitlines()[cmds:]
            gone = not any(l.strip() == "Deny" for l in screen_state.display)
            ok = gone and not [l for l in new if l.startswith("error") or "Unbound" in l]
            print("  deny ok  the card's Deny ran and the card left" if ok else "FAIL the Deny tap: " + str(new)[:300])
            failed |= not ok
        shot = list(screen_state.display)
    if button is None:
        print("FAIL no button on the page"); failed = True
    else:
        cmds = len(read(out + ".cmds").splitlines())
        col = int(button[1])
        if stream:
            # a header line can change after the report was made (the compose box learns its
            # recipient later): tap where the terminal shows the label now
            word = button[3].split()[0] if button[3].split() else ""
            hits = [(abs(n - int(button[2])), n, l.find(word)) for n, l in enumerate(screen_state.display)
                    if word and word in l]
            if hits: _, row, col = min(hits)
            else: row = int(button[2])
        else:
            row = int(button[2])
        tap(col, row)
        pump(1.5)
        new = read(out + ".cmds").splitlines()[cmds:]
        # the click itself only places point: the button's own command follows as mouse-1
        # (a button's own command is bound to the press or the release, whichever the widget follows)
        ran = [l for l in new if l.startswith("cmd") and (" mouse-1 " in l or " down-mouse-1 " in l)
               and not l.startswith(("cmd mouse-set-point", "cmd mouse-set-region", "cmd mouse-drag",
                                     "cmd ignore"))]
        errs = [l for l in new if l.startswith("error") or "Unbound" in l]
        os.write(fd, b"\x07\x07"); pump(0.5)  # C-g: close what the tap opened
        print(("  tap ok   " if ran and not errs else "FAIL tap ") + str(new)[:300])
        failed |= not ran or bool(errs)
        if page == "compose" and stream:
            # the tap must have sent: the draft is gone from the box
            sent = not any("A draft message" in l for l in screen_state.display)
            print("  send ok  the draft left the box" if sent else "FAIL the Send tap left the draft in the box")
            failed |= not sent
    print("  screen (the terminal's):" if stream else "  screen (buffer text):")
    for l in shot:
        print("  |" + l.rstrip())
os.kill(pid, 9)
sys.exit(1 if failed else 0)
