"""Turn new errors from three sources into one `error` alarm each to the manager.

Sources, each read from its last offset or as a whole small file:
- journal: host/status.json `journal`, the host units' error lines of the last hour;
- service: `claude-services: exit N` lines (N > 0) in ~/claude/.services/*/log;
- emacs: emacs/errors.jsonl records whose kind is not a warning.

It also sends one `agent-stall` alarm per stall episode of a running subagent (a row of
tasks/links.jsonl whose transcript under ~/.claude/projects/*/<session>/subagents/ has not been
written for STALL seconds, or, when its last entry is a tool call with no result, for WAIT
seconds: a permission prompt or a very long tool).  A new write starts a new episode.  The
open stalls are kept in state.json `stalls` for the Work page.  When the last running subagent
ends (a transcript ending on its hand-back or an end_turn, as claude-tasks.el reads it) it sends
one `queue-empty` alarm per transition from running to none, unless the user wrote in the last
QUEUE_QUIET minutes (cal/log.jsonl); `NEOMOON_QUEUE_EMPTY=0` turns it off.

A signature is the source plus the line with digits and hex blanked.  A new signature is
alarmed once; the new ones of a pass go out as one alarm, at most RATE alarms an hour (held ones
go out later); repeats only bump its count.  The first pass, with no state yet, only takes
everything as seen.  User signals (motions at a buffer's edge, quit, read-only) are dropped;
an Emacs command error outside Neomoon's code is a warning: kept for the Work page, never
alarmed.

Lifecycle: each signature has a short `id` (sig_id) and is kept 30 days.  `resolved` maps an id
to the commit that fixed it and when that was recorded: a `fixes-error: <id>` line in a commit of
the launcher checkout (read when its HEAD moves) or `watch.py resolve <id> <commit>`.

Each entry also has a `state` (tracked, fixing, workaround, resolved, archived) and a `history` of
[state, time, reason] (see `heal`).  `watch.py workaround <id> <what was done>` marks a live patch
(a reload, a variable set by hand, a restarted service): it stays open until a landed change of
its source has been quiet, never by age.  `watch.py hotfix` (a JSON record on stdin, see `hotfix`)
adds the same kind of entry for a visual breakage that raised no error: the hotfix agents' triage record.  Resolved for a week, an entry moves to archive.jsonl.
"""

import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path



def env2(new, old, default=None):
    """Rename bridge: the new environment variable name, else the old one."""
    return os.environ.get(new) or os.environ.get(old) or default


SERVICES = Path(env2("NEOMOON_SERVICES", "HOMUN_SERVICES", Path.home() / "claude/.services"))
STATE = SERVICES / "errwatch/state.json"


def merge_queue():
    """The merge queue's spool: the new directory, else the old one until `neom migrate` moves it."""
    new, old = SERVICES / "neomoon/merge-queue", SERVICES / "homun/merge-queue"
    return new if new.exists() or not old.exists() else old
RATE = 6
KEEP = 30 * 86400
# Noise: what only the user's own input causes (motions at an edge, quit, a failed search, an
# unbound key, a non-character event read as a character).  Never recorded; old records dropped.
USER = re.compile(
    r"^(beginning-of-buffer|end-of-buffer|beginning-of-line|end-of-line|quit|user-error|text-read-only|buffer-read-only)\b"
    r"|^(Beginning|End) of (buffer|line)|^Quit$|^Text is read-only|^Buffer is read-only"
    r"|Non-character input-event|^Search failed|is undefined\"?$|[Bb]efore.first.heading"
)
def launcher():
    """The launcher's tree: the tools checkout, else its read-only mount ($NEOMOON_LAUNCHER) on a
    fresh install. The rule of Emacs's `neomoon-launcher-dir'."""
    co = Path(env2("NEOMOON_REPO", "HOMUN_REPO", Path.home() / "claude/_tools/homun"))
    return co if co.is_dir() else Path(os.environ.get("NEOMOON_LAUNCHER") or "/opt/homun-launcher")


REPO = launcher()
FIXES = re.compile(r"^fixes-error: ([0-9a-f]{6})\s*$", re.M)


def sig_id(sig):
    """The short id commits and the tracker name a signature by (`fixes-error: <id>`)."""
    return hashlib.sha1(sig.encode()).hexdigest()[:6]


def noise(e):
    return USER.search(e["line"].split(": ", 1)[-1] if e["source"] == "emacs" else "") is not None


def resolve(state, ident, commit, now):
    """Record COMMIT as the fix of IDENT; the newest fix wins, a repeat changes nothing."""
    resolved = state.setdefault("resolved", {})
    if resolved.get(ident, {}).get("commit") != commit:
        resolved[ident] = {"commit": commit, "at": now}


def fixes(state, now):
    """Resolve each id a `fixes-error: <id>` line of a recent commit of REPO names, once per HEAD."""
    out = subprocess.run(["git", "-C", str(REPO), "log", "-200", "--format=%h%x1f%B%x1e"],
                         capture_output=True, text=True, check=False)
    if out.returncode:
        return
    for rec in reversed(out.stdout.split("\x1e")):
        commit, _, body = rec.strip().partition("\x1f")
        for ident in FIXES.findall(body):
            if ident not in state.get("resolved", {}):
                resolve(state, ident, commit, now)
