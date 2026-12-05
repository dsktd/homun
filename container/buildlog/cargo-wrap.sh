# cargo-wrap.sh: source from a devShell shellHook (bash or zsh). Defines `cargo`, which tees
# build, run, test, check and clippy output to $BUILDLOG_ROOT/<project>/<UTC>.log (default
# ~/claude/.services/buildlog), keeps the 20 newest and writes latest.json (project, command,
# exit code, where, seconds, log). Output, colours and exit code stay as without the wrapper.
# The buildlog-watch service alarms the manager on a failing latest.json. Linux only.
# Build progress: unless the command line has its own --message-format, cargo runs with
# --message-format=json-render-diagnostics and container/homun_buildprog.py (next to this file's
# parent, or $NEOMOON_BUILDPROG) counts the crates, prints the usual text plus a progress line on a
# terminal, and keeps $BUILDLOG_ROOT/progress/<id>.json and the `build.progress` event up to date.
_homun_buildprog_py=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." 2>/dev/null && pwd)/homun_buildprog.py
cargo() {
	case ${1:-} in
	build | b | run | r | test | t | check | c | clippy) ;;
	*) command cargo "$@"; return ;;
	esac
	local root=${BUILDLOG_ROOT:-$HOME/claude/.services/buildlog}
	local proj=${BUILDLOG_PROJECT:-$(basename "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")}
	local dir=$root/$proj log where=host start rc
	mkdir -p "$dir" 2>/dev/null || { command cargo "$@"; return; }
	[ -e /run/.containerenv ] && where=container
	log=$dir/$(date -u +%Y%m%dT%H%M%SZ).log
	start=$(date +%s.%N)
	local prog=${NEOMOON_BUILDPROG:-${HOMUN_BUILDPROG:-$_homun_buildprog_py}} a sub=$1 id
	local progress=1
	for a in "$@"; do
		case $a in --) break ;; --message-format | --message-format=*) progress=0; break ;; esac
	done
	[ -f "$prog" ] && command -v python3 >/dev/null 2>&1 || progress=0
	if [ "$progress" = 1 ]; then
		id=$proj-$(date +%s)-$$
		shift
		CARGO_TERM_COLOR=${CARGO_TERM_COLOR:-$([ -t 1 ] && echo always || echo auto)} \
			command cargo "$sub" --message-format=json-render-diagnostics "$@" 2>&1 |
			python3 -I "$prog" filter cargo --id "$id" --cmd "cargo $sub${*:+ $*}" --cwd "$PWD" \
				--root "$root" --log "$log" | tee "$log"
		rc=${pipestatus[1]:-${PIPESTATUS[0]}}
		python3 -I "$prog" finish --id "$id" --root "$root" --exit "$rc" >/dev/null 2>&1
		set -- "$sub" "$@"
	elif [ -t 1 ]; then
		CARGO_TERM_COLOR=${CARGO_TERM_COLOR:-always} command cargo "$@" 2>&1 | tee "$log"
		rc=${pipestatus[1]:-${PIPESTATUS[0]}}
	else
		command cargo "$@" 2>&1 | tee "$log"
		rc=${pipestatus[1]:-${PIPESTATUS[0]}}
	fi
	printf '{"project":"%s","command":"cargo %s","exit":%d,"where":"%s","seconds":%s,"log":"%s"}\n' \
		"$proj" "$*" "$rc" "$where" "$(awk "BEGIN{print $(date +%s.%N) - $start}")" "$log" \
		>"$dir/latest.json.tmp" && mv "$dir/latest.json.tmp" "$dir/latest.json"
	ls -1t "$dir"/*.log 2>/dev/null | tail -n +21 | xargs -r rm -f
	return "$rc"
}
