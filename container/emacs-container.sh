#!/usr/bin/env sh
# The command of the claude-emacs and claude-emacs-b containers (CLAUDE_ROLE=editor in both): slot a's
# starts the emacs service (container/services/emacs, which runs only there), the claude-neomacs one
# and the gateway under its runit; slot b's (NEOMOON_SLOT=b) only claude-neomacs-b. It stays up as
# PID 1, showing its log.
export PATH=/nix/var/nix/profiles/emacs/bin:$PATH
slot=${NEOMOON_SLOT:-a}
neo=$HOME/claude/.services/claude-neomacs
if [ "$slot" = b ]; then log=$neo-b/log; else log=$HOME/claude/.services/emacs/log; fi
mkdir -p "$(dirname "$log")" && touch "$log"
# Slot a's container: everything the editor runs besides slot b's daemon
start_a() {
	# GNU Emacs is the backup: off while its `disabled` marker is there (`neom editor use gnu` removes it)
	[ -e "$HOME/claude/.services/emacs/disabled" ] || { claude-services start emacs || echo 'emacs-container: the emacs service did not start' >&2; } &
	# The Neomacs daemon runs here too (its `only` file), beside GNU Emacs: only this
	# container may write approve/answers/, so only here can its approvals be delivered. The shipped
	# copy follows host config neomoon.neomacs (NEOMOON_NEOMACS; the older names are those of a container
	# created before the rename); a host's own copy is left alone.
	use_neomacs=${NEOMOON_NEOMACS:-${NEOMOON_COCKPIT_NEOMACS:-${HOMUN_COCKPIT_NEOMACS:-}}}
	# A first start may come before the manager's container installed the shipped services
	[ -n "$use_neomacs" ] && [ ! -d "$neo" ] && claude-services install-bundled
	if [ -e "$neo/.from-wrapper" ]; then
		if [ -n "$use_neomacs" ]; then rm -f "$neo/disabled"; else : >"$neo/disabled"; fi
	fi
	# Slot b (claude-neomacs-b, the development slot while a is active) follows slot a; its own
	# container (claude-emacs-b) starts it
	if [ -e "$neo-b/.from-wrapper" ]; then
		if [ -e "$neo/disabled" ]; then : >"$neo-b/disabled"; else rm -f "$neo-b/disabled"; fi
	fi
	[ -e "$HOME/claude/.services/claude-neomacs/disabled" ] || claude-services start claude-neomacs >/dev/null 2>&1 &
	# The remote Neomoon's gateway, once a device was added (its `disabled` marker gone)
	[ -e "$HOME/claude/.services/neomoon-gateway/disabled" ] || claude-services start neomoon-gateway >/dev/null 2>&1 &
	# The phone notifier runs only here (its `only` file), where approvals can be answered
	[ -e "$HOME/claude/.services/ntfy/disabled" ] || claude-services start ntfy >/dev/null 2>&1 &
}
# Slot b's container: only its own daemon, once slot a's container has built the links (its run does,
# in a's directory, once)
start_b() {
	[ -e "$neo-b/disabled" ] || (until [ -e "$neo/bin" ]; do sleep 5; done; claude-services start claude-neomacs-b) >/dev/null 2>&1 &
}
if [ "$slot" = b ]; then start_b; else start_a; fi
# PID 1 gets no default signal actions, so a bare `tail` would ignore podman's SIGTERM and wait
# out its 10 s before SIGKILL. Trap it instead (`wait` returns early on a trapped signal), see bye.
tail -n 20 -F "$log" &
tpid=$!
bye() {
	trap '' TERM INT HUP
	# the start-up jobs above (one may still wait for slot a's links) must not hold the exit up
	kill $(jobs -p) 2>/dev/null
	# every running service is stopped at once, in parallel: TERM to its group (Emacs's
	# kill-emacs-hook runs), KILL after a 1 s grace; PID 1 leaves after 2.5 s at most
	pids=
	for s in $(claude-services list 2>/dev/null | awk '$3 == "running" { print $1 }'); do
		CLAUDE_SERVICES_STOP_WAIT=1 claude-services stop "$s" >/dev/null 2>&1 &
		pids="$pids $!"
	done
	n=0
	while [ $n -lt 25 ]; do
		alive=
		for p in $pids; do kill -0 "$p" 2>/dev/null && alive=1; done
		[ -z "$alive" ] && break
		sleep 0.1
		n=$((n + 1))
	done
	exit 0
}
trap bye TERM INT HUP
while kill -0 "$tpid" 2>/dev/null; do wait "$tpid"; done
