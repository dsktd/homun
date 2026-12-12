package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type pushRig struct {
	p    *Pusher
	a    *Actor
	dev  Device
	mu   sync.Mutex
	got  []Push
	srv  *httptest.Server
	appr string
}

func newPushRig(t *testing.T, status int) *pushRig {
	t.Helper()
	dir := t.TempDir()
	devices := Devices{dir: filepath.Join(dir, "devices")}
	os.MkdirAll(devices.dir, 0o700)
	dev := Device{Name: "neomoon-phone", Hash: hashKey("k")}
	body, _ := json.Marshal(dev)
	os.WriteFile(devices.path(dev.Name), body, 0o600)
	rig := &pushRig{dev: dev, appr: filepath.Join(dir, "approve")}
	os.MkdirAll(filepath.Join(rig.appr, "requests"), 0o700)
	rig.srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var m Push
		b, _ := io.ReadAll(r.Body)
		json.Unmarshal(b, &m)
		rig.mu.Lock()
		rig.got = append(rig.got, m)
		rig.mu.Unlock()
		w.WriteHeader(status)
	}))
	t.Cleanup(rig.srv.Close)
	rig.p = newPusher(devices, rig.appr)
	rig.p.client = rig.srv.Client()
	rig.a = &Actor{logFile: filepath.Join(dir, "actions.jsonl"), now: time.Now, done: map[string]Result{}, pusher: rig.p}
	return rig
}

func (r *pushRig) register(t *testing.T, endpoint string) Result {
	t.Helper()
	return r.a.Do(r.dev, Action{ID: fmt.Sprint(time.Now().UnixNano()), Kind: "push", Args: map[string]string{"endpoint": endpoint}})
}

func (r *pushRig) pushes() []Push {
	r.p.wg.Wait()
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]Push(nil), r.got...)
}

func busRecord(to, msg string, ts int64) Record {
	data, _ := json.Marshal(map[string]any{"from": "manager", "to": to, "alarm": "push", "msg": msg, "ts": ts})
	return Record{Kind: "bus", Source: to, Data: data}
}

func TestPushNothingWithoutEndpoint(t *testing.T) {
	r := newPushRig(t, 200)
	r.p.Record(busRecord("user", "hi", time.Now().Unix()))
	if got := r.pushes(); len(got) != 0 {
		t.Fatalf("pushed with no endpoint: %v", got)
	}
}

func TestPushBusToUser(t *testing.T) {
	r := newPushRig(t, 200)
	if res := r.register(t, r.srv.URL+"/up"); !res.OK {
		t.Fatal(res.Error)
	}
	r.p.Record(busRecord("user", "step 1 landed", time.Now().Unix()))
	r.p.Record(busRecord("manager", "not for the user", time.Now().Unix()))
	r.p.Record(busRecord("user", "old backlog", time.Now().Add(-time.Hour).Unix()))
	got := r.pushes()
	want := Push{Title: "manager: push", Message: "step 1 landed", Target: "role=manager"}
	if len(got) != 1 || got[0] != want {
		t.Fatalf("got %v, want [%v]", got, want)
	}
}

func TestPushApprovalOnceWithoutInput(t *testing.T) {
	r := newPushRig(t, 200)
	r.register(t, r.srv.URL)
	req := `{"id":"1-2","tool":"Bash","summary":"secret","input":{"command":"echo TOKEN"},"since":%d,"timeout":300}`
	os.WriteFile(filepath.Join(r.appr, "requests", "1-2.json"), []byte(fmt.Sprintf(req, time.Now().Unix())), 0o600)
	scene := Record{Kind: "scene", Source: "approve.json", Data: []byte(`{}`)}
	r.p.Record(scene)
	r.p.Record(scene)
	got := r.pushes()
	if len(got) != 1 || got[0].Message != "Bash" || got[0].Target != "region=main" {
		t.Fatalf("got %v", got)
	}
	if b, _ := json.Marshal(got[0]); strings.Contains(string(b), "TOKEN") || strings.Contains(string(b), "secret") {
		t.Fatalf("payload carries request content: %s", b)
	}
}

func TestPushFailureDoesNotBreak(t *testing.T) {
	r := newPushRig(t, 500)
	r.register(t, r.srv.URL)
	j := NewJournal(1)
	j.notify = r.p.Record
	data, _ := json.Marshal(map[string]any{"from": "manager", "to": "user", "msg": "x", "ts": time.Now().Unix()})
	j.add("bus", "user", data)
	if len(r.pushes()) != 1 || j.Cursor() != "1-1" {
		t.Fatal("a failed push must still record the event")
	}
}

func TestPushRegisterChecks(t *testing.T) {
	r := newPushRig(t, 200)
	for _, bad := range []string{"http://x/up", "file:///etc/passwd", "https://u:p@x/", "https:///nohost", "https://x/" + strings.Repeat("a", 1100)} {
		if res := r.register(t, bad); res.OK {
			t.Errorf("accepted %q", bad)
		}
	}
	r.register(t, r.srv.URL)
	if len(r.p.endpoints()) != 1 {
		t.Fatal("not stored")
	}
	if res := r.register(t, ""); !res.OK || len(r.p.endpoints()) != 0 {
		t.Fatal("empty endpoint must unregister")
	}
	r.register(t, r.srv.URL)
	os.Remove(r.p.devices.path(r.dev.Name))
	if len(r.p.endpoints()) != 0 {
		t.Fatal("a removed device's endpoint is still posted to")
	}
}

func TestPushClientRefusesNonPublic(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("reached a loopback server") }))
	defer srv.Close()
	for _, u := range []string{srv.URL, "http://192.168.1.1/", "http://169.254.169.254/", "http://100.64.0.1/", "http://[::1]/"} {
		if resp, err := pushClient().Post(u, "application/json", nil); err == nil {
			resp.Body.Close()
			t.Errorf("%s was posted to", u)
		}
	}
}

func TestPushReadOnlyMayRegister(t *testing.T) {
	r := newPushRig(t, 200)
	r.dev.ReadOnly = true
	if res := r.register(t, r.srv.URL); !res.OK {
		t.Fatal(res.Error)
	}
}
