#!/bin/sh
# homun doctor (container/homun-doctor) against a made-up ~/claude/.services, a host snapshot and
# a fake claude-services: each area's checks, their status, hint and exit code. The clock is
# fixed, nothing real is read. Run it alone: sh tests/doctor-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d --suffix -homun-doctor-test); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

now=1800000000
s=$tmp/home/claude/.services
mkdir -p "$tmp/bin" "$s/host" "$s/update" "$s/mechanic/reports" "$s/manager" "$s/emacs" "$s/scheduler" "$s/registry/alarm/a" "$s/usage-db"
for n in proxy broken off scheduler report-inbox emacs; do mkdir -p "$s/$n"; printf '#!/bin/sh\n' > "$s/$n/run"; chmod +x "$s/$n/run"; done
echo editor > "$s/emacs/only"; echo 79 > "$s/emacs/pid"
echo PORT=8080 > "$s/proxy/env"
printf 'claude-services: starting 2027-01-15T08:00:00+00:00\nlistening\n' > "$s/proxy/log"
printf 'ok\nTraceback (most recent call last):\nValueError: x\n' > "$s/scheduler/log"
touch "$s/off/disabled"
# The manager's supervisor: emacs is another container's, so its "stopped" here is not believed
cat > "$tmp/bin/claude-services" <<'EOS'
#!/bin/sh
[ "$1" = list ] || exit 2
printf 'broken\t-\tstopped\nemacs\t-\tstopped\noff\t-\tdisabled\nproxy\t8080\trunning 11\nreport-inbox\t-\trunning 12\nscheduler\t8424\trunning 13\n'
EOS
chmod +x "$tmp/bin/claude-services"
touch "$tmp/containerenv"
mkdir "$tmp/eng"; touch "$tmp/eng/docker.sock"

status() { # status <tick age> <mechanic status> <workspace avail>
	cat > "$s/host/status.json" <<EOS
{"ts":$((now - $1)),"host":{"pid":7,"started":$((now - 7200)),"root":"/x","head":"aaaaaaaaaaaaaaaa","pin":"bbbbbbbbbbbbbbbb","pin_state":"held","pin_why":"uncommitted changes","live":{"state":"held","rev":"cccccccccccccccc","why":"gates failed for 1234567: start.sh: sh -n","ahead":3}},
 "containers":[{"role":"manager","name":"claude-manager","status":"running","health":"healthy","image":"1111111111111111","rev":"aaaaaaaaaaaaaaaa","started":$((now - 3600)),"restarts":0,"supervised":0,"stopped":false},
  {"role":"editor","name":"claude-emacs","status":"running","health":"starting","image":"1111111111111111","rev":null,"started":$((now - 60)),"restarts":2,"supervised":0,"stopped":false},
  {"role":"mechanic","name":"claude-mechanic","status":"$2","health":"","image":null,"rev":null,"started":null,"restarts":null,"supervised":3,"stopped":false}],
 "staged":null,"update":"done 1","sync_failed":null,
 "units":[{"unit":"homun-host.service","active":"active"},{"unit":"claude-supervise.timer","active":"active"},{"unit":"homun.service","active":"inactive"}],
 "ports":[{"spec":"8080:8080/tcp","from":"container","scope":"host","state":"listening","source":""},{"spec":"8443:8443/tcp","from":"container","scope":"lan","state":"down: not listening","source":"(nix)"}],
 "mounts":[{"path":"/home/u/labs","mode":"rw","live":false,"left":"forever"},{"path":"/home/u/src","mode":"ro","live":true,"left":"(nix)"},{"path":"/home/u/old","mode":"ro","live":false,"left":"expired"},{"path":"$tmp/eng","mode":"rw","live":true,"left":"(nix)"}],
 "disk":[{"what":"workspace","path":"/w","avail":$3,"size":1000000000000},{"what":"store","path":"/p","avail":500000000000,"size":1000000000000}]}
EOS
}
status 20 exited 30000000000
echo '{"image":"2222222222222222","built":'$((now - 600))',"rev":"cccccccccccccccc"}' > "$s/update/staged.json"
echo '{"manager":{"current":{"image":"1111111111111111"}}}' > "$s/update/images.json"
echo "failed $((now - 120)) mechanic failed" > "$s/update/state"
echo '{"holder":"mechanic","since":'$((now - 9000))',"scope":"a repair"}' > "$s/mechanic/lease"
touch "$s/mechanic/reports/20270115T080000Z.md"
mkdir -p "$s/signin"; echo '{"expires":'$((now + 7200))',"checked":'$now'}' > "$s/signin/status.json"
echo '{"seen":'$((now - 5))'}' > "$s/scheduler/state.json"
printf '* a :sched:\n* b :alarm:\n' > "$s/scheduler/schedule.org"
echo '{"ts":'$((now - 300))',"name":"digest","missed":true}' > "$s/scheduler/history.jsonl"
echo '{}' > "$s/report-inbox/state.json"
printf '{}\n' > "$s/emacs/eval-log.jsonl"; echo '[]' > "$s/emacs/api-schema.json"
stamp() { touch -d "@$(($now - $1))" "$2"; }
stamp 10 "$s/scheduler/log"; stamp 10 "$s/proxy/log"
stamp 30 "$s/manager/heartbeat"; stamp 2400 "$s/mechanic/heartbeat"; stamp 60 "$s/report-inbox/state.json"
stamp 60 "$s/emacs/eval-log.jsonl"; stamp 999999999 "$s/emacs/api-schema.json"

