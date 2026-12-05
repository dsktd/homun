"""Rename bridge: read the new environment variable name, else the old one."""

import os


def env2(new, old, default=None):
    return os.environ.get(new) or os.environ.get(old) or default
