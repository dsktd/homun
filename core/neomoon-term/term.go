package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
)

const (
	pasteOn  = "\x1b[200~"
	pasteOff = "\x1b[201~"
	maxReq   = 16 << 10
	perMin   = 6

	noticeGap = time.Minute // at most one refusal line is printed per gap

	maxScan    = 4096            // names read from requests/ in one poll
	maxForeign = 16              // requests kept for other terminals
	foreignAge = 1 * time.Minute // and for how long
)

// Request is a proposal a container writes to <spool>/requests/term-<id>.json.
type Request struct {
	Term string `json:"term"`
	Text string `json:"text"`
	Why  string `json:"why"`
}

// Term runs a shell under a pty. Its only writes to the pty are Cal's keys (In) and the
// sanitized text of an accepted proposal inside bracketed paste (insert). Nothing in this
// program writes a newline or a carriage return of its own.
type Term struct {
	Name    string
	Argv    []string // the shell
	Spool   string   // container-writable: requests/ only
	Mirror  string   // host-only (0700), outside the container-writable tree: screen and state
	Nu      string   // path of nu for the Nushell parser
	In      io.Reader
	Out     io.Writer
	Color   bool
	Quiet   time.Duration // output must be quiet this long before an insert
	Guard   time.Duration // RET is swallowed this long after an insert
	Expire  time.Duration // a proposal that waited this long for an idle prompt is dropped
	PollGap time.Duration

	mu         sync.Mutex // guards everything below and writes to the pty
	pty        *os.File
	pid        int
	screen     Screen
	dirty      bool // Cal typed something on the line since the last RET or C-c
	lastOut    time.Time
	private    bool
	pending    *pending
	last       string // "ran", "dropped" of the last proposal
	seq        int
	sent       []time.Time
	notice     string    // why the last proposal was refused, until poll prints it at an idle prompt
	lastNotice time.Time // when a refusal line was last printed
	paste      bool      // the shell has bracketed paste on
	marks      bool      // the shell emitted OSC 133 marks: they, not ECHO, say where the prompt is
	atPrompt   bool      // 133;A then 133;B came and no 133;C or RET since: the shell is reading a line
	sawA       bool      // 133;A (prompt start) came and its 133;B has not yet
	started    bool      // a RET was forwarded: output can no longer switch marks on
	tail       []byte    // last bytes of output, for a sequence split across reads
	pasted     time.Time // when the last proposal was pasted: RET is swallowed for Guard after it

	// poll's goroutine only, no lock:
	spoolBad bool   // the spool could not be opened safely and that was said once
	written  string // what the mirror files hold
	scrText  string // the rendered screen
	scrGen   int    // the screen generation scrText was rendered from
	scrOK    bool   // scrText holds a rendering
}

type pending struct {
	Why, Text, State string // State: waiting, inserted
	cmds             []Command
	perr             error
	at               time.Time // when it was queued: a waiting one expires after Expire
}

func (t *Term) dir() string { return filepath.Join(t.Mirror, t.Name) }

