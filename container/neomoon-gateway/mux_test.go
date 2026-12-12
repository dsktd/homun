package main

import (
	"bufio"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// muxClient is a client of /mux over a real connection: frames come out of the stream, up goes a POST.
type muxClient struct {
	t       *testing.T
	srv     *httptest.Server
	key     string
	sid     string
	frames  chan map[string]any
	resp    *http.Response
	skipped []map[string]any // frames passed over, still there for a later next
}

func openMux(t *testing.T, s *Server, key string) *muxClient {
	t.Helper()
	srv := httptest.NewServer(s.Handler())
	t.Cleanup(srv.Close)
	req, _ := http.NewRequest("GET", srv.URL+"/mux?caps=mux", nil)
	req.Header.Set(keyHeader, key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("mux: %v %v", err, resp)
	}
	c := &muxClient{t: t, srv: srv, key: key, frames: make(chan map[string]any, 64), resp: resp}
	t.Cleanup(func() { resp.Body.Close() })
	go func() {
		sc := bufio.NewScanner(resp.Body)
		sc.Buffer(make([]byte, 64<<10), 8<<20)
		for sc.Scan() {
			var f map[string]any
			json.Unmarshal(sc.Bytes(), &f)
			c.frames <- f
		}
		close(c.frames)
	}()
	h := c.next(func(f map[string]any) bool { return f["type"] == "hello" })
	c.sid, _ = h["sid"].(string)
	return c
}

// next waits for the first frame that WANT accepts; the others (roles, bundle) are skipped.
func (c *muxClient) next(want func(map[string]any) bool) map[string]any {
	c.t.Helper()
	for i, f := range c.skipped {
		if want(f) {
			c.skipped = append(c.skipped[:i], c.skipped[i+1:]...)
			return f
		}
	}
	for {
		select {
		case f, ok := <-c.frames:
			if !ok {
				c.t.Fatal("the channel closed")
			}
			if want(f) {
				return f
			}
			c.skipped = append(c.skipped, f)
		case <-time.After(5 * time.Second):
			c.t.Fatal("no such frame in time")
		}
	}
}

func (c *muxClient) up(frames ...map[string]any) int {
	b, _ := json.Marshal(map[string]any{"frames": frames})
	req, _ := http.NewRequest("POST", c.srv.URL+"/mux/up?s="+c.sid, strings.NewReader(string(b)))
	req.Header.Set(keyHeader, c.key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		c.t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func isDoc(doc string) func(map[string]any) bool {
	return func(f map[string]any) bool { return f["doc"] == doc }
}

func TestMuxCarriesEveryDocumentOnOneConnection(t *testing.T) {
	s, key, _ := relaySetup(t)
	mgr := startOwner(t, s.sock("session/manager"), true)
	startOwner(t, s.sock("tasks"), false)
	c := openMux(t, s, key)

	if code := c.up(
		map[string]any{"k": "sub", "doc": "session/manager", "kinds": "snapshot,delta.set,ack", "schema": 1},
		map[string]any{"k": "sub", "doc": "tasks"},
	); code != 200 {
		t.Fatalf("up: %d", code)
	}
	snap := c.next(isDoc("session/manager"))
	if snap["epoch"] != "e1" || snap["seq"] != float64(5) || snap["line"].(map[string]any)["type"] != "snapshot" {
		t.Fatalf("snapshot frame: %v", snap)
	}
	c.next(isDoc("tasks"))
	if got := mgr.last(); got["kinds"] == nil || got["schema"] != float64(1) {
		t.Fatalf("the client's hello must reach the owner: %v", got)
	}
	roles := c.next(func(f map[string]any) bool { return f["type"] == "roles" })
	if r, _ := roles["roles"].([]any); len(r) != 1 || r[0] != "manager" {
		t.Fatalf("roles push: %v", roles)
	}
	// an op is acked in the same stream
	c.up(map[string]any{"k": "op", "body": map[string]any{"op": "say", "role": "manager", "id": "x1", "text": "hi"}})
	ack := c.next(func(f map[string]any) bool { return f["type"] == "ack" })
	if ack["id"] != "x1" || ack["ok"] != true {
		t.Fatalf("ack: %v", ack)
	}
	c.up(map[string]any{"k": "op", "body": map[string]any{"op": "bogus", "role": "manager", "id": "x2"}})
	if ack = c.next(func(f map[string]any) bool { return f["type"] == "ack" }); ack["ok"] != false {
		t.Fatalf("a refused op must be an ack with ok false: %v", ack)
	}
	// telemetry goes through the actor as on POST /act
	c.up(map[string]any{"k": "act", "body": map[string]any{"id": "t1", "kind": "nonsense"}})
	if ack = c.next(func(f map[string]any) bool { return f["id"] == "t1" }); ack["ok"] != false {
		t.Fatalf("act ack: %v", ack)
	}
}

func TestMuxResumesFromTheCursor(t *testing.T) {
	s, key, _ := relaySetup(t)
	owner := startOwner(t, s.sock("session/manager"), false)
	c := openMux(t, s, key)
	c.up(map[string]any{"k": "sub", "doc": "session/manager", "since": "e1-3"})
	a := c.next(isDoc("session/manager"))
	b := c.next(isDoc("session/manager"))
	if a["seq"] != float64(4) || b["seq"] != float64(5) || b["line"].(map[string]any)["type"] != "delta" {
		t.Fatalf("deltas after the cursor: %v %v", a, b)
	}
	if owner.last()["since"] != "e1-3" {
		t.Fatalf("cursor not passed: %v", owner.last())
	}
	// a second sub of the same doc without a cursor is a fresh snapshot
	c.up(map[string]any{"k": "sub", "doc": "session/manager"})
	if f := c.next(isDoc("session/manager")); f["line"].(map[string]any)["type"] != "snapshot" {
		t.Fatalf("snapshot expected: %v", f)
	}
	// a document nobody owns is lost, not a hang
	c.up(map[string]any{"k": "sub", "doc": "queue"})
	if f := c.next(func(f map[string]any) bool { return f["type"] == "lost" }); f["doc"] != "queue" || f["absent"] != true {
		t.Fatalf("a document with no owner is absent, not a lost link: %v", f)
	}
	// a document the gateway builds itself is served with no file behind it (empty), and is not lost
	c.up(map[string]any{"k": "sub", "doc": "stage"})
	if f := c.next(isDoc("stage")); f["line"].(map[string]any)["type"] != "snapshot" {
		t.Fatalf("stage: %v", f)
	}
}

func TestMuxFallsBackForAClientWithoutTheCapability(t *testing.T) {
	s, key, _ := relaySetup(t)
	startOwner(t, s.sock("session/manager"), false)
	if rec := do(t, s, key, "GET", "/mux", ""); rec.Code != 400 {
		t.Fatalf("no caps: %d", rec.Code)
	}
	if rec := do(t, s, "nope", "GET", "/mux?caps=mux", ""); rec.Code != 401 {
		t.Fatalf("key checked: %d", rec.Code)
	}
	// the old per-document route still answers
	if rec := do(t, s, key, "GET", "/state/session/manager", ""); rec.Code != 200 {
		t.Fatalf("old route: %d", rec.Code)
	}
	// a channel is its device's: another device cannot post into it
	c := openMux(t, s, key)
	req, _ := http.NewRequest("POST", c.srv.URL+"/mux/up?s="+c.sid, strings.NewReader(`{"frames":[]}`))
	req.Header.Set(keyHeader, "talk")
	resp, _ := http.DefaultClient.Do(req)
	resp.Body.Close()
	if resp.StatusCode != 404 {
		t.Fatalf("foreign post: %d", resp.StatusCode)
	}
	if code := (&muxClient{t: t, srv: c.srv, key: key, sid: "nope"}).up(); code != 404 {
		t.Fatalf("unknown channel: %d", code)
	}
}