RESOLVE = float(env2("NEOMOON_ERR_RESOLVE_HOURS", "HOMUN_ERR_RESOLVE_HOURS", 24)) * 3600  # unseen this long: resolved
QUIET = float(env2("NEOMOON_ERR_QUIET_MIN", "HOMUN_ERR_QUIET_MIN", 10)) * 60  # quiet this long after a change of its source
ARCHIVE = float(env2("NEOMOON_ERR_ARCHIVE_DAYS", "HOMUN_ERR_ARCHIVE_DAYS", 7)) * 86400  # resolved this long: archived
GRACE = 300  # a repeat this soon after a fix does not reopen it: the fix may not be loaded yet
HISTORY = 20


def move(e, to, now, reason):
    """Put E in state TO, with the reason in its history (nothing when it is there already)."""
    if e.get("state") != to:
        e["state"] = to
        e["history"] = (e.get("history", []) + [[to, now, reason]])[-HISTORY:]


def hotfix(state, rec, now):
    """Record a hotfix agent's triage RECORD (a dict: symptom, observation, patch, undo, cause,
    files, agent, state `workaround` or `triaged`, optional id of an earlier record) as an entry of
    the store the errors use, so the fix agent reads it as triage input.  Returns the entry's id."""
    seen = state.setdefault("seen", {})
    ident = rec.get("id")
    e = next((x for x in seen.values() if ident and ident in (x.get("id"), *x.get("aliases", []))), None)
    if e is None:
        key = "hotfix:" + re.sub(r"\s+", " ", rec["symptom"])[:200]
        e = seen.setdefault(key, {"source": "hotfix", "line": rec["symptom"][:300], "lines": [], "first": now,
                                  "count": 0, "warning": False, "sent": True, "id": sig_id(key)})
    e["last"] = now
    e["count"] += 1
    e["lines"] = [str(rec.get("observation", ""))[:300]]
    e["triage"] = {k: rec.get(k) for k in ("symptom", "observation", "patch", "undo", "cause", "files", "agent")}
    files = rec.get("files") or []
    e["file"] = files[0] if files else e.get("file", "")
    to = {"workaround": "workaround", "triaged": "triaged"}[rec.get("state", "workaround")]
    move(e, to, now, f"{rec.get('agent') or 'hotfix'}: {str(rec.get('cause') or rec['symptom'])[:120]}")
    return e["id"]


def commits():
    """(hash, time, files) of the launcher's last 200 commits, newest first."""
    out = subprocess.run(["git", "-C", str(REPO), "log", "-200", "--format=%x1e%h %ct", "--name-only"],
                         capture_output=True, text=True, check=False).stdout
    rows = []
    for rec in out.split("\x1e")[1:]:
        head, *files = rec.strip().splitlines()
        h, _, ts = head.partition(" ")
        rows.append((h, int(ts), [f for f in files if f]))
    return rows


def locate(e):
    """Where the code behind entry E is: a path, or a directory (service) ending in /; '' unknown."""
    if e["source"] == "service":
        return f"container/services/{e['line'].split(' ', 1)[0]}/"
    parts = e["line"].split(": ", 1)[0].split(" ")
    if e["source"] != "emacs" or len(parts) < 2 or parts[1].startswith("#"):
        return ""
    pat = re.compile(r"^\(\s*(?:cl-)?def\w*\s+" + re.escape(parts[1]) + r"[\s)]", re.M)
    for f in sorted((REPO / "container/emacs").glob("*.el")):
        try:
            if pat.search(f.read_text(errors="replace")):
                return f"container/emacs/{f.name}"
        except OSError:
            pass
    return ""


def heal(state, seen, now):
    """Move each entry along its states: tracked, fixing (`fixed?`: its source changed in a landed
    commit, waiting to see it stay quiet), resolved (a fix commit, a change that stayed quiet, or
    age without a repeat), archived (resolved a week: appended to errwatch/archive.jsonl).
    A repeat after a resolve reopens it as tracked."""
    log = None
    fixed = state.get("resolved", {})
    for k, e in list(seen.items()):
        if not e.get("history"):
            move(e, "tracked", e["first"], "first seen")
        cur, last = e["state"], e["last"]
        if cur == "resolved":
            at = e["history"][-1][1]
            if last > at + GRACE:
                move(e, "tracked", now, "recurred after it was resolved")
            elif now - at > ARCHIVE:
                move(e, "archived", now, "resolved for a week")
                with (SERVICES / "errwatch/archive.jsonl").open("a") as f:
                    f.write(json.dumps(e) + "\n")
                del seen[k]
            continue
        fix = next((fixed[i] for i in [e["id"], *e.get("aliases", [])] if i in fixed), None)
        if fix and last <= fix["at"] + GRACE:
            move(e, "resolved", now, f"fixed by {fix['commit']}")
            continue
        if "file" not in e:
            e["file"] = locate(e)
        log = log if log is not None else commits()
        change = next((c for c in log if c[1] > last and any(f == e["file"] or f.startswith(e["file"])
                                                              for f in c[2] if e["file"])), None)
        if change and now - change[1] >= QUIET:
            move(e, "resolved", now, f"{change[0]} changed {e['file']}, quiet {int((now - change[1]) // 60)} min")
        elif cur == "workaround":
            pass  # patched live: only a landed change that stays quiet resolves it, never age
        elif change:
            move(e, "fixing", now, f"fixed? {change[0]} changed {e['file']}, waiting to see it stay quiet")
        elif now - last > RESOLVE:
            move(e, "resolved", now, f"unseen {int((now - last) // 3600)} h")
        elif cur == "fixing":
            move(e, "tracked", now, "recurred after the change")


