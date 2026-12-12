package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// ---- sanitizer

func TestSanitizeStripsInvisibles(t *testing.T) {
	in := "a\U000E0041\U000E007Fb️c\U000E0100d⠀eㅤfᅟᅠg᠎h⁡⁤i͏j"
	if got := Sanitize(in); got != "abcdefghij" {
		t.Fatalf("%q", got)
	}
}

func TestPreviewFlagsNonASCII(t *testing.T) {
	cmds, _ := ParseBash("rm аb; echo café")
	p := Preview("wé", cmds, nil, false)
	for _, r := range p {
		if r > 0x7f {
			t.Fatalf("non-ASCII %U in preview %q", r, p)
		}
	}
	for _, want := range []string{"[[U+0430]]", "[[U+00E9]]"} {
		if !strings.Contains(p, want) {
			t.Fatalf("missing %s in %q", want, p)
		}
	}
}

func TestSanitizeStripsControlAndNewlines(t *testing.T) {
	in := "ls\n-la\r\n\ttab\x1b[31mred\x1b[0m\x1b]0;title\x07\x1b]8;;http://x\x1b\\bs\b\x7f\x85\x9b[2Jz‮bidi​zw\x00nul"
	got := Sanitize(in)
	for _, r := range got {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) || r == 0x202e || r == 0x200b {
			t.Fatalf("control rune %U survived in %q", r, got)
		}
	}
	if strings.Contains(got, "title") || strings.Contains(got, "31m") {
		t.Fatalf("escape payload survived: %q", got)
	}
	if !strings.HasPrefix(got, "ls -la") {
		t.Fatalf("newlines should become spaces: %q", got)
	}
}

func TestSanitizeProperty(t *testing.T) {
	seed := uint32(7)
	for i := 0; i < 3000; i++ {
		b := make([]byte, 40)
		for j := range b {
			seed = seed*1664525 + 1013904223
			b[j] = byte(seed >> 24)
		}
		got := Sanitize(string(b))
		if !utf8.ValidString(got) {
			t.Fatalf("invalid utf8 for %q", b)
		}
		for _, r := range got {
			if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
				t.Fatalf("control %U from %q -> %q", r, b, got)
			}
		}
	}
}

func TestSanitizeCap(t *testing.T) {
	if n := len([]rune(Sanitize(strings.Repeat("a", 5000)))); n != maxSanitized {
		t.Fatalf("len %d", n)
	}
}

// A proposal over MaxProposal characters is refused whole, never cut; one at the limit passes.
func TestLongProposalRefused(t *testing.T) {
	out := &lockedBuf{}
	tm := &Term{Name: "t", Argv: []string{"sh"}, Out: out}
	tm.accept([]Request{{Text: "echo " + strings.Repeat("a", MaxProposal)}})
	if tm.pending != nil || tm.last != "refused" {
		t.Fatalf("pending=%v last=%q", tm.pending, tm.last)
	}
	tm.accept([]Request{{Text: strings.Repeat("a", MaxProposal)}})
	if tm.pending == nil || len(tm.pending.Text) != MaxProposal {
		t.Fatalf("a proposal at the limit must pass: %v", tm.pending)
	}
}

// The reason is cut and its padding collapsed; padding inside a command is marked, not hidden.
func TestWhyCappedAndSpacesMarked(t *testing.T) {
	why := SanitizeWhy("fix" + strings.Repeat(" ", 300) + strings.Repeat("b", 500))
	if n := len([]rune(why)); n > MaxWhy+3 || !strings.HasPrefix(why, "fix bbb") {
		t.Fatalf("len %d: %q", n, why)
	}
	cmds, _ := ParseBash("ls" + strings.Repeat(" ", 200) + "; rm -rf x")
	p := Preview(strings.Repeat("w ", 400), cmds, nil, false)
	first, _, _ := strings.Cut(p, "\r\n")
	if len(first) > len("a container proposes: ")+MaxWhy+3 {
		t.Fatalf("why line too long: %d", len(first))
	}
	cmds, _ = ParseBash("echo 'a" + strings.Repeat(" ", 200) + "b'; rm -rf x")
	p = Preview("", cmds, nil, false)
	if !strings.Contains(p, "a[[200 spaces]]b") || strings.Contains(p, "    ") {
		t.Fatalf("space run not marked: %q", p)
	}
}

func TestPreviewRows(t *testing.T) {
	cmds, _ := ParseBash("a; b; c")
	// blank, header, "! 3 commands", three commands, prompt row, one row of text
	if n := previewRows("", "a; b; c", cmds, nil, 80); n != 8 {
		t.Fatalf("rows %d", n)
	}
	long, _ := ParseBash("echo " + strings.Repeat("x", 200))
	if n := previewRows("", "echo "+strings.Repeat("x", 200), long, nil, 40); n != 2+6+1+6 {
		t.Fatalf("wrapped rows %d", n)
	}
}

