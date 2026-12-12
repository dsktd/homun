package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// The relay (neomoon-next step 9a): a device follows a document and sends input ops through the
// owner's own socket, and the gateway keeps no parser, ring or state of its own.
//
//	GET  /state/<doc>?since=<epoch>-<seq>[&wait=<s>]
//	     doc is session/<role>, tasks, inbox, queue, doctor, look, resolved, stage (stage.go) or host/term/<name> (term.go). A long poll: the lines the owner sends for a hello
//	     with that cursor (a snapshot, or the deltas after it), one JSON object a line, with the
//	     cursor to ask from next in X-Neomoon-Cursor. 204 and the same cursor when nothing came
//	     within the wait (25 s, 55 at most). &kinds=a,b,c and &schema=<n> are the client's own
//	     hello (the kinds of line it has a handler for, the schema it was written against) and are
//	     passed to the owner as they are: the owner filters, the gateway does not. Without them
//	     the hello is the old one and the owner sends everything.
//	POST /op     {"role","op","id",...}: one input op for that role's session, answered with its ack.
//	             The right is the device's, per op: say needs Talk (not read-only); approve, deny,
//	             interrupt and stop need Approve. The gateway sets `device` itself and forwards only
//	             the fields of the op, so a client can neither name another device nor add fields.
//
// Whether a role takes input at all is the role's own setting (`session.shim_input`, off by
// default): the owner answers an op on such a role with its visible refusal, and that ack is
// relayed as it is. The device key is checked on every request; keys are never logged.

const (
	pollWait    = 25 * time.Second
	pollMax     = 55 * time.Second
	pollQuiet   = 120 * time.Millisecond // the lines of one burst are sent together
	pollLines   = 512
	pollBytes   = 8 << 20
	opWait      = 12 * time.Second
	opBody      = 64 << 10
	shimVersion = 1
)

var (
	cursorRe = regexp.MustCompile(`\A([A-Za-z0-9_-]{1,64})-([0-9]{1,18})\z`)
	docRe    = regexp.MustCompile(`\A(tasks|inbox|queue|doctor|look|resolved|stage|role-colours|session/[a-z][a-z0-9_-]{0,31})\z`)
	roleRe   = regexp.MustCompile(`\A[a-z][a-z0-9_-]{0,31}\z`)
	kindsRe  = regexp.MustCompile(`\A[a-z][a-z0-9_.]{0,31}(,[a-z][a-z0-9_.]{0,31})*\z`) // 64 names at most
	schemaRe = regexp.MustCompile(`\A[0-9]{1,6}\z`)
)

// opRights is what an op needs; an op that is not here is refused before any socket is opened.
var opRights = map[string]func(Device) bool{
	"say":       func(d Device) bool { return !d.ReadOnly },
	"approve":   func(d Device) bool { return d.Approve && !d.ReadOnly },
	"deny":      func(d Device) bool { return d.Approve && !d.ReadOnly },
	"interrupt": func(d Device) bool { return d.Approve && !d.ReadOnly },
	"stop":      func(d Device) bool { return d.Approve && !d.ReadOnly },
}

// opFields are the only fields of an op that reach the owner.
var opFields = []string{"id", "text", "permission", "updated_input", "message", "agent"}

func (s *Server) servicesDir() string {
	if s.services != "" {
		return s.services
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "claude/.services")
}

// shimSock is the socket of document DOC: a session's own, or the one of the documents the
// session daemon serves besides.
func (s *Server) shimSock(doc string) string {
	if role, ok := strings.CutPrefix(doc, "session/"); ok {
		return filepath.Join(s.servicesDir(), role, "stream/shim.sock")
	}
	return filepath.Join(s.servicesDir(), "docs", doc+".sock")
}

// dialShim connects to an owner's socket; a canceled request closes the connection at once.
func dialShim(ctx context.Context, sock string, deadline time.Time) (net.Conn, func(), error) {
	d := net.Dialer{Timeout: 3 * time.Second}
	conn, err := d.DialContext(ctx, "unix", sock)
	if err != nil {
		return nil, nil, err
	}
	conn.SetDeadline(deadline)
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	return conn, func() { stop(); conn.Close() }, nil
}

