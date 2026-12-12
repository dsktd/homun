#!/usr/bin/env python3
"""Collect how agents improve the system, and the usage forecast, into agents.sqlite, for Grafana
(the graphs service).

  collect.py once   one pass
  collect.py loop   a pass every EVERY seconds

Tables (times are epoch seconds):
  commits(hash, ts, added, removed, fixes, node, stream)  main of the launcher checkout, whole history
  errors(id, source, first, last, count, resolved, commit, commit_ts)  errwatch signatures, kept after
      errwatch drops them; lines are not copied (they may carry anything)
  error_states(ts, state, n)  open|quiet|resolved|reopened as errwatch's reader defines them, per pass
  runs(agent, kind, start, end, status)  tasks/links.jsonl
  issues(id, state, created, closed)  `tracker list`
  stalls(ts, agent, waiting)  agent-stall alarms, from errwatch's log
  queue(entry, submitted, done, state, node)  merge-queue spool entries, kept after the spool drops them
  forecast(window, method, used, resets_at, rate, at_reset, runs_out, runs_out_text, at)  the budget
      windows 7d and 5h of usage.sqlite, projected to their reset at the burn rate (points an hour) of
      each method: 3h, 24h, and for 7d `profile` (the last 7 days by hour of day, so quiet nights count)
  forecast_series(window, series, ts, hours, used)  the lines of those: `used` so far in the window
      and one projection per method; hours counts from the window's start
  usage_days(day, five_hour, seven_day)  points used per day of the last 14, day = its midnight in ZONE
Every table but error_states and the kept ones is rebuilt each pass, so the history backfills itself.
"""

import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

HOME = Path.home()
SERVICES = HOME / "claude/.services"
def launcher():
    """The launcher's tree: the tools checkout, else its read-only mount ($NEOMOON_LAUNCHER) on a
    fresh install. The rule of Emacs's `neomoon-launcher-dir'."""
    co = Path(os.environ.get("NEOMOON_REPO") or os.environ.get("HOMUN_REPO") or HOME / "claude/_tools/homun")
    return co if co.is_dir() else Path(os.environ.get("NEOMOON_LAUNCHER") or "/opt/homun-launcher")


REPO = launcher()
DB = Path(os.environ.get("AGENTSTATS_DB", SERVICES / "agentstats/agents.sqlite"))
USAGE_DB = Path(os.environ.get("USAGE_DB", SERVICES / "usage-db/usage.sqlite"))
EVERY = 300
ZONE = ZoneInfo("America/New_York")
# window: (its used and reset columns' place in forecast()'s rows, seconds, methods)
WINDOWS = {"7d": (3, 7 * 86400, ("3h", "24h", "profile")), "5h": (1, 5 * 3600, ("3h", "24h"))}
LOOKBACK = {"3h": 3, "24h": 24}  # hours
FIXES = re.compile(r"^fixes-error: ([0-9a-f]{6})\s*$", re.M)
STALL = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d) agent (\S+) \(.*\): (waiting|no transcript)")
OPEN, REOPEN = 6 * 3600, 300  # errwatch's: open while seen within 6 h; reopened when seen 5 min after the fix

SCHEMA = """
create table if not exists commits (hash text primary key, ts integer, added integer, removed integer, fixes integer, node text, stream text);
create table if not exists errors (id text primary key, source text, first integer, last integer, count integer, resolved integer, "commit" text, commit_ts integer);
create table if not exists error_states (ts integer, state text, n integer);
create table if not exists runs (agent text primary key, kind text, start integer, "end" integer, status text);
create table if not exists issues (id integer primary key, state text, created integer, closed integer);
create table if not exists stalls (ts integer, agent text, waiting integer, primary key (ts, agent));
create table if not exists queue (entry text primary key, submitted integer, done integer, state text, node text);
create table if not exists forecast (window text, method text, used real, resets_at integer, rate real, at_reset real, runs_out integer, runs_out_text text, at integer, primary key (window, method));
create table if not exists forecast_series (window text, series text, ts integer, hours real, used real);
create table if not exists usage_days (day integer primary key, five_hour real, seven_day real);
"""


def tree_nodes():
    """Full commit hash -> (task node, its top stream) from the work tree runs."""
    out = {}
    for f in (SERVICES / "worktree/tree").glob("*.json"):
        try:
            nodes = {n["id"]: n for n in json.loads(f.read_text())["nodes"]}
        except (OSError, ValueError, KeyError):
            continue
        for n in nodes.values():
            s = n
            while s.get("parent") and nodes.get(s["parent"], {}).get("kind") not in (None, "root"):
                s = nodes[s["parent"]]
            for c in n.get("commits", []):
                out[c] = (f"{f.stem}/{n['id']}", f"{f.stem}/{s['id']}")
    return out


