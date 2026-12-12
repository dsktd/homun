#!/usr/bin/env sh
# The stop path of container/emacs-container.sh against stub services: TERM must reach a graceful
# service (its exit hook runs), one that ignores TERM is killed after the grace, and PID 1 exits
# well under podman's 10 s. Usage: sh tests/emacs-container-stop-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
trap 'kill $(cat "$t"/*.pid 2>/dev/null) 2>/dev/null; rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/home/claude/.services/emacs" "$t/home/claude/.services/claude-neomacs"
touch "$t/home/claude/.services/emacs/disabled" "$t/home/claude/.services/claude-neomacs/disabled"
# stub: `list` names a graceful and a stubborn service; `stop` TERMs, waits STOP_WAIT, then KILLs
cat >"$t/bin/claude-services" <<EOF
#!/bin/sh
case \$1 in
	list) echo "good  -  running 1"; echo "stubborn  -  running 2"; echo "ntfy  -  stopped" ;;
	stop) p=\$(cat "$t/\$2.pid"); kill -TERM "\$p" 2>/dev/null
		i=0; while kill -0 "\$p" 2>/dev/null && [ \$i -lt \$((\${CLAUDE_SERVICES_STOP_WAIT:-5} * 10)) ]; do sleep 0.1; i=\$((i + 1)); done
		kill -KILL "\$p" 2>/dev/null; true ;;
	*) true ;;
esac
EOF
chmod +x "$t/bin/claude-services"
sh -c 'trap "echo hook >'"$t"'/good.hook; exit 0" TERM; while :; do sleep 0.1; done' & echo $! >"$t/good.pid"
sh -c 'trap "" TERM; while :; do sleep 0.1; done' & echo $! >"$t/stubborn.pid"
# a start-up job that never ends, as the slot b wait for slot a's links can
PATH="$t/bin:$PATH" HOME="$t/home" NEOMOON_NEOMACS=1 sh "$here/container/emacs-container.sh" >/dev/null 2>&1 &
pid1=$!
sleep 1
start=$(date +%s.%N)
kill -TERM "$pid1"
while kill -0 "$pid1" 2>/dev/null; do sleep 0.05; done
took=$(awk "BEGIN{print $(date +%s.%N) - $start}")
echo "stopped in ${took}s"
[ -e "$t/good.hook" ] || { echo "FAIL: graceful service never got TERM" >&2; exit 1; }
kill -0 "$(cat "$t/stubborn.pid")" 2>/dev/null && { echo "FAIL: stubborn service still alive" >&2; exit 1; }
awk "BEGIN{exit !($took < 3)}" || { echo "FAIL: slower than 3 s" >&2; exit 1; }
echo ok