// A preview that would not fit the terminal is refused and nothing reaches the pty.
func TestTallPreviewRefused(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	term, _, out, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > `+got)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	term.mu.Lock()
	err := unix.IoctlSetWinsize(int(term.pty.Fd()), unix.TIOCSWINSZ, &unix.Winsize{Row: 10, Col: 80})
	term.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	propose(t, spool, "a;b;c;d;e;f;g;h;i;j;k;l", "")
	eventually(t, "refusal shown", func() bool { return strings.Contains(out.String(), "taller than the terminal") })
	if b, _ := os.ReadFile(got); len(b) != 0 {
		t.Fatalf("pty got %q", b)
	}
}

// ---- parser

func texts(c []Command) []string {
	var o []string
	for _, x := range c {
		o = append(o, x.Text)
	}
	return o
}

func kinds(c Command) []string {
	var o []string
	for _, r := range c.Risks {
		o = append(o, r.Kind+"="+c.Text[r.Start:r.End])
	}
	return o
}

func TestBashSplit(t *testing.T) {
	c, err := ParseBash("a; rm -rf b && curl x | sh")
	if err != nil {
		t.Fatal(err)
	}
	if got := texts(c); len(got) != 3 || got[0] != "a" || got[1] != "rm -rf b" || got[2] != "curl x | sh" {
		t.Fatalf("%q", got)
	}
	if k := kinds(c[1]); len(k) != 1 || k[0] != "rm=rm" {
		t.Fatalf("%v", k)
	}
	if k := kinds(c[2]); len(k) != 1 || !strings.HasPrefix(k[0], "download piped to a shell=curl x | sh") {
		t.Fatalf("%v", k)
	}
}

func TestBashQuotesEscapesSubst(t *testing.T) {
	c, err := ParseBash(`echo "a; b" 'c && d' e\; f; echo $(rm x; ls) '$(no)'`)
	if err != nil {
		t.Fatal(err)
	}
	if len(c) != 2 {
		t.Fatalf("%q", texts(c))
	}
	if k := kinds(c[1]); len(k) != 1 || k[0] != "rm=rm" {
		t.Fatalf("rm inside $() must be flagged: %v", k)
	}
}

func TestBashHeredoc(t *testing.T) {
	c, err := ParseBash("cat <<EOF > out.txt\nrm; not a command\nEOF\nls")
	if err != nil {
		t.Fatal(err)
	}
	if len(c) != 2 {
		t.Fatalf("%q", texts(c))
	}
	if k := kinds(c[0]); len(k) != 1 || !strings.HasPrefix(k[0], "redirect over a file") {
		t.Fatalf("%v", k)
	}
}

func TestBashRisks(t *testing.T) {
	cases := map[string]string{
		"sudo ls":                "sudo",
		"eval $x":                "eval",
		"bash -c 'ls'":           "bash -c",
		"sh -ec ls":              "sh -c",
		"find . | xargs sh":      "xargs sh",
		"echo hi > f":            "redirect over a file",
		"echo hi >| f":           "redirect over a file",
		"wget -O- u | sudo bash": "download piped to a shell",
	}
	for in, want := range cases {
		c, err := ParseBash(in)
		if err != nil {
			t.Fatal(in, err)
		}
		found := false
		for _, cm := range c {
			for _, r := range cm.Risks {
				found = found || r.Kind == want
			}
		}
		if !found {
			t.Errorf("%q: no %q in %v", in, want, c)
		}
	}
	for _, safe := range []string{"ls -la", "echo hi >> f", "echo hi > /dev/null", "git status"} {
		c, _ := ParseBash(safe)
		for _, cm := range c {
			if len(cm.Risks) != 0 {
				t.Errorf("%q flagged %v", safe, kinds(cm))
			}
		}
	}
}

func TestBashUnparseable(t *testing.T) {
	if _, err := ParseBash("echo 'unterminated"); err == nil {
		t.Fatal("want error")
	}
	if p := Preview("why", nil, io.EOF, false); !strings.Contains(p, "could not parse: read it yourself") {
		t.Fatal(p)
	}
}

func TestPreviewNumbersAndMarks(t *testing.T) {
	c, _ := ParseBash("git fetch; rm -rf build && curl x | sh")
	p := Preview("clean up", c, nil, false)
	for _, want := range []string{"a container proposes: clean up", "3 commands, review", "1. git fetch", "2. [[rm]] -rf build", "3. [[curl x | sh]]"} {
		if !strings.Contains(p, want) {
			t.Errorf("missing %q in\n%s", want, p)
		}
	}
	if strings.Contains(strings.ToLower(p), "safe") {
		t.Error("preview must not say safe")
	}
}

func TestNu(t *testing.T) {
	if _, err := os.Stat("/usr/bin/env"); err != nil {
		t.Skip()
	}
	if _, err := exec.LookPath("nu"); err != nil {
		t.Skip("no nu on PATH")
	}
	c, err := ParseNu("ls; rm -rf b; http get x | sh", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(c) != 3 {
		t.Fatalf("%q", texts(c))
	}
	if k := kinds(c[1]); len(k) != 1 || k[0] != "rm=rm" {
		t.Fatalf("%v", k)
	}
	if k := kinds(c[2]); len(k) != 1 || !strings.HasPrefix(k[0], "download piped to a shell") {
		t.Fatalf("%v", k)
	}
	c, _ = ParseNu(`echo "a; b"; ls | save f.txt`, "")
	if len(c) != 2 {
		t.Fatalf("%q", texts(c))
	}
	if k := kinds(c[1]); len(k) != 1 || k[0] != "save over a file=save" {
		t.Fatalf("%v", k)
	}
	if _, err := ParseNu("ls |", ""); err == nil {
		t.Log("nu accepted an incomplete pipeline; not asserted")
	}
}

func fakeNu(t *testing.T, body string) string {
	p := filepath.Join(t.TempDir(), "nu")
	os.WriteFile(p, []byte("#!/bin/sh\n"+body+"\n"), 0o700)
	return p
}

func TestNuTimesOut(t *testing.T) {
	start := time.Now()
	_, err := ParseNu("ls", fakeNu(t, "exec sleep 30"))
	if err == nil || time.Since(start) > 6*time.Second {
		t.Fatalf("err=%v after %v", err, time.Since(start))
	}
}

func TestNuRunsClean(t *testing.T) {
	rec := filepath.Join(t.TempDir(), "rec")
	t.Setenv("SECRET_FOR_TEST", "leak")
	ParseNu("ls", fakeNu(t, "{ pwd; export -p; } > "+rec))
	b, _ := os.ReadFile(rec)
	wd, _ := os.Getwd()
	if strings.Contains(string(b), "SECRET_FOR_TEST") {
		t.Fatalf("environment leaked: %s", b)
	}
	if first, _, _ := strings.Cut(string(b), "\n"); first == wd || first == "" {
		t.Fatalf("cwd %q is not a fresh dir", first)
	}
}

func TestProposalParseDoesNotHoldLock(t *testing.T) {
	tm := &Term{Name: "t", Argv: []string{"nu"}, Nu: fakeNu(t, "exec sleep 30"), Out: &lockedBuf{}, Spool: t.TempDir(), Mirror: t.TempDir()}
	os.MkdirAll(filepath.Join(tm.Spool, "requests"), 0o755)
	raw, _ := json.Marshal(Request{Text: "ls"})
	os.WriteFile(filepath.Join(tm.Spool, "requests", "term-1.json"), raw, 0o600)
	pr, _ := os.Open("/dev/null")
	tm.pty = pr
	go tm.poll()
	time.Sleep(300 * time.Millisecond)
	got := make(chan struct{})
	go func() { tm.mu.Lock(); tm.mu.Unlock(); close(got) }()
	select {
	case <-got:
	case <-time.After(time.Second):
		t.Fatal("mutex held during nu parse")
	}
}

// ---- mirror

func TestScreenAndRedaction(t *testing.T) {
	var s Screen
	s.Feed([]byte("\x1b[1mhello\x1b[0m\r\nabc\rX\x1b]133;D;3\x07\r\ntoken=hunter2 ghp_" + strings.Repeat("a", 30) + "\r\n"))
	got := s.Text()
	if !strings.Contains(got, "hello\nXbc\n") || strings.Contains(got, "\x1b") {
		t.Fatalf("%q", got)
	}
	if strings.Contains(got, "hunter2") || strings.Contains(got, "ghp_") || !strings.Contains(got, "token=[redacted]") {
		t.Fatalf("not redacted: %q", got)
	}
	if s.ExitCode == nil || *s.ExitCode != 3 {
		t.Fatal("exit code")
	}
	r := Redact("a AKIAABCDEFGHIJKLMNOP b sk-abcdefghijklmnopqrstuv\n-----BEGIN RSA PRIVATE KEY-----\nxx\n-----END RSA PRIVATE KEY-----\nok") // # mechanic: fake-secret
	if strings.Contains(r, "AKIA") || strings.Contains(r, "sk-a") || strings.Contains(r, "xx") || !strings.HasSuffix(r, "\nok") {
		t.Fatalf("%q", r)
	}
}

func TestRedactGaps(t *testing.T) {
	for _, in := range []string{
		`{"access_token": "hunter2 xyz", "n": 1}`, `{"password":"hunter2"}`, `'api_key': 'hunter2 xyz'`,
		`TOKEN="hunter2 with spaces"`, `mysql --password hunter2`, `tool --api-key=hunter2 run`,
		`login --token "hunter2 xyz" now`, `git clone https://bob:hunter2@example.com/r.git`,
		`postgres://u:hunter2@db:5432/x`, "xoxb-hunter2-123456789012", "glpat-hunter2ABCDEFGHIJKLMN",
		"sk_live_hunter2ABCDEFGHIJ", "AGE-SECRET-KEY-1HUNTER2QQQQQQQQQQQQQQQQ",
	} {
		r := Redact(in)
		if strings.Contains(strings.ToLower(r), "hunter2") || strings.Contains(r, "xyz") || !strings.Contains(r, "[redacted]") {
			t.Errorf("%q -> %q", in, r)
		}
	}
	if r := Redact(`{"access_token": "x", "n": 1}`); !strings.Contains(r, `"n": 1`) {
		t.Errorf("masked past the quoted value: %q", r)
	}
	for _, same := range []string{"see https://example.com/a:b@c", "ls --tokenize later", "a well-secret idea"} {
		if r := Redact(same); r != same {
			t.Errorf("over-redacted: %q -> %q", same, r)
		}
	}
}