COCKPIT = ("/container/emacs/", "/.services/emacs/elc/", "/.services/claude-neomacs/elc/", "/.services/claude-neomacs-b/elc/")
STALL = int(env2("NEOMOON_STALL", "HOMUN_STALL", 300))
# A tool call open this long reads as a permission wait; builds and device runs often take 2+ min
WAIT = int(env2("NEOMOON_STALL_WAIT", "HOMUN_STALL_WAIT", 240))
PROJECTS = Path(env2("NEOMOON_PROJECTS", "HOMUN_PROJECTS",Path.home() / ".claude/projects"))
QUEUE_EMPTY = env2("NEOMOON_QUEUE_EMPTY", "HOMUN_QUEUE_EMPTY", "1") != "0"
QUEUE_QUIET = int(env2("NEOMOON_QUEUE_QUIET_MIN", "HOMUN_QUEUE_QUIET_MIN", 10)) * 60
EXIT = re.compile(r"claude-services: exit (-?\d+)")


def strip_balanced(text, opener):
    """TEXT with each OPENER...matching close paren cut out (to the end when unbalanced)."""
    while (i := text.find(opener)) >= 0:
        depth, j = 0, len(text)
        for k in range(i, len(text)):
            depth += (text[k] == "(") - (text[k] == ")")
            if depth == 0 and k >= i + len(opener):
                j = k + 1
                break
        text = text[:i] + opener[:2] + text[j:]
    return text


def signature(source, line):
    """The key of a line: what changes between occurrences is blanked.

    Hash tables, objects (#<...>), numbers, positions and closure text are dropped, and an
    anonymous function as the source is one name.  A hash-table payload names the cause, so
    the kind and function in front of it are dropped too: one cause, one entry."""
    line = re.sub(r"^\S+T\S+ \S+ ", "", line)  # short-iso timestamp and host
    data = "#s(hash-table" in line
    line = strip_balanced(line, "#s(hash-table")
    line = re.sub(r"#<[^>]*(>|$)", "#<>", line)
    head, sep, rest = line.partition(": ")
    if source == "emacs" and "#[" in head:
        head = head.split(" ", 1)[0] + " #[]"
    if source == "emacs" and data:
        head, sep = "", ""
    return source + ":" + re.sub(r"0x[0-9a-f]+|\d+", "#", head + sep + rest)[:200]


def merge(seen):
    """SEEN re-keyed by `signature`: entries of one key merge (counts add, the busiest keeps
    its id and line), so a change of the rule folds the old variants together."""
    out = {}
    for e in seen.values():
        k = signature(e["source"], e["line"])
        o = out.get(k)
        if o is None:
            out[k] = e
            continue
        big, small = (e, o) if e["count"] > o["count"] else (o, e)
        big["count"] = e["count"] + o["count"]
        big["first"] = min(e["first"], o["first"])
        big["last"] = max(e["last"], o["last"])
        big["sent"] = e["sent"] and o["sent"]
        ids = {*big.get("aliases", []), *small.get("aliases", []), *filter(None, [small.get("id")])}
        big["aliases"] = sorted(ids - {big.get("id")})
        out[k] = big
    return out


def tail(path, offset):
    """New lines of `path` after byte `offset` (from 0 when it shrank) and the new offset."""
    try:
        size = path.stat().st_size
        if size < offset:
            offset = 0
        with path.open("rb") as f:
            f.seek(offset)
            data = f.read()
    except OSError:
        return [], offset
    return data.decode(errors="replace").splitlines(), offset + len(data)


def journal():
    try:
        lines = json.loads((SERVICES / "host/status.json").read_text()).get("journal") or []
    except (OSError, ValueError):
        return []
    return [("journal", ln, [ln], False) for ln in lines if ln.strip()]


TERM = ("15", "143")  # SIGTERM, bare or as a shell reports it: a deliberate stop or restart
LOOP = 3  # this many in LOOP_WINDOW seconds is a crash loop, not a restart
LOOP_WINDOW = 600
TERM_LINE = re.compile(r"^(\S+) exited (15|143)$")


