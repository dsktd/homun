package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net/http"
	"os"
)

// History pages a followed session backwards: the ring starts at the file's last backlogMax
// bytes, so a phone scrolled to the top asks for the lines before its oldest one. Only a file the
// journal already follows as a session is read (the client names a source, never a path), and only
// what /stream would have sent of it: whole JSON lines under recordMax.

const historyPage = 256 << 10 // bytes of lines one request returns, at most

// sessionFile notes FILE as the session behind SOURCE, for History.
func (j *Journal) sessionFile(source, file string) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.sessions == nil {
		j.sessions = map[string]string{}
	}
	j.sessions[source] = file
}

// History returns the lines of SOURCE's session before the line whose uuid is BEFORE, oldest
// first, newest kept up to historyPage bytes; more says older lines remain. ok is false for a
// source that is no followed session or a uuid that is not in it.
func (j *Journal) History(source, before string) (lines []json.RawMessage, more, ok bool) {
	j.mu.Lock()
	file := j.sessions[source]
	j.mu.Unlock()
	fh, err := os.Open(file)
	if file == "" || before == "" || err != nil {
		return nil, false, false
	}
	defer fh.Close()
	id, _ := json.Marshal(before)
	mark := append([]byte(`"uuid":`), id...)
	var window [][]byte // the lines before the current one, at most historyPage bytes
	size, dropped := 0, false
	rd := bufio.NewReader(fh)
	for {
		line, err := rd.ReadBytes('\n')
		if err != nil { // EOF too: a line still being written is not the asked one
			return nil, false, false
		}
		if bytes.Contains(line, mark) {
			for _, l := range window {
				lines = append(lines, json.RawMessage(l))
			}
			return lines, dropped, true
		}
		line = bytes.TrimSpace(line)
		if len(line) == 0 || len(line) > recordMax || !json.Valid(line) {
			continue
		}
		window = append(window, line)
		size += len(line)
		for size > historyPage {
			size -= len(window[0])
			window, dropped = window[1:], true
		}
	}
}

// historyRoute: GET /history?source=<s>&before=<uuid>
func (s *Server) historyRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); !ok {
		return
	}
	q := r.URL.Query()
	lines, more, ok := s.journal.History(q.Get("source"), q.Get("before"))
	if !ok {
		http.Error(w, "no such session line", http.StatusNotFound)
		return
	}
	if lines == nil {
		lines = []json.RawMessage{}
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"lines": lines, "more": more})
}
