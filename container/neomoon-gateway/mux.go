package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The multiplexed channel (one per remote client, instead of a long poll per document):
//
//	GET  /mux?caps=mux   a streaming response (NDJSON, no length: HTTP/1.0 clients read to the close)
//	POST /mux/up?s=<id>  {"frames":[...]}: what the client says, in the order it says it
//
// A client that does not send caps=mux gets 400 and keeps the per-document routes, which stay as
// they are; a gateway without this file answers 404 and the client falls back the same way.
//
// Down, one JSON object a line. The first is {"type":"hello","mux":1,"sid":ID}. A document's line is
// {"doc","epoch","seq","line":<the owner's line as it is>}, in that key order (a client may cut
// "line" out of the text without parsing it). Other frames: {"type":"ack","id","ok","error"?}
// (an op's or an action's), {"type":"lost","doc","why"} (the owner's socket closed: subscribe again
// with the cursor), {"type":"roles","roles":[..]}, {"type":"bundle","version":V},
// {"type":"upgrade"}, {"type":"check"} and {"type":"ping"}.
//
// Up, frames with "k": sub {doc, since?, kinds?, schema?, window?} (again for the same doc restarts it: no
// since is a snapshot), unsub {doc}, op {body: the POST /op body}, act {body: the POST /act body}.
// The gateway keeps no state of a document: each subscription is one connection to the owner's
// own socket, so the epoch and seq model is the owner's, and a resume is a sub with the cursor.

const muxOut = 1024 // frames queued to a client before its channel is closed (it resumes)

var (
	muxPing         = 15 * time.Second
	muxRolesEvery   = 5 * time.Second
	muxVersionEvery = 2 * time.Second
)

type muxSession struct {
	s      *Server
	dev    Device
	ctx    context.Context
	cancel context.CancelFunc
	out    chan []byte
	mu     sync.Mutex
	subs   map[string]context.CancelFunc
}

func (m *muxSession) send(v any) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	m.sendRaw(b)
}

func (m *muxSession) sendRaw(b []byte) {
	select {
	case m.out <- b:
	default:
		m.cancel() // a client that cannot keep up reconnects and resumes from its cursors
	}
}

type muxDocFrame struct {
	Doc   string          `json:"doc"`
	Epoch string          `json:"epoch"`
	Seq   uint64          `json:"seq"`
	Line  json.RawMessage `json:"line"`
}

func hasCap(caps, want string) bool {
	for _, c := range strings.Split(caps, ",") {
		if c == want {
			return true
		}
	}
	return false
}

func (s *Server) muxRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	if !hasCap(r.URL.Query().Get("caps"), "mux") {
		http.Error(w, "mux not requested", http.StatusBadRequest)
		return
	}
	fl, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "no streaming", http.StatusInternalServerError)
		return
	}
	var raw [8]byte
	rand.Read(raw[:])
	sid := hex.EncodeToString(raw[:])
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	m := &muxSession{s: s, dev: dev, ctx: ctx, cancel: cancel, out: make(chan []byte, muxOut), subs: map[string]context.CancelFunc{}}
	s.muxes.Store(sid, m)
	defer s.muxes.Delete(sid)
	if s.devlog != nil {
		s.devlog.Conn(dev.Name, 1)
		defer s.devlog.Conn(dev.Name, -1)
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	m.send(map[string]any{"type": "hello", "mux": 1, "sid": sid})
	go m.watch()
	ping := time.NewTicker(muxPing)
	defer ping.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case b := <-m.out:
			w.Write(append(b, '\n'))
			// what is queued goes out with it
			for more := true; more; {
				select {
				case b = <-m.out:
					w.Write(append(b, '\n'))
				default:
					more = false
				}
			}
			fl.Flush()
		case <-ping.C:
			io.WriteString(w, `{"type":"ping"}`+"\n")
			fl.Flush()
		}
	}
}

// watch pushes what no document carries: the roles that run, the bundle's version and a queued
// remote_upgrade or remote_check, each when it changes.
func (m *muxSession) watch() {
	var roles, version string
	pushRoles := func() {
		list := m.s.liveRoles()
		if r := strings.Join(list, ","); r != roles || roles == "" && version == "" {
			roles = r
			m.send(map[string]any{"type": "roles", "roles": list})
		}
	}
	pushVersion := func() {
		if v, err := m.s.client.bundleVersion(); err == nil && v != version {
			version = v
			m.send(map[string]any{"type": "bundle", "version": v})
		}
		for _, cmd := range []string{"upgrade", "check"} {
			if m.s.devlog != nil && m.s.devlog.TakeCmd(m.dev.Name, cmd) {
				m.send(map[string]any{"type": cmd})
			}
		}
	}
	pushRoles()
	pushVersion()
	rt, vt := time.NewTicker(muxRolesEvery), time.NewTicker(muxVersionEvery)
	defer rt.Stop()
	defer vt.Stop()
	for {
		select {
		case <-m.ctx.Done():
			return
		case <-rt.C:
			pushRoles()
		case <-vt.C:
			pushVersion()
		}
	}
}

type muxUp struct {
	Frames []map[string]any `json:"frames"`
}

