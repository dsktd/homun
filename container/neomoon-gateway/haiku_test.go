package main

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeHaiku answers like the service and records every request body it got.
func fakeHaiku(t *testing.T, status int, reply string) (string, *[]map[string]any) {
	dir, err := os.MkdirTemp("/tmp", "haiku")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	var got []map[string]any
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req map[string]any
		raw, _ := io.ReadAll(r.Body)
		json.Unmarshal(raw, &req)
		req["_path"] = r.Method + " " + r.URL.Path
		got = append(got, req)
		w.WriteHeader(status)
		io.WriteString(w, reply)
	})}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return sock, &got
}

func haikuActor(t *testing.T, sock string) *Actor {
	return &Actor{now: time.Now, done: map[string]Result{}, haiku: &Haiku{sock: sock, now: time.Now},
		logFile: filepath.Join(t.TempDir(), "actions.jsonl")}
}

func TestHaikuForwardsToTheServiceAndReturnsItsText(t *testing.T) {
	sock, got := fakeHaiku(t, 200, `{"text": "an answer", "latency_ms": 12, "extra": "x"}`)
	a := haikuActor(t, sock)
	// no approve needed: the answer is only text
	r := a.Do(Device{Name: "phone"}, Action{ID: "h1", Kind: "haiku", Args: map[string]string{
		"kind": "actions", "system": "sys", "prompt": "s3cret prompt", "max_tokens": "40"}})
	if !r.OK || r.Reply != `{"latency_ms":12,"text":"an answer"}` {
		t.Fatalf("reply: %+v", r)
	}
	req := (*got)[0]
	if req["_path"] != "POST /" || req["kind"] != "actions" || req["system"] != "sys" ||
		req["prompt"] != "s3cret prompt" || req["max_tokens"] != float64(40) {
		t.Fatalf("request: %v", req)
	}
	if log, _ := os.ReadFile(a.logFile); strings.Contains(string(log), "s3cret") || strings.Contains(string(log), "an answer") {
		t.Fatalf("the action log has the call's text: %s", log)
	}
	if r := a.Do(Device{Name: "ro", ReadOnly: true}, Action{ID: "h2", Kind: "haiku", Args: map[string]string{"kind": "explain", "prompt": "p"}}); r.OK {
		t.Fatalf("a read-only device asked: %+v", r)
	}
	if r := a.Do(Device{Name: "phone"}, Action{ID: "h3", Kind: "haiku", Args: map[string]string{"kind": "explain", "prompt": "p", "max_tokens": "many"}}); r.OK || len(*got) != 1 {
		t.Fatalf("a bad max_tokens went on: %+v", r)
	}
}

func TestHaikuHandsOnTheServiceRefusal(t *testing.T) {
	sock, _ := fakeHaiku(t, 400, `{"error": "kind is actions, complete or explain"}`)
	r := haikuActor(t, sock).Do(Device{Name: "phone"}, Action{ID: "h1", Kind: "haiku", Args: map[string]string{"kind": "chat", "prompt": "p"}})
	if r.OK || r.Error != "kind is actions, complete or explain" {
		t.Fatalf("reply: %+v", r)
	}
	r = haikuActor(t, filepath.Join(t.TempDir(), "none")).Do(Device{Name: "phone"}, Action{ID: "h1", Kind: "haiku", Args: map[string]string{"kind": "explain", "prompt": "p"}})
	if r.OK || r.Error != "the haiku service is not running" {
		t.Fatalf("no service: %+v", r)
	}
}

func TestHaikuRateCapIsPerDevice(t *testing.T) {
	sock, got := fakeHaiku(t, 200, `{"text": "x", "latency_ms": 1}`)
	a := haikuActor(t, sock)
	now := time.Unix(1000, 0)
	a.haiku.now = func() time.Time { return now }
	ask := func(dev, id string) Result {
		return a.Do(Device{Name: dev}, Action{ID: id, Kind: "haiku", Args: map[string]string{"kind": "explain", "prompt": "p"}})
	}
	for i := 0; i < haikuPerMinute; i++ {
		if r := ask("phone", "a"+string(rune('A'+i))); !r.OK {
			t.Fatalf("call %d: %+v", i, r)
		}
	}
	if r := ask("phone", "over"); r.OK || len(*got) != haikuPerMinute {
		t.Fatalf("over the cap: %+v after %d", r, len(*got))
	}
	if r := ask("tab", "other"); !r.OK {
		t.Fatalf("another device: %+v", r)
	}
	now = now.Add(time.Minute)
	if r := ask("phone", "later"); !r.OK {
		t.Fatalf("a minute later: %+v", r)
	}
}
