#!/bin/sh
# Claude Code hook (managed-settings.json): SubagentStart, SubagentStop, Stop, PreToolUse and
# PostToolUse put Neomoon events on the event log (homund events, see homun-emit.sh), in the
# background: session.end {role, primary, code} (not a Claude hook: start.sh feeds it a
# SessionExit object with the exit code of claude), agent.start {agent_type, session}, agent.end {status}, turn.stop {session},
# tool.start / tool.end {agent, tool, file, line, main} (line: a Read's offset, else 0; main: a
# call of the main agent). Keys: the agent id (the session id for the main
# agent, and for turn.stop). Only names and paths, never tool input or output. A dual run beside
# the older hooks: no output, always exits 0, an emit failure is logged once and ignored.
set -u
[ -z "${NEOMOON_ASK:-${HOMUN_ASK:-}}" ] || exit 0 # homun-ask: a quick question leaves no trace
here=$(dirname "$0")
in=$(cat) || exit 0
obj=$(printf '%s' "$in" | jq -c '
  (.session_id // "") as $s | (.agent_id // "") as $a | ($a | if . == "" then $s else . end) as $who
  | (.tool_input.file_path // .tool_input.notebook_path // "") as $f
  | (.tool_input.offset | if type == "number" then floor else 0 end) as $l
  | def ev($kind; $key; $data): {src: "hook", kind: $kind, key: $key, data: $data};
  .hook_event_name as $e
  | if $e == "SubagentStart" then ev("agent.start"; $a; {agent_type: (.agent_type // ""), session: $s})
    elif $e == "SubagentStop" then ev("agent.end"; $a; {status: "done", agent_type: (.agent_type // ""), session: $s})
    elif $e == "SessionExit" then ev("session.end"; $s; {role: (.role // ""), primary: (.primary == true), code: .code})
    elif $e == "Stop" then ev("turn.stop"; $s; {session: $s})
    elif $e == "PreToolUse" then ev("tool.start"; $who; {agent: $who, tool: (.tool_name // ""), file: $f, line: $l, main: ($a == "")})
    elif $e == "PostToolUse" then ev("tool.end"; $who; {agent: $who, tool: (.tool_name // ""), file: $f, line: $l, main: ($a == "")})
    else empty end
  | select(.key != "")' 2>/dev/null) || exit 0
[ -n "$obj" ] || exit 0
. "$here/homun-emit.sh" 2>/dev/null || exit 0
homun_emit_json "$obj"
exit 0