def commits():
    p = subprocess.run(["git", "-C", str(REPO), "log", "main", "--numstat", "--format=%x1e%H %ct%n%B%x1f"],
                       capture_output=True, text=True, check=False)
    nodes = tree_nodes()
    for rec in p.stdout.split("\x1e")[1:]:
        head, _, rest = rec.partition("\n")
        h, ts = head.split()
        body, _, stat = rest.partition("\x1f")
        add = rem = 0
        for line in stat.splitlines():
            parts = line.split("\t")
            if len(parts) == 3 and parts[0].isdigit():
                add, rem = add + int(parts[0]), rem + int(parts[1])
        node, stream = nodes.get(h, (None, None))
        yield h, int(ts), add, rem, len(FIXES.findall(body)), node, stream


def errors(con, now):
    try:
        st = json.loads((SERVICES / "errwatch/state.json").read_text())
    except (OSError, ValueError):
        return
    resolved = st.get("resolved", {})
    for e in st.get("seen", {}).values():
        if e.get("warning") or "id" not in e:
            continue
        r = resolved.get(e["id"], {})
        con.execute("insert or replace into errors values (?,?,?,?,?,?,?,?)",
                    (e["id"], e["source"], int(e["first"]), int(e["last"]), e.get("count", 1),
                     int(r["at"]) if r else None, r.get("commit"), None))
    for ident, r in resolved.items():  # a fix of a signature errwatch no longer keeps
        con.execute("update errors set resolved=?, \"commit\"=? where id=?", (int(r["at"]), r["commit"], ident))
    con.execute("update errors set commit_ts=(select ts from commits where hash like errors.\"commit\" || '%')"
                " where \"commit\" is not null")
    counts = dict.fromkeys(("open", "quiet", "resolved", "reopened"), 0)
    for last, fix in con.execute("select last, resolved from errors where last > ?", (now - 30 * 86400,)):
        if fix is not None and last > fix + REOPEN:
            counts["reopened"] += 1
        elif fix is not None:
            counts["resolved"] += 1
        else:
            counts["open" if now - last < OPEN else "quiet"] += 1
    con.executemany("insert into error_states values (?,?,?)", [(int(now), k, v) for k, v in counts.items()])


def runs():
    try:
        lines = (SERVICES / "tasks/links.jsonl").read_text().splitlines()
    except OSError:
        return
    for line in lines:
        try:
            r = json.loads(line)
            yield r["agent"], r.get("kind"), int(r["start"]), int(r["end"]) if r.get("end") else None, r.get("status")
        except (ValueError, KeyError, TypeError):
            continue


def org_time(s):
    m = s and re.match(r"\[(\d{4}-\d\d-\d\d) \w+ (\d\d:\d\d)\]", s)
    return int(datetime.strptime(" ".join(m.groups()), "%Y-%m-%d %H:%M").timestamp()) if m else None


def issues():
    p = subprocess.run(["tracker", "list"], capture_output=True, text=True, check=False)
    try:
        items = json.loads(p.stdout)
    except ValueError:
        return
    for i in items:
        yield i["id"], i["state"], org_time(i.get("created")), org_time(i.get("closed"))


