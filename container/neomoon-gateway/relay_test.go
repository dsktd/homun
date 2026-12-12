package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// A fake owner: the shim's wire as design/session-shim describes it, over the session daemon's own
// golden state (tests/fixtures/session/plain.state.json). It answers hello with a snapshot, or with
// nothing when the cursor is current, then pushes what the test sends on `push`; an op gets an ack,
// or the refusal `input disabled` when input is off. The lines it received are kept in `got`.
type fakeOwner struct {
	mu    sync.Mutex
	got   []map[string]any
	input bool
	held  []string
}

func startOwner(t *testing.T, sock string, input bool) *fakeOwner {
	t.Helper()
	state, err := os.ReadFile("../../core/homund/tests/fixtures/session/plain.state.json")
	if err != nil {
		t.Fatal(err)
	}
	var doc any
	json.Unmarshal(state, &doc)
	snap, _ := json.Marshal(map[string]any{"type": "snapshot", "v": 1, "epoch": "e1", "seq": 5, "blocks_base": 0, "state": doc})
	os.MkdirAll(filepath.Dir(sock), 0o700)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	o := &fakeOwner{input: input}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go o.serve(c, string(snap))
		}
	}()
	return o
}

func (o *fakeOwner) serve(c net.Conn, snap string) {
	defer c.Close()
	sc := bufio.NewScanner(c)
	for sc.Scan() {
		var op map[string]any
		json.Unmarshal(sc.Bytes(), &op)
		o.mu.Lock()
		o.got = append(o.got, op)
		o.mu.Unlock()
		switch op["op"] {
		case "hello":
			switch op["since"] {
			case "e1-5": // current: nothing until something happens
				o.mu.Lock()
				for _, l := range o.held { // what the ring holds after the cursor
					c.Write([]byte(l + "\n"))
				}
				o.mu.Unlock()
			case "e1-3":
				c.Write([]byte(`{"type":"delta","epoch":"e1","seq":4,"op":"set","path":"/session/state","value":"running"}` + "\n"))
				c.Write([]byte(`{"type":"delta","epoch":"e1","seq":5,"op":"set","path":"/session/state","value":"idle"}` + "\n"))
			default:
				c.Write([]byte(snap + "\n"))
			}
		case "say", "approve", "deny", "interrupt":
			if !o.input {
				c.Write([]byte(`{"type":"ack","id":"` + op["id"].(string) + `","ok":false,"error":"input disabled"}` + "\n"))
			} else {
				c.Write([]byte(`{"type":"ack","id":"` + op["id"].(string) + `","ok":true}` + "\n"))
			}
		default:
			c.Write([]byte(`{"type":"ack","id":"` + op["id"].(string) + `","ok":false,"error":"unknown op"}` + "\n"))
		}
	}
}

func (o *fakeOwner) last() map[string]any {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.got[len(o.got)-1]
}

// relaySetup is a gateway whose owners' sockets are in a short temp dir (socket paths are short).
func relaySetup(t *testing.T) (*Server, string, string) {
	s, key, home := setup(t)
	dir, err := os.MkdirTemp("", "gw")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	s.services = dir
	// a second device: Talk but no Approve
	os.WriteFile(s.devices.path("talker"), []byte(`{"name":"talker","sha256":"`+hashKey("talk")+`"}`), 0o600)
	os.WriteFile(s.devices.path("viewer"), []byte(`{"name":"viewer","sha256":"`+hashKey("view")+`","readonly":true,"approve":true}`), 0o600)
	os.WriteFile(s.devices.path("neomoon-phone"), []byte(`{"name":"neomoon-phone","sha256":"`+hashKey(key)+`","approve":true}`), 0o600)
	_ = home
	return s, key, dir
}

func (s *Server) sock(doc string) string { return s.shimSock(doc) }

