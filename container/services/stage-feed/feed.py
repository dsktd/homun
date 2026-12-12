#!/usr/bin/env python3
"""stage-feed: numbers for the scene widgets, published on the bus to `stage` as stage topics.

Every TICK seconds it reads the newest usage sample, the subagent transcripts of the main
session's project, the build progress records and the budget governor's state, maps them to
topics and sends only those whose value changed, as bus messages to `stage` (topic, JSON value):

    stage.usage.7d, stage.usage.5h      fraction of the limit used (0..1); 5h only while its window is live
    stage.agents.running                how many subagents run
    stage.agents.list                   [{id, title, model, elapsed, step}], newest first, elapsed in
                                        whole minutes (s), cut to the bus's 500 bytes
    stage.agent.<id>.p                  0..1, the agent's current build (one under its cwd), if any
    stage.builds.<id>.p                 0..1, done of total of a running build (1 once it is done)
    stage.budget.target, .actual        fraction of the 7d limit the governor aims at / sees used
    stage.budget.slots, .agents, .target_agents   the governor's advice and counts
    stage.usage.7d_days                 the 7d used at each day's peak, the last 8 days, oldest first
    stage.budget.advice                the governor's last advice, one line of text
    stage.budget.ontrack               {projected, by, exhausted_at, runs_out, verdict}: the 7d used
                                       plus the forecast's 24 h rate times the hours to the governor's
                                       deadline (target.json), against its end_pct; `by` is the
                                       deadline as "Sat 20:00"; verdict is "on track" (90-110% of
                                       end_pct), "under", or "too fast" (over 110%, or end_pct hit
                                       more than 6 h before the deadline, then `runs_out` is set)

    feed.py loop | once [print]
"""

import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.request
from datetime import datetime
from pathlib import Path

HOME = Path.home()
SERVICES = HOME / "claude/.services"
USAGE_DB = SERVICES / "usage-db/usage.sqlite"
BUDGET = SERVICES / "budget-governor/state.json"
TARGET = SERVICES / "budget-governor/target.json"
PROGRESS = SERVICES / "buildlog/progress"
PROJECT = HOME / ".claude/projects" / str(HOME / "claude").replace("/", "-")
FORECAST = "http://127.0.0.1:8420/forecast.json"
TICK = 5
EARLY = 6 * 3600  # hitting the goal this long before the deadline is too fast
QUIET_AFTER = 600  # a subagent whose transcript is quiet this long is gone (the board's rule)
BUILD_LINGER = 60  # a finished build still publishes its last value this long
TAIL = 65536
MSG_MAX = 500  # the bus keeps the first 500 bytes of a message
TITLE_MAX = 40
TOPIC_ID = re.compile(r"[^A-Za-z0-9_-]")


def frac(pct):
    """A percentage as a fraction rounded to 3 places, or None."""
    return None if pct is None else round(max(0.0, min(100.0, float(pct))) / 100, 3)


def usage_topics(seven_day, five_hour):
    out = {"stage.usage.7d": frac(seven_day), "stage.usage.5h": frac(five_hour)}
    return {k: v for k, v in out.items() if v is not None}


def budget_topics(state):
    out = {"stage.budget.target": frac(state.get("target_used")),
           "stage.budget.actual": frac(state.get("actual_used"))}
    for key in ("slots", "agents", "target_agents"):
        if isinstance(state.get(key), (int, float)):
            out[f"stage.budget.{key}"] = state[key]
    if isinstance(state.get("advice"), str):
        out["stage.budget.advice"] = state["advice"][:200]
    return {k: v for k, v in out.items() if v is not None}


def topic_id(s):
    """S safe as one dotted topic segment."""
    return TOPIC_ID.sub("_", s)


def build_fraction(rec):
    if rec.get("state") == "done":
        return 1.0
    total, done = rec.get("total"), rec.get("done") or 0
    if not total:
        return None
    return round(min(1.0, done / total), 3)


def live_builds(recs, now):
    """The records of builds running, or finished under BUILD_LINGER seconds ago."""
    return [r for r in recs if r.get("id") and (
        r.get("state") == "running" or now - (r.get("updated") or 0) < BUILD_LINGER)]


def build_topics(builds):
    out = {}
    for r in builds:
        p = build_fraction(r)
        if p is not None:
            out[f"stage.builds.{topic_id(r['id'])}.p"] = p
    return out


def fit(rows, limit=MSG_MAX):
    """The first ROWS whose JSON fits in LIMIT bytes (the bus cuts a message there)."""
    while rows and len(json.dumps(rows)) > limit:
        rows = rows[:-1]
    return rows


