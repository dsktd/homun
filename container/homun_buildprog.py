#!/usr/bin/env python3
"""homun_buildprog: build progress for the cargo, nix and go wrappers.

The wrapper pipes the tool's output through `filter`; the filter prints the human text, keeps one
progress line on a terminal and keeps ONE common progress record up to date:

    {id, tool, cmd, cwd, total, done, current, eta_s, first_error, state: running|done|failed}

The record goes to <root>/progress/<id>.json (atomic; Neomoon watches the directory) and, on the
Neomoon event log, as `build.progress` (src build, key <id>) through homun_events (a homund without
`events` is homun-emit.sh's to log once; nothing here depends on it). The file also has pid, pgid,
where, log, started and updated, for Neomoon's actions.

The build is also a task, `build-<id>` (neomoon-task: kind build, the filter's pid, the log, its
progress every TASK_EVERY seconds, ended by `finish`), so a recreate shows it as lost. A failing
task list never changes the build.

    homun_buildprog.py filter cargo|nix|go --id ID --cmd CMD --cwd DIR --root DIR [--log F] [--metadata F]
    homun_buildprog.py finish --id ID --root DIR --exit N
    homun_buildprog.py args cargo ARG...      the cargo arguments with the JSON format added
"""

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

STATES = ("running", "done", "failed")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
CARGO_FORMAT = "--message-format=json-render-diagnostics"
NIX_BUILDS, NIX_COPY = 104, 103  # activity types; their progress result (105) is [done, expected, ...]
NIX_BUILD, NIX_PROGRESS, NIX_LOG = 105, 105, 101


def package_name(pid):
    """The crate name of a cargo package id (new `src#name@ver` or old `name ver (src)`)."""
    if "#" in pid:
        src, frag = pid.rsplit("#", 1)
        return frag.split("@")[0] if "@" in frag else src.rstrip("/").rsplit("/", 1)[-1]
    return pid.split(" ")[0]


def names_from_metadata(meta):
    return sorted({package_name(n["id"]) for n in meta.get("resolve", {}).get("nodes", [])})


def cargo_args(args):
    """ARGS with the JSON format added unless the user gave one (before any `--`)."""
    own = args[: args.index("--")] if "--" in args else args
    if any(a == "--message-format" or a.startswith("--message-format=") for a in own):
        return list(args)
    if "--" in args:
        i = args.index("--")
        return [*args[:i], CARGO_FORMAT, *args[i:]]
    return [*args, CARGO_FORMAT]


class Progress:
    def __init__(self, id, tool, cmd, cwd):
        self.id, self.tool, self.cmd, self.cwd = id, tool, cmd, cwd
        self.total = self.current = self.eta_s = self.first_error = None
        self.done = 0
        self.state = "running"

    def set_state(self, state):
        if state not in STATES:
            raise ValueError(f"build state {state!r}")
        self.state = state

    def event(self):
        return {k: getattr(self, k) for k in (
            "id", "tool", "cmd", "cwd", "total", "done", "current", "eta_s", "first_error", "state")}


def fmt_eta(s):
    s = int(s)
    return f"{s // 60}:{s % 60:02d}"


def progress_line(p, width=10):
    n = p.done if p.total is None else min(p.done, p.total)
    frac = 0 if not p.total else n / p.total
    fill = round(frac * width)
    count = f"{p.done}/{p.total}" if p.total else f"{p.done}"
    parts = [f"[{'#' * fill}{'-' * (width - fill)}] {count}"]
    if p.current:
        parts.append(p.current)
    if p.eta_s is not None:
        parts.append(f"eta {fmt_eta(p.eta_s)}")
    return " ".join(parts)


def history_key(cmd, cwd):
    return f"{cmd} @ {cwd}"


def _read(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}


def load_history(path, cmd, cwd):
    return _read(path).get(history_key(cmd, cwd), {})