# The task door: neomoon-task runs `$NEOMOON_DAEMON task list`; a fake daemon answers it
mkdir -p "$s/tasks/records"
printf '#!/bin/sh\n[ "$1 $2" = "task list" ]\n' > "$tmp/bin/fake-daemon"; chmod +x "$tmp/bin/fake-daemon"
probe='{"pid":79,"version":"31.1","uptime_s":4000,"frames":2,"buffers":30,"errors_1h":3,"last_error":"Error running timer"}'
doctor() {
	env HOME="$tmp/home" CLAUDE_SERVICES_DIR="$s" HOMUN_DOCTOR_NOW=$now CLAUDE_ROLE="${ROLE-manager}" \
		HOMUN_CONTAINERENV="$tmp/containerenv" PATH="$tmp/bin:$PATH" \
		NEOMOON_DAEMON="$tmp/bin/fake-daemon" NEOMOON_DOCTOR_PROBE="${PROBE-$probe}" \
		NEOMOON_DOCTOR_WAYLAND="${WAYLAND-$tmp/no-display/wayland-0}" NEOMOON_CONFIG="$tmp/config.json" \
		NEOMOON_DOCTOR_ASK="${ASK-$tmp/no-ask}" \
		${WRAP-} nu "$here/container/homun-doctor" "$@"
}
rc=0; doctor json > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" = 1 ] || fail "exit $rc with failing checks: $(cat "$tmp/err")"
is() { # is <id> <status> [<text in the summary or hint>]
	jq -e --arg id "$1" --arg st "$2" --arg t "${3:-}" '.checks[] | select(.id == $id) | select(.status == $st) | select((.summary + " | " + .hint) | contains($t))' "$tmp/out" > /dev/null \
		|| fail "$1 is not $2 with '${3:-}': $(jq -c --arg id "$1" '.checks[] | select(.id == $id)' "$tmp/out")"
}
is container.manager ok "running healthy, image 111111111111 at aaaaaaaaaaaa, up 60 min, 0 restarts"
is container.editor warn "starting"
is roles.primary ok "is the one primary"
is container.mechanic fail "homun role start mechanic"
is host.service ok "pid 7, up 2 h, last tick 20 s ago"
is host.code warn "held: gates failed for 1234567: start.sh: sh -n, the last good rev stays"
is host.pin warn "bbbbbbbbbbbb pinned, aaaaaaaaaaaa checked out: uncommitted changes"
is host.staged warn "222222222222 at cccccccccccc, built 10 min ago, not applied"
is host.update fail "failed 2 min ago: mechanic failed"
is host.units warn "also active: claude-supervise.timer"
is ports.8080:8080/tcp ok "listening (from container)"
is ports.8443:8443/tcp fail "down: not listening (from container, lan) (nix)"
is mounts./home/u/labs fail "not live, rw, forever"
is mounts./home/u/src ok "live, ro, declared"
is "engine.$tmp/eng/docker.sock" fail "does not answer"
jq -e '.checks[] | select(.id == "mounts./home/u/old")' "$tmp/out" > /dev/null && fail "an expired mount has a doctor row"
is disk.workspace fail "(3%)"
is disk.store ok "(50%)"
ok "containers and host: read from the snapshot, with a hint on every check that is not ok"