def looping(exits, name):
    return len(exits.get(name, [])) >= LOOP


def services(offsets, exits, now):
    """Exit lines of the services' logs.  A SIGTERM exit is info (the warning flag) unless the
    service has LOOP of them within LOOP_WINDOW: that is a crash loop and an error."""
    found = []
    for log in sorted(SERVICES.glob("*/log")):
        name = log.parent.name
        if name == "errwatch":
            continue
        start = offsets.get(name)
        lines, offsets[name] = tail(log, start if start is not None else log.stat().st_size)
        rows = []
        for i, ln in enumerate(lines):
            m = EXIT.search(ln)
            if m and int(m.group(1)) > 0:
                rows.append((m.group(1), lines[max(0, i - 5) : i + 1]))
        exits[name] = [t for t in exits.get(name, []) if now - t < LOOP_WINDOW]
        exits[name] += [now for code, _ in rows if code in TERM]
        for code, ctx in rows:
            found.append(("service", f"{name} exited {code}", ctx, code in TERM and not looping(exits, name)))
    return found


def stamp(r):
    """Epoch seconds of a record's `ts` (0 when missing or unreadable)."""
    try:
        return datetime.fromisoformat(r["ts"]).timestamp()
    except (KeyError, TypeError, ValueError):
        return 0.0


def active_slot():
    """The service of the active Neomacs slot (editor/use: `b` is claude-neomacs-b, else slot a).
    The other slot is where agents develop: its errors are theirs, never the user's alarms."""
    try:
        word = (SERVICES / "editor" / "use").read_text().strip()
    except OSError:
        word = ""
    return "claude-neomacs-b" if word == "b" else "claude-neomacs"


def emacs(offsets):
    """New records of each daemon's errors.jsonl, by record time, not byte offset.

    The writer trims or rotates the file, so a byte offset cannot tell new lines from old
    ones (a shrunk file was re-read whole).  The mark kept per daemon is the newest `ts`
    taken; only later records count.  With no mark, the file's records are taken as seen."""
    found = []
    for key in ("emacs", active_slot()):
        recs = []
        try:
            lines = (SERVICES / key / "errors.jsonl").read_text(errors="replace").splitlines()
        except OSError:
            continue
        for ln in lines:
            try:
                r = json.loads(ln)
            except ValueError:
                continue
            if isinstance(r, dict):
                recs.append(r)
        mark = offsets.get(key + "-ts")
        offsets[key + "-ts"] = max([mark or 0.0] + [stamp(r) for r in recs])
        for r in recs if mark is not None else []:
            kind, message = str(r.get("kind")), str(r.get("message"))
            if stamp(r) <= mark or "warning" in kind or USER.search(message):
                continue
            warn = kind == "command" and not any(c in str(r.get("file")) for c in COCKPIT)
            text = f"{kind} {r.get('source')}: {message}"
            found.append(("emacs", text, [text, " ".join(r.get("frames") or [])[:300]], warn))
    return found


def alarm(kind, text):
    """Send one alarm to the manager; a missing or failing homun-msg is logged, never fatal
    (an exception here ends the watch before the state is saved, and a restart re-sends)."""
    try:
        subprocess.run([env2("NEOMOON_MSG", "HOMUN_MSG", "homun-msg"), "send", "manager", kind, text], check=False)
    except OSError as e:
        print(f"errwatch: {kind} alarm not sent: {e}", file=sys.stderr, flush=True)


def send(entries):
    one = [f"{e['source']}: {e['line']} | " + " / ".join(e["lines"][-3:])[:400] for e in entries]
    msg = f"{len(entries)} new error{'s' * (len(entries) > 1)}: " + " || ".join(one)
    alarm("error", msg[:3000])


def pending_call(path):
    """The last message's tool call (a dict) when it has no result yet, else None."""
    try:
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size - 65536))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return None
    for ln in reversed(lines):
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        if r.get("type") in ("assistant", "user"):
            content = (r.get("message") or {}).get("content")
            if r["type"] == "assistant" and isinstance(content, list):
                return next((c for c in reversed(content) if c.get("type") == "tool_use"), None)
            return None
    return None


def after_result(path):
    """True when the last message of a transcript is a tool result: the model is writing its next turn."""
    try:
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size - 65536))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return False
    for ln in reversed(lines):
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        if r.get("type") in ("assistant", "user"):
            content = (r.get("message") or {}).get("content")
            return r["type"] == "user" and isinstance(content, list) and any(
                isinstance(c, dict) and c.get("type") == "tool_result" for c in content)
    return False


def pending_tool(path):
    """True when the last message of a transcript is a tool call that has no result yet."""
    return pending_call(path) is not None