// Run starts the shell and blocks until it exits or In ends.
func (t *Term) Run(stop <-chan struct{}) error {
	if t.Quiet == 0 {
		t.Quiet = 150 * time.Millisecond
	}
	if t.Expire == 0 {
		t.Expire = time.Minute
	}
	if t.Guard == 0 {
		t.Guard = 1200 * time.Millisecond
	}
	if t.PollGap == 0 {
		t.PollGap = 250 * time.Millisecond
	}
	_ = os.MkdirAll(t.Spool, 0o755)
	rfd, err := openRequests(t.Spool, true)
	if err != nil {
		return err
	}
	unix.Close(rfd)
	cmd := exec.Command(t.Argv[0], t.Argv[1:]...)
	f, err := pty.Start(cmd)
	if err != nil {
		return err
	}
	defer f.Close()
	t.pty, t.pid = f, cmd.Process.Pid
	if err := os.MkdirAll(t.dir(), 0o700); err != nil {
		return err
	}
	if fi, err := os.Lstat(t.dir()); err != nil || !fi.IsDir() {
		return fmt.Errorf("mirror dir %s is not a directory", t.dir())
	}
	defer os.RemoveAll(t.dir())

	if in, ok := t.In.(*os.File); ok {
		_ = pty.InheritSize(in, f)
		if restore, err := rawMode(in); err == nil {
			defer restore()
		}
	}
	done := make(chan struct{})
	go func() { // the shell's output
		buf := make([]byte, 4096)
		for {
			n, err := f.Read(buf)
			if n > 0 {
				t.Out.Write(buf[:n])
				t.output(buf[:n])
			}
			if err != nil {
				close(done)
				return
			}
		}
	}()
	go func() { // Cal's keys
		buf := make([]byte, 1024)
		for {
			n, err := t.In.Read(buf)
			if n > 0 {
				t.keys(buf[:n])
			}
			if err != nil {
				return
			}
		}
	}()
	tick := time.NewTicker(t.PollGap)
	defer tick.Stop()
	for {
		select {
		case <-done:
			_ = cmd.Wait()
			return nil
		case <-stop:
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
			return nil
		case <-tick.C:
			t.poll()
		}
	}
}

// replyKeys matches the terminal's own replies (cursor position, focus, paste marks, keys such as
// arrows): they are not typing, so they must not make the line dirty.
var replyKeys = regexp.MustCompile("\x1b(\\[[0-9;:?<>=]*[ -/]*[@-~]|O.)")

// keys forwards Cal's keystrokes and follows what they do to the pending proposal. For Guard
// after a paste, RET (C-m, C-j) is not forwarded and the bell rings instead: a RET that was
// already on its way when the proposal appeared (a double tap, typing ahead) must not run text
// Cal has not read. Every other key passes.
func (t *Term) keys(b []byte) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.pasted.IsZero() && time.Since(t.pasted) < t.Guard && bytes.ContainsAny(b, "\r\n") {
		b = bytes.Map(func(r rune) rune {
			if r == '\r' || r == '\n' {
				return -1
			}
			return r
		}, b)
		t.Out.Write([]byte("\a"))
	}
	t.pty.Write(b)
	for _, c := range replyKeys.ReplaceAll(b, nil) {
		switch c {
		case '\r', '\n':
			if t.pending != nil && t.pending.State == "inserted" {
				t.last, t.pending = "ran", nil
				t.seq++
			}
			t.dirty = false
			// the line is submitted: not at a prompt again until the shell draws a new one
			t.atPrompt, t.sawA, t.started = false, false, true
		case 0x03, 0x15:
			if t.pending != nil && t.pending.State == "inserted" {
				t.last, t.pending = "dropped", nil
				t.seq++
			}
			t.dirty = false
		default:
			t.dirty = true
		}
	}
}

func (t *Term) output(b []byte) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.lastOut = time.Now()
	t.trackPaste(b)
	if t.private || t.echoOff() {
		return
	}
	t.screen.Feed(b)
}

// trackPaste follows what the shell's output says about itself: ESC[?2004h / ESC[?2004l (only
// while the shell asked for bracketed paste may a proposal be pasted, else the markers would
// reach it as plain text) and the OSC 133 marks of its shell integration (A prompt start, B
// prompt end, C command start, D command end).
//
// Any program can print these, so the marks are believed as little as possible: they count
// only when the first one came before Cal's first RET (the shell's own first prompt; later
// output cannot move an unmarked shell off the ECHO rule), the prompt is idle only after an A
// and then a B (a lone B is ignored), and a C or a forwarded RET ends it until the next A, B.
func (t *Term) trackPaste(b []byte) {
	old := len(t.tail) // a sequence wholly inside the tail was acted on by the last call
	data := append(t.tail, b...)
	for i := 0; i+7 <= len(data); i++ {
		switch {
		case i+7 > old && string(data[i:i+6]) == "\x1b]133;":
			if !t.marks && t.started {
				continue
			}
			t.marks = true
			switch data[i+6] {
			case 'A':
				t.sawA, t.atPrompt = true, false
			case 'B':
				t.atPrompt, t.sawA = t.atPrompt || t.sawA, false
			case 'C':
				t.atPrompt, t.sawA = false, false
			}
		case i+8 > old && i+8 <= len(data) && string(data[i:i+7]) == "\x1b[?2004":
			switch data[i+7] {
			case 'h':
				t.paste = true
			case 'l':
				t.paste = false
			}
		}
	}
	if len(data) > 7 {
		data = data[len(data)-7:]
	}
	t.tail = append([]byte(nil), data...)
}

