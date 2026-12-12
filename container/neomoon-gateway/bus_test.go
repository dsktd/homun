package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The phone parses emacsclient's Lisp-printed reply; the homund path must print the same bytes.
func TestApiKeepsEmacsclientReply(t *testing.T) {
	s, key, _ := setup(t)
	fake := filepath.Join(t.TempDir(), "homund")
	script := "#!/bin/sh\ncase \"$2\" in\nshow) printf 'line \"one\"\\nback\\\\slash\\n';;\nstate) echo 'invalid: bad id' >&2; exit 1;;\nesac\n"
	os.WriteFile(fake, []byte(script), 0o755)
	s.actor.emacs = []string{fake}
	reply := func(id, argv string) string {
		var r Result
		json.Unmarshal(do(t, s, key, "POST", "/act", `{"id":"`+id+`","kind":"api","argv":`+argv+`}`).Body.Bytes(), &r)
		return r.Reply
	}
	if got, want := reply("b1", `["tracker","show","id","7"]`), "\"ok\\nline \\\"one\\\"\\nback\\\\slash\"\n"; got != want {
		t.Fatalf("ok reply %q, want %q", got, want)
	}
	if got, want := reply("b2", `["tracker","state","id","7","state","done"]`), "\"err invalid\\nbad id\"\n"; got != want {
		t.Fatalf("err reply %q, want %q", got, want)
	}
}