GEN = int(env2("NEOMOON_STALL_GEN", "HOMUN_STALL_GEN", 12)) * 60  # the model may write a long reply this long
POLL = re.compile(r"\bsleep\b|\btail\s+-\w*f|\bwatch\b|\b(?:while|for)\b.*\bdo\b", re.S)
LOCK = re.compile(r"\bflock\b")  # queued on a lock: no CPU, but nothing is asking the user
PROC = Path("/proc")
LONG = int(os.environ.get("NEOMOON_STALL_LONG", 45)) * 60  # busy this long: wake once
NAP = 1.0  # seconds between the two CPU readings
SNAPSHOT = "shell-snapshots/"
QUOTE = "'\"'\"'"  # how Claude Code writes a ' inside the eval'd command


def procs(proc=PROC):
    """pid -> (ppid, cpu ticks, start ticks, comm, cmdline) of every readable process."""
    out = {}
    for d in proc.iterdir():
        if not d.name.isdigit():
            continue
        try:
            st = (d / "stat").read_text()
            f = st[st.rindex(")") + 2:].split()  # fields from the state on: f[0] is field 3
            cmd = (d / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").strip()
            out[int(d.name)] = (int(f[1]), int(f[11]) + int(f[12]), int(f[19]), st[st.index("(") + 1:st.rindex(")")], cmd)
        except (OSError, ValueError, IndexError):
            continue
    return out


def tree_of(table, roots):
    seen = set(roots)
    todo = list(roots)
    while todo:
        p = todo.pop()
        for q, v in table.items():
            if v[0] == p and q not in seen:
                seen.add(q)
                todo.append(q)
    return seen


def bash_busy(command, proc=PROC, nap=1.0, now=None):
    """None when no live process was started for this Bash command, else (busy, name, seconds).
    The call runs as `bash -c 'source shell-snapshots/... && eval <command>'`: that process is
    found by the command text in its arguments.  Its tree is busy when its utime+stime moved over
    `nap` seconds; the name is the process that used most, the seconds the root's run time."""
    command = command.strip()
    if not command:
        return None
    table = procs(proc)
    roots = [p for p, v in table.items() if SNAPSHOT in v[4] and command in v[4].replace(QUOTE, "'")]
    if not roots:
        return None
    first = tree_of(table, roots)
    time.sleep(nap)
    after = procs(proc)
    delta = {p: after[p][1] - table[p][1] for p in first if p in after}
    top = max(delta, key=delta.get, default=None)
    root = min(roots)
    try:
        boot = next(int(x.split()[1]) for x in (proc / "stat").read_text().splitlines() if x.startswith("btime"))
        secs = (now or time.time()) - boot - table[root][2] / os.sysconf("SC_CLK_TCK")
    except (OSError, StopIteration, ValueError):
        secs = 0
    name = after[top][3] if top in after else table[root][3]
    return (sum(delta.values()) > 0, name, max(0, secs))


def background_calls(path):
    """The Bash calls of a transcript's tail that run in the background (their result says so)
    and have no completion notification yet, as a list of tool_use dicts."""
    try:
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size - 524288))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return []
    uses, ids, done = {}, {}, set()
    for ln in lines:
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        content = (r.get("message") or {}).get("content")
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for c in content if isinstance(content, list) else []:
            if not isinstance(c, dict):
                continue
            if c.get("type") == "tool_use" and c.get("name") == "Bash":
                uses[c.get("id")] = c
            elif c.get("type") == "tool_result":
                m = re.search(r"running in background with ID: (\w+)", json.dumps(c.get("content")))
                if m:
                    ids[m[1]] = c.get("tool_use_id")
            elif c.get("type") == "text":
                done.update(re.findall(r"<task-id>(\w+)</task-id>", str(c.get("text"))))
    return [uses[u] for i, u in ids.items() if i not in done and u in uses]


def triage(call, proc=PROC, nap=1.0, now=None, background=()):
    """Classify a stalled agent: ("busy", text, seconds) when a process of its pending Bash call
    is using CPU, ("bg", text, seconds) when one of its background Bash calls is, ("dead", "", 0)
    for a pending call with no live process (maybe a permission prompt), ("poll", text, seconds) for
    a live sleep/tail/watch/loop call that uses no CPU, ("idle", "", 0) else."""
    def probe(c):
        cmd = str((c.get("input") or {}).get("command", ""))
        r = bash_busy(cmd, proc, nap, now) if str(c.get("name")) == "Bash" else None
        return r and (r, " ".join(cmd.split()[:2]))

    r = call and probe(call)
    if r and not r[0][0] and LOCK.search(str((call.get("input") or {}).get("command", ""))):
        return ("busy", f"queued on a lock: {r[0][1]}, {int(r[0][2] // 60)} min", r[0][2])
    if r and not r[0][0] and POLL.search(str((call.get("input") or {}).get("command", ""))):
        return ("poll", f"{int(r[0][2] // 60)} min", r[0][2])
    r = r and r[0][0] and r
    if r:
        return ("busy", f"building: {r[0][1]} ({r[1]}), {int(r[0][2] // 60)} min", r[0][2])
    for c in background:
        r = probe(c)
        if r:
            return ("bg", f"waiting on background: {r[0][1]} ({r[1]}), {int(r[0][2] // 60)} min", r[0][2])
    return ("dead" if call else "idle", "", 0)


