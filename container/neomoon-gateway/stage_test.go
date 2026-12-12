package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func stageOf(t *testing.T, body string) map[string]map[string]any {
	t.Helper()
	var snap struct {
		Type  string                    `json:"type"`
		Epoch string                    `json:"epoch"`
		State map[string]map[string]any `json:"state"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(body)), &snap); err != nil || snap.Type != "snapshot" || snap.Epoch != stageEpoch {
		t.Fatalf("not a snapshot line: %q (%v)", body, err)
	}
	return snap.State
}

func TestStageDocServesTheMirrorAndAnswers204WhenQuiet(t *testing.T) {
	s, key, dir := relaySetup(t)

	// no mirror yet: an empty stage, not an error
	rec := do(t, s, key, "GET", "/state/stage", "")
	st := stageOf(t, rec.Body.String())
	if rec.Code != 200 || len(st["scenes"]) != 0 || len(st["topics"]) != 0 {
		t.Fatalf("empty: %d %v", rec.Code, st)
	}

	file := filepath.Join(dir, "emacs/next/stage.json")
	os.MkdirAll(filepath.Dir(file), 0o700)
	os.WriteFile(file, []byte(`{"scenes":{"dotfiles-ci":{"id":"dotfiles-ci","title":"CI","version":2,"rank":0}},"topics":{"stage.ci.frac":0.5},"extra":1}`), 0o600)
	rec = do(t, s, key, "GET", "/state/stage", "")
	st = stageOf(t, rec.Body.String())
	scene, _ := st["scenes"]["dotfiles-ci"].(map[string]any)
	if scene["title"] != "CI" || st["topics"]["stage.ci.frac"] != 0.5 {
		t.Fatalf("mirror: %v", st)
	}
	cursor := rec.Header().Get("X-Neomoon-Cursor")
	if !strings.HasPrefix(cursor, stageEpoch+"-") {
		t.Fatalf("cursor %q", cursor)
	}

	// nothing changed: 204 with the same cursor
	rec = do(t, s, key, "GET", "/state/stage?wait=1&since="+cursor, "")
	if rec.Code != 204 || rec.Header().Get("X-Neomoon-Cursor") != cursor {
		t.Fatalf("quiet: %d %q", rec.Code, rec.Header().Get("X-Neomoon-Cursor"))
	}

	// a publish: another cursor and the new value
	os.WriteFile(file, []byte(`{"scenes":{"dotfiles-ci":{"id":"dotfiles-ci","title":"CI","version":2,"rank":0}},"topics":{"stage.ci.frac":0.75}}`), 0o600)
	rec = do(t, s, key, "GET", "/state/stage?wait=1&since="+cursor, "")
	if rec.Code != 200 || rec.Header().Get("X-Neomoon-Cursor") == cursor || stageOf(t, rec.Body.String())["topics"]["stage.ci.frac"] != 0.75 {
		t.Fatalf("publish: %d %s", rec.Code, rec.Body.String())
	}

	// a broken mirror is an empty stage
	os.WriteFile(file, []byte(`{"scenes":`), 0o600)
	if st := stageOf(t, do(t, s, key, "GET", "/state/stage", "").Body.String()); len(st["scenes"]) != 0 {
		t.Fatalf("broken: %v", st)
	}
}