func TestRolesListsOnlyLiveOwners(t *testing.T) {
	s, key, dir := relaySetup(t)
	startOwner(t, s.sock("session/manager"), false)
	startOwner(t, s.sock("session/scout"), false)
	// a dead role: a socket file nobody listens on
	os.MkdirAll(filepath.Dir(s.sock("session/gone")), 0o700)
	l, _ := net.Listen("unix", s.sock("session/gone"))
	l.Close()
	os.MkdirAll(filepath.Join(dir, "plain"), 0o700)
	rec := do(t, s, key, "GET", "/roles", "")
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != `{"roles":["manager","scout"]}` {
		t.Fatalf("roles: %d %q", rec.Code, rec.Body.String())
	}
	if do(t, s, "nope", "GET", "/roles", "").Code != 401 {
		t.Fatal("a wrong key must be refused")
	}
	if do(t, s, key, "POST", "/roles", "").Code != 405 {
		t.Fatal("GET only")
	}
}

func TestStateSnapshotThenDeltasThenLongPoll(t *testing.T) {
	s, key, _ := relaySetup(t)
	owner := startOwner(t, s.sock("session/manager"), false)

	rec := do(t, s, key, "GET", "/state/session/manager", "")
	if rec.Code != 200 || rec.Header().Get("X-Neomoon-Cursor") != "e1-5" || !strings.Contains(rec.Body.String(), `"type":"snapshot"`) {
		t.Fatalf("snapshot: %d %v %.80s", rec.Code, rec.Header(), rec.Body.String())
	}
	rec = do(t, s, key, "GET", "/state/session/manager?since=e1-3", "")
	if n := strings.Count(rec.Body.String(), "\n"); n != 2 || rec.Header().Get("X-Neomoon-Cursor") != "e1-5" {
		t.Fatalf("deltas: %d lines, cursor %q", n, rec.Header().Get("X-Neomoon-Cursor"))
	}
	if owner.last()["since"] != "e1-3" {
		t.Fatalf("the cursor must reach the owner: %v", owner.last())
	}
	// current cursor: nothing within the wait is a 204 with the same cursor, then a push wakes a poll
	rec = do(t, s, key, "GET", "/state/session/manager?since=e1-5&wait=1", "")
	if rec.Code != 204 || rec.Header().Get("X-Neomoon-Cursor") != "e1-5" {
		t.Fatalf("idle poll: %d %v", rec.Code, rec.Header())
	}
	owner.held = append(owner.held, `{"type":"delta","epoch":"e1","seq":6,"op":"set","path":"/session/state","value":"running"}`)
	rec = do(t, s, key, "GET", "/state/session/manager?since=e1-5&wait=5", "")
	if rec.Code != 200 || rec.Header().Get("X-Neomoon-Cursor") != "e1-6" {
		t.Fatalf("woken poll: %d %v %s", rec.Code, rec.Header(), rec.Body.String())
	}
}

func TestStateChecksKeyAndNames(t *testing.T) {
	s, key, _ := relaySetup(t)
	for _, c := range []struct {
		key, path string
		code      int
	}{
		{"", "/state/tasks", 401},
		{"wrong", "/state/tasks", 401},
		{key, "/state/nothing", 404},
		{key, "/state/session/x/y", 404},
		{key, "/state/session/Bad", 404},
		{key, "/state/tasks?since=bad", 400},
		{key, "/state/tasks?wait=x", 400},
		{key, "/state/tasks", 404}, // no owner socket yet
	} {
		if rec := do(t, s, c.key, "GET", c.path, ""); rec.Code != c.code {
			t.Errorf("%s with key %q: %d, want %d", c.path, c.key, rec.Code, c.code)
		}
	}
	if rec := do(t, s, key, "POST", "/state/tasks", ""); rec.Code != 405 {
		t.Errorf("POST /state: %d", rec.Code)
	}
}

func TestTasksAndInboxAreServedFromTheDocsSockets(t *testing.T) {
	s, key, _ := relaySetup(t)
	startOwner(t, s.sock("tasks"), false)
	startOwner(t, s.sock("inbox"), false)
	startOwner(t, s.sock("look"), false) // the desktop's look rides the same relay
	for _, doc := range []string{"tasks", "inbox", "look"} {
		if rec := do(t, s, key, "GET", "/state/"+doc, ""); rec.Code != 200 {
			t.Errorf("%s: %d", doc, rec.Code)
		}
	}
}

