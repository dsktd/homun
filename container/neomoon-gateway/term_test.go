package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// termDocOf decodes the one snapshot line of a /state/host/term answer.
func termDocOf(t *testing.T, body string) map[string]any {
	t.Helper()
	var snap struct {
		Type  string         `json:"type"`
		Epoch string         `json:"epoch"`
		State map[string]any `json:"state"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(body)), &snap); err != nil || snap.Type != "snapshot" || snap.Epoch != termEpoch {
		t.Fatalf("not a snapshot line: %q (%v)", body, err)
	}
	return snap.State
}

func writeTerm(t *testing.T, mirror, name, state, screen string) {
	t.Helper()
	dir := filepath.Join(mirror, name)
	os.MkdirAll(dir, 0o700)
	for file, text := range map[string]string{"state.json": state, "screen.txt": screen} {
		os.WriteFile(filepath.Join(dir, file+".tmp"), []byte(text), 0o600)
		os.Rename(filepath.Join(dir, file+".tmp"), filepath.Join(dir, file))
	}
}

func TestTermDocFollowsTheMirror(t *testing.T) {
	s, key, _ := relaySetup(t)
	s.termMirror = filepath.Join(t.TempDir(), "mirror")

	// not mounted: the document says so instead of failing
	rec := do(t, s, key, "GET", "/state/host/term/main", "")
	if st := termDocOf(t, rec.Body.String()); rec.Code != 200 || st["shared"] != false || st["open"] != false {
		t.Fatalf("unshared: %d %v", rec.Code, st)
	}
	// mounted, no terminal open
	os.MkdirAll(s.termMirror, 0o700)
	if st := termDocOf(t, do(t, s, key, "GET", "/state/host/term/main", "").Body.String()); st["shared"] != true || st["open"] != false {
		t.Fatalf("no terminal: %v", st)
	}
	// a terminal with a pending proposal: its state fields and the end of its screen
	long := strings.Repeat("line\n", termLines+50) + "$ df -h\n"
	writeTerm(t, s.termMirror, "main", `{"seq":3,"private":false,"pending":{"why":"free space","text":"df -h","state":"waiting"},"exit_code":0,"secret":"x"}`, long)
	rec = do(t, s, key, "GET", "/state/host/term/main", "")
	st := termDocOf(t, rec.Body.String())
	pending, _ := st["pending"].(map[string]any)
	screen, _ := st["screen"].(string)
	if st["open"] != true || st["seq"] != float64(3) || st["exit_code"] != float64(0) || pending["text"] != "df -h" {
		t.Fatalf("state: %v", st)
	}
	if !strings.HasSuffix(screen, "$ df -h") || strings.Count(screen, "\n") != termLines-1 {
		t.Fatalf("screen: %d lines, ends %q", strings.Count(screen, "\n")+1, screen[max(0, len(screen)-20):])
	}
	if _, leaked := st["secret"]; leaked {
		t.Fatal("only the known state fields are relayed")
	}
	cursor := rec.Header().Get("X-Neomoon-Cursor")
	if !cursorRe.MatchString(cursor) {
		t.Fatalf("cursor %q", cursor)
	}

	// nothing changed: 204 and the same cursor after the wait
	rec = do(t, s, key, "GET", "/state/host/term/main?since="+cursor+"&wait=1", "")
	if rec.Code != 204 || rec.Header().Get("X-Neomoon-Cursor") != cursor {
		t.Fatalf("idle: %d %q", rec.Code, rec.Header().Get("X-Neomoon-Cursor"))
	}
	// a change during the wait answers at once with the new state
	go func() {
		time.Sleep(200 * time.Millisecond)
		writeTerm(t, s.termMirror, "main", `{"seq":4,"private":false,"pending":null,"last_proposal":"ran","exit_code":1}`, "$ false\n")
	}()
	start := time.Now()
	rec = do(t, s, key, "GET", "/state/host/term/main?since="+cursor+"&wait=10", "")
	st = termDocOf(t, rec.Body.String())
	if time.Since(start) > 5*time.Second || st["last_proposal"] != "ran" || st["exit_code"] != float64(1) || st["pending"] != nil {
		t.Fatalf("change: %v after %v", st, time.Since(start))
	}
}

func TestTermDocPrivateHidesTheScreenAndNamesAreChecked(t *testing.T) {
	s, key, _ := relaySetup(t)
	s.termMirror = t.TempDir()
	writeTerm(t, s.termMirror, "main", `{"seq":1,"private":true,"pending":null}`, "secret\n")
	st := termDocOf(t, do(t, s, key, "GET", "/state/host/term/main", "").Body.String())
	if _, shown := st["screen"]; shown || st["private"] != true {
		t.Fatalf("private: %v", st)
	}
	// a symlink in the mirror is never followed
	victim := filepath.Join(t.TempDir(), "victim")
	os.WriteFile(victim, []byte(`{"seq":9}`), 0o600)
	os.MkdirAll(filepath.Join(s.termMirror, "link"), 0o700)
	os.Symlink(victim, filepath.Join(s.termMirror, "link", "state.json"))
	if st := termDocOf(t, do(t, s, key, "GET", "/state/host/term/link", "").Body.String()); st["open"] != false {
		t.Fatalf("symlink followed: %v", st)
	}
	for path, want := range map[string]int{
		"/state/host/term/..":             307, // the mux cleans the path before any handler
		"/state/host/term/a/b":            404,
		"/state/host/term/":               404,
		"/state/host/term/.hidden":        404,
		"/state/host/term/main?since=bad": 400,
	} {
		if c := do(t, s, key, "GET", path, "").Code; c != want {
			t.Errorf("%s: %d, want %d", path, c, want)
		}
	}
	if c := do(t, s, "wrong", "GET", "/state/host/term/main", "").Code; c != 401 {
		t.Fatalf("a wrong key: %d", c)
	}
	// read only: there is no op that reaches the terminal
	if rec := do(t, s, key, "POST", "/op", `{"role":"manager","op":"term","id":"x"}`); rec.Code != 400 {
		t.Fatalf("an op for the terminal: %d", rec.Code)
	}
}