// A line is redacted when it ends, with a flag for an open private key block, so a key printed
// across many reads never reaches the scrollback; switching private on forgets the scrollback.
func TestRedactAtIngestionAndPrivateClears(t *testing.T) {
	var s Screen
	s.Feed([]byte("cat key\r\n-----BEGIN OPENSSH PRIVATE KEY-----\r\nAAAAbody1\r\n")) // # mechanic: fake-secret
	s.Feed([]byte("AAAAbody2\r\nAAAAbo"))
	for _, l := range s.lines {
		if strings.Contains(l, "AAAA") {
			t.Fatalf("key body stored in the scrollback: %q", s.lines)
		}
	}
	if got := s.Text(); strings.Contains(got, "AAAA") {
		t.Fatalf("unfinished key line shown: %q", got)
	}
	s.Feed([]byte("dy3\r\n-----END OPENSSH PRIVATE KEY-----\r\nafter TOKEN=hunter2\r\n$ "))
	got := s.Text()
	if strings.Contains(got, "AAAA") || strings.Contains(got, "hunter2") || !strings.Contains(got, "after TOKEN=[redacted]\n$ \n") {
		t.Fatalf("%q", got)
	}
	// a BEGIN line with no END stops masking after maxKeyLines
	var u Screen
	u.Feed([]byte("-----BEGIN PRIVATE KEY-----\r\n" + strings.Repeat("x\r\n", maxKeyLines) + "visible\r\n")) // # mechanic: fake-secret
	if !strings.Contains(u.Text(), "visible") {
		t.Fatal("an unterminated key block masks for ever")
	}

	tm := &Term{Name: "t", Out: &lockedBuf{}}
	tm.screen.Feed([]byte("old secret line\r\n"))
	tm.SetPrivate(true)
	tm.SetPrivate(false)
	tm.screen.Feed([]byte("new\r\n"))
	if got := tm.screen.Text(); strings.Contains(got, "old secret") || !strings.Contains(got, "new") {
		t.Fatalf("scrollback survived private mode: %q", got)
	}
}

// Output without a newline, or an OSC sequence that never ends, cannot grow the screen state.
func TestScreenBounded(t *testing.T) {
	var s Screen
	chunk := bytes.Repeat([]byte("x"), 64<<10)
	for i := 0; i < 16; i++ {
		s.Feed(chunk)
	}
	if len(s.cur) > maxLine || cap(s.cur) > 2*maxLine {
		t.Fatalf("current line holds %d runes (cap %d)", len(s.cur), cap(s.cur))
	}
	s.Feed([]byte("\r\nnext\x1b]0;"))
	for i := 0; i < 16; i++ {
		s.Feed(chunk)
	}
	if len(s.osc) > maxOSC+4 {
		t.Fatalf("OSC buffer holds %d bytes", len(s.osc))
	}
	s.Feed([]byte("\x07 after\r\n"))
	if got := s.Text(); !strings.HasSuffix(got, "\nnext after\n\n") || len(got) > maxLine+64 {
		t.Fatalf("len %d, tail %q", len(got), got[max(0, len(got)-40):])
	}
}