// refuse drops the pending proposal. The reason is kept as a notice for poll to print, at most
// one per noticeGap: a refusal inside the gap changes the state only, so a container cannot
// fill the terminal with refusal lines.
func (t *Term) refuse(why string) {
	if t.notice == "" && time.Since(t.lastNotice) >= noticeGap {
		t.notice = why
	}
	t.last, t.pending = "refused", nil
	t.seq++
}

// flushNotice prints the kept refusal on our own side of the terminal. poll calls it only at an
// idle prompt, so the line never lands in the output of a running program.
func (t *Term) flushNotice() {
	if t.notice == "" {
		return
	}
	t.Out.Write([]byte("\r\n[neom term: proposal refused: " + t.notice + "]\r\n"))
	t.notice, t.lastNotice = "", time.Now()
}

// size is the terminal's size in rows and columns: Cal's terminal when In is one, else the
// pty's, else 24 by 80.
func (t *Term) size() (int, int) {
	fds := []int{int(t.pty.Fd())}
	if in, ok := t.In.(*os.File); ok {
		fds = []int{int(in.Fd()), fds[0]}
	}
	for _, fd := range fds {
		if ws, err := unix.IoctlGetWinsize(fd, unix.TIOCGWINSZ); err == nil && ws.Row > 0 && ws.Col > 0 {
			return int(ws.Row), int(ws.Col)
		}
	}
	return 24, 80
}

func (t *Term) echoOff() bool {
	tio, err := unix.IoctlGetTermios(int(t.pty.Fd()), unix.TCGETS)
	return err == nil && tio.Lflag&unix.ECHO == 0
}

// idle: the shell is the foreground process of the pty, Cal has typed nothing on the line and
// output is quiet. A shell with OSC 133 marks is at its prompt after 133;B and before 133;C
// (readline turns ECHO off while it reads a line, so ECHO says nothing there); without marks
// echo must be on, which keeps a password prompt out of reach.
func (t *Term) idle() bool {
	pg, err := unix.IoctlGetInt(int(t.pty.Fd()), unix.TIOCGPGRP)
	if err != nil || pg != t.pid || t.dirty || time.Since(t.lastOut) < t.Quiet {
		return false
	}
	if t.marks {
		return t.atPrompt
	}
	return !t.echoOff()
}

// poll reads new requests, inserts a waiting proposal when the prompt is idle and writes the
// mirror.
func (t *Term) poll() {
	reqs := t.loadRequests() // file I/O on untrusted paths, never under the lock
	t.mu.Lock()
	text, why, ok := t.admit(reqs)
	t.mu.Unlock()
	var cmds []Command
	var perr error
	if ok { // the parser runs an external program: not under the lock
		cmds, perr = Parse(text, t.Argv[0], t.Nu)
	}
	t.mu.Lock()
	if ok {
		t.install(text, why, cmds, perr)
	}
	t.expire()
	idle := t.idle()
	if p := t.pending; p != nil && p.State == "waiting" && idle {
		rows, cols := t.size()
		if !t.paste {
			t.refuse("bracketed paste is off in this shell")
		} else if previewRows(p.Why, p.Text, p.cmds, p.perr, cols) > rows {
			t.refuse("its preview is taller than the terminal")
		} else {
			t.insert(p)
		}
	}
	if idle {
		t.flushNotice()
	}
	s := t.snapshot()
	t.mu.Unlock()
	t.writeMirror(s)
}

