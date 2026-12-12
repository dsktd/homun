package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// boxSetup: a role "robot" whose box.chat is a socket answered by REPLY (nothing listens when
// REPLY is nil); the phone's compose goes there.
func boxSetup(t *testing.T, reply func(net.Conn)) (*Server, string, string) {
	t.Helper()
	s, key, home := setup(t)
	dir, _ := os.MkdirTemp("", "bx")
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "c.sock")
	roles := filepath.Join(dir, "roles.json")
	os.WriteFile(roles, []byte(`{"robot":{"name":"Robot","box":{"chat":"`+sock+`"}}}`), 0o600)
	t.Setenv("ROLES_FILE", roles)
	if reply != nil {
		ln, err := net.Listen("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ln.Close() })
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				go func() { defer c.Close(); reply(c) }()
			}
		}()
	}
	return s, key, filepath.Join(home, "claude/.services/robot-chat/neomoon-phone.jsonl")
}

// boxLog waits for the log to hold N lines.
func boxLog(t *testing.T, file string, n int) []string {
	t.Helper()
	for i := 0; i < 100; i++ {
		raw, _ := os.ReadFile(file)
		if lines := strings.Split(strings.TrimSpace(string(raw)), "\n"); len(lines) >= n && lines[0] != "" {
			return lines
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("log %s has fewer than %d lines", file, n)
	return nil
}

func boxCompose(t *testing.T, s *Server, key string) {
	t.Helper()
	r := do(t, s, key, "POST", "/act", `{"id":"b1","kind":"compose","args":{"role":"robot","text":"hello"}}`)
	if !strings.Contains(r.Body.String(), `"ok":true`) {
		t.Fatalf("compose: %s", r.Body.String())
	}
}

func TestBoxChatAnswer(t *testing.T) {
	s, key, log := boxSetup(t, func(c net.Conn) {
		buf := make([]byte, 512)
		n, _ := c.Read(buf)
		if !strings.Contains(string(buf[:n]), `"session":"neomoon-phone"`) || !strings.Contains(string(buf[:n]), `"text":"hello"`) {
			c.Write([]byte(`{"ok":false,"error":"bad request"}` + "\n"))
			return
		}
		c.Write([]byte(`{"ok":true,"lines":["one","two"]}` + "\n"))
	})
	boxCompose(t, s, key)
	lines := boxLog(t, log, 2)
	if !strings.Contains(lines[0], `"who":"user"`) || !strings.Contains(lines[1], `"who":"bot"`) || !strings.Contains(lines[1], `one\ntwo`) {
		t.Fatalf("turns: %v", lines)
	}
	if _, err := os.Stat(filepath.Join(s.actor.bus, "robot")); err == nil {
		t.Fatal("a box role's words must not sit in the bus")
	}
}

func TestBoxChatRefusalAndNoSocket(t *testing.T) {
	s, key, log := boxSetup(t, func(c net.Conn) { c.Write([]byte(`{"ok":false,"error":"no such session"}` + "\n")) })
	boxCompose(t, s, key)
	if l := boxLog(t, log, 2); !strings.Contains(l[1], `"who":"error"`) || !strings.Contains(l[1], "no such session") {
		t.Fatalf("refusal: %v", l)
	}
	s, key, log = boxSetup(t, nil)
	boxCompose(t, s, key)
	if l := boxLog(t, log, 2); !strings.Contains(l[1], `"who":"error"`) || !strings.Contains(l[1], "cannot reach") {
		t.Fatalf("no socket: %v", l)
	}
}

func TestBoxChatClosedAndNotJSON(t *testing.T) {
	s, key, log := boxSetup(t, func(c net.Conn) {})
	boxCompose(t, s, key)
	if l := boxLog(t, log, 2); !strings.Contains(l[1], "closed the connection") {
		t.Fatalf("closed: %v", l)
	}
	s, key, log = boxSetup(t, func(c net.Conn) { c.Write([]byte("hi\n")) })
	boxCompose(t, s, key)
	if l := boxLog(t, log, 2); !strings.Contains(l[1], "not JSON") {
		t.Fatalf("not json: %v", l)
	}
}

func TestBoxChatTimeout(t *testing.T) {
	old := boxChatTimeout
	boxChatTimeout = 100 * time.Millisecond
	t.Cleanup(func() { boxChatTimeout = old })
	s, key, log := boxSetup(t, func(c net.Conn) { time.Sleep(time.Second) })
	boxCompose(t, s, key)
	if l := boxLog(t, log, 2); !strings.Contains(l[1], "no reply in") {
		t.Fatalf("timeout: %v", l)
	}
}

func TestBoxChatJournalSource(t *testing.T) {
	s, _, _ := setup(t)
	s.actor.boxTurn("robot", "neomoon-phone", "bot", "hi")
	srcs, _ := ParseSources(defaultSources, filepath.Dir(filepath.Dir(filepath.Dir(s.actor.bus))))
	s.journal.Scan(srcs)
	var got []Record
	for _, r := range s.journal.Snapshot(50, 1<<20) {
		if r.Kind == "boxchat" {
			got = append(got, r)
		}
	}
	if len(got) != 1 || got[0].Source != "robot/neomoon-phone" {
		t.Fatalf("boxchat records: %+v", got)
	}
	for _, r := range s.journal.Snapshot(50, 1<<20) {
		if r.Kind == "bus" && r.Source != "user" {
			t.Fatalf("bus source renamed: %+v", r)
		}
	}
}
