package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Device telemetry (remote management): homun-remote sends what goes wrong on the device as
// telemetry actions, and the gateway keeps it per device in devices/<name>/:
//
//	log.jsonl    errors, warnings, the tail of *Messages*, the startup log; capped at logMax
//	status.json  the device's last answer from its fixed status allow-list
//	seen         when the device last made an authenticated request (its mtime)
//	conn.json    the streams it has open now, and since when
//	push/        commands for the device (check, upgrade), sent once over its stream
//
// A phone's own errors and outages alarm nobody: they are no action for the manager. The one
// that is: a link service (proxy, edge, neomoon-iroh) down while a device was active in the last
// day, one device-unreachable alarm per outage (WatchLink). Neomoon's MCP tools (remote logs,
// remote status, remote check, remote upgrade) read and write these files.

const (
	logMax     = 1 << 20 // bytes of log.jsonl before its older half is dropped
	entryMax   = 16 << 10
	telemTypes = "error warning messages startup status upgrade hitch"
)

type DevLog struct {
	dir   string // the devices directory
	now   func() time.Time
	mu    sync.Mutex
	conns map[string]int
	down  string // the link services last alarmed as down
}

// linkServices carry a phone's traffic to the gateway.
var linkServices = []string{"proxy", "edge", "neomoon-iroh"}

// linkDown names the link services that STATUS (status/status.json, fresh within 5 minutes)
// reports neither running nor disabled; nil when the file is missing or stale.
func linkDown(status string, now time.Time) []string {
	var st struct {
		Now      int64 `json:"now"`
		Services []struct{ Name, State string }
	}
	if b, err := os.ReadFile(status); err != nil || json.Unmarshal(b, &st) != nil || now.Unix()-st.Now > 300 {
		return nil
	}
	var down []string
	for _, s := range st.Services {
		for _, l := range linkServices {
			if s.Name == l && s.State != "running" && s.State != "disabled" {
				down = append(down, l+" "+s.State)
			}
		}
	}
	return down
}

// WatchLink sends ALARM once per outage when a link service is down and a device was heard from
// in the last day: the phone cannot reach Neomoon and the manager can bring the service back.
func (d *DevLog) WatchLink(status string, alarm func(text string) error) {
	down := strings.Join(linkDown(status, d.now()), ", ")
	if down == "" || down == d.down {
		d.down = down
		return
	}
	seen, _ := filepath.Glob(filepath.Join(d.dir, "*", "seen"))
	for _, p := range seen {
		if st, err := os.Stat(p); err == nil && d.now().Sub(st.ModTime()) < 24*time.Hour {
			d.down = down
			alarm(fmt.Sprintf("%s: phone link down (%s); restart it with claude-services start <name>",
				filepath.Base(filepath.Dir(p)), down))
			return
		}
	}
}

func (d *DevLog) path(name string, parts ...string) string {
	return filepath.Join(append([]string{d.dir, name}, parts...)...)
}

func (d *DevLog) mkdir(name string) error { return os.MkdirAll(d.path(name), 0o700) }

// Seen marks that NAME made an authenticated request, at most every ten seconds.
func (d *DevLog) Seen(name string) {
	p := d.path(name, "seen")
	if st, err := os.Stat(p); err == nil && d.now().Sub(st.ModTime()) < 10*time.Second {
		return
	}
	if d.mkdir(name) == nil {
		os.WriteFile(p, []byte(d.now().UTC().Format(time.RFC3339)+"\n"), 0o600)
		os.Chtimes(p, d.now(), d.now())
	}
}

// Conn counts NAME's open streams up (DELTA 1) or down (-1) and writes conn.json.
func (d *DevLog) Conn(name string, delta int) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.conns == nil {
		d.conns = map[string]int{}
	}
	d.conns[name] += delta
	if d.mkdir(name) == nil {
		body, _ := json.Marshal(map[string]any{"streams": d.conns[name], "time": d.now().UTC().Format(time.RFC3339)})
		writeAtomic(d.path(name, "conn.json"), body)
	}
}

// Record files one telemetry entry from device NAME: ARGS type, text, and sig for an error.
func (d *DevLog) Record(name string, args map[string]string) error {
	typ, text := args["type"], args["text"]
	if !strings.Contains(" "+telemTypes+" ", " "+typ+" ") {
		return fmt.Errorf("telemetry: type must be one of %s", telemTypes)
	}
	if text == "" {
		return errors.New("telemetry: text is needed")
	}
	if len(text) > entryMax {
		text = text[:entryMax] + "\n[truncated]"
	}
	if err := d.mkdir(name); err != nil {
		return err
	}
	if typ == "status" {
		if !json.Valid([]byte(text)) {
			return errors.New("telemetry: a status is JSON")
		}
		return writeAtomic(d.path(name, "status.json"), []byte(text))
	}
	sig := args["sig"]
	if typ == "error" && sig == "" {
		sum := sha256.Sum256([]byte(strings.SplitN(text, "\n", 2)[0]))
		sig = hex.EncodeToString(sum[:8])
	}
	entry := map[string]any{"time": d.now().UTC().Format(time.RFC3339), "type": typ, "text": text}
	if sig != "" {
		entry["sig"] = sig
	}
	if n := args["count"]; n != "" {
		entry["count"] = n
	}
	body, _ := json.Marshal(entry)
	if err := d.append(name, append(body, '\n')); err != nil {
		return err
	}
	return nil
}

func (d *DevLog) append(name string, line []byte) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	p := d.path(name, "log.jsonl")
	if st, err := os.Stat(p); err == nil && st.Size()+int64(len(line)) > logMax {
		old, _ := os.ReadFile(p)
		keep := old[len(old)/2:]
		if i := strings.IndexByte(string(keep), '\n'); i >= 0 {
			keep = keep[i+1:]
		}
		if err := writeAtomic(p, keep); err != nil {
			return err
		}
	}
	f, err := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.Write(line)
	return err
}

// Pending takes NAME's queued commands (push/*.json), oldest first, removing them.
func (d *DevLog) Pending(name string) []json.RawMessage {
	files, _ := filepath.Glob(d.path(name, "push", "*.json"))
	sort.Strings(files)
	var out []json.RawMessage
	for _, f := range files {
		body, err := os.ReadFile(f)
		os.Remove(f)
		if err == nil && json.Valid(body) {
			out = append(out, body)
		}
	}
	return out
}

// TakeCmd removes NAME's queued commands named CMD and says whether there were any; the others
// stay for the stream. A device without a stream (the new client) is told this way.
func (d *DevLog) TakeCmd(name, cmd string) bool {
	files, _ := filepath.Glob(d.path(name, "push", "*.json"))
	taken := false
	for _, f := range files {
		body, err := os.ReadFile(f)
		var c struct {
			Cmd string `json:"cmd"`
		}
		if err == nil && json.Unmarshal(body, &c) == nil && c.Cmd == cmd {
			os.Remove(f)
			taken = true
		}
	}
	return taken
}
