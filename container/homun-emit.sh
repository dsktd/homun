# homun-emit.sh: the shell helper that puts an event on the Neomoon event log (`homund events
# emit`, see docs/state.md). Sourced by the producers:
#   . /opt/homun/homun-emit.sh
#   homun_emit <src> <kind> <key> [<data json>]   # in the background, returns at once
#   homun_emit_json '<{src,kind,key,data} json>'  # the same, the whole event as one JSON object
#   homun_emit_run <emit args...|->               # in the foreground (stdin for "-"): the engine of both
# The old paths of a producer stay as they are: an emit that fails (an old homund without `events`,
# the bus locked) is written once to $NEOMOON_EMIT_LOG (default ~/claude/.services/events/emit-failed.log;
# later failures stay silent while the file exists) and never changes the producer's exit code or output.

homun_emit_run() {
	homund events emit "$@" >/dev/null 2>&1 && return 0
	rc=$?
	log=${NEOMOON_EMIT_LOG:-${HOMUN_EMIT_LOG:-$HOME/claude/.services/events/emit-failed.log}}
	[ -e "$log" ] && return 0
	mkdir -p "$(dirname "$log")" 2>/dev/null &&
		printf '%s homund events emit failed (exit %s): %s\n' "$(date +%FT%T)" "$rc" "${1:-}" >"$log" 2>/dev/null
	return 0
}

homun_emit() {
	(homun_emit_run "$@" &) </dev/null >/dev/null 2>&1
}

homun_emit_json() {
	(printf '%s' "$1" | homun_emit_run - &) >/dev/null 2>&1
}
