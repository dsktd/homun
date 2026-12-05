"""voice confirmation guard: a PreToolUse hook of the answerer's claude session.

Reads the hook JSON on stdin. A risky Home Assistant call is denied (and parked in
<dir>/pending.json for the answerer) unless <dir>/grant.json holds the one-time token of that
same call, unexpired. Everything else is allowed. Also imported by answerer.py.
Env: VOICE_DIR. Risky: lock.unlock/open, alarm_control_panel.*disarm*, cover open on garage or
gate entities, plus entries of <dir>/risky ("domain.service" or "domain.*", one per line).
"""
import hashlib, json, os, sys, time

TTL = 30
BUILTIN = ("lock.unlock", "lock.open", "alarm_control_panel.alarm_disarm", "alarm_control_panel.disarm")
COVER_OPEN = ("open_cover", "open_cover_tilt", "open")


def find(o, keys):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in keys and isinstance(v, str):
                return v
        for v in o.values():
            r = find(v, keys)
            if r:
                return r
    return None


def parse(inp):
    """(domain, service, flat-text) of a call_action input, loosely."""
    dom = find(inp, ("domain",)) or ""
    svc = find(inp, ("action", "service", "name")) or ""
    if "." in svc:
        dom, svc = svc.split(".", 1)
    return dom, svc, json.dumps(inp, sort_keys=True).lower()


def risky(tool, inp, extra=()):
    if not tool.endswith("call_action"):
        return False
    dom, svc, flat = parse(inp)
    full = dom + "." + svc
    if full in BUILTIN or full in extra or dom + ".*" in extra:
        return True
    return dom == "cover" and svc in COVER_OPEN and ("garage" in flat or "gate" in flat)


def digest(tool, inp):
    return hashlib.sha256(json.dumps([tool, inp], sort_keys=True).encode()).hexdigest()


def describe(inp):
    dom, svc, _ = parse(inp)
    ent = find(inp, ("entity_id", "device_id", "area", "name")) or ""
    return ("%s %s %s" % (svc.replace("_", " "), ent, "(" + dom + ")")).replace("  ", " ").strip()


def extra_of(d):
    try:
        with open(os.path.join(d, "risky")) as f:
            return tuple(l.strip() for l in f if l.strip() and not l.startswith("#"))
    except OSError:
        return ()


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def put(path, obj):
    with open(path + ".tmp", "w") as f:
        json.dump(obj, f)
    os.rename(path + ".tmp", path)


def main():
    d = os.environ["VOICE_DIR"]
    ev = json.load(sys.stdin)
    tool, inp = ev.get("tool_name", ""), ev.get("tool_input") or {}
    if not risky(tool, inp, extra_of(d)):
        return
    h, g, now = digest(tool, inp), os.path.join(d, "grant.json"), time.time()
    grant = load(g)
    if grant.get("digest") == h and grant.get("exp", 0) > now:
        os.remove(g)  # one time
        return
    cur = load(os.path.join(d, "current.json"))
    put(os.path.join(d, "pending.json"), {
        "device": cur.get("device", ""), "digest": h, "tool": tool, "input": inp,
        "desc": describe(inp), "token": os.urandom(8).hex(), "exp": now + TTL})
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "deny",
        "permissionDecisionReason": "Held: needs the user's spoken confirmation. Do not retry; reply with a short question."}}))


if __name__ == "__main__":
    main()
