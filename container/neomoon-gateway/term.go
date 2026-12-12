package main

import (
	"context"
	"encoding/json"
	"hash/fnv"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// The host terminal's document (neomoon-next step 13, docs/host-term.md):
//
//	GET /state/host/term/<name>?since=<epoch>-<seq>[&wait=<s>]
//
// It answers in the relay's form (relay.go): one snapshot line, the cursor in X-Neomoon-Cursor,
// 204 when nothing changed within the wait. This document has no owner socket: it is the mirror
// neomoon-term writes on the host, read here when its directory is mounted into this container
// (`neom mount add ~/.local/state/neomoon-term/mirror ro`). The state is
//
//	{"shared": bool, "open": bool, "name", "seq", "private", "pending", "last_proposal",
//	 "exit_code", "screen"}
//
// shared false: the mirror is not mounted; open false: no terminal of that name runs. The screen
// is the last termLines lines, already redacted by the host, and absent in private mode. The
// gateway keeps nothing between requests: the cursor's seq is a hash of the state, so "changed"
// is "another hash". Read only: there is no op for this document, and a device proposes a
// command through the api entry `term propose` (actions.go); RET is only ever the user's key in
// the terminal itself.

const (
	termEpoch    = "term"
	termLines    = 200
	termScreen   = 32 << 10 // bytes of screen.txt read, from its end
	termStateMax = 64 << 10
	termPoll     = 400 * time.Millisecond
)

var (
	termDocRe = regexp.MustCompile(`\Ahost/term/([A-Za-z0-9][A-Za-z0-9_-]{0,31})\z`)
	// the fields of state.json a device gets
	termFields = []string{"seq", "private", "pending", "last_proposal", "exit_code"}
)

func (s *Server) termMirrorDir() string {
	if s.termMirror != "" {
		return s.termMirror
	}
	if d := os.Getenv("NEOMOON_TERM_MIRROR"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local/state/neomoon-term/mirror")
}

// readTail returns at most max bytes from the end of the regular file path, never through a symlink.
func readTail(path string, max int64) ([]byte, bool) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		return nil, false
	}
	cut := fi.Size() > max
	if cut {
		if _, err := f.Seek(-max, io.SeekEnd); err != nil {
			return nil, false
		}
	}
	raw, err := io.ReadAll(io.LimitReader(f, max))
	if err != nil {
		return nil, false
	}
	if cut { // the first line is a fragment
		if i := strings.IndexByte(string(raw), '\n'); i >= 0 {
			raw = raw[i+1:]
		}
	}
	return raw, true
}

// termState reads terminal name of the mirror as the document's state.
func (s *Server) termState(name string) map[string]any {
	dir := s.termMirrorDir()
	st := map[string]any{"name": name, "shared": false, "open": false}
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return st
	}
	st["shared"] = true
	raw, ok := readTail(filepath.Join(dir, name, "state.json"), termStateMax)
	var state map[string]any
	if !ok || json.Unmarshal(raw, &state) != nil {
		return st
	}
	st["open"] = true
	for _, k := range termFields {
		if v, ok := state[k]; ok {
			st[k] = v
		}
	}
	if private, _ := state["private"].(bool); private {
		return st
	}
	if raw, ok := readTail(filepath.Join(dir, name, "screen.txt"), termScreen); ok {
		lines := strings.Split(strings.TrimRight(strings.ToValidUTF8(string(raw), "?"), "\n"), "\n")
		if len(lines) > termLines {
			lines = lines[len(lines)-termLines:]
		}
		st["screen"] = strings.Join(lines, "\n")
	}
	return st
}

// termSnapshot is the state as a snapshot line and its cursor.
func (s *Server) termSnapshot(name string) (string, string) {
	state, _ := json.Marshal(s.termState(name))
	h := fnv.New64a()
	h.Write(state)
	seq := h.Sum64() % 1_000_000_000_000_000 // fits the cursor's 18 digits
	line, _ := json.Marshal(map[string]any{"type": "snapshot", "v": shimVersion, "epoch": termEpoch,
		"seq": seq, "state": json.RawMessage(state)})
	return string(line), termEpoch + "-" + strconv.FormatUint(seq, 10)
}

// termDoc answers one long poll of the document: the snapshot at once for a new cursor, else
// when the state changes, else 204 after the wait.
func (s *Server) termDoc(ctx context.Context, w http.ResponseWriter, name, since string, wait time.Duration) {
	pollSnapshot(ctx, w, func() (string, string) { return s.termSnapshot(name) }, since, wait)
}

// pollSnapshot is the long poll of a document the gateway builds itself: snapshot gives the line
// and its cursor, asked again until the cursor is not SINCE or the wait ends.
func pollSnapshot(ctx context.Context, w http.ResponseWriter, snapshot func() (string, string), since string, wait time.Duration) {
	deadline := time.Now().Add(wait)
	line, cursor := snapshot()
	for cursor == since && time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return
		case <-time.After(termPoll):
		}
		line, cursor = snapshot()
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Neomoon-Cursor", cursor)
	if cursor == since {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	io.WriteString(w, line+"\n")
}
