package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func agentActor(t *testing.T) (*Actor, *[][3]string) {
	links := filepath.Join(t.TempDir(), "links.jsonl")
	os.WriteFile(links, []byte(`{"agent": "a2a9621589fa78630", "status": "running"}`+"\n"+"not json\n"), 0o600)
	var sent [][3]string
	return &Actor{links: links, sendHook: func(_ Device, to, alarm, msg string) error {
		sent = append(sent, [3]string{to, alarm, msg})
		return nil
	}}, &sent
}

func TestAgentRequests(t *testing.T) {
	a, sent := agentActor(t)
	dev := Device{Name: "phone", Approve: true}
	id := "a2a9621589fa78630"
	if err := a.agent(dev, "stop", id, ""); err != nil {
		t.Fatal(err)
	}
	if err := a.agent(dev, "message", id, "use main\nplease"); err != nil {
		t.Fatal(err)
	}
	want := [][3]string{
		{"manager", "agent-stop", `{"agent":"a2a9621589fa78630","from":"device:phone","op":"stop"}`},
		{"manager", "agent-message", `{"agent":"a2a9621589fa78630","from":"device:phone","op":"message","text":"use main\nplease"}`},
	}
	if len(*sent) != 2 || (*sent)[0] != want[0] || (*sent)[1] != want[1] {
		t.Fatalf("sent %q", *sent)
	}
}

func TestAgentRefusals(t *testing.T) {
	a, sent := agentActor(t)
	dev := Device{Name: "phone", Approve: true}
	id := "a2a9621589fa78630"
	for name, c := range map[string][3]string{
		"unknown op":     {"kill", id, ""},
		"not an id":      {"stop", "../x", ""},
		"unlisted id":    {"stop", "abcdef0123456789", ""},
		"empty message":  {"message", id, "  "},
		"long message":   {"message", id, strings.Repeat("x", agentMax+1)},
		"stop with text": {"stop", id, "hi"},
	} {
		if err := a.agent(dev, c[0], c[1], c[2]); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if len(*sent) != 0 {
		t.Fatalf("sent %q", *sent)
	}
	// read-only and non-approving devices are refused before the request
	a.emacs = []string{"false"}
	a.done = map[string]Result{}
	a.now = time.Now
	a.logFile = filepath.Join(t.TempDir(), "log")
	for _, d := range []Device{{Name: "a", ReadOnly: true, Approve: true}, {Name: "b"}} {
		r := a.Do(d, Action{ID: "x1", Kind: "agent", Args: map[string]string{"op": "stop", "agent": id}})
		if r.OK {
			t.Errorf("%s: allowed", d.Name)
		}
	}
}