// loadRequests reads and consumes the request files for this terminal. It takes no lock: the
// spool is container-writable, so every file is untrusted. Each is opened O_NOFOLLOW|O_NONBLOCK
// (a symlink or a FIFO cannot redirect or stall us), must be a regular file, and is read through
// a limit. Requests for other terminals are left for them, but only maxForeign of them and only
// for a minute: the rest are deleted. A request older than Expire is deleted unread, so one
// written while no terminal was open is not pasted when the next one starts.
//
// The directory itself is reached through fds (openRequests), and every file is opened and
// unlinked relative to that fd, so a symlink planted at the spool or at requests/ cannot make
// this program read or delete files somewhere else.
func (t *Term) loadRequests() []Request {
	rfd, err := openRequests(t.Spool, false)
	if err != nil {
		if !t.spoolBad {
			t.spoolBad = true
			t.mu.Lock()
			t.Out.Write([]byte("\r\n[neom term: proposals are off: " + err.Error() + "]\r\n"))
			t.mu.Unlock()
		}
		return nil
	}
	t.spoolBad = false
	dir := os.NewFile(uintptr(rfd), "requests")
	defer dir.Close()
	var names []string
	for scanned := 0; scanned < maxScan; {
		batch, err := dir.Readdirnames(256)
		scanned += len(batch)
		for _, name := range batch {
			if ok, _ := filepath.Match("term-*.json", name); ok {
				names = append(names, name)
			}
		}
		if err != nil || len(batch) == 0 {
			break
		}
	}
	sort.Strings(names)
	remove := func(name string) {
		if unix.Unlinkat(rfd, name, 0) != nil {
			_ = unix.Unlinkat(rfd, name, unix.AT_REMOVEDIR)
		}
	}
	var out []Request
	foreign := 0
	for _, name := range names {
		fd, err := unix.Openat(rfd, name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err != nil {
			remove(name)
			continue
		}
		f := os.NewFile(uintptr(fd), name)
		fi, err := f.Stat()
		if err != nil || !fi.Mode().IsRegular() || fi.Size() > maxReq {
			f.Close()
			remove(name)
			continue
		}
		raw, err := io.ReadAll(io.LimitReader(f, maxReq+1))
		f.Close()
		var r Request
		if err != nil || len(raw) > maxReq || json.Unmarshal(raw, &r) != nil {
			remove(name)
			continue
		}
		if r.Term != "" && r.Term != t.Name {
			if foreign++; foreign > maxForeign || time.Since(fi.ModTime()) > foreignAge {
				remove(name)
			}
			continue // another terminal's
		}
		remove(name)
		if t.Expire > 0 && time.Since(fi.ModTime()) > t.Expire {
			continue // written while no terminal read it: too old to appear now
		}
		out = append(out, r)
	}
	return out
}

// openRequests returns a directory fd of <spool>/requests. The spool and requests/ are each
// opened O_DIRECTORY|O_NOFOLLOW, so a symlink planted at either is refused instead of followed,
// and each must belong to this user. With create, a missing requests/ is made (through the
// spool's fd). The path above the spool is the host's to keep free of symlinks it does not trust.
func openRequests(spool string, create bool) (int, error) {
	const flags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	owned := func(fd int, what string) error {
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			return err
		}
		if st.Uid != uint32(os.Geteuid()) {
			return fmt.Errorf("%s is not owned by this user", what)
		}
		return nil
	}
	sfd, err := unix.Open(spool, flags, 0)
	if err != nil {
		return -1, fmt.Errorf("spool %s is not a plain directory (%v)", spool, err)
	}
	defer unix.Close(sfd)
	if err := owned(sfd, "spool "+spool); err != nil {
		return -1, err
	}
	if create {
		if err := unix.Mkdirat(sfd, "requests", 0o755); err != nil && err != unix.EEXIST {
			return -1, err
		}
	}
	rfd, err := unix.Openat(sfd, "requests", flags, 0)
	if err != nil {
		return -1, fmt.Errorf("%s/requests is not a plain directory (%v)", spool, err)
	}
	if err := owned(rfd, spool+"/requests"); err != nil {
		unix.Close(rfd)
		return -1, err
	}
	return rfd, nil
}

