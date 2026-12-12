"""Budget governor: steer token spend so the 7-day limit is used up by a deadline.

Every INTERVAL seconds (one timer, idle otherwise): setpoint (target.json) -> feedforward (burn per
agent from the usage.sqlite samples and the agent counts it recorded itself) -> PI trim on the
error -> hard limits -> state.json -> one `budget` alarm per change of advice.  The controller is
pure functions (setpoint, estimate_rate, advise); `once` and `loop` do the I/O.
"""

import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

SERVICES = Path(os.environ.get("CLAUDE_SERVICES_DIR", Path.home() / "claude/.services"))
HERE = Path(__file__).resolve().parent
DIR = Path(os.environ.get("BUDGET_DIR", HERE))
INTERVAL = int(os.environ.get("BUDGET_INTERVAL", "600"))
DEFAULT_TARGET = {"deadline": "2026-12-05T20:00-05:00", "end_pct": 100, "shape": "front"}
DEFAULTS = {
    "kp": 0.4,  # agents per % of error
    "ki": 0.02,  # agents per %-hour of error
    "i_cap": 100.0,  # |integral| cap, %-hours
    "rate_min": 0.02,  # % of the 7d limit per hour per agent
    "rate_max": 3.0,
    "rate_default": 0.12,  # until an hour of history
    "window_min": 90,  # minutes of samples the rate is measured over
    "alpha": 0.3,  # EWMA weight of a new measurement
    "max_agents": 12,
    "min_disk_gb": 100.0,
    "queue_min": 5,
}
FRONT = 0.85  # exponent of the front-loaded shape: used(x) = x ** FRONT
STALE = 1800  # seconds after which the newest usage sample no longer describes the window
WEEK = 7 * 86400
LIVE = 120  # seconds a subagent transcript stays "running" after its last write


def parse_ts(s):
    t = datetime.fromisoformat(s)
    return (t if t.tzinfo else t.replace(tzinfo=timezone.utc)).timestamp()


def setpoint(now, start_ts, start_pct, deadline_ts, end_pct, shape="front"):
    """Target 7d used % at `now` on the way from (start_ts, start_pct) to (deadline_ts, end_pct)."""
    span = deadline_ts - start_ts
    if span <= 0 or now >= deadline_ts:
        return float(end_pct)
    x = min(max((now - start_ts) / span, 0.0), 1.0)
    x = x**FRONT if shape == "front" else x
    return start_pct + (end_pct - start_pct) * x


def avg_agents(history, a, b):
    """Time-weighted mean agent count over [a, b] from history [(ts, count)] (a step function:
    a count holds until the next point).  None when the history does not reach back to `a`."""
    if not history or history[0][0] > a + 60 or b <= a:
        return None
    total = 0.0
    for (t0, n), nxt in zip(history, [*history[1:], (b, 0)]):
        lo, hi = max(t0, a), min(nxt[0], b)
        if hi > lo:
            total += n * (hi - lo)
    return total / (b - a)


def estimate_rate(samples, history, now, cfg, prev=None, base=0.0):
    """Measured 7d % per hour per agent, from the samples and the counted agents themselves.

    samples: [(ts, seven_day_used)] sorted; history: [(ts, agents)].  Over the last `window_min`
    minutes: burn = rise / hours, per agent = (burn - base) / mean agents, EWMA-smoothed into
    `prev`.  With no agents the burn is the base load (the manager and the user), itself smoothed.
    Less than an hour of history: the default.  Returns (rate, base, source)."""
    win = cfg["window_min"] * 60
    pts = [s for s in samples if s[0] >= now - win]
    if len(pts) < 2 or pts[-1][0] - pts[0][0] < 3600:
        return (prev or cfg["rate_default"]), base, "default"
    t0, t1 = pts[0][0], pts[-1][0]
    n = avg_agents(history, t0, t1)
    if n is None:
        return (prev or cfg["rate_default"]), base, "default"
    burn = max(pts[-1][1] - pts[0][1], 0.0) / ((t1 - t0) / 3600)
    a = cfg["alpha"]
    if n < 0.5:
        return (prev or cfg["rate_default"]), a * burn + (1 - a) * base, "base"
    per = min(max((burn - base) / n, cfg["rate_min"]), cfg["rate_max"])
    return (a * per + (1 - a) * prev if prev else per), base, "measured"