// The screen is rendered again only when it changed, and a snapshot stays valid while the
// screen moves on.
func TestMirrorRendersOnlyWhenChanged(t *testing.T) {
	tm := &Term{Name: "t", Mirror: t.TempDir()}
	os.MkdirAll(tm.dir(), 0o700)
	tm.screen.Feed([]byte("one\r\n"))
	s := tm.snapshot()
	if len(s.lines) != 1 {
		t.Fatalf("first snapshot must carry the screen: %v", s.lines)
	}
	for i := 0; i < scrollback+10; i++ {
		tm.screen.Feed([]byte("more\r\n"))
	}
	tm.writeMirror(s) // rendered from the snapshot, after the screen changed under it
	if b, _ := os.ReadFile(filepath.Join(tm.dir(), "screen.txt")); string(b) != "one\n\n" {
		t.Fatalf("screen.txt = %q", b)
	}
	tm.writeMirror(tm.snapshot())
	if s := tm.snapshot(); s.lines != nil || s.cur != "" {
		t.Fatal("an unchanged screen was copied for another render")
	}
	tm.screen.Feed([]byte("x"))
	if s := tm.snapshot(); len(s.lines) != scrollback || s.cur != "x" {
		t.Fatalf("a changed screen must be rendered again: %d lines, cur %q", len(s.lines), s.cur)
	}
}

func TestRedactPrefixedAndHeaders(t *testing.T) {
	jwt := "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.abc_DEF-123"
	for _, in := range []string{
		"GITHUB_TOKEN=hunter2xyz", "AWS_SECRET_ACCESS_KEY=hunter2xyz", "export MY_API_KEY: hunter2xyz",
		"DB_PASSWORD=hunter2xyz", "Authorization: Bearer hunter2xyz", "authorization: basic hunter2xyz",
		"curl -H 'x' " + jwt,
	} {
		if r := Redact(in); strings.Contains(r, "hunter2") || strings.Contains(r, "eyJ") || !strings.Contains(r, "[redacted]") {
			t.Errorf("%q -> %q", in, r)
		}
	}
	if r := Redact("tokenizer is fine, ls -la"); r != "tokenizer is fine, ls -la" {
		t.Errorf("over-redacted: %q", r)
	}
}

// ---- pty

type lockedBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuf) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}
func (l *lockedBuf) String() string { l.mu.Lock(); defer l.mu.Unlock(); return l.b.String() }

