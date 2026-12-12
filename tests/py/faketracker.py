#!/usr/bin/env python3
"""A stand-in for the tracker CLI on PATH: its entries are a JSON list in $FAKE_TRACKER_DB, every
call is logged to $FAKE_TRACKER_DB.log. Only what claude-mechanic-request uses: list, show, add,
set, state, note."""

import json
import os
import sys

DB = os.environ["FAKE_TRACKER_DB"]
DONE = ("DONE", "DROP")


def load():
    try:
        with open(DB) as f:
            return json.load(f)
    except FileNotFoundError:
        return []


def entry(rows, tid):
    return next(e for e in rows if e["id"] == int(tid))


def main(args):
    with open(DB + ".log", "a") as f:
        f.write(json.dumps(args) + "\n")
    rows = load()
    verb, rest = args[0], args[1:]
    kw = dict(zip(rest[::2], rest[1::2]))
    if verb == "list":
        state = kw.get("state", "open")
        out = [e for e in rows
               if (state == "all" or (state == "open" and e["state"] not in DONE) or e["state"] == state.upper())
               and ("id" not in kw or e["id"] == int(kw["id"]))]
        print(json.dumps([{k: v for k, v in e.items() if k not in ("body", "notes")} for e in out]))
        return 0
    if verb == "show":
        print(json.dumps(entry(rows, rest[0])))
        return 0
    if verb == "add":
        tid = max([e["id"] for e in rows] or [0]) + 1
        rows.append({"id": tid, "state": "TODO", "priority": kw.get("prio", "").upper() or None,
                     "title": kw["title"], "repo": kw["repo"], "owner": None, "queue": None,
                     "order": None, "body": kw.get("body", ""), "notes": []})
    elif verb == "set":
        entry(rows, rest[0])[rest[1].lower()] = rest[2]
    elif verb == "state":
        e = entry(rows, rest[0])
        e["state"] = rest[1].upper()
        e["order"] = (max([x["order"] or 0 for x in rows]) + 1) if e["state"] == "NEXT" else None
        tid = e["id"]
    elif verb == "note":
        entry(rows, rest[0])["notes"].insert(0, rest[1])
    else:
        print(f"tracker: no verb {verb}", file=sys.stderr)
        return 1
    with open(DB, "w") as f:
        json.dump(rows, f)
    print(tid if verb in ("add", "state") else rest[0])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