def waiting_to_land(path):
    """True when the last message of a transcript is a homun-land call (Bash or the git tool) whose
    branch still has a queued or landing entry in the merge queue: it blocks for hours by design."""
    try:
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size - 65536))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return False
    call = None
    for ln in reversed(lines):
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        if r.get("type") in ("assistant", "user"):
            content = (r.get("message") or {}).get("content")
            if r["type"] == "assistant" and isinstance(content, list):
                call = next((c for c in reversed(content) if c.get("type") == "tool_use"), None)
            break
    if not call:
        return False
    args = call.get("input") or {}
    if str(call.get("name", "")).endswith("homun_land"):
        branch = args.get("branch")
    else:
        m = re.search(r"homun-land\s+(?!queue\b)(\S+)", str(args.get("command", "")))
        branch = m and m[1]
    if not branch:
        return False
    spool = Path(env2("NEOMOON_MERGE_QUEUE", "HOMUN_MERGE_QUEUE") or merge_queue())
    for p in spool.glob("*.json"):
        try:
            e = json.loads(p.read_text())
        except (OSError, ValueError):
            continue
        if e.get("branch") == branch and e.get("state") in ("queued", "landing"):
            return True
    return False


def link_rows():
    rows = {}
    # close the rows of dead sessions first: a stale "running" must not be alarmed on
    # Not on the service's PATH: name it by path. A failed reap must not end the watch
    # (a crash loop re-sends every alarm, as its state is never saved).
    reap = env2("NEOMOON_TASK_LINKS", "HOMUN_TASK_LINKS") or "/opt/homun/claude-task-links"
    try:
        subprocess.run([reap, "reap"], capture_output=True, check=False)
    except OSError as e:
        print(f"errwatch: reap failed: {e}", file=sys.stderr)
    try:
        for ln in (SERVICES / "tasks/links.jsonl").read_text().splitlines():
            try:
                r = json.loads(ln)
                rows[r["agent"]] = r
            except (ValueError, KeyError, TypeError):
                pass
    except OSError:
        pass
    return list(rows.values())


def running_agents():
    return [r for r in link_rows() if r.get("status") == "running"]


def open_outputs():
    """Ids of the background tasks (tasks/<id>.output) whose shell some process holds open."""
    out = set()
    for fd in Path("/proc").glob("[0-9]*/fd/*"):
        try:
            m = re.search(r"/tasks/(\w+)\.output$", os.readlink(fd))
        except OSError:
            continue
        if m:
            out.add(m[1])
    return out


def has_live_children(path, held):
    """True when the agent's transcript names a background task whose shell is still running."""
    try:
        ids = set(re.findall(r"tasks/(b\w+)\.output", path.read_text(errors="replace")))
    except OSError:
        return False
    return bool(ids & held)


def handed_back(path):
    """True when the last user/assistant record of a transcript ends its turn (claude-tasks.el's rule)."""
    try:
        with path.open("rb") as f:
            f.seek(max(0, path.stat().st_size - 65536))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return False
    for ln in reversed(lines):
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        if r.get("type") == "user":
            return r.get("toolEndsTurn") is True
        if r.get("type") == "assistant":
            return (r.get("message") or {}).get("stop_reason") == "end_turn"
    return False


RESUMED = 600  # seconds a transcript that has not ended its turn counts as working


def resumed(path, now):
    """True when a transcript was written lately and does not end its turn: the agent is working,
    whatever its links row says (a finished row is not reopened when a notification wakes the agent)."""
    try:
        return now - path.stat().st_mtime < RESUMED and not handed_back(path)
    except OSError:
        return False


def queue_empty(state, now):
    """One `queue-empty` alarm when the running subagents drop from some to none; re-armed by the next."""
    if not QUEUE_EMPTY:
        return
    n = 0
    held = open_outputs()
    for r in link_rows():
        running = r.get("status") == "running"
        if not running and now - (r.get("end") or 0) > 6 * 3600:
            continue
        found = list(PROJECTS.glob(f"*/{r.get('session')}/subagents/agent-{r['agent']}.jsonl"))
        if found and has_live_children(found[0], held):
            n += 1  # handed back, even reported done, but its background shells still run
        elif running and (not found or not handed_back(found[0])):
            n += 1
        elif found and resumed(found[0], now):
            n += 1  # its row says done, but a task notification woke it and it is writing again
    was = state.get("running", 0)
    state["running"] = n
    if n or not was:
        return
    try:
        quiet = now - (SERVICES / "cal/log.jsonl").stat().st_mtime > QUEUE_QUIET
    except OSError:
        quiet = True
    if quiet:
        alarm("queue-empty", "no agents running; pick the next backlog item or decision")
        print(f"{time.strftime('%FT%T')} queue empty", flush=True)


