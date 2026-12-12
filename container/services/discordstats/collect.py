#!/usr/bin/env python3
"""Collect the Discord cleanroom's outcomes and response times into discord.sqlite, for Grafana
(the graphs service).

  collect.py once   one pass
  collect.py loop   a pass every EVERY seconds

Tables (ts is epoch seconds; no text, drafts, author or channel ids, or verdicts are copied):
  audit(at, ts, event, who)  one row per line of discord-cleanroom/audit.jsonl; who is the author
      as a keyed hash (key in discord.key beside the db), for counting unique visitors; at is the line's own
      timestamp string, so a re-read, a rotated or a truncated file never duplicates or drops a row
  done(at, ts, outcome, kind, took, since)  the "cleanroom: done" lines of ping-groups' log; kind is
      chime or mention (from the trigger), took and since_message are seconds
Rows are only added, never deleted, so history survives a rotation of either file.
"""

import hmac
import json
import os
import re
import secrets
import sqlite3
import sys
import time
from datetime import datetime
from pathlib import Path

SERVICES = Path.home() / "claude/.services"
DB = Path(os.environ.get("DISCORDSTATS_DB", SERVICES / "discordstats/discord.sqlite"))
AUDIT = Path(os.environ.get("DISCORD_AUDIT", SERVICES / "discord-cleanroom/audit.jsonl"))
LOG = Path(os.environ.get("DISCORD_LOG", SERVICES / "ping-groups/log"))
EVERY = 60
SCHEMA = """
create table if not exists audit (at text, ts integer, event text, who text, primary key (at, event));
create table if not exists done (at text primary key, ts integer, outcome text, kind text, took real, since real);
"""
UNITS = {"h": 3600, "m": 60, "s": 1, "ms": 1e-3, "us": 1e-6, "µs": 1e-6, "ns": 1e-9}
PART = re.compile(r"([\d.]+)(ms|us|µs|ns|h|m|s)")


def epoch(s):
    """Epoch seconds of an ISO time with a nanosecond fraction and an offset."""
    return int(datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", s)).timestamp())


def seconds(d):
    """Seconds of a Go duration like 1m2.5s or 850ms."""
    return sum(float(n) * UNITS[u] for n, u in PART.findall(d))


def lines(path, needle=""):
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return
    for line in text.splitlines():
        if needle in line:
            try:
                yield json.loads(line)
            except ValueError:
                continue


def once():
    DB.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(DB, timeout=10)
    try:
        con.executescript(SCHEMA)
        keyfile = DB.with_suffix(".key")
        if not keyfile.exists():
            keyfile.write_text(secrets.token_hex(16))
        key = keyfile.read_text().strip().encode()
        for r in lines(AUDIT):
            try:
                who = r.get("author") and hmac.new(key, str(r["author"]).encode(), "sha256").hexdigest()[:16]
                con.execute("insert or ignore into audit values (?,?,?,?)", (r["ts"], epoch(r["ts"]), r["event"], who))
            except (KeyError, ValueError, TypeError):
                continue
        for r in lines(LOG, "cleanroom: done"):
            try:
                if r["msg"] != "cleanroom: done":
                    continue
                kind = "chime" if "chime" in r["trigger"] else "mention"
                con.execute("insert or ignore into done values (?,?,?,?,?,?)",
                            (r["time"], epoch(r["time"]), r["outcome"], kind, seconds(r["took"]),
                             seconds(r.get("since_message", ""))))
            except (KeyError, ValueError, TypeError):
                continue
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
                print(f"discordstats: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
            time.sleep(EVERY)
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