def advise(inp, cfg):
    """inp: now, used, target, hours_left, end_pct, rate, agents, disk_gb, gaming,
    integral, dt_h.  Returns (state dict, new integral)."""
    err = inp["used"] - inp["target"]
    hours = max(inp["hours_left"], 0.5)
    base = inp.get("base", 0.0)
    remaining = max(inp["end_pct"] - inp["used"], 0.0)
    # feedforward: the agents whose burn, on top of the base load, lands exactly on end_pct
    ff = max(remaining / hours - base, 0.0) / inp["rate"]

    def project(n):  # 7d % at the deadline with n agents running from now on
        return inp["used"] + (inp["rate"] * n + base) * inp["hours_left"]

    # PI trim on the curve error.  Landing on end_pct is the goal, so a behind-the-curve trim may
    # not lift the advice above ff; while it is clamped the integral is held (anti-windup).
    i = max(-cfg["i_cap"], min(cfg["i_cap"], inp["integral"] + err * inp["dt_h"]))
    want = ff - (cfg["kp"] * err + cfg["ki"] * i)
    if want > ff:
        want = ff
        if err < 0:
            i = inp["integral"]
    # a front curve can be ahead while the current agents still project short: no trimming below ff
    if project(inp["agents"]) < inp["end_pct"]:
        want = max(want, ff)
    want = max(0, min(cfg["max_agents"], round(want)))
    # the goal is to reach at least end_pct: being ahead of the curve never removes agents
    want = max(want, min(inp["agents"], cfg["max_agents"]))
    slots = want - inp["agents"]
    hold = None
    if inp["gaming"]:
        hold = "gaming"
    elif inp["disk_gb"] < cfg["min_disk_gb"]:
        hold = f"disk {inp['disk_gb']:.0f} GB free"
    if hold:
        slots = 0
    elif inp["agents"] > cfg["max_agents"]:
        slots = cfg["max_agents"] - inp["agents"]
    out = {
        "target_agents": want,
        "feedforward": round(ff, 2),
        "error": round(err, 2),
        "projected": round(project(inp["agents"]), 1),
        "projected_advised": round(project(want), 1),
        "slots": int(slots),
        "hold": hold,
    }
    return out, i


