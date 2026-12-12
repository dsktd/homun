# neomoon-cmd.sh: the sh side of neomoon-cmd.nu. Source it, then report steps and the result:
#
#   . "${NEOMOON_CMD_LIB:-/opt/homun/cmd}/neomoon-cmd.sh"
#   cmd_steps build flash
#   cmd_step build nix build ...      # a failing command ends the task failed and exits 1
#   cmd_progress 0.5                  # a fraction, or: cmd_progress 3 10
#   cmd_note "waiting"; cmd_log /path/to/log
#   cmd_done "flashed"                # or: cmd_fail "why"
#
# Under `neom cmd` the task exists ($NEOMOON_TASK_ID); otherwise sourcing starts one for this
# shell. Reporting never fails the script.

_cmd_door="${NEOMOON_CMD_LIB:-/opt/homun/cmd}/../neomoon-task"
_cmd_steps=0
_cmd_done=0
_cmd_step=

_cmd_task() {
	command -v python3 >/dev/null 2>&1 && [ -f "$_cmd_door" ] || return 0
	python3 "$_cmd_door" "$@" >/dev/null 2>&1 || true
}

# a JSON string of $1
_cmd_json() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\t' '  ')"; }

_cmd_progress_json() {
	if [ -n "$3" ]; then
		printf '{"done":%s,"total":%s,"current":%s}' "$1" "$2" "$(_cmd_json "$3")"
	else
		printf '{"done":%s,"total":%s}' "$1" "$2"
	fi
}

if [ -z "$NEOMOON_TASK_ID" ]; then
	_cmd_name=$(basename "$0" .sh | tr 'A-Z' 'a-z' | tr -c 'a-z0-9._\n-' '-')
	NEOMOON_TASK_ID="cmd-$_cmd_name-$(date +%s)-$$"
	export NEOMOON_TASK_ID
	_cmd_task start "$NEOMOON_TASK_ID" cmd "$_cmd_name" pid "$$" resume \
		"{\"kind\":\"cmd\",\"argv\":[$(_cmd_json "$0")],\"cwd\":$(_cmd_json "$PWD")}"
fi

cmd_steps() {
	_cmd_steps=$#
	_cmd_done=0
	_cmd_task update "$NEOMOON_TASK_ID" progress "$(_cmd_progress_json 0 "$_cmd_steps")"
}

# cmd_step NAME COMMAND [ARGS...]: run one step; its failure ends the task and exits 1
cmd_step() {
	_cmd_step=$1
	shift
	_cmd_total=$((_cmd_done + 1 > _cmd_steps ? _cmd_done + 1 : _cmd_steps))
	_cmd_task update "$NEOMOON_TASK_ID" note "$_cmd_step" progress "$(_cmd_progress_json "$_cmd_done" "$_cmd_total" "$_cmd_step")"
	"$@" || cmd_fail "failed in $_cmd_step: exit $?"
	_cmd_done=$((_cmd_done + 1))
	_cmd_task update "$NEOMOON_TASK_ID" progress "$(_cmd_progress_json "$_cmd_done" "$_cmd_total")"
}

# cmd_progress FRACTION | cmd_progress DONE TOTAL
cmd_progress() {
	if [ -n "$2" ]; then set -- "$1" "$2"; else set -- "$(awk "BEGIN{printf \"%d\", $1 * 100 + 0.5}")" 100; fi
	_cmd_task update "$NEOMOON_TASK_ID" progress "$(_cmd_progress_json "$1" "$2" "$_cmd_step")"
}

cmd_note() { _cmd_task update "$NEOMOON_TASK_ID" note "$1"; }
cmd_log() { _cmd_task update "$NEOMOON_TASK_ID" log "$1"; }

cmd_done() {
	_cmd_task update "$NEOMOON_TASK_ID" note "${1:-done}"
	_cmd_task end "$NEOMOON_TASK_ID" done "{\"message\":$(_cmd_json "${1:-done}")}"
}

cmd_fail() {
	_cmd_task update "$NEOMOON_TASK_ID" note "$1"
	if [ -n "$_cmd_step" ]; then _cmd_r=",\"step\":$(_cmd_json "$_cmd_step")"; else _cmd_r=; fi
	_cmd_task end "$NEOMOON_TASK_ID" failed "{\"message\":$(_cmd_json "$1")$_cmd_r}"
	echo "error: $1" >&2
	exit 1
}
