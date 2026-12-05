"""homun_events: the Python helper that puts an event on the Neomoon event log.

    from homun_events import emit
    emit("job", "job.start", "build", {"log": "/tmp/build.log"})   # src, kind, key, data

It runs the shell helper (homun-emit.sh, next to this file; NEOMOON_EMIT_SH overrides) in a child that
hands the event to `homund events emit` in the background, so the caller waits for nothing. Any
failure is the shell helper's to log once (NEOMOON_EMIT_LOG); here it only means no event: emit
never raises and returns nothing.
"""

import json
import os
import subprocess
import uuid
from pathlib import Path

SCRIPT = '. "$0"; homun_emit_json "$1"'


def command(src, kind, key, data=None):
    """Emit a command: the event carries a fresh `cmd_id` in its data, which is returned."""
    cmd = f"c{uuid.uuid4().hex[:12]}"
    emit(src, kind, key, {**(data or {}), "cmd_id": cmd})
    return cmd


def emit(src, kind, key, data=None):
    helper = os.environ.get("NEOMOON_EMIT_SH") or os.environ.get("HOMUN_EMIT_SH") or str(
        Path(__file__).resolve().with_name("homun-emit.sh")
    )
    event = json.dumps(
        {"src": src, "kind": kind, "key": str(key), "data": data},
        separators=(",", ":"),
    )
    try:
        subprocess.run(
            ["sh", "-c", SCRIPT, helper, event],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