def write_atomic(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def save_history(path, cmd, cwd, crates, total):
    data = _read(path)
    data[history_key(cmd, cwd)] = {"crates": crates, "total": total}
    write_atomic(path, json.dumps(data))


class CargoAdapter:
    """Counts compiler-artifact messages (one per package), reads the first error from the text."""

    def __init__(self, prog, names, history, clock=time.monotonic):
        self.prog, self.names, self.clock = prog, list(names), clock
        self.hist = history.get("crates", {})
        self.last_total = history.get("total")
        self.start = self.last = clock()
        self.seen, self.times = set(), {}
        self.pending = None  # an error line waiting for its --> location
        prog.total = len(self.names) or None
        self.eta()

    def eta(self):
        p = self.prog
        if self.hist and self.names:
            known = [v for v in self.hist.values()]
            avg = sum(known) / len(known)
            left = [n for n in self.names if n not in self.seen]
            p.eta_s = round(sum(self.hist.get(n, avg) for n in left))
        elif self.last_total:
            p.eta_s = max(0, round(self.last_total - (self.clock() - self.start)))

    def crate_times(self):
        return dict(self.times)

    def feed(self, line):
        if line.startswith("{"):
            try:
                msg = json.loads(line)
            except ValueError:
                return [line]
            self.message(msg)
            return []
        self.text(line)
        return [line]

    def message(self, msg):
        p = self.prog
        reason = msg.get("reason")
        if reason == "compiler-artifact" and "custom-build" not in msg.get("target", {}).get("kind", []):
            name = package_name(msg["package_id"])
            now = self.clock()
            if name not in self.seen:
                self.seen.add(name)
                self.times[name] = round(now - self.last, 3)
                p.done = len(self.seen)
            self.last = now
            p.current = name
            self.eta()
        elif reason == "build-finished":
            p.set_state("done" if msg.get("success") else "failed")
            if msg.get("success"):
                p.total = p.done
                p.eta_s = 0

    def text(self, line):
        p = self.prog
        plain = ANSI.sub("", line)
        if p.first_error:
            return
        if self.pending:
            m = re.match(r"\s*--> (\S+)", plain)
            if m:
                p.first_error = f"{m.group(1)} {self.pending}"
            self.pending = None
        elif re.match(r"error(\[\w+\])?:", plain) and "could not compile" not in plain:
            self.pending = plain


class NixAdapter:
    """Reads `--log-format internal-json`: Builds and CopyPaths activity counts, build names."""

    def __init__(self, prog, history, clock=time.monotonic):
        self.prog, self.clock = prog, clock
        self.last_total = history.get("total")
        self.start = clock()
        self.counts = {}  # activity id -> (done, expected)

    def feed(self, line):
        if not line.startswith("@nix "):
            return [line]
        try:
            msg = json.loads(line[5:])
        except ValueError:
            return [line]
        p, act = self.prog, msg.get("action")
        out = []
        if act == "msg":
            text = ANSI.sub("", msg.get("msg", ""))
            if msg.get("level") == 0 and not p.first_error:
                p.first_error = text.splitlines()[0] if text else None
            out.append(msg.get("msg", ""))
        elif act == "start":
            f = msg.get("fields") or []
            if msg.get("type") == NIX_BUILD and f:
                p.current = re.sub(r"^[0-9a-z]{32}-|\.drv$", "", os.path.basename(str(f[0]))).removesuffix(".drv")
            if msg.get("type") == NIX_BUILD and msg.get("text") and msg.get("level", 9) <= 3:
                out.append(msg["text"])
            if msg.get("type") in (NIX_BUILDS, NIX_COPY):
                self.counts[msg["id"]] = (0, 0)
        elif act == "result":
            f = msg.get("fields") or []
            if msg.get("type") == NIX_LOG and f:
                out.append(str(f[0]))
            elif msg.get("type") == NIX_PROGRESS and msg.get("id") in self.counts and len(f) >= 2:
                self.counts[msg["id"]] = (f[0], f[1])
                p.done = sum(c[0] for c in self.counts.values())
                p.total = sum(c[1] for c in self.counts.values()) or None
                if self.last_total:
                    p.eta_s = max(0, round(self.last_total - (self.clock() - self.start)))
        return out


class GoAdapter:
    """Reads `go build -v` (or test -v) output: a bare import path is a package being built, and a
    `file.go:line: text` line is an error.  Total: the non-std packages `go list -deps` knows (an
    upper bound, as packages in the build cache are not printed; a success sets it to the count)."""

    def __init__(self, prog, total, history, clock=time.monotonic):
        self.prog, self.clock = prog, clock
        self.last_total = history.get("total")
        self.start = clock()
        prog.total = total or None

    def feed(self, line):
        p = self.prog
        plain = ANSI.sub("", line)
        if re.fullmatch(r"[\w.-]+(/[\w.-]+)*", plain):
            p.done += 1
            p.current = plain
            if self.last_total:
                p.eta_s = max(0, round(self.last_total - (self.clock() - self.start)))
        elif not p.first_error:
            m = re.match(r"(\S+\.go:\d+(:\d+)?: .+)", plain)
            if m:
                p.first_error = m.group(1)
        return [line]


def go_total(cwd):
    try:
        r = subprocess.run(["go", "list", "-deps", "-f", "{{if not .Standard}}x{{end}}", "./..."], cwd=cwd,
                           capture_output=True, text=True, timeout=30, check=False)
        return r.stdout.count("x") if r.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        return None


class Display:
    """Text lines through, and on a terminal one progress line of its own below them."""

    def __init__(self, out, err):
        """The text goes to OUT (a pipe to tee in the wrapper); the progress line to ERR, the
        terminal, and only when ERR is one."""
        self.out, self.err, self.shown = out, err, False
        self.tty = err.isatty()

    def clear(self):
        if self.shown:
            self.err.write("\r\x1b[2K")
            self.err.flush()
            self.shown = False

    def text(self, line):
        self.clear()
        self.out.write(line + "\n")
        self.out.flush()

    def status(self, prog):
        if self.tty:
            self.err.write("\r\x1b[2K" + progress_line(prog))
            self.err.flush()
            self.shown = True

    def end(self):
        self.clear()
        self.out.flush()


class Sink:
    """The record on disk and on the event log, throttled; state changes and errors go at once."""

    def __init__(self, prog, root, extra, every=0.5):
        self.prog, self.path = prog, Path(root) / "progress" / f"{prog.id}.json"
        self.extra, self.every = extra, every
        self.mark, self.sent, self.tasked = 0.0, None, 0.0

    def write(self, force=False):
        p, now = self.prog, time.monotonic()
        key = (p.state, p.first_error)
        if not force and key == self.sent and now - self.mark < self.every:
            return
        self.mark, self.sent = now, key
        data = {**p.event(), **self.extra, "updated": time.time()}
        write_atomic(self.path, json.dumps(data))
        emit(data)
        progress = task_progress(data)
        if progress and now - self.tasked >= TASK_EVERY:
            self.tasked = now
            task("update", task_id(p.id), "progress", progress)


TASK = Path(__file__).resolve().parent / "neomoon-task"
TASK_EVERY = 10.0


def task_id(build_id):
    return "build-" + re.sub(r"[^a-z0-9._-]+", "-", build_id.lower())


def task(*args, wait=False):
    """One call of the task list; in the background unless WAIT (a start, so later updates find it)."""
    try:
        proc = subprocess.Popen([sys.executable, str(TASK), *args], stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        if wait:
            proc.wait(timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def task_progress(data):
    keys = ("done", "total", "current", "eta_s")
    if data.get("total") is None and not data.get("done"):
        return None
    progress = {k: data[k] for k in keys if data.get(k) is not None}
    if "eta_s" in progress:
        progress["eta_s"] = max(0, round(progress["eta_s"]))
    return json.dumps(progress)


def emit(data):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    try:
        from homun_events import emit as _emit
        _emit("build", "build.progress", data["id"], data)
    except Exception:  # an event never changes the build
        pass


def handle_control(path, pgid, setprio=os.setpriority, kill=os.killpg):
    """Do what the control file PATH asks of the build's process group (`cancel`: SIGINT, `nice`:
    priority 19), then remove it. Neomoon writes it when the build is in another container."""
    try:
        word = Path(path).read_text().strip()
        Path(path).unlink()
    except OSError:
        return
    try:
        if word == "cancel":
            kill(pgid, signal.SIGINT)
        elif word == "nice":
            setprio(os.PRIO_PGRP, pgid, 19)
    except OSError:
        pass


def watch_control(path, pgid):
    """A daemon thread that looks for the control file once a second; it ends with the filter."""
    def loop():
        while True:
            if Path(path).exists():
                handle_control(path, pgid)
            time.sleep(1)
    threading.Thread(target=loop, daemon=True).start()


def where():
    return "container" if os.path.exists("/run/.containerenv") else "host"


def run_filter(a, stdin, stdout):
    prog = Progress(a.id, a.tool, a.cmd, a.cwd)
    root = Path(a.root)
    hist = load_history(root / "history.json", a.cmd, a.cwd)
    if a.tool == "cargo":
        meta = _read(a.metadata) if a.metadata else cargo_metadata(a.cwd)
        adapter = CargoAdapter(prog, names_from_metadata(meta), hist)
    elif a.tool == "go":
        adapter = GoAdapter(prog, go_total(a.cwd), hist)
    else:
        adapter = NixAdapter(prog, hist)
    extra = {"pid": os.getpid(), "pgid": os.getpgid(0), "where": where(), "log": a.log,
             "started": time.time()}
    start = ["start", task_id(a.id), "build", f"{a.cmd} ({Path(a.cwd).name})", "pid", str(extra["pid"])]
    task(*start, *(["log", a.log] if a.log else []), wait=True)
    sink, disp = Sink(prog, root, extra), Display(stdout, sys.stderr)
    sink.write(True)
    watch_control(root / "progress" / f"{a.id}.ctl", extra["pgid"])
    for raw in stdin:
        for ln in adapter.feed(raw.rstrip("\n")):
            disp.text(ln)
        disp.status(prog)
        sink.write()
    disp.end()
    if a.tool == "cargo":
        extra["crates"] = adapter.crate_times()
    sink.write(True)


def cargo_metadata(cwd):
    try:
        r = subprocess.run(["cargo", "metadata", "--format-version", "1", "--offline"], cwd=cwd,
                           capture_output=True, text=True, timeout=30, check=False)
        return json.loads(r.stdout) if r.returncode == 0 else {}
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}


def run_finish(a):
    root = Path(a.root)
    path = root / "progress" / f"{a.id}.json"
    data = _read(path)
    if not data:
        return
    code = int(a.exit)
    data["state"] = "done" if code == 0 else "failed"
    if code == 0:
        data["total"], data["eta_s"] = data.get("done"), 0
    elif code in (130, 143) and not data.get("first_error"):
        data["first_error"] = "cancelled"
    crates = data.pop("crates", None)
    if code == 0:
        elapsed = time.time() - data.get("started", time.time())
        save_history(root / "history.json", data["cmd"], data["cwd"], crates or {}, round(elapsed, 2))
    data["updated"] = time.time()
    write_atomic(path, json.dumps(data))
    emit(data)
    result = {"exit": code, **({"error": data["first_error"]} if data.get("first_error") else {})}
    task("end", task_id(a.id), data["state"], json.dumps(result), wait=True)


def main(argv):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="op", required=True)
    f = sub.add_parser("filter")
    f.add_argument("tool", choices=("cargo", "nix", "go"))
    for k in ("id", "cmd", "cwd", "root"):
        f.add_argument(f"--{k}", required=True)
    f.add_argument("--log", default=None)
    f.add_argument("--metadata", default=None)
    g = sub.add_parser("finish")
    for k in ("id", "root", "exit"):
        g.add_argument(f"--{k}", required=True)
    h = sub.add_parser("args")
    h.add_argument("tool")
    h.add_argument("rest", nargs=argparse.REMAINDER)
    a = ap.parse_args(argv)
    if a.op == "filter":
        run_filter(a, sys.stdin, sys.stdout)
    elif a.op == "finish":
        run_finish(a)
    else:
        print("\n".join(cargo_args(a.rest)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