def roll_window(deadline, now, last_ts):
    """(deadline, rolled): an ended window moves to the next week's end once a sample newer than
    the old end exists; (None, False) while the window ended without such a sample."""
    d = datetime.fromisoformat(deadline)
    end = parse_ts(deadline)
    if now < end:
        return deadline, False
    if last_ts < end:
        return None, False
    weeks = int((now - end) // WEEK) + 1
    return (d + timedelta(days=7 * weeks)).isoformat(timespec="minutes"), True


def advice_key(a, model, top):
    """What makes an advice new: hold, slot count, model, queued agent; never the percentages."""
    return [a["hold"], a["slots"], model, top and top.get("id")]


def mix(rates, fable_left):
    """Model suggestion: Fable while its budget lasts, else the model burning slowest per agent."""
    if fable_left is None or fable_left > 0:
        fable = [k for k in rates if "fable" in k.lower()]
        if fable or fable_left:
            return fable[0] if fable else "Fable"
    named = {k: v for k, v in rates.items() if k not in ("all", "unknown")}
    return min(named, key=named.get) if named else "Opus"


def advice_text(a, behind, model, deadline=""):
    if a["hold"]:
        return f"hold ({a['hold']})"
    s = a["slots"]
    if s == 0:
        return "steady"
    side = "behind" if behind else "ahead of"
    return (f"{s:+d} slots (weekly {side} curve {abs(a['error']):.1f}%; ends at "
            f"{a['projected']:.0f}% by {deadline} as is, {a['projected_advised']:.0f}% with the "
            f"advice; {model})")


# I/O


def read_json(path, default):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def write_json(path, data):
    tmp = Path(str(path) + ".tmp")
    tmp.write_text(json.dumps(data, indent=1) + "\n")
    tmp.replace(path)


def load_target():
    p = DIR / "target.json"
    if not p.exists():
        write_json(p, DEFAULT_TARGET)
    return {**DEFAULT_TARGET, **read_json(p, {})}


def load_cfg():
    return {**DEFAULTS, **read_json(DIR / "gains.json", {})}


def db_rows(path, sql, args=()):
    try:
        c = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
        try:
            return c.execute(sql, args).fetchall()
        finally:
            c.close()
    except sqlite3.Error as e:
        print(f"budget-governor: {path}: {e}", file=sys.stderr, flush=True)
        return []


SCHEMA = (
    "create table if not exists governor (ts integer primary key, actual_used real, "
    "target_used real, projected real, slots integer, agents integer, rate real, "
    "deadline integer, advice text, origin_ts integer, origin_pct real, end_pct real)"
)


def record_tick(path, out, deadline, end_pct):
    """Append one row of this tick to the `governor` table of usage.sqlite (Grafana's Governor
    dashboard reads it).  A busy or missing database costs the row, never the pass."""
    row = (
        out["ts"], out["actual_used"], out["target_used"], out["projected"], out["slots"],
        out["agents"], out["rate"], int(deadline), out["advice"], int(out["origin"]["ts"]),
        out["origin"]["pct"], end_pct,
    )
    try:
        c = sqlite3.connect(path, timeout=5)
        try:
            c.execute(SCHEMA)
            c.execute("create index if not exists governor_ts on governor (ts)")
            c.execute("insert or replace into governor values (?,?,?,?,?,?,?,?,?,?,?,?)", row)
            c.commit()
        finally:
            c.close()
    except sqlite3.Error as e:
        print(f"budget-governor: {path}: {e}", file=sys.stderr, flush=True)


def gaming():
    if (SERVICES / "locks/gaming").exists():
        return "lock file"
    st = read_json(SERVICES / "status/status.json", {})
    g = st.get("game") or {}
    return "game running" if g.get("running") else None


def open_outputs():
    """Ids of background tasks (tasks/<id>.output) whose shell some process holds open."""
    out = set()
    for fd in Path("/proc").glob("[0-9]*/fd/*"):
        try:
            m = re.search(r"/tasks/(\w+)\.output$", os.readlink(fd))
        except OSError:
            continue
        if m:
            out.add(m[1])
    return out


def waiting_on_children(r, held):
    """An agent reported done whose background shells still run counts as running (as errwatch)."""
    if time.time() - (r.get("end") or 0) > 6 * 3600:
        return False
    for f in (Path.home() / ".claude/projects").glob(f"*/{r.get('session')}/subagents/agent-{r['agent']}.jsonl"):
        try:
            if set(re.findall(r"tasks/(b\w+)\.output", f.read_text(errors="replace"))) & held:
                return True
            return time.time() - f.stat().st_mtime < RESUMED and not handed_back(f)
        except OSError:
            return False
    return False


RESUMED = 600  # seconds a transcript that has not ended its turn counts as working


def handed_back(path):
    """True when the last user/assistant record of a transcript ends its turn (as errwatch)."""
    with path.open("rb") as f:
        f.seek(max(0, path.stat().st_size - 65536))
        lines = f.read().decode(errors="replace").splitlines()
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


def link_agents():
    """Running agents per container from tasks/links.jsonl (status running, or done with its
    background shells still running; a `container` or `role` field names another container)."""
    rows = {}
    held = open_outputs()
    try:
        for ln in (SERVICES / "tasks/links.jsonl").read_text().splitlines():
            try:
                r = json.loads(ln)
                rows[r["agent"]] = r
            except (ValueError, KeyError, TypeError):
                pass
    except OSError:
        pass
    out = {}
    for r in rows.values():
        if r.get("status") == "running" or waiting_on_children(r, held):
            c = r.get("container") or r.get("role") or "manager"
            out[c] = out.get(c, 0) + 1
    return out


def count_agents():
    """Running agents per container: link_agents, plus other roles' subagents."""
    out = link_agents()
    # other roles' containers: subagent transcripts written in the last LIVE seconds under their
    # Claude state (the manager's own ~/.claude is counted from the links above)
    home, now = Path.home(), time.time()
    for root in home.glob(".local/share/claude/*/claude/projects"):
        name = root.parent.parent.name
        n = sum(1 for f in root.glob("*/*/subagents/*.jsonl") if now - f.stat().st_mtime < LIVE)
        if n:
            out[name] = out.get(name, 0) + n
    return out


def queue_open():
    """Open tracker items tagged burn or next; None when the tracker does not answer."""
    try:
        p = subprocess.run(["tracker", "list"], capture_output=True, text=True, timeout=30)
        rows = json.loads(p.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    n = 0
    for r in rows:
        tags = r.get("tags") or []
        if isinstance(tags, str):
            tags = tags.split()
        if r.get("state", "open") in ("done", "closed", "dropped"):
            continue
        if {"burn", "next"} & set(tags) or r.get("state") == "NEXT":
            n += 1
    return n


def queue_top():
    """The first queued agent (`tracker next`: a NEXT entry with its AGENT, BRIEF, MODEL, GO), or
    None when the queue is empty or the tracker does not answer."""
    try:
        p = subprocess.run(["tracker", "next"], capture_output=True, text=True, timeout=30)
        rows = json.loads(p.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    return rows[0] if isinstance(rows, list) and rows else None


def next_text(top):
    return f"next: #{top['id']} {top['title']}"


def launch_alarm(text, top):
    """The alarm text that lets the manager launch the top queued agent in one step: the advice,
    `next: #ID title`, then the `tracker next` entry as JSON, brief included."""
    return f"{text}\n{json.dumps(top, ensure_ascii=False)}"


def go_pending(top, sent):
    """The top entry when the user marked it go-now and no alarm named it yet, else None."""
    return top if top and top.get("go") is True and top.get("id") != sent else None


def alarm(text, kind="budget"):
    msg = os.environ.get("NEOMOON_MSG") or shutil.which("homun-msg") or "homun-msg"
    try:
        subprocess.run([msg, "send", "manager", kind, text], check=False)
    except OSError as e:
        print(f"budget-governor: alarm not sent: {e}", file=sys.stderr, flush=True)


def quiet(state, now, why):
    """No advice and no alarm on stale data; the reason is logged once per stretch."""
    if state.get("quiet") != why:
        print(f"budget-governor: {why}; no advice", flush=True)
        write_json(DIR / "state.json", {**state, "quiet": why, "ts": int(now)})
    return None


def five_back(usage, now, was):
    """True while the 5h window is live: the newest sample's reset is in the future. Alarm on the rise."""
    r = db_rows(usage, "select five_hour_resets_at from samples "
                "where five_hour_resets_at is not null order by ts desc limit 1")
    back = bool(r) and r[0][0] > now
    if back and not was:
        alarm(f"5h window is back, resets {r[0][0]}; pacing ignores it", "usage-limit")
    return back


def once(now=None):
    now = now or time.time()
    cfg, tgt = load_cfg(), load_target()
    state = read_json(DIR / "state.json", {})
    usage = SERVICES / "usage-db/usage.sqlite"
    rows = db_rows(
        usage,
        "select ts, max(model), max(seven_day_used) from samples "
        "where ts >= ? and seven_day_used is not null group by ts order by ts",
        (int(now - 86400),),
    )
    if not rows:
        print("budget-governor: no usage samples; idle", flush=True)
        return None
    if now - rows[-1][0] > STALE:
        return quiet(state, now, "usage data is stale")
    new_deadline, rolled = roll_window(tgt["deadline"], now, rows[-1][0])
    if new_deadline is None:
        return quiet(state, now, "the window ended and no newer usage data")
    if rolled:
        tgt["deadline"] = new_deadline
        write_json(DIR / "target.json", {**read_json(DIR / "target.json", {}), "deadline": new_deadline})
        state = {**state, "origin": None, "integral": 0.0}
    samples = [(r[0], r[2]) for r in rows]
    used = rows[-1][2]
    by_container = count_agents()
    agents = sum(by_container.values())
    history = [h for h in state.get("history", []) if h[0] >= now - 3 * 3600] + [[int(now), agents]]
    origin = state.get("origin") or {"ts": now, "pct": used}
    deadline = parse_ts(tgt["deadline"])
    target = setpoint(now, origin["ts"], origin["pct"], deadline, tgt["end_pct"], tgt["shape"])
    rate, base, source = estimate_rate(
        samples, history, now, cfg, state.get("rate"), state.get("base_rate", 0.0)
    )
    rates = {"all": round(rate, 4)}
    model = mix(rates, tgt.get("fable_left_pct"))
    dt_h = min((now - state["ts"]) / 3600, 1.0) if state.get("ts") else 0.0
    disk = shutil.disk_usage(SERVICES).free / 1e9
    inp = {
        "used": used, "target": target, "hours_left": (deadline - now) / 3600,
        "end_pct": tgt["end_pct"], "rate": rate, "agents": agents,
        "disk_gb": disk, "gaming": gaming(), "integral": state.get("integral", 0.0), "dt_h": dt_h,
        "base": base,
    }
    a, integral = advise(inp, cfg)
    text = advice_text(a, used < target, model, tgt["deadline"])
    if a["slots"] > 0:
        text += f"; in {min(by_container, key=by_container.get) if by_container else 'manager'}"
    elif a["slots"] < 0:
        text += f"; from {max(by_container, key=by_container.get)}"
    out = {
        "ts": int(now), "origin": origin, "integral": integral, "target_used": round(target, 2),
        "actual_used": used, "agents": agents, "by_container": by_container,
        "rate_per_agent": rates, "rate": rate, "base_rate": base, "rate_source": source,
        "history": history,
        "model_mix": model, "reason": text, "advice": text, **a,
    }
    q = queue_open() if a["slots"] > 0 else None
    out["queue_open"] = q
    low = q is not None and q < cfg["queue_min"]
    out["queue_low"] = low
    top = queue_top() if a["slots"] > 0 else None
    out["advice_key"] = advice_key(a, model, top)
    if top:
        text += f"; {next_text(top)}"
        out["reason"] = out["advice"] = text
    out["next"] = top and {"id": top["id"], "title": top["title"]}
    # only an action wakes the manager: free slots with a startable entry, or too many agents;
    # steady, a hold, or slots with nothing to start stay in state.json
    if out["advice_key"] != state.get("advice_key") and ((a["slots"] > 0 and top) or a["slots"] < 0):
        alarm(launch_alarm(text, top) if top else text)
    if low and not state.get("queue_low"):
        alarm(f"queue low ({q} open burn/next items; advice {text})")
    out["five_back"] = five_back(usage, now, state.get("five_back"))
    write_json(DIR / "state.json", out)
    record_tick(usage, out, deadline, tgt["end_pct"])
    return out


GO_INTERVAL = int(os.environ.get("BUDGET_GO_INTERVAL", "20"))
QUIET_MIN = int(os.environ.get("BUDGET_QUEUE_QUIET_MIN", "10")) * 60


def idle_check(now=None):
    """One `queue-empty` alarm when the manager's running agents drop from some to none, the user
    has not written for QUIET_MIN and `tracker next` has a startable entry; the next running agent
    re-arms it."""
    now = now or time.time()
    n = link_agents().get("manager", 0)
    was = read_json(DIR / "idle.json", {}).get("running", 0)
    if n != was:
        write_json(DIR / "idle.json", {"running": n})
    if n or not was:
        return
    try:
        quiet = now - (SERVICES / "cal/log.jsonl").stat().st_mtime > QUIET_MIN
    except OSError:
        quiet = True
    top = quiet and queue_top()
    if top:
        alarm(launch_alarm(f"no agents running; {next_text(top)}", top), "queue-empty")


def go_check():
    """A queued agent the user marked go-now (S on the board) alarms at once, slots or not, once."""
    top = queue_top()
    sent = read_json(DIR / "go.json", {}).get("sent")
    if go_pending(top, sent):
        alarm(launch_alarm(f"go now ({next_text(top)}; the user asked for it)", top))
        write_json(DIR / "go.json", {"sent": top["id"]})
    elif not (top and top.get("go") is True) and sent is not None:
        write_json(DIR / "go.json", {})


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "loop"
    DIR.mkdir(parents=True, exist_ok=True)
    if cmd == "once":
        print(json.dumps(once(), indent=1))
        return
    due = 0.0
    while True:
        try:
            if time.time() >= due:
                due = time.time() + INTERVAL
                once()
            go_check()
            idle_check()
        except Exception as e:  # one bad pass must not end the timer
            print(f"budget-governor: pass failed: {e!r}", file=sys.stderr, flush=True)
        time.sleep(min(GO_INTERVAL, INTERVAL))


if __name__ == "__main__":
    main()
