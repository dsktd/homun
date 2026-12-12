package main

import (
	"net/http/httptest"
	"testing"
)

// The relay's contract (relay.go): what a device reads from /state/<doc> and gets for /op, over a
// fake owner that speaks the shim's wire on the session daemon's golden state. The phone's decode
// test replays tests/contract/relay.json through its one decode function.
func TestContractRelay(t *testing.T) {
	s, key, _ := relaySetup(t)
	startOwner(t, s.sock("session/manager"), true)
	on := func(rec *httptest.ResponseRecorder) map[string]any {
		return map[string]any{"status": rec.Code, "type": rec.Header().Get("Content-Type"),
			"cursor": rec.Header().Get("X-Neomoon-Cursor"), "body": rec.Body.String()}
	}
	say := `{"role":"manager","op":"say","id":"op-1","text":"hello"}`
	approve := `{"role":"manager","op":"approve","id":"op-2","permission":"p1"}`
	fixture(t, "relay", map[string]any{
		"snapshot":        on(do(t, s, key, "GET", "/state/session/manager", "")),
		"deltas":          on(do(t, s, key, "GET", "/state/session/manager?since=e1-3", "")),
		"idle":            on(do(t, s, key, "GET", "/state/session/manager?since=e1-5&wait=1", "")),
		"bad_cursor":      on(do(t, s, key, "GET", "/state/session/manager?since=x", "")),
		"say_ack":         on(do(t, s, "talk", "POST", "/op", say)),
		"approve_refused": on(do(t, s, "talk", "POST", "/op", approve)),
		"approve_ack":     on(do(t, s, key, "POST", "/op", approve)),
		"unknown_op":      on(do(t, s, key, "POST", "/op", `{"role":"manager","op":"rm","id":"op-3"}`)),
	})
}

// With input off for the role, the owner's refusal is relayed as it is.
func TestContractRelayInputDisabled(t *testing.T) {
	s, _, _ := relaySetup(t)
	startOwner(t, s.sock("session/manager"), false)
	rec := do(t, s, "talk", "POST", "/op", `{"role":"manager","op":"say","id":"op-1","text":"hello"}`)
	fixture(t, "relay-input-off", map[string]any{"status": rec.Code, "body": rec.Body.String()})
}
