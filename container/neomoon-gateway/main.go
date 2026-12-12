// neomoon-gateway: the remote Neomoon's one door to the host (design 3.6b). It follows the
// records the host Neomoon reads (bus inboxes, approval scenes, any `sources` lines) into one
// numbered journal and serves, to devices holding a key:
//
//	GET  /stream?since=<cursor>  server-sent events, resumable (Last-Event-ID works too)
//	GET  /snapshot               the newest records, bounded, and the cursor to stream from
//	GET  /history?source=&before=<uuid>  a session's lines before that one, a page (history.go)
//	POST /act                    one typed action (compose, alarm, approve, api allow-list, signin, haiku, push)
//	POST /voice                  one spoken question for the voice role, answered in the request (voice.go)
//	GET  /state/<doc>?since=     long poll of one document (session/<role>, tasks, inbox) from its owner (relay.go)
//	POST /op                     one input op for a session, the device's right checked per op (relay.go)
//	GET  /mux?caps=mux           one long stream of NDJSON frames for every followed document; POST /mux/up takes the client's frames (mux.go)
//	GET  /p/<id>                the pairing page of a live code, no key (page.go)
//	POST /pair                   a one-time pairing code for a new device key (pair.go)
//	GET  /reload?file=<name>     one Neomoon .el file of the source tree, for a phone with live reload on
//	GET  /client                 the client's Elisp files, framed (client.go); ?files=a.el,b.el only those
//	GET  /client/manifest        their hashes and lengths, no bodies
//	GET  /client/next            the new tree's files and the phone's, framed alike (new client, side by side)
//	GET  /client/bundle          the new client as one version with a load order (bundle.go); /manifest, /version, ?files=
//	GET  /client/boot            the new client's init.el block; /client/boot.el the file it loads (bundle.go)
//	GET  /client/apk/manifest    the phone app's APK: version code, sha256, URL; /client/apk/neomoon.apk the file (apk.go)
//	GET  /client/changes        commit subjects touching the named files (?files=a.el,b.el)
//	GET  /fonts                  Neomoon's font files (NEOMOON_FONTS, colon-separated), framed alike
//	GET  /ca.crt                 the proxy's root certificate, to pin on first use (a live pairing's id too)
//	GET  /bootstrap              a tunnel device's whole init.el, on the tunnel door only (tunnel.go)
//
// It listens on a Unix socket in its service directory, which the proxy in the manager's
// container reaches over the shared ~/claude, so it is only ever behind the proxy's TLS; the
// proxy's login is skipped here (an own-auth marker), because every endpoint checks for itself.
// The key goes in the X-Homun-Key header. /ca.crt also takes the id of a live pairing
// (X-Homun-Pair), for the phone's first start. A second socket, `tunnel`, takes connections whose
// device a local service has already established (tunnel.go); it asks no key.
//
//	neomoon-gateway serve   (GATEWAY_DIR: the service directory; device keys come from its devices/;
//	                          GATEWAY_LISTEN=127.0.0.1:<port> listens there instead, for tests)
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const defaultSources = `bus lines ~/claude/.services/bus/*/inbox.jsonl
scene files ~/claude/.homun/state/stage/*.json
closed files ~/claude/.homun/state/stage/closed/*.json
transcript pinned ~/claude
transcript roles /mnt/*-claude
boxchat lines ~/claude/.services/*-chat/*.jsonl
glance files ~/claude/.homun/state/phone/glance.json
`

