"""Shared by the checker and notifier scripts in bin/: the run record, the alarm, the registry loader, the finding ids
and the metrics store.

Stdlib only. Each checker passes its role name; nothing else differs between them.

As a command, `neomoon_findings.py metric <name> <value> [<key>=<value> ...]` (the `neomoon-metric` shim) records one metric.
"""

import hashlib
import importlib.machinery
import importlib.util
import json
import os
import re
import sqlite3
import subprocess
import sys
import time

MB = 1024 * 1024


def services_dir():
    return os.environ.get("CLAUDE_SERVICES_DIR") or os.path.expanduser(
        "~/claude/.services"
    )


def bus_send(to, alarm, msg):
    """The alarm into the bus inbox of `to`; a failure is one stderr line, never fatal."""
    try:
        subprocess.run(
            ["homun-msg", "send", to, alarm, msg],
            check=True,
            capture_output=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError) as e:
        print(f"homun-msg send {to} {alarm} failed: {e}", file=sys.stderr)


def notify(role, count):
    state = os.environ.get("SCHEDULER_DIR") or os.path.join(services_dir(), "scheduler")
    os.makedirs(state, exist_ok=True)
    msg = f"{role}: {count} findings; run bin/claude-{role}"
    with open(os.path.join(state, "events"), "a") as f:
        f.write(json.dumps({"alarm": role, "msg": msg, "bus": True}) + "\n")
    bus_send("manager", role, msg)  # events line: one release more


def load_registry(bin_dir):
    """The claude-registry script of `bin_dir`, loaded as a module."""
    path = os.path.join(bin_dir, "claude-registry")
    loader = importlib.machinery.SourceFileLoader("claude_registry", path)
    module = importlib.util.module_from_spec(
        importlib.util.spec_from_loader(loader.name, loader)
    )
    loader.exec_module(module)
    return module


def run_source(argv, extra=()):
    """Value of --source (cron|manual|test, plus `extra`); manual when absent."""
    if "--source" not in argv:
        return "manual"
    i = argv.index("--source")
    value = argv[i + 1] if i + 1 < len(argv) else ""
    allowed = ("cron", "manual", "test", *extra)
    if value not in allowed:
        raise SystemExit(f"--source must be one of {', '.join(allowed)}")
    return value


def finding_id(role, line):
    """Stable id of a finding: a hash of the role and its `check: message` line."""
    return hashlib.sha1(f"{role}|{re.sub(r'\d+', '#', line)}".encode()).hexdigest()[:10]


def record_run(role, path, findings, checks, source):
    """Append one run row to the jsonl at `path`; keep the last 2000 rows once it passes 1 MB."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    row = {
        "ts": int(time.time()),
        "findings": len(findings),
        "checks": checks,
        "ids": [finding_id(role, x) for x in findings],
        "source": source,
    }
    with open(path, "a") as f:
        f.write(json.dumps(row) + "\n")
    if os.path.getsize(path) > MB:
        with open(path) as f:
            keep = f.readlines()[-2000:]
        with open(path, "w") as f:
            f.writelines(keep)


METRICS_SCHEMA = """
create table if not exists metrics (ts integer, name text, labels text, value real);
create index if not exists metrics_name_ts on metrics (name, ts);
"""
_metrics_failed = False


def metrics_db():
    return os.environ.get("NEOMOON_METRICS_DB") or os.path.join(services_dir(), "metrics", "metrics.sqlite")


def record(rows, ts=None, keep_days=90):
    """Append (name, value, labels) ROWS to metrics.sqlite, the one store Grafana's metrics datasource reads;
    rows of a name older than KEEP_DAYS go. Never raises: a failure is one stderr line per process."""
    global _metrics_failed
    ts = int(ts or time.time())
    try:
        rows = [(ts, n, json.dumps(labels or {}, sort_keys=True), float(v)) for n, v, labels in rows if v is not None]
        os.makedirs(os.path.dirname(metrics_db()), exist_ok=True)
        con = sqlite3.connect(metrics_db(), timeout=5)
        try:
            con.execute("pragma journal_mode=wal")
            con.executescript(METRICS_SCHEMA)
            with con:
                con.executemany("insert into metrics values (?,?,?,?)", rows)
                con.executemany("delete from metrics where name = ? and ts < ?", {(r[1], ts - keep_days * 86400) for r in rows})
        finally:
            con.close()
    except (OSError, sqlite3.Error, TypeError, ValueError) as e:
        if not _metrics_failed:
            print(f"metrics: {e}", file=sys.stderr)
        _metrics_failed = True


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) < 3 or a[0] != "metric" or not all("=" in x for x in a[3:]):
        sys.exit("usage: neomoon-metric <name> <value> [<key>=<value> ...]")
    record([(a[1], a[2], dict(x.split("=", 1) for x in a[3:]))])