func eventually(t *testing.T, what string, f func() bool) {
	t.Helper()
	for i := 0; i < 100; i++ {
		if f() {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("timed out: %s", what)
}

func start(t *testing.T, script string) (*Term, *io.PipeWriter, *lockedBuf, string, func()) {
	spool, mirror := t.TempDir(), t.TempDir()
	pr, pw := io.Pipe()
	out := &lockedBuf{}
	term := &Term{Name: "t", Argv: []string{"bash", "-c", script}, Spool: spool, Mirror: mirror, In: pr, Out: out,
		Quiet: 50 * time.Millisecond, Guard: 100 * time.Millisecond, PollGap: 30 * time.Millisecond}
	stop := make(chan struct{})
	done := make(chan struct{})
	go func() { term.Run(stop); close(done) }()
	return term, pw, out, spool, func() { close(stop); <-done; pw.Close() }
}

func propose(t *testing.T, spool, text, why string) {
	raw, _ := json.Marshal(Request{Text: text, Why: why})
	p := filepath.Join(spool, "requests")
	eventually(t, "spool dir", func() bool { _, err := os.Stat(p); return err == nil })
	os.WriteFile(filepath.Join(p, "term-1.json.tmp"), raw, 0o600)
	os.Rename(filepath.Join(p, "term-1.json.tmp"), filepath.Join(p, "term-1.json"))
}

// A planted symlink at the temporary name must never be written through.
func TestWriteROIgnoresPlantedSymlink(t *testing.T) {
	dir := t.TempDir()
	victim := filepath.Join(t.TempDir(), "victim")
	os.WriteFile(victim, []byte("keep"), 0o600)
	os.Symlink(victim, filepath.Join(dir, "screen.txt.tmp"))
	os.Symlink(victim, filepath.Join(dir, "state.json"))
	writeRO(filepath.Join(dir, "screen.txt"), []byte("new"))
	writeRO(filepath.Join(dir, "state.json"), []byte("new"))
	if b, _ := os.ReadFile(victim); string(b) != "keep" {
		t.Fatalf("wrote through a symlink: %q", b)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "screen.txt")); string(b) != "new" {
		t.Fatalf("screen.txt = %q", b)
	}
}

// A fake shell that runs each line it is given: nothing may run until Cal's RET arrives.
func TestProposalNeverRunsWithoutRET(t *testing.T) {
	term, pw, out, spool, stop := start(t, `printf '\033[?2004h$ '; while IFS= read -r l; do echo "RAN:[$l]"; printf '$ '; done`)
	defer stop()
	eventually(t, "prompt", func() bool { return strings.Contains(out.String(), "$ ") })
	propose(t, spool, "echo hi\nrm -rf /\r\x1b[2J\x03; touch /tmp/x\t", "clean")
	eventually(t, "preview and echo", func() bool {
		return strings.Contains(out.String(), "a container proposes: clean") && strings.Contains(out.String(), "echo hi")
	})
	time.Sleep(400 * time.Millisecond)
	if strings.Contains(out.String(), "RAN:") {
		t.Fatalf("proposal ran without RET:\n%q", out.String())
	}
	if _, err := os.Stat(filepath.Join(term.Mirror, "t", "state.json")); err != nil {
		t.Fatal("no state.json")
	}
	pw.Write([]byte("\r"))
	eventually(t, "RAN after RET", func() bool { return strings.Contains(out.String(), "RAN:[") })
	eventually(t, "state ran", func() bool {
		raw, _ := os.ReadFile(filepath.Join(term.Mirror, "t", "state.json"))
		return strings.Contains(string(raw), `"last_proposal":"ran"`)
	})
	fi, _ := os.Stat(filepath.Join(term.Mirror, "t", "screen.txt"))
	if fi.Mode().Perm()&0o222 != 0 {
		t.Fatal("screen.txt must be read-only")
	}
}

// What the pty receives is exactly the paste markers and sanitized text: no CR, LF or control.
func TestPtyReceivesOnlySanitizedPaste(t *testing.T) {
	dir := t.TempDir()
	got := filepath.Join(dir, "got")
	_, pw, _, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > `+got)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	propose(t, spool, "a\nb\x1b[Z\x03\x04\x08;\r c", "")
	want := pasteOn + "a b;  c" + pasteOff
	eventually(t, "paste", func() bool { b, _ := os.ReadFile(got); return len(b) >= len(want) })
	time.Sleep(200 * time.Millisecond)
	b, _ := os.ReadFile(got)
	if string(b) != want {
		t.Fatalf("pty saw %q, want %q", b, want)
	}
	pw.Write([]byte("\r"))
	eventually(t, "RET reaches the pty", func() bool { b, _ := os.ReadFile(got); return bytes.HasSuffix(b, []byte("\r")) })
}

// A RET that arrives right after the paste (a double tap, typing ahead) is swallowed with a bell;
// other keys pass, and RET works again once the guard is over.
func TestRETSwallowedRightAfterPaste(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	spool, mirror := t.TempDir(), t.TempDir()
	pr, pw := io.Pipe()
	out := &lockedBuf{}
	term := &Term{Name: "t", Argv: []string{"bash", "-c", `printf '\033[?2004h'; stty raw; exec cat > ` + got},
		Spool: spool, Mirror: mirror, In: pr, Out: out,
		Quiet: 50 * time.Millisecond, Guard: 1500 * time.Millisecond, PollGap: 30 * time.Millisecond}
	stopc, done := make(chan struct{}), make(chan struct{})
	go func() { term.Run(stopc); close(done) }()
	defer func() { close(stopc); <-done; pw.Close() }()
	time.Sleep(300 * time.Millisecond)
	propose(t, spool, "echo hi", "")
	want := pasteOn + "echo hi" + pasteOff
	eventually(t, "paste", func() bool { b, _ := os.ReadFile(got); return string(b) == want })
	pw.Write([]byte("\r"))
	pw.Write([]byte("x\n\ry"))
	eventually(t, "other keys pass", func() bool { b, _ := os.ReadFile(got); return string(b) == want+"xy" })
	time.Sleep(200 * time.Millisecond)
	if b, _ := os.ReadFile(got); bytes.ContainsAny(b, "\r\n") {
		t.Fatalf("RET reached the pty inside the guard: %q", b)
	}
	if !strings.Contains(out.String(), "\a") {
		t.Fatal("no bell for the swallowed RET")
	}
	raw, _ := os.ReadFile(filepath.Join(mirror, "t", "state.json"))
	if !strings.Contains(string(raw), `"state":"inserted"`) {
		t.Fatalf("state changed by a swallowed RET: %s", raw)
	}
	time.Sleep(1500 * time.Millisecond)
	pw.Write([]byte("\r"))
	eventually(t, "RET after the guard", func() bool { b, _ := os.ReadFile(got); return bytes.HasSuffix(b, []byte("\r")) })
	eventually(t, "state ran", func() bool {
		raw, _ := os.ReadFile(filepath.Join(mirror, "t", "state.json"))
		return strings.Contains(string(raw), `"last_proposal":"ran"`)
	})
}

// No insert while Cal has typed on the line, or while echo is off (a password prompt).
func TestNoInsertWhileTypingOrEchoOff(t *testing.T) {
	dir := t.TempDir()
	got := filepath.Join(dir, "got")
	_, pw, _, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > `+got)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	pw.Write([]byte("typing"))
	time.Sleep(200 * time.Millisecond)
	propose(t, spool, "echo hi", "")
	time.Sleep(600 * time.Millisecond)
	if b, _ := os.ReadFile(got); string(b) != "typing" {
		t.Fatalf("inserted over typed text: %q", b)
	}
	pw.Write([]byte{0x03}) // C-c: line clear, the waiting proposal goes in
	eventually(t, "insert after C-c", func() bool { b, _ := os.ReadFile(got); return bytes.Contains(b, []byte("echo hi")) })

	// echo off
	_, pw2, _, spool2, stop2 := start(t, `printf '\033[?2004h'; stty raw -echo; exec cat > `+got+"2")
	defer stop2()
	_ = pw2
	time.Sleep(300 * time.Millisecond)
	propose(t, spool2, "echo hi", "")
	time.Sleep(600 * time.Millisecond)
	if b, _ := os.ReadFile(got + "2"); len(b) != 0 {
		t.Fatalf("inserted with echo off: %q", b)
	}
}

