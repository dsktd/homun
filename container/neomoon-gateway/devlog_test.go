package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTelemetryLogsAndAlarmsOncePerSignature(t *testing.T) {
	s, key, _ := setup(t)
	var alarms []string
	s.devlog = &DevLog{dir: s.devices.dir, now: time.Now, alarm: func(d, sig, text string) error {
		alarms = append(alarms, d+" "+text)
		return nil
	}}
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
	if len(alarms) != 1 || alarms[0] != "neomoon-phone void-function foo" {
		t.Fatalf("one alarm per signature: %v", alarms)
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

func TestWatchAlarmsOnceWhenADeviceWentQuiet(t *testing.T) {
	now := time.Now()
	d := &DevLog{dir: t.TempDir(), now: func() time.Time { return now }}
	var got []string
	d.unreach = func(device, text string) error { got = append(got, device+": "+text); return nil }
	d.mkdir("phone")
	d.mkdir("old")
	seen := func(name string, ago time.Duration) {
		p := d.path(name, "seen")
		os.WriteFile(p, []byte("x"), 0o600)
		os.Chtimes(p, now.Add(-ago), now.Add(-ago))
	}
	seen("phone", 2*time.Minute)
	seen("old", 72*time.Hour) // not active lately: never alarmed
	d.Watch(10 * time.Minute)
	if len(got) != 0 {
		t.Fatalf("heard from two minutes ago: %v", got)
	}
	seen("phone", 15*time.Minute)
	d.Watch(10 * time.Minute)
	d.Watch(10 * time.Minute)
	if len(got) != 1 || !strings.HasPrefix(got[0], "phone: ") {
		t.Fatalf("one alarm for the outage: %v", got)
	}
	d.Conn("phone", 1) // a stream is open: it is there, however quiet
	now = now.Add(2 * time.Hour)
	seen("phone", 40*time.Minute)
	d.Watch(10 * time.Minute)
	if len(got) != 1 {
		t.Fatalf("an open stream is not an outage: %v", got)
	}
	d.Conn("phone", -1)
	seen("phone", 30*time.Minute) // back, then quiet again, more than an hour after the last alarm
	d.Watch(10 * time.Minute)
	if len(got) != 2 {
		t.Fatalf("a new outage alarms again: %v", got)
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
