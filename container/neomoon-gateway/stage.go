package main

import (
	"encoding/json"
	"hash/fnv"
	"io"
	"os"
	"path/filepath"
	"strconv"
)

// The stage document (GET /state/stage, relay.go): the scenes agents show on the desktop and the
// values published to them, relayed read only so a remote client draws the same stage.
//
//	{"scenes": {<id>: <scene, with "rank": 0 for the most recently used>}, "topics": {<topic>: <value>}}
//
// Like host/term it has no owner socket: the desktop Emacs mirrors its stage into
// <services>/emacs/next/stage.json at every change (nm-stage.el, whole file, temporary file and
// rename), and the gateway reads that file, so the document is served, last state included, when
// Emacs is busy or down. Every answer is a snapshot; the cursor's seq is a hash of the document, so
// "changed" is "another hash" and a publish reaches a client within the poll. Input does not go
// through it: a press of a scene's widget is a `say` op to the manager, as on the desktop.

const (
	stageEpoch = "stage"
	stageMax   = 4 << 20
)

func (s *Server) stageFile() string {
	return filepath.Join(s.servicesDir(), "emacs/next/stage.json")
}

// stageState is the mirror as the document: both sections objects, empty when the file is
// missing, too big or not JSON.
func (s *Server) stageState() map[string]any {
	st := map[string]any{"scenes": map[string]any{}, "topics": map[string]any{}}
	f, err := os.Open(s.stageFile())
	if err != nil {
		return st
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, stageMax+1))
	var in map[string]any
	if err != nil || len(raw) > stageMax || json.Unmarshal(raw, &in) != nil {
		return st
	}
	for k := range st {
		if m, ok := in[k].(map[string]any); ok {
			st[k] = m
		}
	}
	return st
}

// stageSnapshot is the document as a snapshot line and its cursor.
func (s *Server) stageSnapshot() (string, string) {
	state, _ := json.Marshal(s.stageState()) // map keys are sorted: equal content, equal bytes
	h := fnv.New64a()
	h.Write(state)
	seq := h.Sum64() % 1_000_000_000_000_000
	line, _ := json.Marshal(map[string]any{"type": "snapshot", "v": shimVersion, "epoch": stageEpoch,
		"seq": seq, "state": json.RawMessage(state)})
	return string(line), stageEpoch + "-" + strconv.FormatUint(seq, 10)
}
