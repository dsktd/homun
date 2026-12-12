# cargo-wrap.sh: source from a devShell shellHook (bash or zsh). Defines `cargo` and `go`, which tee
# cargo build, run, test, check and clippy and go build, test and install output to $BUILDLOG_ROOT/<project>/<UTC>.log (default
# ~/claude/.services/buildlog), keeps the 20 newest and writes latest.json (project, command,
# exit code, where, seconds, log). Output, colours and exit code stay as without the wrapper.
# The buildlog-watch service alarms the manager on a failing latest.json. Linux only. Only inside a
# container (agents, services): the user's own host shell runs plain cargo, no log, no alarm.
# Build progress: unless the command line has its own --message-format, cargo runs with
# --message-format=json-render-diagnostics and container/homun_buildprog.py (next to this file's
# parent, or $NEOMOON_BUILDPROG) counts the crates, prints the usual text plus a progress line on a
# terminal, and keeps $BUILDLOG_ROOT/progress/<id>.json and the `build.progress` event up to date.
_homun_buildprog_py=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." 2>/dev/null && pwd)/homun_buildprog.py
# `go build|test|install` runs with -v (unless given), stderr merged, through `filter go` the same way;
# other go subcommands run plain.
_neom_prog() {
	local p=${NEOMOON_BUILDPROG:-${HOMUN_BUILDPROG:-$_homun_buildprog_py}}
	[ -f "$p" ] && command -v python3 >/dev/null 2>&1 && printf %s "$p"
}
# _neom_wrap <tool> <shown command> <filter 0|1> <argv...>: run argv, stderr merged, through
# `filter <tool>` (when 1) and tee into the log, then write latest.json; returns the exit code.
_neom_wrap() {
	local tool=$1 shown=$2 filter=$3 root=${BUILDLOG_ROOT:-$HOME/claude/.services/buildlog}
	local proj=${BUILDLOG_PROJECT:-$(basename "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")}
	local prog dir log start rc id
	shift 3
	dir=$root/$proj
	mkdir -p "$dir" 2>/dev/null || { command "$@"; return; }
	log=$dir/$(date -u +%Y%m%dT%H%M%SZ).log
	start=$(date +%s.%N)
	prog=$(_neom_prog) || filter=0
	if [ "$filter" = 1 ]; then
		id=$proj-$(date +%s)-$$
		command "$@" 2>&1 |
			python3 -I "$prog" filter "$tool" --id "$id" --cmd "$shown" --cwd "$PWD" \
				--root "$root" --log "$log" | tee "$log"
		rc=${pipestatus[1]:-${PIPESTATUS[0]}}
		python3 -I "$prog" finish --id "$id" --root "$root" --exit "$rc" >/dev/null 2>&1
	else
		command "$@" 2>&1 | tee "$log"
		rc=${pipestatus[1]:-${PIPESTATUS[0]}}
	fi
	printf '{"project":"%s","command":"%s","exit":%d,"where":"%s","seconds":%s,"log":"%s"}\n' \
		"$proj" "$shown" "$rc" container "$(awk "BEGIN{print $(date +%s.%N) - $start}")" "$log" \
		>"$dir/latest.json.tmp" && mv "$dir/latest.json.tmp" "$dir/latest.json"
	ls -1t "$dir"/*.log 2>/dev/null | tail -n +21 | xargs -r rm -f
	return "$rc"
}
cargo() {
	case ${1:-} in
	build | b | run | r | test | t | check | c | clippy) ;;
	*) command cargo "$@"; return ;;
	esac
	[ -e "${NEOMOON_CONTAINERENV:-/run/.containerenv}" ] && typeset -f _neom_wrap >/dev/null ||
		{ command cargo "$@"; return; }
	local a sub=$1 progress=1
	for a in "$@"; do
		case $a in --) break ;; --message-format | --message-format=*) progress=0; break ;; esac
	done
	_neom_prog >/dev/null || progress=0
	local color=${CARGO_TERM_COLOR:-$([ -t 1 ] && echo always || echo auto)}
	if [ "$progress" = 1 ]; then
		shift
		CARGO_TERM_COLOR=$color _neom_wrap cargo "cargo $sub${*:+ $*}" 1 \
			cargo "$sub" --message-format=json-render-diagnostics "$@"
	else
		CARGO_TERM_COLOR=$color _neom_wrap cargo "cargo $*" 0 cargo "$@"
	fi
}
go() {
	case ${1:-} in
	build | test | install) ;;
	*) command go "$@"; return ;;
	esac
	[ -e "${NEOMOON_CONTAINERENV:-/run/.containerenv}" ] && typeset -f _neom_wrap >/dev/null ||
		{ command go "$@"; return; }
	local a sub=$1 v=-v
	shift
	for a in "$@"; do
		case $a in --) break ;; -v | -v=*) v= ;; esac
	done
	_neom_wrap go "go $sub${*:+ $*}" 1 go "$sub" ${v:+"$v"} "$@"
}
# A child bash (just, `bash -c`) inherits functions only when exported: export the helpers with
# cargo and go, so a devShell that exports only `cargo` never leaves it calling a missing _neom_wrap.
# Without the helpers (an older exported cargo), cargo and go run plain.
if [ -n "${BASH_VERSION:-}" ]; then
	export -f _neom_prog _neom_wrap cargo go
	export _homun_buildprog_py
fi