func (s *Server) muxUpRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	v, ok := s.muxes.Load(r.URL.Query().Get("s"))
	m, _ := v.(*muxSession)
	if !ok || m == nil || m.dev.Name != dev.Name {
		http.Error(w, "no such channel", http.StatusNotFound)
		return
	}
	var up muxUp
	if err := json.NewDecoder(io.LimitReader(r.Body, 512<<10)).Decode(&up); err != nil {
		http.Error(w, "bad frames: "+err.Error(), http.StatusBadRequest)
		return
	}
	for _, f := range up.Frames {
		m.handle(f)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (m *muxSession) handle(f map[string]any) {
	k, _ := f["k"].(string)
	body, _ := f["body"].(map[string]any)
	switch k {
	case "sub":
		m.subscribe(f)
	case "unsub":
		doc, _ := f["doc"].(string)
		m.mu.Lock()
		if c := m.subs[doc]; c != nil {
			c()
			delete(m.subs, doc)
		}
		m.mu.Unlock()
	case "op":
		go func() {
			res := m.s.doOp(m.ctx, m.dev, body)
			ack, _ := res.ack.(map[string]any)
			id := body["id"]
			switch {
			case res.err != "":
				ack = refusal(id, res.err)
			case ack == nil || ack["type"] != "ack":
				msg, _ := ack["error"].(string)
				ack = refusal(id, "the owner: "+msg)
			}
			m.send(ack)
		}()
	case "act":
		go func() {
			var act Action
			b, _ := json.Marshal(body)
			if json.Unmarshal(b, &act) != nil {
				m.send(refusal(body["id"], "bad action"))
				return
			}
			res := m.s.actor.Do(m.dev, act)
			a := map[string]any{"type": "ack", "id": act.ID, "ok": res.OK}
			if res.Error != "" {
				a["error"] = res.Error
			}
			m.send(a)
		}()
	}
}

func (m *muxSession) subscribe(f map[string]any) {
	doc, _ := f["doc"].(string)
	since, _ := f["since"].(string)
	kinds, _ := f["kinds"].(string)
	schema, window := "", ""
	if n, ok := f["schema"].(float64); ok {
		schema = strconv.Itoa(int(n))
	}
	if n, ok := f["window"].(float64); ok {
		window = strconv.Itoa(int(n))
	}
	// absent: the document has no owner here (yet); that is the document's state, not the link's
	lost := func(why string, absent bool) {
		m.send(map[string]any{"type": "lost", "doc": doc, "why": why, "absent": absent})
	}
	term := termDocRe.FindStringSubmatch(doc)
	if !(docRe.MatchString(doc) || term != nil) || since != "" && !cursorRe.MatchString(since) ||
		kinds != "" && (!kindsRe.MatchString(kinds) || strings.Count(kinds, ",") >= 64) || schema != "" && !schemaRe.MatchString(schema) ||
		window != "" && !schemaRe.MatchString(window) {
		lost("no such document", true)
		return
	}
	ctx, cancel := context.WithCancel(m.ctx)
	m.mu.Lock()
	if old := m.subs[doc]; old != nil {
		old()
	}
	m.subs[doc] = cancel
	m.mu.Unlock()
	// the documents the gateway builds itself have no owner socket: a snapshot when the hash changes
	var build func() (string, string)
	if doc == "stage" {
		build = m.s.stageSnapshot
	} else if term != nil {
		build = func() (string, string) { return m.s.termSnapshot(term[1]) }
	}
	if build != nil {
		go func() {
			defer cancel()
			last := since
			for {
				line, cursor := build()
				if cursor != last {
					last = cursor
					if mm := cursorRe.FindStringSubmatch(cursor); mm != nil {
						seq, _ := strconv.ParseUint(mm[2], 10, 64)
						m.send(muxDocFrame{Doc: doc, Epoch: mm[1], Seq: seq, Line: json.RawMessage(line)})
					}
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(termPoll):
				}
			}
		}()
		return
	}
	go func() {
		defer cancel()
		conn, closeConn, err := dialShim(ctx, m.s.shimSock(doc), time.Time{})
		if err != nil {
			if ctx.Err() == nil {
				lost("the owner does not answer", errors.Is(err, os.ErrNotExist))
			}
			return
		}
		defer closeConn()
		if _, err := conn.Write(hello(since, kinds, schema, window)); err != nil {
			if ctx.Err() == nil {
				lost("the owner does not answer", false)
			}
			return
		}
		epoch, seq := "", uint64(0)
		if mm := cursorRe.FindStringSubmatch(since); mm != nil {
			epoch = mm[1]
			seq, _ = strconv.ParseUint(mm[2], 10, 64)
		}
		sc := bufio.NewScanner(conn)
		sc.Buffer(make([]byte, 64<<10), 32<<20)
		for sc.Scan() {
			line := append([]byte(nil), sc.Bytes()...)
			var h struct {
				Type  string `json:"type"`
				Epoch string `json:"epoch"`
				Seq   uint64 `json:"seq"`
			}
			if json.Unmarshal(line, &h) != nil {
				continue
			}
			switch h.Type {
			case "snapshot":
				epoch, seq = h.Epoch, h.Seq
			case "delta":
				seq = h.Seq
				if h.Epoch != "" {
					epoch = h.Epoch
				}
			}
			if ctx.Err() != nil {
				return
			}
			m.send(muxDocFrame{Doc: doc, Epoch: epoch, Seq: seq, Line: line})
		}
		if ctx.Err() == nil {
			lost("the owner closed the connection", false)
		}
	}()
}
