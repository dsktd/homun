#!/bin/sh
# The restart drill (M3 acceptance, design/m3): an agent, a build and a neom cmd run, the
# container is recreated, and then
#   - `neomoon-task list lost` has all three, each with its resume field,
#   - the primary role got exactly one tasks-lost alarm,
#   - resuming one (`neomoon-task resume`, then the resumer's `start`) shows it running, resumes=1,
#   - the trains view from the task records shows the same states, trains.json untouched.
# It runs against a sandbox, never the live containers: a temp HOME, its own records, bus and
# events, and a recreate simulated by a new task epoch with the old pids gone.
# Run: NEOMOON_DAEMON=<daemon binary built from this tree> sh tests/drill/restart.sh
# (without it, neomoon-task's default daemon on PATH, which needs the `task set` verb)
set -eu
here=$(cd "$(dirname "$0")/../.." && pwd)
home=$(mktemp -d --suffix -neomoon-drill)
pids=""
trap 'for p in $pids; do kill "$p" 2>/dev/null || true; done; rm -rf "$home"' EXIT
export HOME="$home" NEOMOON_PRIMARY=manager NEOMOON_TASK_WHERE=manager \
    NEOMOON_BUS_DIR="$home/claude/.services/bus" NEOMOON_BUS="$home/claude/.services/bus"
task() { python3 "$here/container/neomoon-task" "$@"; }
fail() { echo "FAIL: $*"; exit 1; }
field() { python3 -c "import json,sys; r=json.loads(sys.argv[1]); print(eval(sys.argv[2]))" "$1" "$2"; }

trains="$home/claude/.services/manager/trains.json"
mkdir -p "$(dirname "$trains")"
cat >"$trains" <<'EOF'
{"trains": [{"id": "R9", "name": "Drill", "state": "open", "eta": ""}],
 "plan": {"901": {"must": true, "order": 0}}}
EOF
# The tracker's entries for the three items, in train R9 by milestone
export NEOMOON_TRACKER_JSON="$home/tracker.json"
cat >"$NEOMOON_TRACKER_JSON" <<'EOF'
[{"id":901,"state":"DOING","title":"Fix the drill","milestone":"R9","tags":["agent"]},
 {"id":902,"state":"DOING","title":"Build drill","milestone":"R9","tags":["build"]},
 {"id":903,"state":"DOING","title":"neom cmd drill","milestone":"R9","tags":["cmd"]}]
EOF
before=$(sha256sum "$trains")

# 1. Before: three running tasks in this container's epoch, filed in train R9
export NEOMOON_TASK_EPOCH=before
sleep 600 & pids="$pids $!"; a=$!
sleep 600 & pids="$pids $!"; b=$!
sleep 600 & pids="$pids $!"; c=$!
task start agent-drill agent "Fix the drill" pid "$a" resume \
    '{"kind":"agent","agent":"drill","worktree":"~/claude/drill/repo","branch":"feature/drill"}' >/dev/null
task start build-drill-1 build "Build drill" pid "$b" log /tmp/build.log >/dev/null
task start cmd-drill-1 cmd "neom cmd drill" pid "$c" resume '{"kind":"cmd","argv":["make","drill"],"cwd":"/w"}' >/dev/null
task set agent-drill item 901 >/dev/null
task set build-drill-1 item 902 >/dev/null
task set cmd-drill-1 item 903 >/dev/null
[ "$(task list running | wc -l)" = 3 ] || fail "three running before the recreate"
echo "ok   three tasks running before the recreate"

# 2. The recreate: everything in the container ends, the new one has a new epoch
for p in $pids; do kill "$p" 2>/dev/null || true; done
pids=""
export NEOMOON_TASK_EPOCH=after
task lost-alarm >/dev/null
task lost-alarm >/dev/null  # a second start sweep finds nothing new

# 3. One list: all three lost, each with how to resume (the build has its log)
lost=$(task list lost)
[ "$(printf '%s\n' "$lost" | wc -l)" = 3 ] || fail "three lost, got: $lost"
for t in agent-drill cmd-drill-1; do
    [ "$(field "$(task get "$t")" 'r["resume"]["kind"] != ""')" = True ] || fail "$t has no resume field"
done
echo "ok   all three lost in one list, with resume fields"

# 4. Exactly one tasks-lost alarm
n=$(grep -c '"alarm":"tasks-lost"' "$home/claude/.services/bus/manager/inbox.jsonl" || true)
[ "$n" = 1 ] || fail "one tasks-lost alarm, got $n"
echo "ok   one tasks-lost alarm"

# 5. Resume one: running again, resumes=1
task resume cmd-drill-1 | grep -q "command: make drill" || fail "resume prints the command"
sleep 600 & pids="$pids $!"
task start cmd-drill-1 cmd "neom cmd drill" pid "$!" >/dev/null
r=$(task get cmd-drill-1)
[ "$(field "$r" 'r["state"], r["resumes"]')" = "('running', 1)" ] || fail "resumed: $r"
echo "ok   resumed task runs, resumes=1"

# 6. The trains view reads the same states, nobody edited trains.json
view=$(NEOMOON_TRAINS_SOURCE=tasks nu "$here/bin/neom-trains" show)
echo "$view" | grep -q '\[lost\] #901 Fix the drill' || fail "trains: agent lost: $view"
echo "$view" | grep -q '\[lost\] #902 Build drill' || fail "trains: build lost: $view"
echo "$view" | grep -q '\[working\] #903 neom cmd drill' || fail "trains: cmd running: $view"
[ "$(sha256sum "$trains")" = "$before" ] || fail "trains.json was edited"
echo "ok   trains view shows the record states, trains.json untouched"
echo "drill passed"
