package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"time"
)

// The live block: the reply a headless Manager is writing. Its broker folds the text deltas into
// stream/live.json ({"turn","text","state","tool","at"}); the gateway sends that file as one
// `live` record at most every liveEvery, each superseding the last (Journal.put). The phone draws
// it at the transcript's end until the finished message arrives in the transcript source.

const liveEvery = 250 * time.Millisecond

type Live struct {
	file string // the role's stream/live.json
	at   float64
	sent time.Time
}

// Emit puts the file's block into the journal when it changed and liveEvery has passed.
func (l *Live) Emit(j *Journal, now time.Time) {
	if now.Sub(l.sent) < liveEvery {
		return
	}
	data, err := os.ReadFile(l.file)
	if err != nil {
		return
	}
	var r struct {
		At float64 `json:"at"`
	}
	if json.Unmarshal(data, &r) != nil || r.At == l.at {
		return
	}
	j.put("live", "manager", data)
	l.at, l.sent = r.At, now
}

func newLive(streamDir string) *Live { return &Live{file: filepath.Join(streamDir, "live.json")} }