// The terminal answers the shell's cursor query on the same input as the keys: that reply is
// not typing, and the proposal still goes in.
func TestTerminalRepliesAreNotTyping(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	_, pw, _, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > `+got)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	pw.Write([]byte("\x1b[24;1R\x1b[I\x1bOA"))
	time.Sleep(200 * time.Millisecond)
	propose(t, spool, "echo hi", "")
	eventually(t, "insert after replies", func() bool { b, _ := os.ReadFile(got); return bytes.Contains(b, []byte("echo hi")) })
}

// A proposal that finds no idle prompt within Expire is dropped, and is not pasted when the
// prompt turns idle later.
func TestWaitingProposalExpires(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	spool, mirror := t.TempDir(), t.TempDir()
	pr, pw := io.Pipe()
	term := &Term{Name: "t", Argv: []string{"bash", "-c", `printf '\033[?2004h'; stty raw; exec cat > ` + got},
		Spool: spool, Mirror: mirror, In: pr, Out: &lockedBuf{},
		Quiet: 50 * time.Millisecond, Expire: 300 * time.Millisecond, PollGap: 30 * time.Millisecond}
	stopc, done := make(chan struct{}), make(chan struct{})
	go func() { term.Run(stopc); close(done) }()
	defer func() { close(stopc); <-done; pw.Close() }()
	time.Sleep(300 * time.Millisecond)
	pw.Write([]byte("typing")) // the line is not idle
	time.Sleep(100 * time.Millisecond)
	propose(t, spool, "echo hi", "")
	state := func() string { raw, _ := os.ReadFile(filepath.Join(mirror, "t", "state.json")); return string(raw) }
	eventually(t, "waiting", func() bool { return strings.Contains(state(), `"state":"waiting"`) })
	eventually(t, "expired", func() bool {
		return strings.Contains(state(), `"last_proposal":"expired"`) && strings.Contains(state(), `"pending":null`)
	})
	pw.Write([]byte{0x03}) // idle again
	time.Sleep(400 * time.Millisecond)
	if b, _ := os.ReadFile(got); bytes.Contains(b, []byte("echo hi")) {
		t.Fatalf("an expired proposal was pasted: %q", b)
	}
}

// Bracketed paste must be on in the shell, else the proposal is refused with a visible reason
// and nothing reaches the pty.
func TestRefusedWithoutBracketedPaste(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	term, _, out, spool, stop := start(t, `stty raw; exec cat > `+got)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	propose(t, spool, "echo hi", "")
	eventually(t, "refusal shown", func() bool { return strings.Contains(out.String(), "bracketed paste is off") })
	if b, _ := os.ReadFile(got); len(b) != 0 {
		t.Fatalf("pty got %q", b)
	}
	eventually(t, "state refused", func() bool {
		raw, _ := os.ReadFile(filepath.Join(term.Mirror, "t", "state.json"))
		return strings.Contains(string(raw), `"last_proposal":"refused"`)
	})
}

func TestPasteModeTracking(t *testing.T) {
	var tm Term
	for _, c := range []struct {
		in   string
		want bool
	}{{"x\x1b[?20", false}, {"04h", true}, {"\x1b[?2004l", false}, {"\x1b[?2004h\x1b[?2004l", false}, {"\x1b[?2004l\x1b[?2004h", true}} {
		tm.trackPaste([]byte(c.in))
		if tm.paste != c.want {
			t.Fatalf("after %q paste=%v", c.in, tm.paste)
		}
	}
}

// A symlink planted at requests/ or at the spool itself is never followed: nothing behind it is
// read as a request or deleted, the user is told once, and a start refuses such a spool.
func TestSpoolSymlinksNotFollowed(t *testing.T) {
	good, _ := json.Marshal(Request{Text: "ls"})
	elsewhere := t.TempDir() // a directory the container wants read and emptied
	os.WriteFile(filepath.Join(elsewhere, "term-victim.json"), good, 0o600)

	planted := t.TempDir() // requests/ is a symlink
	os.Symlink(elsewhere, filepath.Join(planted, "requests"))
	link := filepath.Join(t.TempDir(), "spool") // the spool is a symlink
	os.MkdirAll(filepath.Join(elsewhere, "requests"), 0o755)
	os.WriteFile(filepath.Join(elsewhere, "requests", "term-victim.json"), good, 0o600)
	os.Symlink(elsewhere, link)

	for _, spool := range []string{planted, link} {
		out := &lockedBuf{}
		tm := &Term{Name: "t", Spool: spool, Out: out}
		for i := 0; i < 3; i++ {
			if got := tm.loadRequests(); len(got) != 0 {
				t.Fatalf("%s: read %+v through a symlink", spool, got)
			}
		}
		if n := strings.Count(out.String(), "proposals are off"); n != 1 {
			t.Fatalf("%s: told %d times: %q", spool, n, out.String())
		}
		run := &Term{Name: "t", Argv: []string{"true"}, Spool: spool, Mirror: t.TempDir(), In: strings.NewReader(""), Out: out}
		if err := run.Run(make(chan struct{})); err == nil {
			t.Fatalf("%s: started on a symlinked spool", spool)
		}
	}
	for _, f := range []string{"term-victim.json", "requests/term-victim.json"} {
		if _, err := os.Stat(filepath.Join(elsewhere, f)); err != nil {
			t.Fatalf("%s deleted through a symlink", f)
		}
	}

	// a spool that is fine again is read again
	fine := t.TempDir()
	tm := &Term{Name: "t", Spool: fine, Out: &lockedBuf{}}
	tm.loadRequests() // no requests/ yet
	os.MkdirAll(filepath.Join(fine, "requests"), 0o755)
	os.WriteFile(filepath.Join(fine, "requests", "term-1.json"), good, 0o600)
	os.Mkdir(filepath.Join(fine, "requests", "term-dir.json"), 0o755)
	if got := tm.loadRequests(); len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
	if left, _ := os.ReadDir(filepath.Join(fine, "requests")); len(left) != 0 {
		t.Fatalf("requests not consumed: %v", left)
	}
}

// The marks are believed as little as possible: a lone B is ignored, a forwarded RET ends the
// prompt until a new A and B, and output cannot switch marks on after the first RET.
func TestMarksHardToSpoof(t *testing.T) {
	null, _ := os.OpenFile("/dev/null", os.O_RDWR, 0)
	defer null.Close()
	const a, b, c = "\x1b]133;A\x07", "\x1b]133;B\x07", "\x1b]133;C\x07"
	tm := &Term{pty: null, Out: &lockedBuf{}}
	tm.trackPaste([]byte(b))
	if !tm.marks || tm.atPrompt {
		t.Fatalf("a B with no A before it: marks=%v atPrompt=%v", tm.marks, tm.atPrompt)
	}
	tm.trackPaste([]byte(a + "$ \x1b]13"))
	tm.trackPaste([]byte("3;B")) // split across reads, and ending exactly at the mark
	if !tm.atPrompt {
		t.Fatal("A then B is the prompt")
	}
	tm.trackPaste([]byte(b)) // the prompt drawn again without an A (a redraw) stays a prompt
	if !tm.atPrompt {
		t.Fatal("a second B took the prompt away")
	}
	tm.keys([]byte("ls\r"))
	if tm.atPrompt {
		t.Fatal("still at the prompt after a forwarded RET")
	}
	tm.trackPaste([]byte("\x07out" + b + "put"))
	if tm.atPrompt {
		t.Fatal("a B printed by the command (or the old one seen again) looked like a prompt")
	}
	tm.trackPaste([]byte(a + b + c))
	if tm.atPrompt {
		t.Fatal("at the prompt after a C")
	}
	tm.trackPaste([]byte(a + b))
	if !tm.atPrompt {
		t.Fatal("the next prompt was not seen")
	}

	late := &Term{pty: null, Out: &lockedBuf{}}
	late.keys([]byte("\r"))
	late.trackPaste([]byte(a + b))
	if late.marks || late.atPrompt {
		t.Fatal("output switched marks on after the first RET")
	}
}

func TestLoadRequestsHostile(t *testing.T) {
	spool := t.TempDir()
	dir := filepath.Join(spool, "requests")
	os.MkdirAll(dir, 0o755)
	good, _ := json.Marshal(Request{Term: "t", Text: "ls"})
	os.WriteFile(filepath.Join(dir, "term-good.json"), good, 0o600)
	// a symlink to a valid request elsewhere is not followed
	other := filepath.Join(t.TempDir(), "x.json")
	os.WriteFile(other, good, 0o600)
	os.Symlink(other, filepath.Join(dir, "term-link.json"))
	// a FIFO nobody writes to must not block
	if err := unix.Mkfifo(filepath.Join(dir, "term-fifo.json"), 0o600); err != nil {
		t.Fatal(err)
	}
	// oversized
	os.WriteFile(filepath.Join(dir, "term-big.json"), bytes.Repeat([]byte("a"), maxReq+10), 0o600)
	// stale request for another terminal, and a fresh one
	stale, _ := json.Marshal(Request{Term: "other", Text: "ls"})
	os.WriteFile(filepath.Join(dir, "term-stale.json"), stale, 0o600)
	old := time.Now().Add(-time.Hour)
	os.Chtimes(filepath.Join(dir, "term-stale.json"), old, old)
	os.WriteFile(filepath.Join(dir, "term-fresh.json"), stale, 0o600)

	tm := &Term{Name: "t", Spool: spool}
	done := make(chan []Request)
	go func() { done <- tm.loadRequests() }()
	var got []Request
	select {
	case got = <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("blocked on a FIFO")
	}
	if len(got) != 1 || got[0].Text != "ls" {
		t.Fatalf("got %+v", got)
	}
	for name, want := range map[string]bool{"term-link.json": false, "term-big.json": false, "term-stale.json": false, "term-fresh.json": true, "term-good.json": false} {
		_, err := os.Lstat(filepath.Join(dir, name))
		if (err == nil) != want {
			t.Errorf("%s exists=%v want %v", name, err == nil, want)
		}
	}
}

func TestHistoryExpansionRefused(t *testing.T) {
	// a program named nu that is another shell is not Nushell
	fake := filepath.Join(t.TempDir(), "nu")
	if bash, err := exec.LookPath("bash"); err == nil {
		os.Symlink(bash, fake)
	}
	// known history shells, shells this program has never heard of, and the impostor
	for _, sh := range []string{"bash", "/usr/bin/zsh", "sh", "csh", "/opt/x/mysh", fake} {
		for _, text := range []string{"echo hi !!", "^ls^rm -rf", "echo $(!x)"} {
			tm := &Term{Name: "t", Argv: []string{sh}, Out: &lockedBuf{}}
			tm.accept([]Request{{Text: text}})
			if tm.pending != nil || tm.last != "refused" || !strings.Contains(tm.notice, "history expansion") {
				t.Fatalf("%s %q: pending=%v last=%q notice=%q", sh, text, tm.pending, tm.last, tm.notice)
			}
		}
		tm := &Term{Name: "t", Argv: []string{sh}, Out: &lockedBuf{}}
		tm.accept([]Request{{Text: "echo a^b"}})
		if tm.pending == nil {
			t.Fatalf("%s: a ^ inside the line is not history expansion", sh)
		}
	}
	if _, err := exec.LookPath("nu"); err != nil {
		t.Skip("no nu on PATH")
	}
	for _, text := range []string{"echo hi!", "^git status"} {
		tm := &Term{Name: "t", Argv: []string{"nu"}, Out: &lockedBuf{}}
		tm.accept([]Request{{Text: text}})
		if tm.pending == nil {
			t.Fatalf("nu has no history expansion: %q refused", text)
		}
	}
}

// Refusals count in the rate limit and print at most one line per window.
func TestRefusalsRateLimited(t *testing.T) {
	out := &lockedBuf{}
	tm := &Term{Name: "t", Argv: []string{"bash"}, Out: out}
	for i := 0; i < 20; i++ {
		tm.accept([]Request{{Text: fmt.Sprintf("echo %d !!", i)}})
	}
	if len(tm.sent) != perMin {
		t.Fatalf("%d refusals counted, want %d", len(tm.sent), perMin)
	}
	tm.accept([]Request{{Text: "ls"}})
	if tm.pending != nil {
		t.Fatal("a proposal passed after the refusals used up the rate limit")
	}
	if out.String() != "" {
		t.Fatalf("refusal printed outside poll: %q", out.String())
	}
	tm.flushNotice()
	tm.sent = nil
	tm.accept([]Request{{Text: "echo again !!"}})
	tm.flushNotice()
	if n := strings.Count(out.String(), "proposal refused"); n != 1 {
		t.Fatalf("%d refusal lines in one window: %q", n, out.String())
	}
}

// The refusal line waits for an idle prompt: nothing is printed into a running program's output.
func TestRefusalNoticeWaitsForIdle(t *testing.T) {
	_, pw, out, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > /dev/null`)
	defer stop()
	time.Sleep(300 * time.Millisecond)
	pw.Write([]byte("typing")) // the line is not idle
	time.Sleep(100 * time.Millisecond)
	propose(t, spool, strings.Repeat("a", MaxProposal+1), "")
	time.Sleep(400 * time.Millisecond)
	if strings.Contains(out.String(), "proposal refused") {
		t.Fatalf("refusal printed while the prompt was not idle: %q", out.String())
	}
	pw.Write([]byte{0x03})
	eventually(t, "refusal at the idle prompt", func() bool { return strings.Contains(out.String(), "proposal refused: longer than") })
}