type Server struct {
	devices     Devices
	journal     *Journal
	actor       *Actor
	beat        time.Duration
	client      Client
	pairs       Pairings
	devlog      *DevLog
	reloader    *Reloader
	uploads     string        // where /upload saves: <dir>/<device>/<timestamp>-<name>
	uploadMax   int64         // the byte cap of one upload; 0 is 25 MB
	downloads   string        // where /download serves from, read-only
	fileRoot    string        // the tree /file serves from, read-only (files.go): ~/claude
	projects    string        // ~/.claude/projects, where /agent reads subagent transcripts
	downloadMax int64         // the byte cap of one download; 0 is 200 MB
	voice       string        // the voice role's directory: enabled, requests/, answers/ (voice.go)
	voiceWait   time.Duration // how long /voice waits for an answer; 0 is 8 s
	services    string        // the owners' sockets live under it (relay.go); empty is ~/claude/.services
	termMirror  string        // the host terminal's mirror (term.go); empty is $NEOMOON_TERM_MIRROR or its default
	muxes       sync.Map      // the live multiplexed channels by id (mux.go)
	apk         *APK          // the phone app's APK for runtime updates (apk.go); nil serves none
}

func (s *Server) auth(w http.ResponseWriter, r *http.Request) (Device, bool) {
	dev, ok := tunnelDevice(r)
	if !ok {
		dev, ok = s.devices.Check(r.Header.Get("X-Homun-Key"))
	}
	if !ok {
		http.Error(w, "unknown device key", http.StatusUnauthorized)
	} else if s.devlog != nil {
		s.devlog.Seen(dev.Name)
	}
	return dev, ok
}

func (s *Server) ca(w http.ResponseWriter, r *http.Request) {
	if _, ok := tunnelDevice(r); ok {
		s.client.serveCA(w, r)
		return
	}
	if _, ok := s.devices.Check(r.Header.Get("X-Homun-Key")); ok || s.pairs.Live(r.Header.Get("X-Homun-Pair")) {
		s.client.serveCA(w, r)
		return
	}
	http.Error(w, "a device key or pairing code is needed", http.StatusForbidden)
}

func (s *Server) clientRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); ok {
		s.client.Serve(w, r)
	}
}

func (s *Server) clientManifestRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); ok {
		s.client.ServeManifest(w, r)
	}
}

// clientNextRoute serves the new tree and the phone's files (emacs-next/, remote/, phone/) flat,
// framed as /client, for a phone that runs the new client beside the old one.
func (s *Server) clientNextRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); ok {
		s.client.next().Serve(w, r)
	}
}

func (s *Server) clientChangesRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); ok {
		s.client.ServeChanges(w, r)
	}
}

func (s *Server) fontsRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); ok {
		s.client.ServeFonts(w, r)
	}
}

// pair exchanges a pairing code (JSON {"code": ...}) for the device and its new key, once.
func (s *Server) pair(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	var req struct{ Code string }
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&req); err != nil {
		http.Error(w, "bad request: "+err.Error(), http.StatusBadRequest)
		return
	}
	dev, key, err := s.pairs.Redeem(req.Code)
	if errors.Is(err, errPair) {
		time.Sleep(time.Second) // a guess costs a second, on top of the code being used up
		// 403, not 401: url.el answers a 401 by asking for a login, which hangs a first start
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	log.Printf("neomoon-gateway: paired device %s", dev.Name)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"device": dev, "key": key})
}

func (s *Server) snapshot(w http.ResponseWriter, r *http.Request) {
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	cursor := s.journal.Cursor()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{
		"cursor": cursor, "device": dev, "records": s.journal.Snapshot(400, 512<<10), "widgets": s.journal.Widgets(), "roles": s.roles(),
		"agent": agentIdentity(), "names": s.roleNames(), "boxes": boxChatRoles(),
	})
}

// agentIdentity is the display name from the host-local identities/agent.json, for the phone's
// assistant header; empty fields when there is none (the phone keeps its own fallback).
func agentIdentity() map[string]string {
	out := map[string]string{}
	home, _ := os.UserHomeDir()
	raw, err := os.ReadFile(filepath.Join(home, "claude/.services/identities/agent.json"))
	if err != nil {
		return out
	}
	var a struct{ Name, Emoji string }
	if json.Unmarshal(raw, &a) == nil {
		if a.Name != "" {
			out["name"] = a.Name
		}
		if a.Emoji != "" {
			out["emoji"] = a.Emoji
		}
	}
	return out
}

