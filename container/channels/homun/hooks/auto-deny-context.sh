#!/bin/sh
# Claude Code SessionStart and SubagentStart hook of the homun plugin (hooks/hooks.json): tells
# the session or subagent, as additionalContext, whether permission prompts are auto-denied
# (the marker approve/answers/auto-deny, written by the board's Auto-deny toggle and read by
# `homund approve`), so it does not collect denials. Never fails: any error is exit 0, no output.
marker="${APPROVE_DIR:-$HOME/claude/.services/approve}/answers/auto-deny"
if [ -e "$marker" ]; then
	text="Auto-deny is ON: every permission prompt is refused. Use MCP tools (mcp__plugin_homun_git__*, mcp__plugin_homun_emacs__*, or the same tools under mcp__plugin_neomoon_*) and allowed commands; report 'needs permission: <command> — <why>' to the manager instead of trying."
	why=$(head -c 200 "$marker" 2>/dev/null | tr '\n' ' ')
	[ -n "${why%% }" ] && text="$text Reason: $why"
else
	text="Auto-deny is off."
fi
jq -c --arg text "$text" \
	'{hookSpecificOutput: {hookEventName: .hook_event_name, additionalContext: $text}}' 2>/dev/null
exit 0