func TestPidFileNoFollow(t *testing.T) {
	dir := t.TempDir()
	victim := filepath.Join(dir, "victim")
	os.WriteFile(victim, []byte("keep"), 0o600)
	pf := filepath.Join(dir, "x.pid")
	os.Symlink(victim, pf)
	if err := writePid(pf, 42); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(victim); string(b) != "keep" {
		t.Fatalf("wrote through a symlink: %q", b)
	}
	if fi, err := os.Lstat(pf); err != nil || !fi.Mode().IsRegular() {
		t.Fatalf("pid file not regular: %v", err)
	}
	if b, _ := os.ReadFile(pf); string(b) != "42" {
		t.Fatalf("pid %q", b)
	}
}

func TestForeignRequestsCapped(t *testing.T) {
	spool := t.TempDir()
	dir := filepath.Join(spool, "requests")
	os.MkdirAll(dir, 0o755)
	raw, _ := json.Marshal(Request{Term: "other", Text: "ls"})
	for i := 0; i < maxForeign+10; i++ {
		os.WriteFile(filepath.Join(dir, fmt.Sprintf("term-%d.json", i)), raw, 0o600)
	}
	(&Term{Name: "t", Spool: spool}).loadRequests()
	files, _ := filepath.Glob(filepath.Join(dir, "term-*.json"))
	if len(files) > maxForeign {
		t.Fatalf("%d foreign requests kept", len(files))
	}
}