def stalls():
    try:
        text = (SERVICES / "errwatch/log").read_text(errors="replace")
    except OSError:
        return
    for line in text.splitlines():
        if m := STALL.match(line):
            yield int(datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%S").timestamp()), m[2], int(m[3] == "waiting")


def queue():
    # the old directory until the launcher moves it (lib/migrate.nu)
    spool = next((p for p in (SERVICES / "neomoon/merge-queue", SERVICES / "homun/merge-queue") if p.exists()), None)
    for f in spool.glob("*.json") if spool else ():
        try:
            e = json.loads(f.read_text())
            yield f.stem, int(e["submitted"]), int(e["done"]) if e.get("done") else None, e["state"], e.get("node")
        except (OSError, ValueError, KeyError):
            continue


def climb(rows):
    """[(ts, used, reset, rise)] of (ts, used, reset) samples in time order: used is the running
    maximum within a window (the status line of an older session shows a stale lower value, or an
    ended window), and a later reset starts a new window."""
    out, win, top = [], 0, 0.0
    for ts, used, reset in rows:
        if used is None or reset is None or reset < win:
            continue
        if reset > win:
            win, top = reset, 0.0 if out else used  # the first sample has no known rise
        rise = max(0.0, used - top)
        top += rise
        out.append((ts, top, win, rise))
    return out


def project(used, now, reset, rate_at):
    """[(ts, used)] from now to the reset, an hour a step, at rate_at(ts) points an hour; and when
    it crosses 100, or None."""
    pts, out, t = [(now, used)], now if used >= 100 else None, now
    while t < reset:
        step = min(reset, (t // 3600 + 1) * 3600) - t
        nxt = used + rate_at(t) * step / 3600
        if out is None and nxt >= 100:
            out = int(t + step * (100 - used) / (nxt - used))
        t, used = t + step, nxt
        pts.append((t, used))
    return pts, out


def forecast(con, now):
    """Rebuild forecast, forecast_series and usage_days from usage.sqlite; a missing one keeps them."""
    now = int(now)
    try:
        src = sqlite3.connect(f"file:{USAGE_DB}?mode=ro", uri=True, timeout=10)
    except sqlite3.Error:
        return
    try:
        rows = src.execute("select ts, five_hour_used, five_hour_resets_at, seven_day_used, seven_day_resets_at"
                           " from samples where ts between ? and ? order by ts, rowid", (now - 15 * 86400, now)).fetchall()
    except sqlite3.Error:
        return
    finally:
        src.close()
    for table in ("forecast", "forecast_series", "usage_days"):
        con.execute(f"delete from {table}")
    today = datetime.fromtimestamp(now, ZONE).date()
    days = {today - timedelta(days=i): {} for i in range(14)}
    for window, (col, length, methods) in WINDOWS.items():
        seen = climb((r[0], r[col], r[col + 1]) for r in rows)
        for ts, _, _, rise in seen:
            if (day := datetime.fromtimestamp(ts, ZONE).date()) in days:
                days[day][window] = days[day].get(window, 0.0) + rise
        if not seen or seen[-1][2] <= now:
            continue  # no sample since the reset: nothing to project
        used, reset = seen[-1][1], seen[-1][2]
        line = []
        for ts, u, win, _ in seen:  # the window so far: a point per change, and one every 10 minutes
            if win == reset and (not line or u != line[-1][1] or ts - line[-1][0] >= 600):
                line.append((ts, u))
        series = {"used": line + [(now, used)]}
        by_hour = [0.0] * 24
        for ts, _, _, rise in seen:
            if ts >= now - 7 * 86400:
                by_hour[ts // 3600 % 24] += rise / 7
        for method in methods:
            if method == "profile":
                def rate_at(t):
                    return by_hour[t // 3600 % 24]
            else:
                flat = sum(s[3] for s in seen if s[0] >= now - LOOKBACK[method] * 3600) / LOOKBACK[method]

                def rate_at(_, flat=flat):
                    return flat
            series[method], out = project(used, now, reset, rate_at)
            at_reset = series[method][-1][1]
            text = datetime.fromtimestamp(out, ZONE).strftime("%a %H:%M") if out else "lasts to reset"
            con.execute("insert into forecast values (?,?,?,?,?,?,?,?,?)",
                        (window, method, used, reset, (at_reset - used) * 3600 / (reset - now), at_reset, out, text, now))
        con.executemany("insert into forecast_series values (?,?,?,?,?)",
                        [(window, name, ts, (ts - reset + length) / 3600, u) for name, pts in series.items() for ts, u in pts])
    con.executemany("insert into usage_days values (?,?,?)",
                    [(int(datetime(d.year, d.month, d.day, tzinfo=ZONE).timestamp()), v.get("5h", 0.0), v.get("7d", 0.0))
                     for d, v in days.items()])


def once(now=None):
    now = now or time.time()
    DB.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(DB, timeout=10)
    try:
        con.executescript(SCHEMA)
        for table, rows, n in (("commits", commits(), 7), ("runs", runs(), 5), ("issues", issues(), 4)):
            rows = list(rows)
            if rows:  # a failing source keeps the last good copy
                con.execute(f"delete from {table}")
                con.executemany(f"insert or replace into {table} values ({','.join('?' * n)})", rows)
        con.executemany("insert or ignore into stalls values (?,?,?)", stalls())
        con.executemany("insert or replace into queue values (?,?,?,?,?)", queue())
        errors(con, now)
        forecast(con, now)
        con.execute("delete from error_states where ts < ?", (now - 90 * 86400,))
        con.commit()
    finally:
        con.close()


def main(argv):
    if argv[1:] == ["once"]:
        once()
    elif argv[1:] == ["loop"]:
        while True:
            try:
                once()
            except Exception as e:  # a bad pass is logged; the next one tries again
                print(f"agentstats: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
            time.sleep(EVERY)
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