def stalls(state, now):
    """One `agent-stall` alarm per stalled running subagent and episode; open ones in state."""
    open_ = {}
    busy, busy_ = state.get("busy", {}), {}
    old = state.get("stalls", {})
    for r in running_agents():
        found = list(PROJECTS.glob(f"*/{r.get('session')}/subagents/agent-{r['agent']}.jsonl"))
        if not found:
            continue
        try:
            last = found[0].stat().st_mtime
        except OSError:  # the transcript went away since the glob
            continue
        idle = now - last
        if idle > WAIT and waiting_to_land(found[0]):  # waiting to land, not stalled
            continue
        call = pending_call(found[0]) if idle > WAIT else None
        waiting = call is not None
        if idle <= STALL and not waiting:
            continue
        what, text, secs = triage(call, PROC, NAP, None, background_calls(found[0]))
        e = old.get(r["agent"])
        after = what == "idle" and after_result(found[0])
        if after and idle <= GEN:  # the model is writing its next turn: not stalled yet
            b = busy.get(r["agent"], {})
            if b.get("last") != last:
                b = {"last": last, "long": False}
                print(f"{time.strftime('%FT%T')} agent {r['agent']} ({r.get('desc')}): generating ({int(idle // 60)} min)", flush=True)
            busy_[r["agent"]] = b
            continue
        if what in ("busy", "bg"):  # a live process is using CPU: log it, wake only when it runs long
            b = busy.get(r["agent"], {})
            if b.get("last") != last:
                b = {"last": last, "long": False}
                print(f"{time.strftime('%FT%T')} agent {r['agent']} ({r.get('desc')}): {text}", flush=True)
            if secs > LONG and not b["long"]:
                b["long"] = True
                msg = (f"agent {r['agent']} ({r.get('desc')}): still waiting on a background command after "
                       f"{int(secs // 60)} min ({text})" if what == "bg" else
                       f"agent {r['agent']} ({r.get('desc')}): blocked in a foreground command for "
                       f"{int(secs // 60)} min ({text}); it should run in the background")
                alarm("agent-stall", msg)
                print(f"{time.strftime('%FT%T')} {msg}", flush=True)
            b["text"] = text
            busy_[r["agent"]] = b
            continue
        if not e or e["last"] != last:
            if what == "poll":
                msg = (f"agent {r['agent']} ({r.get('desc')}) is polling in the foreground (sleep/tail loop, "
                       f"{int(secs // 60)} min); its brief should use a background run and wait for the notification")
            elif after:
                msg = (f"agent {r['agent']} ({r.get('desc')}) has produced nothing for "
                       f"{int(idle // 60)} min after its last tool result")
            else:
                shown = (call or {}).get("input") or {}
                shown = " ".join(str(shown.get("command") or shown.get("file_path") or "").split())[:120]
                kind = (f"pending {call.get('name')} call with no live process (permission prompt?): {shown}" if waiting
                        else "truly idle: no tool call running, no transcript activity")
                msg = (f"agent {r['agent']} ({r.get('desc')}): {kind}, last activity "
                       f"{time.strftime('%T', time.localtime(last))}, idle {int(idle // 60)} min")
            alarm("agent-stall", msg)
            print(f"{time.strftime('%FT%T')} {msg}", flush=True)
            e = {"desc": r.get("desc"), "last": last, "since": now, "waiting": waiting}
        open_[r["agent"]] = e
    state["stalls"] = open_
    state["busy"] = busy_  # agent -> {text, ...}: working, not stalled


DAEMONS = {"gnu": "emacs", "neomacs": "claude-neomacs", "b": "claude-neomacs-b"}
EVERY = 60
GAP = re.compile(r"^\(:at \S+ :gap ([0-9.]+)")
SCHEMA = """
create table if not exists samples (ts integer, daemon text, cpu_pct real, gcs integer, gc_secs real, gaps integer, max_gap real);
create table if not exists errors (ts integer, state text, n integer);
"""


def new_gaps(path, offset):
    """(count, largest, new offset) of the gaps over 0.5 s logged after byte `offset`; None starts at the end."""
    try:
        size = path.stat().st_size
        offset = size if offset is None else 0 if size < offset else offset
        with path.open("rb") as f:
            f.seek(offset)
            data = f.read()
    except OSError:
        return 0, 0.0, 0
    gaps = [float(m.group(1)) for ln in data.decode(errors="replace").splitlines() if (m := GAP.match(ln))]
    return len(gaps), max(gaps, default=0.0), offset + len(data)