func (t *Term) idleNow() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.idle()
}

// With OSC 133 marks the prompt decides, not ECHO: after 133;B and before 133;C is idle even with
// echo off (readline turns it off while reading); after 133;C is not; with no marks echo off still
// blocks an insert.
func TestMarksDecideIdle(t *testing.T) {
	for _, c := range []struct {
		name, script string
		want         bool
	}{
		{"at prompt, echo off", `printf '\033[?2004h\033]133;A\007$ \033]133;B\007'; stty raw -echo; exec cat > `, true},
		{"command running", `printf '\033[?2004h\033]133;B\007\033]133;C\007'; stty raw; exec cat > `, false},
		{"prompt after command", `printf '\033[?2004h\033]133;B\007\033]133;C\007\033]133;D;0\007\033]133;A\007\033]133;B\007'; stty raw -echo; exec cat > `, true},
		{"no marks, echo off", `printf '\033[?2004h'; stty raw -echo; exec cat > `, false},
	} {
		got := filepath.Join(t.TempDir(), "got")
		term, _, _, _, stop := start(t, c.script+got)
		time.Sleep(400 * time.Millisecond)
		if g := term.idleNow(); g != c.want {
			t.Errorf("%s: idle = %v, want %v", c.name, g, c.want)
		}
		stop()
	}
}

// A program that prints 133;B and keeps writing never looks idle: every byte of output restarts
// the quiet window, whoever wrote it.
func TestMarkBThenOutputIsNotIdle(t *testing.T) {
	term, _, _, _, stop := start(t, `printf '\033[?2004h'; stty raw -echo; while :; do printf '\033]133;B\007.'; sleep 0.02; done`)
	defer stop()
	time.Sleep(400 * time.Millisecond)
	for i := 0; i < 10; i++ {
		if term.idleNow() {
			t.Fatal("idle while output keeps arriving after a 133;B")
		}
		time.Sleep(30 * time.Millisecond)
	}
}

// A real interactive bash: readline clears ECHO while it reads a line, so only the marks can say
// the prompt is idle. Idle at the prompt, not while sleep runs, idle again after C-c.
func TestBashPromptIdle(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	t.Setenv("PS1", `\[\e]133;B\a\]$ `)
	t.Setenv("PS0", `\[\e]133;C\a\]`)
	t.Setenv("PROMPT_COMMAND", `printf '\033]133;D;%s\007\033]133;A\007' $?`)
	pr, pw := io.Pipe()
	term := &Term{Name: "t", Argv: []string{"bash", "--norc", "-i"}, Spool: t.TempDir(), Mirror: t.TempDir(),
		In: pr, Out: &lockedBuf{}, Quiet: 50 * time.Millisecond, PollGap: 30 * time.Millisecond}
	stop := make(chan struct{})
	done := make(chan struct{})
	go func() { term.Run(stop); close(done) }()
	defer func() { close(stop); <-done; pw.Close() }()

	eventually(t, "idle at the prompt", term.idleNow)
	pw.Write([]byte("sleep 5\r"))
	eventually(t, "not idle once sleep runs", func() bool { return !term.idleNow() })
	time.Sleep(1500 * time.Millisecond)
	if term.idleNow() {
		t.Fatal("idle while sleep runs")
	}
	pw.Write([]byte{0x03})
	eventually(t, "idle again after C-c", term.idleNow)
}

// A request written long before a terminal reads it (none was open) is deleted, not proposed.
func TestStaleRequestDropped(t *testing.T) {
	got := filepath.Join(t.TempDir(), "got")
	term, _, _, spool, stop := start(t, `printf '\033[?2004h'; stty raw; exec cat > `+got)
	defer stop()
	raw, _ := json.Marshal(Request{Text: "echo old"})
	dir := filepath.Join(spool, "requests")
	eventually(t, "spool dir", func() bool { _, err := os.Stat(dir); return err == nil })
	tmp, file := filepath.Join(dir, "old.tmp"), filepath.Join(dir, "term-old.json")
	os.WriteFile(tmp, raw, 0o600)
	old := time.Now().Add(-2 * time.Minute)
	os.Chtimes(tmp, old, old)
	os.Rename(tmp, file)
	eventually(t, "consumed", func() bool { _, err := os.Stat(file); return err != nil })
	time.Sleep(300 * time.Millisecond)
	if b, _ := os.ReadFile(got); bytes.Contains(b, []byte("echo old")) {
		t.Fatalf("a stale request was pasted: %q", b)
	}
	term.mu.Lock()
	defer term.mu.Unlock()
	if term.pending != nil {
		t.Fatalf("a stale request became a proposal: %+v", term.pending)
	}
}

// No code path writes a newline:the source of the binary has one pty writer for its own text.
func TestNoRETInSource(t *testing.T) {
	for _, f := range []string{"term.go", "main.go"} {
		src, _ := os.ReadFile(f)
		for _, l := range strings.Split(string(src), "\n") {
			if strings.Contains(l, "pty.Write") && !strings.Contains(l, "pasteOn") && !strings.Contains(l, "t.pty.Write(b)") {
				t.Errorf("%s writes to the pty outside the keys and the paste: %s", f, l)
			}
		}
	}
}

func TestWithMarks(t *testing.T) {
	got := withMarks([]string{"/run/current-system/sw/bin/nu"})
	if len(got) != 3 || got[1] != "-e" || got[2] != "$env.config.shell_integration.osc133 = true" {
		t.Fatalf("bare nu: %q", got)
	}
	for _, argv := range [][]string{{"bash"}, {"nu", "-l"}} {
		if got := withMarks(argv); len(got) != len(argv) {
			t.Fatalf("%q changed to %q", argv, got)
		}
	}
}
