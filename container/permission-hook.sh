#!/usr/bin/env python3
''''exec python3 "$0" "$@" # sh runs this line; Python sees a string '''
"""Shim over `homund approve`, the PermissionRequest hook. Without a homund it says so and exits
127, which Claude Code takes as a hook that did not decide: its own prompt stays. A Python file on
purpose: callers run it as `sh <this file>` or `python3 <this file>`; stdin passes through."""

import os
import shutil
import sys

homund = shutil.which(os.environ.get("HOMUND", "homund"))
if not homund:
    print("permission-hook: no homund on PATH", file=sys.stderr)
    sys.exit(127)
os.execv(homund, [homund, "approve", *sys.argv[1:]])