// roleNames maps a role key to its display name from the role registry (the merged copy when
// the entrypoint made one), for the phone's labels; the manager takes the local agent name.
func (s *Server) roleNames() map[string]string {
	out := map[string]string{}
	for k, v := range rolesRegistry() {
		if v.Name != "" {
			out[k] = v.Name
		}
	}
	if n := agentIdentity()["name"]; n != "" {
		out["manager"] = n
	}
	return out
}

// roles are the bus's recipients (a directory each), for the phone's To: picker
func (s *Server) roles() []string {
	out := []string{}
	if s.actor == nil {
		return out
	}
	ents, _ := os.ReadDir(s.actor.bus)
	for _, e := range ents {
		if e.IsDir() && busRole.MatchString(e.Name()) {
			out = append(out, e.Name())
		}
	}
	return out
}

var busRole = regexp.MustCompile(`\A[a-z][a-z0-9_-]*\z`)

func (s *Server) stream(w http.ResponseWriter, r *http.Request) {
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	if s.devlog != nil {
		s.devlog.Conn(dev.Name, 1)
		defer s.devlog.Conn(dev.Name, -1)
	}
	fl, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "no streaming", http.StatusInternalServerError)
		return
	}
	cursor := r.URL.Query().Get("since")
	if id := r.Header.Get("Last-Event-ID"); id != "" {
		cursor = id
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Accel-Buffering", "no")
	tick := time.NewTicker(s.beat)
	defer tick.Stop()
	poll := time.NewTicker(time.Second)
	defer poll.Stop()
	for {
		// commands for this device only (remote check, remote upgrade): no id, so no cursor
		if s.devlog != nil {
			for _, cmd := range s.devlog.Pending(dev.Name) {
				body, _ := json.Marshal(map[string]any{"kind": "device", "source": dev.Name, "data": cmd})
				fmt.Fprintf(w, "event: device\ndata: %s\n\n", body)
			}
		}
		recs, reset, wake := s.journal.Since(cursor)
		if reset {
			cursor = s.journal.Cursor()
			fmt.Fprintf(w, "id: %s\nevent: reset\ndata: {}\n\n", cursor)
		}
		for _, rec := range recs {
			body, _ := json.Marshal(rec)
			cursor = fmt.Sprintf("%d-%d", s.journal.epoch, rec.Seq)
			fmt.Fprintf(w, "id: %s\nevent: %s\ndata: %s\n\n", cursor, rec.Kind, body)
		}
		if cursor == "" {
			cursor = s.journal.Cursor()
			fmt.Fprintf(w, "id: %s\nevent: hello\ndata: {}\n\n", cursor)
		}
		fl.Flush()
		select {
		case <-r.Context().Done():
			return
		case <-wake:
		case <-poll.C:
		case <-tick.C:
			fmt.Fprint(w, ": beat\n\n")
		}
	}
}

