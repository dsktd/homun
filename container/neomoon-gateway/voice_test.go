package main

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func voiceSetup(t *testing.T, approve, enabled bool) (*Server, string) {
	s, key, home := setup(t)
	s.voice = filepath.Join(home, "voice")
	s.voiceWait = 2 * time.Second
	os.MkdirAll(s.voice, 0o700)
	if enabled {
		os.WriteFile(filepath.Join(s.voice, "enabled"), nil, 0o600)
	}
	dev := `{"name":"phone","sha256":"` + hashKey(key) + `","approve":` + map[bool]string{true: "true", false: "false"}[approve] + `}`
	os.WriteFile(s.devices.path("phone"), []byte(dev), 0o600)
	return s, key
}

func ask(s *Server, key, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest("POST", "/voice", strings.NewReader(body))
	req.Header.Set("X-Homun-Key", key)
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, req)
	return rec
}

// answerer plays the voice role: it answers the first request it sees.
func answerer(t *testing.T, dir, text string) {
	go func() {
		for i := 0; i < 100; i++ {
			files, _ := filepath.Glob(filepath.Join(dir, "requests", "*.json"))
			if len(files) > 0 {
				var q struct{ ID, Text, Device string }
				body, _ := os.ReadFile(files[0])
				json.Unmarshal(body, &q)
				os.MkdirAll(filepath.Join(dir, "answers"), 0o700)
				os.WriteFile(filepath.Join(dir, "answers", q.ID+".json"), []byte(`{"text":"`+text+` `+q.Text+`"}`), 0o600)
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
}

func TestVoiceAnswered(t *testing.T) {
	s, key := voiceSetup(t, true, true)
	answerer(t, s.voice, "heard")
	rec := ask(s, key, `{"text":"lights off"}`)
	if rec.Code != 200 {
		t.Fatalf("got %d %s", rec.Code, rec.Body)
	}
	var res struct{ Text, Speak string }
	json.Unmarshal(rec.Body.Bytes(), &res)
	if res.Text != "heard lights off" || res.Speak != res.Text {
		t.Fatalf("reply %s", rec.Body)
	}
	if left, _ := filepath.Glob(filepath.Join(s.voice, "*", "*.json")); len(left) != 0 {
		t.Fatalf("left behind: %v", left)
	}
}

func TestVoiceRefusals(t *testing.T) {
	s, key := voiceSetup(t, false, true)
	if rec := ask(s, key, `{"text":"hi"}`); rec.Code != 403 {
		t.Fatalf("no approve: got %d", rec.Code)
	}
	s, key = voiceSetup(t, true, false)
	if rec := ask(s, key, `{"text":"hi"}`); rec.Code != 503 {
		t.Fatalf("role off: got %d", rec.Code)
	}
	s, key = voiceSetup(t, true, true)
	if rec := ask(s, "nope", `{"text":"hi"}`); rec.Code != 401 {
		t.Fatalf("bad key: got %d", rec.Code)
	}
	if rec := ask(s, key, `{"text":"  "}`); rec.Code != 400 {
		t.Fatalf("empty: got %d", rec.Code)
	}
}

func TestVoiceTimeout(t *testing.T) {
	s, key := voiceSetup(t, true, true)
	s.voiceWait = 100 * time.Millisecond
	if rec := ask(s, key, `{"text":"hi"}`); rec.Code != 504 {
		t.Fatalf("got %d", rec.Code)
	}
	if left, _ := filepath.Glob(filepath.Join(s.voice, "requests", "*.json")); len(left) != 0 {
		t.Fatalf("a timed-out request must be withdrawn: %v", left)
	}
}