def metrics(state, db, now, seen):
    """Once a minute, a row per Neomoon daemon (CPU %, GCs, gaps) and per open-error state for Grafana.

    Each daemon's freeze-watch writes metrics.json (counters: CPU seconds, GCs, GC time) next to
    its freeze-gaps.log; the rows are the change since the last sample."""
    old = state.setdefault("metrics", {})
    if now - old.get("ts", 0) < EVERY:
        return
    old["ts"] = int(now)
    states = {"alarmed": 0, "warning": 0, "held": 0}
    for e in seen.values():
        states["warning" if e.get("warning") else "alarmed" if e.get("sent") else "held"] += 1
    db.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(db, timeout=5)
    try:
        con.executescript(SCHEMA)
        for daemon, dirname in DAEMONS.items():
            d = SERVICES / dirname
            prev = old.get(daemon, {})
            gaps, largest, offset = new_gaps(d / "freeze-gaps.log", prev.get("offset"))
            old[daemon] = {"offset": offset}
            try:
                m = json.loads((d / "metrics.json").read_text())
            except (OSError, ValueError):
                continue
            old[daemon].update(at=m["at"], cpu=m["cpu"], gcs=m["gcs"], gc=m["gc"])
            span = m["at"] - prev.get("at", m["at"])
            ok = span > 0 and m["cpu"] >= prev["cpu"] and m["gcs"] >= prev["gcs"]  # a restart resets the counters
            con.execute(
                "insert into samples values (?,?,?,?,?,?,?)",
                (int(now), daemon, 100 * (m["cpu"] - prev["cpu"]) / span if ok else None,
                 m["gcs"] - prev["gcs"] if ok else None, m["gc"] - prev["gc"] if ok else None, gaps, largest),
            )
        con.executemany("insert into errors values (?,?,?)", [(int(now), k, v) for k, v in states.items()])
        for t in ("samples", "errors"):
            con.execute(f"delete from {t} where ts < ?", (now - 30 * 86400,))
        con.commit()
    finally:
        con.close()


def scan(now=None):
    now = now or time.time()
    first = not STATE.exists()
    try:
        state = json.loads(STATE.read_text())
    except (OSError, ValueError):
        state = {}
    offsets = state.setdefault("offsets", {})
    exits = state.setdefault("exits", {})
    seen = state["seen"] = merge(state.get("seen", {}))
    sent = [t for t in state.get("sent", []) if now - t < 3600]
    for source, line, lines, warn in journal() + services(offsets, exits, now) + emacs(offsets):
        sig = signature(source, line)
        e = seen.get(sig)
        if e:
            if source != "journal":  # journal lines repeat on every tick for an hour
                e["count"] += 1
                e["last"] = now
            continue
        seen[sig] = {
            "source": source,
            "line": line[:300],
            "lines": [x[:300] for x in lines[-5:]],
            "first": now,
            "last": now,
            "count": 1,
            "warning": warn,
            "sent": first or warn,
        }
    for k, e in list(seen.items()):
        if noise(e):
            del seen[k]
        else:
            e.setdefault("id", sig_id(k))
            if e["source"] == "service" and (m := TERM_LINE.match(e["line"])):
                loop = looping(exits, m.group(1))  # info, or a crash loop (alarmed as it starts)
                e["sent"] = e["sent"] and not (loop and e.get("warning"))
                e["warning"] = not loop
    new = sorted((e for e in seen.values() if not e["sent"]), key=lambda e: e["first"])
    if new and len(sent) < RATE:
        send(new)
        for e in new:
            e["sent"] = True
        sent.append(now)
        print(f"{time.strftime('%FT%T')} {len(new)} new errors", flush=True)
    for step in (lambda: stalls(state, now), lambda: queue_empty(state, now), lambda: metrics(state, SERVICES / "errwatch/cockpit.sqlite", now, seen)):
        try:  # a failing extra must not lose the state of the alarms just sent
            step()
        except Exception as e:
            print(f"errwatch: {e!r}", file=sys.stderr, flush=True)
    head = subprocess.run(["git", "-C", str(REPO), "rev-parse", "HEAD"], capture_output=True, text=True).stdout
    if head and head != state.get("head"):
        fixes(state, now)
        state["head"] = head
    heal(state, seen, now)
    state["seen"] = {k: e for k, e in seen.items() if now - e["last"] < KEEP or not e["sent"]}
    state["sent"] = sent
    save(state)


def save(state):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)


if __name__ == "__main__":
    if sys.argv[1:2] == ["resolve"] and len(sys.argv) == 4:  # watch.py resolve <id> <commit>
        state = json.loads(STATE.read_text())
        resolve(state, sys.argv[2], sys.argv[3], time.time())
        save(state)
        sys.exit()
    if sys.argv[1:2] == ["hotfix"]:  # watch.py hotfix < record.json; prints the entry's id
        state = json.loads(STATE.read_text()) if STATE.exists() else {}
        print(hotfix(state, json.load(sys.stdin), time.time()))
        save(state)
        sys.exit()
    if sys.argv[1:2] in (["workaround"], ["triage"]) and len(sys.argv) == 4:
        # watch.py workaround <id> <what was done>; watch.py triage <id> <why it waits for a real fix>
        state = json.loads(STATE.read_text())
        for e in state["seen"].values():
            if sys.argv[2] in (e.get("id"), *e.get("aliases", [])):
                move(e, {"workaround": "workaround", "triage": "triaged"}[sys.argv[1]], time.time(), sys.argv[3])
        save(state)
        sys.exit()
    while True:
        try:
            scan()
        except Exception as e:  # a bad pass is retried, never a crash loop
            print(f"errwatch: scan failed: {e!r}", file=sys.stderr, flush=True)
        if sys.argv[1:] != ["loop"]:
            break
        time.sleep(15)
