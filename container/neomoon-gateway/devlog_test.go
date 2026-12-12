package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTelemetryLogs(t *testing.T) {
	s, key, _ := setup(t)
	s.devlog = &DevLog{dir: s.devices.dir, now: time.Now}
	s.actor.devlog = s.devlog
	for i, body := range []string{
		`{"id":"a1","kind":"telemetry","args":{"type":"error","text":"void-function foo\nbt","sig":"s1"}}`,
		`{"id":"a2","kind":"telemetry","args":{"type":"error","text":"void-function foo\nbt","sig":"s1"}}`,
		`{"id":"a3","kind":"telemetry","args":{"type":"warning","text":"w"}}`,
		`{"id":"a4","kind":"telemetry","args":{"type":"status","text":"{\"emacs\":\"31.1\"}"}}`,
	} {
		if rec := do(t, s, key, "POST", "/act", body); rec.Code != 200 || !strings.Contains(rec.Body.String(), `"ok":true`) {
			t.Fatalf("entry %d: %d %s", i, rec.Code, rec.Body.String())
		}
	}
	log, _ := os.ReadFile(filepath.Join(s.devices.dir, "neomoon-phone", "log.jsonl"))
	if strings.Count(string(log), "\n") != 3 {
		t.Fatalf("three log lines: %s", log)
	}
	if _, err := os.Stat(filepath.Join(s.devices.dir, "neomoon-phone", "status.json")); err != nil {
		t.Fatal("the status is kept")
	}
	if rec := do(t, s, key, "POST", "/act", `{"id":"a5","kind":"telemetry","args":{"type":"eval","text":"x"}}`); strings.Contains(rec.Body.String(), `"ok":true`) {
		t.Fatal("unknown types are refused")
	}
}

func TestPendingCommandsOnce(t *testing.T) {
	d := &DevLog{dir: t.TempDir(), now: time.Now}
	os.MkdirAll(d.path("phone", "push"), 0o700)
	os.WriteFile(d.path("phone", "push", "1.json"), []byte(`{"cmd":"check","id":"1"}`), 0o600)
	if got := d.Pending("phone"); len(got) != 1 || len(d.Pending("phone")) != 0 {
		t.Fatalf("a command goes out once: %v", got)
	}
}

func TestWatchLinkAlarmsOnlyWhenALinkServiceIsDown(t *testing.T) {
	now := time.Now()
	d := &DevLog{dir: t.TempDir(), now: func() time.Time { return now }}
	status := filepath.Join(t.TempDir(), "status.json")
	state := func(proxy string) {
		os.WriteFile(status, []byte(fmt.Sprintf(`{"now":%d,"services":[{"name":"proxy","state":%q},{"name":"edge","state":"running"},{"name":"other","state":"stopped"}]}`, now.Unix(), proxy)), 0o600)
	}
	var got []string
	watch := func() { d.WatchLink(status, func(text string) error { got = append(got, text); return nil }) }
	d.mkdir("phone")
	os.WriteFile(d.path("phone", "seen"), []byte("x"), 0o600)
	state("running")
	watch()
	if len(got) != 0 {
		t.Fatalf("links up: %v", got)
	}
	state("stopped")
	watch()
	watch()
	if len(got) != 1 || !strings.Contains(got[0], "proxy stopped") {
		t.Fatalf("one alarm per outage: %v", got)
	}
	state("running")
	watch()
	state("stopped")
	watch()
	if len(got) != 2 {
		t.Fatalf("a new outage alarms again: %v", got)
	}
	old := now.Add(-48 * time.Hour)
	os.Chtimes(d.path("phone", "seen"), old, old)
	state("running")
	watch()
	state("stopped")
	watch()
	if len(got) != 2 {
		t.Fatalf("no device active lately: %v", got)
	}
}
