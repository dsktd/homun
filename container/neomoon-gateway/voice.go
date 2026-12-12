package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// POST /voice, body {"text": "<what was said>"}: one spoken question for the voice role, answered
// in the same request. The gateway drops requests/<id>.json into the voice role's directory and
// waits for answers/<id>.json ({"text", "speak"?}) until the timeout. Only a device with approve
// may ask, and only while <dir>/enabled exists: the role is off until the user turns it on.

const (
	voiceMaxText     = 2000
	voiceWaitDefault = 8 * time.Second
)

type voiceAnswer struct {
	Text  string `json:"text"`
	Speak string `json:"speak,omitempty"` // a shorter line for TextToSpeech; Text when empty
}

func (s *Server) voiceAsk(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	if !dev.Approve || dev.ReadOnly {
		http.Error(w, errDenied.Error(), http.StatusForbidden)
		return
	}
	if _, err := os.Stat(filepath.Join(s.voice, "enabled")); err != nil {
		http.Error(w, "voice: the voice role is off", http.StatusServiceUnavailable)
		return
	}
	var q struct {
		Text string `json:"text"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 8<<10)).Decode(&q); err != nil {
		http.Error(w, "voice: bad body: "+err.Error(), http.StatusBadRequest)
		return
	}
	q.Text = strings.TrimSpace(q.Text)
	if q.Text == "" || len(q.Text) > voiceMaxText {
		http.Error(w, "voice: text must be 1 to 2000 bytes", http.StatusBadRequest)
		return
	}
	id := voiceID()
	body, _ := json.Marshal(map[string]any{"id": id, "device": dev.Name, "text": q.Text, "ts": time.Now().Unix()})
	reqDir := filepath.Join(s.voice, "requests")
	if err := os.MkdirAll(reqDir, 0o700); err != nil {
		http.Error(w, "voice: "+err.Error(), http.StatusInternalServerError)
		return
	}
	reqPath := filepath.Join(reqDir, id+".json")
	if err := writeAtomic(reqPath, body); err != nil {
		http.Error(w, "voice: "+err.Error(), http.StatusInternalServerError)
		return
	}
	start := time.Now()
	ans, found := s.voiceWaitFor(r, id)
	os.Remove(reqPath)
	if !found {
		log.Printf("voice: %s %s: no answer after %v", dev.Name, id, time.Since(start).Round(time.Millisecond))
		http.Error(w, "voice: no answer in time", http.StatusGatewayTimeout)
		return
	}
	if ans.Speak == "" {
		ans.Speak = ans.Text
	}
	log.Printf("voice: %s %s answered in %v", dev.Name, id, time.Since(start).Round(time.Millisecond))
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"ok": true, "id": id, "text": ans.Text, "speak": ans.Speak})
}

// voiceWaitFor polls answers/<id>.json until it parses, the client leaves or the timeout ends;
// a read answer is removed.
func (s *Server) voiceWaitFor(r *http.Request, id string) (voiceAnswer, bool) {
	wait := s.voiceWait
	if wait <= 0 {
		wait = voiceWaitDefault
	}
	path := filepath.Join(s.voice, "answers", id+".json")
	deadline := time.NewTimer(wait)
	defer deadline.Stop()
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for {
		var ans voiceAnswer
		if body, err := os.ReadFile(path); err == nil && json.Unmarshal(body, &ans) == nil && ans.Text != "" {
			os.Remove(path)
			return ans, true
		}
		select {
		case <-r.Context().Done():
			return voiceAnswer{}, false
		case <-deadline.C:
			return voiceAnswer{}, false
		case <-tick.C:
		}
	}
}

func voiceID() string {
	b := make([]byte, 8)
	rand.Read(b)
	return hex.EncodeToString(b)
}