def agents_topics(agents, now):
    rows = [{"id": a["id"], "title": a["title"][:TITLE_MAX], "model": a["model"],
             "elapsed": int(max(0, now - a["started"]) // 60 * 60), "step": a["step"]}
            for a in sorted(agents, key=lambda a: a["started"], reverse=True)]
    return {"stage.agents.running": len(rows), "stage.agents.list": fit(rows)}


def agent_progress(agents, builds):
    """stage.agent.<id>.p from the running build whose cwd is under the agent's cwd."""
    out = {}
    for a in agents:
        cwd = a.get("cwd")
        if not cwd:
            continue
        for r in builds:
            p = build_fraction(r)
            bc = r.get("cwd") or ""
            if r.get("state") == "running" and p is not None and (bc == cwd or bc.startswith(cwd.rstrip("/") + "/")):
                out[f"stage.agent.{topic_id(a['id'])}.p"] = p
                break
    return out


def transcript_tail(lines):
    """(cwd, step) from the last lines of a transcript: the last cwd and the last tool called."""
    cwd = step = None
    for line in reversed(lines):
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        cwd = cwd or rec.get("cwd")
        if step is None and rec.get("type") == "assistant":
            content = (rec.get("message") or {}).get("content")
            if isinstance(content, list):
                names = [c.get("name") for c in content if isinstance(c, dict) and c.get("type") == "tool_use"]
                step = names[-1] if names else None
        if cwd and step:
            break
    return cwd, step


def changed(prev, new):
    """The topics of NEW whose value differs from PREV."""
    return {k: v for k, v in new.items() if prev.get(k, object()) != v}


def ontrack_topics(forecast, target, now):
    """The 7d projection to the governor's deadline against its end_pct, or {}.

    The rate is the forecast's 24 h average: steadier than its 3 h rate, and the governor's own
    rate is per agent, not a total."""
    week = forecast.get("seven_day") if isinstance(forecast, dict) else None
    try:
        used, rate = float(week["used"]), float(week["last_24h_per_hour"])
        end = float(target["end_pct"])
        deadline = datetime.fromisoformat(target["deadline"])
        if deadline.tzinfo is None or end <= 0:
            return {}
    except (TypeError, KeyError, ValueError):
        return {}
    left = max(0.0, (deadline.timestamp() - now) / 3600)
    proj = used + rate * left
    out = now + (end - used) / rate * 3600 if rate > 0 and used < end else None
    early = out is not None and deadline.timestamp() - out > EARLY and out > now
    verdict = "too fast" if early or proj > 1.1 * end else "under" if proj < 0.9 * end else "on track"
    return {"stage.budget.ontrack": {
        "projected": round(proj), "by": deadline.strftime("%a %H:%M"), "verdict": verdict,
        "exhausted_at": round(out) if early else None,
        "runs_out": datetime.fromtimestamp(out, deadline.tzinfo).strftime("%a %H:%M") if early else None}}


# --- reading ---------------------------------------------------------------------------------------

def read_usage():
    try:
        with sqlite3.connect(f"file:{USAGE_DB}?mode=ro", uri=True, timeout=2) as db:
            row = db.execute("select seven_day_used, case when five_hour_resets_at > strftime('%s','now') "
                             "then five_hour_used end from samples "
                             "where seven_day_used is not null order by ts desc limit 1").fetchone()
            days = db.execute("select max(seven_day_used) from samples where seven_day_used is not null "
                              "and ts > strftime('%s','now') - 8*86400 "
                              "group by date(ts, 'unixepoch') order by date(ts, 'unixepoch')").fetchall()
    except sqlite3.Error:
        return {}
    return {**usage_topics(*row), **days_topic([d for (d,) in days])} if row else {}


def days_topic(days):
    """The 7d used at each day's peak, oldest first, as fractions."""
    return {"stage.usage.7d_days": [frac(d) for d in days]} if days else {}


def read_forecast():
    try:
        with urllib.request.urlopen(FORECAST, timeout=2) as r:
            forecast = json.load(r)
        return ontrack_topics(forecast, read_json(TARGET), time.time())
    except (OSError, ValueError):
        return {}


def read_json(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def read_tail(path):
    try:
        with path.open("rb") as f:
            f.seek(max(0, f.seek(0, 2) - TAIL))
            return f.read().decode("utf-8", "replace").splitlines()[1:]
    except OSError:
        return []


def read_agents(now):
    agents = []
    for meta in PROJECT.glob("*/subagents/agent-*.meta.json"):
        log = meta.with_name(meta.name.removesuffix(".meta.json") + ".jsonl")
        try:
            if now - log.stat().st_mtime >= QUIET_AFTER:
                continue
            started = meta.stat().st_mtime
        except OSError:
            continue
        m = read_json(meta)
        if not isinstance(m, dict) or m.get("finished"):
            continue
        cwd, step = transcript_tail(read_tail(log))
        agents.append({"id": log.stem.removeprefix("agent-"), "title": m.get("description") or "",
                       "model": m.get("pickedEffortModel") or m.get("model") or "",
                       "started": started, "step": step, "cwd": cwd})
    return agents


def read_builds(now):
    recs = [read_json(p) for p in PROGRESS.glob("*.json")]
    return live_builds([r for r in recs if isinstance(r, dict)], now)


def collect(now):
    agents, builds = read_agents(now), read_builds(now)
    budget = read_json(BUDGET)
    return {**read_usage(), **read_forecast(), **(budget_topics(budget) if isinstance(budget, dict) else {}),
            **agents_topics(agents, now), **build_topics(builds), **agent_progress(agents, builds)}


def send(topic, value):
    try:
        subprocess.run(["homun-msg", "send", "stage", topic, json.dumps(value)], capture_output=True,
                       timeout=10, check=False)
    except (OSError, subprocess.SubprocessError) as e:
        print(f"send {topic}: {e}", file=sys.stderr, flush=True)


def main(argv):
    mode = argv[1] if len(argv) > 1 else "loop"
    if mode == "once":
        topics = collect(time.time())
        if argv[2:] == ["print"]:
            print(json.dumps(topics, indent=1))
        else:
            for k, v in topics.items():
                send(k, v)
        return 0
    if mode != "loop":
        print(__doc__, file=sys.stderr)
        return 2
    last = {}
    while True:
        topics = collect(time.time())
        for k, v in changed(last, topics).items():
            send(k, v)
        last = topics
        time.sleep(TICK)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