func (s *Server) act(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	var act Action
	if err := json.NewDecoder(io.LimitReader(r.Body, 128<<10)).Decode(&act); err != nil {
		http.Error(w, "bad action: "+err.Error(), http.StatusBadRequest)
		return
	}
	res := s.actor.Do(dev, act)
	w.Header().Set("Content-Type", "application/json")
	if !res.OK && res.Error == errDenied.Error() {
		w.WriteHeader(http.StatusForbidden)
	}
	json.NewEncoder(w).Encode(res)
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/stream", s.stream)
	mux.HandleFunc("/snapshot", s.snapshot)
	mux.HandleFunc("/history", s.historyRoute)
	mux.HandleFunc("/act", s.act)
	mux.HandleFunc("/upload", s.upload)
	mux.HandleFunc("/download", s.download)
	mux.HandleFunc("/file", s.fileRoute)
	mux.HandleFunc("/voice", s.voiceAsk)
	mux.HandleFunc("/agent", s.agentRoute)
	mux.HandleFunc("/state/", s.stateRoute)
	mux.HandleFunc("/roles", s.rolesRoute)
	mux.HandleFunc("/op", s.opRoute)
	mux.HandleFunc("/mux", s.muxRoute)
	mux.HandleFunc("/mux/up", s.muxUpRoute)
	mux.HandleFunc("/pair", s.pair)
	mux.HandleFunc("/p/", s.page)
	mux.HandleFunc("/client", s.clientRoute)
	mux.HandleFunc("/client/manifest", s.clientManifestRoute)
	mux.HandleFunc("/client/changes", s.clientChangesRoute)
	mux.HandleFunc("/client/next", s.clientNextRoute)
	mux.HandleFunc("/client/bundle", s.bundleRoute)
	mux.HandleFunc("/client/bundle/", s.bundleRoute)
	mux.HandleFunc("/client/boot", s.bootRoute)
	mux.HandleFunc("/client/boot.el", s.bootFileRoute)
	mux.HandleFunc("/client/apk/", s.apkRoute)
	mux.HandleFunc("/fonts", s.fontsRoute)
	mux.HandleFunc("/ca.crt", s.ca)
	mux.HandleFunc("/reload", s.reload)
	mux.HandleFunc("/bootstrap", s.bootstrap)
	return mux
}