// verifiedNu: the shell is Nushell for certain, that is, its program resolves (through PATH and
// symlinks) to a file named nu. Nushell has no history expansion. Every other shell, known or
// not, is taken to expand history at an interactive prompt, even inside pasted text: ! anywhere
// (bash, zsh, csh) and ^old^new at the start of the line.
func verifiedNu(sh string) bool {
	p, err := exec.LookPath(sh)
	if err != nil {
		return false
	}
	p, err = filepath.EvalSymlinks(p)
	return err == nil && filepath.Base(p) == "nu"
}

// accept admits, parses and installs a proposal in one go (the tests; poll does the steps
// separately so the parser never runs under the lock).
func (t *Term) accept(reqs []Request) {
	if text, why, ok := t.admit(reqs); ok {
		cmds, perr := Parse(text, t.Argv[0], t.Nu)
		t.install(text, why, cmds, perr)
	}
}

// expire drops a proposal that has waited longer than Expire for an idle prompt: a command
// must not appear at the prompt long after it was asked for, when Cal no longer expects it.
func (t *Term) expire() {
	if p := t.pending; p != nil && p.State == "waiting" && time.Since(p.at) > t.Expire {
		t.last, t.pending = "expired", nil
		t.seq++
	}
}

func (t *Term) install(text, why string, cmds []Command, perr error) {
	t.pending = &pending{Why: SanitizeWhy(why), Text: text, State: "waiting", cmds: cmds, perr: perr, at: time.Now()}
	t.seq++
}

// admit picks the proposal to queue from the requests: one pending at a time, six a minute,
// refused ones included.
func (t *Term) admit(reqs []Request) (string, string, bool) {
	for _, r := range reqs {
		now := time.Now()
		keep := t.sent[:0]
		for _, s := range t.sent {
			if now.Sub(s) < time.Minute {
				keep = append(keep, s)
			}
		}
		t.sent = keep
		text := Sanitize(r.Text)
		if t.pending != nil || len(t.sent) >= perMin || text == "" {
			continue // dropped
		}
		t.sent = append(t.sent, now) // a refusal counts in the rate limit too
		if len([]rune(text)) > MaxProposal {
			t.refuse("longer than " + itoa(MaxProposal) + " characters")
			continue
		}
		if (strings.Contains(text, "!") || strings.HasPrefix(text, "^")) && !verifiedNu(t.Argv[0]) {
			t.refuse("contains ! or starts with ^ (history expansion would rewrite it)")
			continue
		}
		return text, r.Why, true // one pending at a time: later requests are dropped
	}
	return "", "", false
}

// insert prints the preview on our own side, then pastes the sanitized text. It never sends RET.
func (t *Term) insert(p *pending) {
	t.Out.Write([]byte("\r\n" + Preview(p.Why, p.cmds, p.perr, t.Color)))
	t.pty.Write([]byte(pasteOn + p.Text + pasteOff))
	t.dirty = true
	t.pasted = time.Now()
	p.State = "inserted"
	t.seq++
}

// SetPrivate pauses or resumes the mirror and marks the title. Switching it on also forgets
// the scrollback: what was on the screen then does not come back when it is switched off.
func (t *Term) SetPrivate(on bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.private = on
	title := "neom term"
	if on {
		t.screen.Clear()
		title += " [PRIVATE]"
		t.Out.Write([]byte("\r\n\x1b[1;31m[neom term: private, mirror paused]\x1b[0m\r\n"))
	}
	t.Out.Write([]byte("\x1b]0;" + title + "\x07"))
	t.seq++
}