is service.proxy ok "running 11, port 8080"
is service.broken fail "claude-services start broken"
is service.off unknown "disabled"
is service.emacs ok "running 79"
is service.scheduler warn "1 error lines in the last 60 of its log: Traceback"
[ "$(jq -r '.checks[] | select(.id == "service.proxy") | .service' "$tmp/out")" = proxy ] || fail "proxy has no restart"
[ "$(jq -r '.checks[] | select(.id == "service.emacs") | .service' "$tmp/out")" = null ] || fail "a service of another container offers a restart"
[ "$(jq -r '.checks[] | select(.id == "service.proxy") | .open' "$tmp/out")" = "$s/proxy/log" ] || fail "proxy does not open its log"
is scheduler.table ok "1 schedules, 1 alarms armed, 1 alarm kinds registered, last pass 5 s ago"
is scheduler.fire warn "digest 5 min ago, missed"
is scheduler.channel ok "beat 30 s ago"
is report-inbox.poll ok "last poll 60 s ago"
ok "services: the supervisor's list, files for another container's, log tail errors, scheduler and report-inbox"

is neomoon.daemon ok "emacs 31.1 pid 79, up 66 min, 2 frames, 30 buffers"
is neomoon.messages warn "3 in the last hour, the last: Error running timer"
is neomoon.eval-log ok "0 rotated, last eval 60 s ago"
is neomoon.schema warn "before the last change of neomoon-api.el"
is mechanic.heartbeat fail "40 min ago"
is mechanic.report ok "20270115T080000Z.md"
is lease warn "held by mechanic for 2 h: a repair"
is signin.expiry warn "expires in 2 h"
is usage-db.sample unknown "no usage.sqlite"
jq -e '.counts.fail >= 4 and .where == "manager" and .snapshot_age == 20' "$tmp/out" > /dev/null || fail "counts: $(jq -c '[.counts, .where, .snapshot_age]' "$tmp/out")"
ok "neomoon, roles and data: the daemon's own answer, the heartbeat, the lease, the caches"

status 4000 exited 30000000000
doctor json > "$tmp/out" 2> "$tmp/err" || true
is container.manager unknown "as of 66 min ago"
is host.service fail "last tick 66 min ago"
rm "$s/host/status.json"; echo '{"ts":'$((now - 10))',"started":'$((now - 100))',"pid":9,"head":"aaaaaaaaaaaaaaaa","pin":"aaaaaaaaaaaaaaaa","pin_state":"current","pin_why":"","live":{"state":"on","rev":"dddddddddddddddd","why":"","ahead":2}}' > "$s/host/state.json"
PROBE='{"down":"no socket"}' doctor json > "$tmp/out" 2> "$tmp/err" || true
is containers unknown "no host snapshot yet"
is host.service ok "pid 9"
is host.pin ok "aaaaaaaaaaaa checked out"
is host.code ok "live dddddddddddd, pin aaaaaaaaaaaa, 2 ahead"
is neomoon.daemon fail "does not answer: no socket"
is neomoon.messages unknown
[ "$(jq '[.checks[] | select(.id | startswith("disk."))] | length' "$tmp/out")" -ge 1 ] || fail "no disk check without the snapshot"
ok "an old snapshot reads as unknown and a silent host service as failed; without one, state.json stands in"