func opJSON(op, extra string) string {
	return `{"role":"manager","op":"` + op + `","id":"i1"` + extra + `}`
}

func TestOpRightsPerOp(t *testing.T) {
	s, key, _ := relaySetup(t)
	owner := startOwner(t, s.sock("session/manager"), true)
	cases := []struct {
		name, key, op string
		code          int
	}{
		{"say with Talk", "talk", opJSON("say", `,"text":"hi"`), 200},
		{"approve without Approve", "talk", opJSON("approve", `,"permission":"p1"`), 403},
		{"deny without Approve", "talk", opJSON("deny", `,"permission":"p1"`), 403},
		{"interrupt without Approve", "talk", opJSON("interrupt", ``), 403},
		{"stop without Approve", "talk", opJSON("stop", ``), 403},
		{"approve with Approve", key, opJSON("approve", `,"permission":"p1"`), 200},
		{"interrupt with Approve", key, opJSON("interrupt", ``), 200},
		{"read-only cannot say", "view", opJSON("say", `,"text":"hi"`), 403},
		{"read-only cannot approve", "view", opJSON("approve", `,"permission":"p1"`), 403},
		{"unknown op", key, opJSON("rm", ``), 400},
		{"no key", "", opJSON("say", `,"text":"hi"`), 401},
	}
	for _, c := range cases {
		rec := do(t, s, c.key, "POST", "/op", c.op)
		if rec.Code != c.code {
			t.Errorf("%s: %d, want %d (%s)", c.name, rec.Code, c.code, rec.Body.String())
		}
		if c.code == 403 && !strings.Contains(rec.Body.String(), `"ok":false`) {
			t.Errorf("%s: a refusal is an ack with ok false: %s", c.name, rec.Body.String())
		}
	}
	if rec := do(t, s, "talk", "POST", "/op", opJSON("say", `,"text":"hi"`)); !strings.Contains(rec.Body.String(), `"ok":true`) {
		t.Errorf("say ack: %s", rec.Body.String())
	}
	// a refused op never reached the owner: every op it saw was a say or an allowed approve/interrupt
	for _, g := range owner.got {
		if g["op"] == "deny" || g["op"] == "stop" {
			t.Errorf("refused op reached the owner: %v", g)
		}
	}
	if rec := do(t, s, key, "GET", "/op", ""); rec.Code != 405 {
		t.Errorf("GET /op: %d", rec.Code)
	}
}

func TestOpSetsTheDeviceAndForwardsOnlyItsFields(t *testing.T) {
	s, _, _ := relaySetup(t)
	owner := startOwner(t, s.sock("session/manager"), true)
	rec := do(t, s, "talk", "POST", "/op", opJSON("say", `,"text":"hi","agent":"a1","device":"neomoon-desktop","admin":true`))
	if rec.Code != 200 {
		t.Fatal(rec.Body.String())
	}
	got := owner.last()
	if got["device"] != "talker" || got["admin"] != nil || got["role"] != nil || got["text"] != "hi" || got["agent"] != "a1" {
		t.Fatalf("forwarded %v", got)
	}
}

func TestOpOnARoleWithInputOffIsTheOwnersVisibleRefusal(t *testing.T) {
	s, _, _ := relaySetup(t)
	startOwner(t, s.sock("session/manager"), false)
	rec := do(t, s, "talk", "POST", "/op", opJSON("say", `,"text":"hi"`))
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), `"error":"input disabled"`) {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
}

func TestOpRoleErrors(t *testing.T) {
	s, _, _ := relaySetup(t)
	for body, code := range map[string]int{
		`{"op":"say","id":"1","text":"x"}`:                 400, // no role
		`{"role":"../x","op":"say","id":"1","text":"x"}`:   400,
		`{"role":"nobody","op":"say","id":"1","text":"x"}`: 404, // no socket
		`not json`: 400,
	} {
		if rec := do(t, s, "talk", "POST", "/op", body); rec.Code != code {
			t.Errorf("%s: %d, want %d", body, rec.Code, code)
		}
	}
}