// hello is the line that opens a connection to an owner. kinds and schema are a device's own
// (checked by stateRoute) and are left out when it sent none, which is the hello of an older client.
func hello(since, kinds, schema, window string) []byte {
	h := map[string]any{"op": "hello", "v": []int{shimVersion}}
	if window != "" { // the turns a first snapshot carries; an older client sends none and gets them all
		h["window"], _ = strconv.Atoi(window)
	}
	if since != "" {
		h["since"] = since
	}
	if kinds != "" {
		h["kinds"] = strings.Split(kinds, ",")
	}
	if schema != "" {
		h["schema"], _ = strconv.Atoi(schema)
	}
	b, _ := json.Marshal(h)
	return append(b, '\n')
}

func unreachable(w http.ResponseWriter, err error) {
	if errors.Is(err, os.ErrNotExist) {
		http.Error(w, "no such document", http.StatusNotFound)
		return
	}
	http.Error(w, "the owner does not answer", http.StatusServiceUnavailable)
}

// rolesRoute answers the roles whose session owner socket accepts a connection, as {"roles":[...]}
// sorted: the remote client follows exactly these, so a role that is down costs it no polling.
func (s *Server) rolesRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.auth(w, r); !ok {
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"roles": s.liveRoles()})
}

// liveRoles lists the roles whose session owner socket accepts a connection, sorted.
func (s *Server) liveRoles() []string {
	roles := []string{}
	entries, _ := os.ReadDir(s.servicesDir())
	for _, e := range entries {
		if !roleRe.MatchString(e.Name()) {
			continue
		}
		c, err := net.DialTimeout("unix", s.shimSock("session/"+e.Name()), 200*time.Millisecond)
		if err != nil {
			continue
		}
		c.Close()
		roles = append(roles, e.Name())
	}
	sort.Strings(roles)
	return roles
}