rc=0; doctor > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" = 1 ] || fail "the table's exit is $rc"
grep -q "^.*Services" "$tmp/out" && grep -q "broken .*fail .*stopped" "$tmp/out" && grep -q "claude-services start broken" "$tmp/out" && grep -q "ok, .* warn, .* fail, .* unknown" "$tmp/out" || fail "table: $(cat "$tmp/out")"
rm "$s/broken/run" "$s/update/state"; rm -rf "$s/mechanic/heartbeat"
rc=0; PROBE='{"pid":1,"version":"31","uptime_s":1,"frames":1,"buffers":1,"errors_1h":0}' doctor > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" = 0 ] || fail "exit $rc without a failing check: $(grep fail "$tmp/out")"
doctor help | grep -q "usage: neom doctor \[json\]" || fail "no help"
rc=0; doctor nonsense > /dev/null 2>&1 || rc=$?; [ "$rc" = 2 ] || fail "an unknown word exits $rc"
ok "the table: areas, hints, the counts line; exit 1 only with a failing check; help"

# The Wayland socket: a stand-in compositor that only answers the registry with the globals named
compositor() { # compositor <socket> <global>...
	python3 -I - "$@" <<'EOP' &
import os, socket, struct, sys
path, names = sys.argv[1], sys.argv[2:]
server = socket.socket(socket.AF_UNIX); server.bind(path + ".new"); server.listen(); os.rename(path + ".new", path)
while True:
    conn, _ = server.accept()
    conn.recv(24)
    for i, name in enumerate(names):
        text = name.encode() + b"\0"; text += b"\0" * (-len(text) % 4)
        body = struct.pack("=II", i + 1, len(name) + 1) + text + struct.pack("=I", 1)
        conn.sendall(struct.pack("=IHH", 2, 0, 8 + len(body)) + body)
    conn.sendall(struct.pack("=IHHI", 3, 0, 12, 0)); conn.close()
EOP
	pids="$pids $!"; i=0; while [ ! -S "$1" ]; do i=$((i + 1)); [ $i -lt 50 ] || fail "no stand-in compositor"; sleep 0.1; done
}
pids=; trap 'kill $pids 2>/dev/null; rm -rf "$tmp"' EXIT
doctor json > "$tmp/out" 2> "$tmp/err" || true
[ "$(jq '[.checks[] | select(.id == "neomoon.wayland")] | length' "$tmp/out")" = 0 ] || fail "a Wayland row for a role without a display"
mkdir "$tmp/wl"
WAYLAND=$tmp/wl/wayland-0 doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.wayland warn "no display"
compositor "$tmp/wl/wayland-0" wl_compositor wl_seat xdg_wm_base
WAYLAND=$tmp/wl/wayland-0 doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.wayland ok "filtered: 3 globals"
compositor "$tmp/wl/raw" wl_compositor zwlr_screencopy_manager_v1 zwlr_virtual_pointer_manager_v1
WAYLAND=$tmp/wl/raw doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.wayland fail "unfiltered: a container can make input and read the screen (zwlr_virtual_pointer_manager_v1, zwlr_screencopy_manager_v1)"
compositor "$tmp/wl/over" wl_compositor ext_session_lock_manager_v1 zwlr_layer_shell_v1
WAYLAND=$tmp/wl/over doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.wayland fail "(zwlr_layer_shell_v1, ext_session_lock_manager_v1)"
echo '{"wayland_unfiltered":true}' > "$tmp/config.json"
WAYLAND=$tmp/wl/raw doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.wayland warn "unfiltered on purpose"
ok "the Wayland socket: filtered is ok, virtual input or screen copy behind it fails, the opt-out warns"

# The local model: no row undeclared; ok when /models lists the model; fail without it or without an answer
[ "$(jq '[.checks[] | select(.id == "neomoon.local-model")] | length' "$tmp/out")" = 0 ] || fail "a local-model row while undeclared"
mkfifo "$tmp/lm.fifo"
python3 - "$tmp/lm.fifo" <<'EOP' &
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        d = json.dumps({"data": [{"id": "fake-moe"}]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port) + "\n")
s.serve_forever()
EOP
pids="$pids $!"; read -r lm < "$tmp/lm.fifo"
echo '{"local_model":{"port":'$lm',"endpoint":"http://127.0.0.1:'$lm'/v1"}}' > "$tmp/config.json"
doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.local-model ok "model fake-moe"
echo '{"local_model":{"port":'$lm',"model":"other"}}' > "$tmp/config.json"
doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.local-model fail "does not list the model other"
echo '{"local_model":{"port":1}}' > "$tmp/config.json"
doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.local-model fail "does not answer within 3 s"
echo '{"wayland_unfiltered":true}' > "$tmp/config.json"
ok "the local model: no row undeclared, ok when it lists the model, fail otherwise"