type stateFile struct {
	Seq      int      `json:"seq"`
	Private  bool     `json:"private"`
	Pending  *statePr `json:"pending"`
	Last     string   `json:"last_proposal,omitempty"`
	ExitCode *int     `json:"exit_code"`
}

type statePr struct {
	Why   string `json:"why"`
	Text  string `json:"text"`
	State string `json:"state"`
}

// snap is what the mirror shows at one moment, copied under the lock.
type snap struct {
	state   stateFile
	lines   []string // shared with the screen: read only
	cur     string
	red     redactor
	gen     int
	private bool
}

func (t *Term) snapshot() snap {
	st := stateFile{Seq: t.seq, Private: t.private, Last: t.last, ExitCode: t.screen.ExitCode}
	if p := t.pending; p != nil {
		st.Pending = &statePr{p.Why, p.Text, p.State}
	}
	s := snap{state: st, gen: t.screen.Gen, private: t.private}
	if !t.private && (!t.scrOK || t.scrGen != s.gen) {
		s.lines, s.cur, s.red = t.screen.Snapshot()
	}
	return s
}

// writeMirror renders the screen and writes the mirror files. It runs outside the lock (the
// keys and the shell's output never wait for it) and only in poll's goroutine, which owns
// scrText and written; the screen is rendered again only when it changed.
func (t *Term) writeMirror(s snap) {
	scr := ""
	if !s.private {
		if !t.scrOK || t.scrGen != s.gen {
			t.scrText = render(s.lines, s.cur, s.red)
			t.scrGen, t.scrOK = s.gen, true
		}
		scr = t.scrText
	}
	raw, _ := json.Marshal(s.state)
	if key := scr + string(raw); key != t.written {
		t.written = key
		writeRO(filepath.Join(t.dir(), "screen.txt"), []byte(scr))
		writeRO(filepath.Join(t.dir(), "state.json"), raw)
	}
}

// writeRO replaces path with a read-only file through a directory fd: the temporary is
// created with O_EXCL|O_NOFOLLOW (a planted symlink is unlinked, never followed) and renamed
// over the target atomically.
func writeRO(path string, b []byte) {
	dfd, err := unix.Open(filepath.Dir(path), unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_RDONLY|unix.O_CLOEXEC, 0)
	if err != nil {
		return
	}
	defer unix.Close(dfd)
	base := filepath.Base(path)
	tmp := base + ".tmp"
	_ = unix.Unlinkat(dfd, tmp, 0)
	fd, err := unix.Openat(dfd, tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o444)
	if err != nil {
		return
	}
	f := os.NewFile(uintptr(fd), tmp)
	_, werr := f.Write(b)
	f.Close()
	if werr != nil || unix.Renameat(dfd, tmp, dfd, base) != nil {
		_ = unix.Unlinkat(dfd, tmp, 0)
	}
}

// rawMode puts a terminal in raw mode and returns the undo.
func rawMode(f *os.File) (func(), error) {
	old, err := unix.IoctlGetTermios(int(f.Fd()), unix.TCGETS)
	if err != nil {
		return nil, err
	}
	n := *old
	n.Iflag &^= unix.IGNBRK | unix.BRKINT | unix.PARMRK | unix.ISTRIP | unix.INLCR | unix.IGNCR | unix.ICRNL | unix.IXON
	n.Oflag &^= unix.OPOST
	n.Lflag &^= unix.ECHO | unix.ECHONL | unix.ICANON | unix.ISIG | unix.IEXTEN
	n.Cflag |= unix.CS8
	n.Cc[unix.VMIN], n.Cc[unix.VTIME] = 1, 0
	if err := unix.IoctlSetTermios(int(f.Fd()), unix.TCSETS, &n); err != nil {
		return nil, err
	}
	return func() { unix.IoctlSetTermios(int(f.Fd()), unix.TCSETS, old) }, nil
}