func serve(here, home, bus string) error {
	text := defaultSources
	if body, err := os.ReadFile(filepath.Join(here, "sources")); err == nil {
		text = string(body)
	}
	sources, err := ParseSources(text, home)
	if err != nil {
		return err
	}
	j := NewJournal(time.Now().Unix())
	j.Scan(sources)
	// set after the first scan, so the backlog read at start pushes nothing
	devices := Devices{dir: filepath.Join(here, "devices")}
	pusher := newPusher(devices, filepath.Join(home, "claude/.services/approve"))
	j.notify = pusher.Record
	reloader := &Reloader{dir: envOr("NEOMOON_ELISP", "/opt/homun/emacs")}
	reloader.Scan(j)
	widgets := filepath.Join(home, "claude/.homun/state/widgets")
	j.ScanWidgets(widgets)
	stage, approve := filepath.Join(home, "claude/.homun/state/stage"), filepath.Join(home, "claude/.services/approve")
	j.CloseOrphans(stage, approve, time.Now())
	go func() {
		for range time.Tick(time.Second) {
			j.Scan(sources)
			j.ScanWidgets(widgets)
			reloader.Scan(j)
			j.CloseOrphans(stage, approve, time.Now())
		}
	}()
	live := newLive(filepath.Join(home, "claude/.services/manager/stream"))
	go func() {
		for now := range time.Tick(50 * time.Millisecond) {
			live.Emit(j, now)
		}
	}()
	emacs := strings.Fields(envOr("NEOMOON_EMACS", ""))
	if len(emacs) == 0 {
		// Neomoon's API as words, never evaluated: the bus to the primary daemon, whose one
		// fallback is in homund
		emacs = []string{"homund", "rpc", "call"}
	}
	devlog := &DevLog{dir: devices.dir, now: time.Now}
	go func() {
		status := filepath.Join(filepath.Dir(here), "status", "status.json")
		for range time.Tick(time.Minute) {
			devlog.WatchLink(status, func(text string) error {
				return busMsg(bus, []string{"NEOMOON_ROLE=" + gatewayName, "HOMUN_ROLE=" + gatewayName}, "manager", "device-unreachable", text)
			})
		}
	}()
	s := &Server{
		devlog:      devlog,
		devices:     devices,
		pairs:       Pairings{dir: filepath.Join(here, "pair"), devices: devices, now: time.Now},
		journal:     j,
		reloader:    reloader,
		uploads:     filepath.Join(home, "claude/.services/uploads"),
		uploadMax:   int64(envInt("NEOMOON_UPLOAD_MAX_MB", 25)) << 20,
		downloads:   filepath.Join(home, "claude/.services/downloads/files"),
		fileRoot:    filepath.Join(home, "claude"),
		downloadMax: int64(envInt("NEOMOON_DOWNLOAD_MAX_MB", 200)) << 20,
		voice:       filepath.Join(home, "claude/.services/voice"),
		projects:    filepath.Join(home, ".claude/projects"),
		voiceWait:   time.Duration(envInt("NEOMOON_VOICE_WAIT_S", 8)) * time.Second,
		beat:        25 * time.Second,
		apk:         &APK{path: envOr("NEOMOON_APK", filepath.Join(here, "apk", apkName))},
		client: Client{libs: bundleLibs, src: envOr("NEOMOON_ELISP", "/opt/homun/emacs"), ca: filepath.Join(home, "claude/.services/proxy/root.crt"),
			fonts: filepath.SplitList(envOr("NEOMOON_FONTS", ""))},
		actor: &Actor{
			bus: bus, approve: filepath.Join(home, "claude/.services/approve"), widgets: widgets,
			links: filepath.Join(home, "claude/.services/tasks/links.jsonl"),
			spool: filepath.Join(home, "claude/.services/host/requests/cockpit"),
			emacs: emacs, logFile: filepath.Join(here, "actions.jsonl"), now: time.Now,
			done: map[string]Result{}, sendHook: busSend(bus), devlog: devlog, pusher: pusher,
			signin: &Signin{sock: envOr("NEOMOON_SIGNIN_SOCK", filepath.Join(home, "claude/.services/signin/sock"))},
			haiku:  &Haiku{sock: envOr("NEOMOON_HAIKU_SOCK", filepath.Join(home, "claude/.services/haiku/sock")), now: time.Now},
		},
	}
	go s.client.warm() // the first phone check must not pay for the Nix store glob
	sock := filepath.Join(here, "sock")
	var ln net.Listener
	if addr := os.Getenv("GATEWAY_LISTEN"); addr != "" {
		// a test gateway on 127.0.0.1:<port> (the emulator test), never the proxy's
		sock = addr
		ln, err = net.Listen("tcp", addr)
	} else {
		os.Remove(sock)
		ln, err = net.Listen("unix", sock)
		os.Chmod(sock, 0o600)
	}
	if err != nil {
		return err
	}
	tunnel, err := listenTunnel(filepath.Join(here, "tunnel"))
	if err != nil {
		return err
	}
	go func() { log.Fatalf("neomoon-gateway: tunnel door: %v", s.serveTunnel(tunnel)) }()
	log.Printf("neomoon-gateway: on %s, %d sources", sock, len(sources))
	return http.Serve(ln, s.Handler())
}

func envOr(name, fallback string) string {
	return env2(name, legacyName(name), fallback)
}

func main() {
	home, _ := os.UserHomeDir()
	here := os.Getenv("GATEWAY_DIR")
	if here == "" {
		here = filepath.Join(home, "claude/.services/neomoon-gateway")
	}
	if len(os.Args) != 2 || os.Args[1] != "serve" {
		fmt.Fprintln(os.Stderr, "usage: neomoon-gateway serve (device keys: neom open device on the host)")
		os.Exit(2)
	}
	// the one bus setting: GATEWAY_BUS, else under GATEWAY_DIR when that is set, else the live bus
	bus := os.Getenv("GATEWAY_BUS")
	if bus == "" && os.Getenv("GATEWAY_DIR") != "" {
		bus = filepath.Join(here, "bus")
	} else if bus == "" {
		bus = filepath.Join(home, "claude/.services/bus")
	}
	if err := serve(here, home, bus); err != nil {
		fmt.Fprintln(os.Stderr, "neomoon-gateway:", err)
		os.Exit(1)
	}
}

func envInt(name string, fallback int) int {
	if n, err := strconv.Atoi(env2(name, legacyName(name), "")); err == nil && n > 0 {
		return n
	}
	return fallback
}