# The allow verifier: askd's socket directory with its verdicts mounted at ask/ inside it
is neomoon.allow unknown "off: permission requests are allowed at the terminal prompt only"
echo '{"allow":true}' > "$tmp/config.json"
doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.allow warn "not mounted, the container predates it"
mkdir -p "$tmp/ask/ask"
ASK=$tmp/ask doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.allow fail "can be written from the container, so the hook refuses every allow"
ASK=$tmp/ask ROLE=mechanic doctor json > "$tmp/out" 2> "$tmp/err" || true
[ "$(jq '[.checks[] | select(.id == "neomoon.allow")] | length' "$tmp/out")" = 0 ] || fail "an allow row in a role whose hook asks nothing"
ASK=$tmp/ask; ROLE=manager
# Read-only verdicts need a real read-only mount where the test is root (access(2) lets root
# write a 0555 directory): a bind mount in a user namespace of its own, skipped where that is refused
chmod 555 "$tmp/ask/ask"
printf '#!/bin/sh\nmount --bind "$RO" "$RO" && mount -o remount,bind,ro "$RO" && exec "$@"\n' > "$tmp/bin/ro-mount"; chmod +x "$tmp/bin/ro-mount"
if [ ! -w "$tmp/ask/ask" ]; then WRAP=
elif RO=$tmp/ask/ask unshare -rm "$tmp/bin/ro-mount" true 2> /dev/null; then WRAP="unshare -rm $tmp/bin/ro-mount"; export RO="$tmp/ask/ask"
else WRAP=skip; fi
if [ "$WRAP" = skip ]; then
	ok "the allow verifier: no mounts warn, writable verdicts fail (read-only cases skipped: no user namespace here)"
else
	# The hook takes an allow only at the launcher's own path, so a read-only mount anywhere else
	# is not ok either; askd answering or not at that path is tests/py/test_ask_probe.py
	doctor json > "$tmp/out" 2> "$tmp/err" || true
	is neomoon.allow fail "the hook takes no allow from here ($tmp/ask/ask is not the launcher's path /run/neomoon/ask)"
	ok "the allow verifier: off without the config key; with it no mounts warn, writable verdicts and a read-only mount that is not the launcher's fail"
fi
# The compositor's rendering: a made-up /proc, /sys and /etc under a root
r=$tmp/root; mkdir -p "$r/proc/42/fd" "$r/sys/class/drm/card0/device" "$r/etc"
echo niri > "$r/proc/42/comm"; ln -s /nix/store/x-niri/bin/niri "$r/proc/42/exe"
ln -s /sys/bus/pci/drivers/amdgpu "$r/sys/class/drm/card0/device/driver"
echo 'ID=fedora' > "$r/etc/os-release"
echo '7f00 r-xp /nix/store/y-mesa/lib/dri/swrast_dri.so' > "$r/proc/42/maps"
NEOMOON_DOCTOR_ROOT=$r doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.render warn "niri draws in software (swrast); GPU: amdgpu, distro: fedora, binary: from /nix/store"
is neomoon.render warn "nixGL; to file it: neom report"
echo 'ID=nixos' > "$r/etc/os-release"
NEOMOON_DOCTOR_ROOT=$r doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.render warn "hardware.graphics.enable"
echo '7f00 r-xp /usr/lib/libgallium.so' > "$r/proc/42/maps"
NEOMOON_DOCTOR_ROOT=$r doctor json > "$tmp/out" 2> "$tmp/err" || true
is neomoon.render ok "niri draws on the GPU"
rm -r "$r/proc/42"
NEOMOON_DOCTOR_ROOT=$r doctor json > "$tmp/out" 2> "$tmp/err" || true
[ "$(jq '[.checks[] | select(.id == "neomoon.render")] | length' "$tmp/out")" = 0 ] || fail "a render row without a compositor"
ok "the compositor's rendering: software warns with GPU, distro and fix, hardware is ok, no compositor no row"
chmod 755 "$tmp/ask/ask"
echo "all passed"