func TestPollEndsWhenTheRequestIsCanceled(t *testing.T) {
	s, _, _ := relaySetup(t)
	startOwner(t, s.sock("session/manager"), false)
	done := make(chan struct{})
	go func() {
		req := httptest.NewRequest("GET", "/state/session/manager?since=e1-5&wait=50", nil)
		req.Header.Set("X-Homun-Key", "talk")
		ctx, cancel := context.WithCancel(req.Context())
		go func() { time.Sleep(100 * time.Millisecond); cancel() }()
		s.Handler().ServeHTTP(httptest.NewRecorder(), req.WithContext(ctx))
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("the poll outlived its request")
	}
}

// The client's hello reaches the owner as it is (tracker 322): the kinds and the schema the new
// tree's client records in tests/contract/shim-client-hello.json, and nothing when a client sends
// none, which is the hello an owner has always had. The gateway's own hello for an op names none.
func TestStatePassesTheClientsHelloToTheOwner(t *testing.T) {
	s, key, _ := relaySetup(t)
	owner := startOwner(t, s.sock("session/manager"), true)
	raw, err := os.ReadFile(filepath.Join(contractDir, "shim-client-hello.json"))
	if err != nil {
		t.Fatal(err)
	}
	var recorded struct {
		Kinds  []string `json:"kinds"`
		Schema int      `json:"schema"`
	}
	if json.Unmarshal(raw, &recorded) != nil || len(recorded.Kinds) == 0 {
		t.Fatalf("the recorded hello: %s", raw)
	}
	path := "/state/session/manager?wait=1&kinds=" + strings.Join(recorded.Kinds, ",") + "&schema=1"
	if rec := do(t, s, key, "GET", path, ""); rec.Code != 200 {
		t.Fatalf("with kinds: %d %s", rec.Code, rec.Body.String())
	}
	got, _ := json.Marshal(owner.last())
	want, _ := json.Marshal(map[string]any{"op": "hello", "v": []int{1}, "kinds": recorded.Kinds, "schema": recorded.Schema})
	if string(got) != string(want) {
		t.Fatalf("the owner got %s, want %s", got, want)
	}
	old := `{"op":"hello","v":[1]}`
	do(t, s, key, "GET", "/state/session/manager", "")
	if got, _ := json.Marshal(owner.last()); string(got) != old {
		t.Fatalf("a client without kinds must give the old hello, got %s", got)
	}
	// a window (the turns of a first snapshot) is passed as a number, and checked
	do(t, s, key, "GET", "/state/session/manager?wait=1&window=6", "")
	if got, _ := json.Marshal(owner.last()); string(got) != `{"op":"hello","v":[1],"window":6}` {
		t.Fatalf("the hello with a window: %s", got)
	}
	if rec := do(t, s, key, "GET", "/state/session/manager?window=x", ""); rec.Code != 400 {
		t.Fatalf("a bad window: %d", rec.Code)
	}
	do(t, s, key, "GET", "/state/session/manager", "")
	do(t, s, key, "POST", "/op", `{"role":"manager","op":"say","id":"k1","text":"hi"}`)
	owner.mu.Lock()
	first, _ := json.Marshal(owner.got[len(owner.got)-2])
	owner.mu.Unlock()
	if string(first) != old {
		t.Fatalf("the hello of an op: %s", first)
	}
	for _, q := range []string{"kinds=Snapshot", "kinds=a,,b", "kinds=a%20b", "kinds=" + strings.Repeat("a,", 64) + "a", "schema=x", "schema=-1"} {
		if rec := do(t, s, key, "GET", "/state/session/manager?"+q, ""); rec.Code != 400 {
			t.Fatalf("%s: %d", q, rec.Code)
		}
	}
}