func (s *Server) stateRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.auth(w, r); !ok {
		return
	}
	doc := strings.TrimPrefix(r.URL.Path, "/state/")
	term := termDocRe.FindStringSubmatch(doc) // the host terminal's mirror has no owner socket (term.go)
	if term == nil && !docRe.MatchString(doc) {
		http.Error(w, "no such document", http.StatusNotFound)
		return
	}
	since := r.URL.Query().Get("since")
	m := cursorRe.FindStringSubmatch(since)
	if since != "" && m == nil {
		http.Error(w, "bad cursor", http.StatusBadRequest)
		return
	}
	wait := pollWait
	if v := r.URL.Query().Get("wait"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 0 {
			http.Error(w, "bad wait", http.StatusBadRequest)
			return
		}
		wait = min(max(time.Duration(n)*time.Second, time.Second), pollMax)
	}
	kinds, schema, window := r.URL.Query().Get("kinds"), r.URL.Query().Get("schema"), r.URL.Query().Get("window")
	if kinds != "" && (!kindsRe.MatchString(kinds) || strings.Count(kinds, ",") >= 64) || schema != "" && !schemaRe.MatchString(schema) ||
		window != "" && !schemaRe.MatchString(window) {
		http.Error(w, "bad kinds", http.StatusBadRequest)
		return
	}
	if term != nil {
		s.termDoc(r.Context(), w, term[1], since, wait)
		return
	}
	if doc == "stage" { // the desktop's mirror, not an owner socket (stage.go)
		pollSnapshot(r.Context(), w, s.stageSnapshot, since, wait)
		return
	}
	conn, closeConn, err := dialShim(r.Context(), s.shimSock(doc), time.Now().Add(wait))
	if err != nil {
		unreachable(w, err)
		return
	}
	defer closeConn()
	if _, err := conn.Write(hello(since, kinds, schema, window)); err != nil {
		unreachable(w, err)
		return
	}
	lines := collect(conn)
	epoch, seq := "", uint64(0)
	if m != nil {
		epoch = m[1]
		seq, _ = strconv.ParseUint(m[2], 10, 64)
	}
	bad := false
	for _, l := range lines {
		var f struct {
			Type  string `json:"type"`
			Epoch string `json:"epoch"`
			Seq   uint64 `json:"seq"`
		}
		if json.Unmarshal([]byte(l), &f) != nil {
			continue
		}
		switch f.Type {
		case "snapshot":
			epoch, seq = f.Epoch, f.Seq
		case "delta":
			seq = f.Seq
		case "error":
			bad = true
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	if epoch != "" {
		w.Header().Set("X-Neomoon-Cursor", epoch+"-"+strconv.FormatUint(seq, 10))
	}
	switch {
	case len(lines) == 0:
		w.WriteHeader(http.StatusNoContent)
		return
	case bad:
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.WriteHeader(http.StatusBadGateway)
	default:
		w.Header().Set("Content-Type", "application/x-ndjson")
	}
	io.WriteString(w, strings.Join(lines, "\n")+"\n")
}

// collect reads the owner's lines: the first until the connection's deadline, then the rest of
// the burst until it goes quiet.
func collect(conn net.Conn) []string {
	sc := bufio.NewScanner(conn)
	sc.Buffer(make([]byte, 64<<10), 32<<20)
	var out []string
	size := 0
	for sc.Scan() {
		out = append(out, sc.Text())
		size += len(sc.Text())
		if len(out) >= pollLines || size >= pollBytes {
			break
		}
		conn.SetReadDeadline(time.Now().Add(pollQuiet))
	}
	return out
}

func refusal(id any, msg string) map[string]any {
	return map[string]any{"type": "ack", "id": id, "ok": false, "error": msg}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func (s *Server) opRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	var in map[string]any
	if err := json.NewDecoder(io.LimitReader(r.Body, opBody)).Decode(&in); err != nil {
		http.Error(w, "bad op: "+err.Error(), http.StatusBadRequest)
		return
	}
	res := s.doOp(r.Context(), dev, in)
	if res.err != "" {
		http.Error(w, res.err, res.code)
		return
	}
	writeJSON(w, res.code, res.ack)
}

// opResult is what doOp made of an op: an ack (or a refusal) with its HTTP status, or err, a
// transport failure (the owner is down) that opRoute answers as plain text.
type opResult struct {
	code int
	ack  any
	err  string
}

func unreachableResult(err error) opResult {
	if errors.Is(err, os.ErrNotExist) {
		return opResult{code: http.StatusNotFound, err: "no such document"}
	}
	return opResult{code: http.StatusServiceUnavailable, err: "the owner does not answer"}
}

// doOp checks the device's right for the op IN, sends it to the role's owner and waits for its
// ack. POST /op and the multiplexed channel (mux.go) both come here.
func (s *Server) doOp(ctx context.Context, dev Device, in map[string]any) opResult {
	name, _ := in["op"].(string)
	role, _ := in["role"].(string)
	id := in["id"]
	allowed, known := opRights[name]
	switch {
	case !known:
		return opResult{code: http.StatusBadRequest, ack: refusal(id, "unknown op")}
	case !roleRe.MatchString(role):
		return opResult{code: http.StatusBadRequest, ack: refusal(id, "role required")}
	case !allowed(dev):
		return opResult{code: http.StatusForbidden, ack: refusal(id, errDenied.Error())}
	}
	line := map[string]any{"op": name, "device": dev.Name}
	for _, k := range opFields {
		if v, ok := in[k]; ok {
			line[k] = v
		}
	}
	body, _ := json.Marshal(line)
	conn, closeConn, err := dialShim(ctx, s.shimSock("session/"+role), time.Now().Add(opWait))
	if err != nil {
		return unreachableResult(err)
	}
	defer closeConn()
	if _, err := conn.Write(append(hello("", "", "", ""), append(body, '\n')...)); err != nil {
		return unreachableResult(err)
	}
	sc := bufio.NewScanner(conn)
	sc.Buffer(make([]byte, 64<<10), 32<<20)
	for sc.Scan() {
		var f map[string]any
		if json.Unmarshal(sc.Bytes(), &f) != nil {
			continue
		}
		if f["type"] == "ack" && f["id"] == id || f["type"] == "error" {
			return opResult{code: http.StatusOK, ack: f}
		}
	}
	return opResult{code: http.StatusGatewayTimeout, ack: refusal(id, "no answer from the owner")}
}
