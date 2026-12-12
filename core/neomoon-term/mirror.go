package main

import (
	"regexp"
	"strconv"
	"strings"
)

const (
	scrollback = 2000
	maxLine    = 4096 // runes kept of one line; the rest of it is dropped
	maxOSC     = 256  // bytes kept of one OSC sequence
)

// Screen turns the shell's output into plain text lines: escape sequences are dropped, \r and
// \b move a cursor inside the line, and the OSC 133;D mark of the shell's integration gives the
// last exit code. It is a text approximation of the screen, not a terminal emulator. Its memory
// is bounded: scrollback lines of at most maxLine runes each. A line is redacted once, when it
// ends, so the scrollback never holds a secret the patterns know.
type Screen struct {
	lines    []string
	cur      []rune
	col      int
	mode     int // 0 text, 1 after ESC, 2 CSI, 3 OSC, 4 OSC after ESC
	osc      []byte
	ExitCode *int
	Gen      int // counts the Feeds: unchanged means nothing to render again
	red      redactor
}

func (s *Screen) Feed(p []byte) {
	if len(p) > 0 {
		s.Gen++
	}
	for _, r := range string(p) {
		switch s.mode {
		case 1:
			switch r {
			case '[':
				s.mode = 2
			case ']':
				s.mode, s.osc = 3, s.osc[:0]
			default:
				s.mode = 0
			}
		case 2:
			if r >= 0x40 && r <= 0x7e {
				s.mode = 0
			}
		case 3, 4:
			switch {
			case r == 0x07 || (s.mode == 4 && r == '\\'):
				s.endOSC()
				s.mode = 0
			case r == 0x1b:
				s.mode = 4
			default:
				if len(s.osc) < maxOSC {
					s.osc = append(s.osc, string(r)...)
				}
				s.mode = 3
			}
		default:
			s.text(r)
		}
	}
}

func (s *Screen) endOSC() {
	str := string(s.osc)
	if rest, ok := strings.CutPrefix(str, "133;D"); ok {
		code := 0
		if v, ok := strings.CutPrefix(rest, ";"); ok {
			code, _ = strconv.Atoi(v)
		}
		s.ExitCode = &code
	}
}

func (s *Screen) text(r rune) {
	switch {
	case r == 0x1b:
		s.mode = 1
	case r == '\n':
		s.lines = append(s.lines, s.red.line(strings.TrimRight(string(s.cur), " ")))
		if len(s.lines) > scrollback {
			s.lines = s.lines[len(s.lines)-scrollback:]
		}
		s.cur, s.col = s.cur[:0], 0
	case r == '\r':
		s.col = 0
	case r == '\b':
		if s.col > 0 {
			s.col--
		}
	case r == '\t':
		s.put(' ')
	case r < 0x20 || r == 0x7f:
	default:
		s.put(r)
	}
}

func (s *Screen) put(r rune) {
	if s.col >= maxLine {
		return
	}
	for len(s.cur) < s.col {
		s.cur = append(s.cur, ' ')
	}
	if s.col < len(s.cur) {
		s.cur[s.col] = r
	} else {
		s.cur = append(s.cur, r)
	}
	s.col++
}

// Clear forgets the scrollback and the current line (private mode was switched on: what was on
// the screen must not come back when it is switched off).
func (s *Screen) Clear() {
	s.lines, s.cur, s.col, s.red = nil, s.cur[:0], 0, redactor{}
	s.Gen++
}

// Snapshot is the scrollback (redacted when each line ended), the current line (not yet
// redacted) and the redactor's state for it. The lines are shared, not copied: the screen only
// ever appends past them, so a reader may keep them without the lock.
func (s *Screen) Snapshot() ([]string, string, redactor) {
	return s.lines[:len(s.lines):len(s.lines)], string(s.cur), s.red
}

// render joins a snapshot into the mirror's text.
func render(lines []string, cur string, red redactor) string {
	var b strings.Builder
	for _, l := range lines {
		b.WriteString(l + "\n")
	}
	return b.String() + red.line(cur) + "\n"
}

// Text is the scrollback and the current line, redacted.
func (s *Screen) Text() string {
	return render(s.Snapshot())
}

// secretWord is what a name must contain for its value to be masked; secretVal is that value:
// a whole quoted string (to the end of the line when the quote never closes), else up to the
// next space.
const (
	secretWord = `(?:pass(?:word|wd)?|token|secret|api[_-]?key)`
	secretVal  = `(?:"(?:[^"\\]|\\.)*"?|'[^']*'?|\S+)`
)

// secrets are the patterns masked inside one line; the match is replaced by repl.
var secrets = []struct {
	re   *regexp.Regexp
	repl string
}{
	{regexp.MustCompile(`gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}`), "[redacted]"},
	{regexp.MustCompile(`glpat-[A-Za-z0-9_-]{16,}`), "[redacted]"},
	{regexp.MustCompile(`xox[a-z]-[A-Za-z0-9-]{10,}`), "[redacted]"}, // Slack
	{regexp.MustCompile(`sk-[A-Za-z0-9_-]{16,}`), "[redacted]"},
	{regexp.MustCompile(`[sr]k_(?:live|test)_[A-Za-z0-9]{10,}`), "[redacted]"}, // Stripe
	{regexp.MustCompile(`AGE-SECRET-KEY-[A-Z0-9]+`), "[redacted]"},
	{regexp.MustCompile(`AKIA[0-9A-Z]{16}`), "[redacted]"},
	{regexp.MustCompile(`eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*`), "[redacted]"}, // JWT
	// https://user:pass@host
	{regexp.MustCompile(`\b([A-Za-z][A-Za-z0-9+.-]*://[^\s/:@]*:)[^\s/@]+@`), "${1}[redacted]@"},
	{regexp.MustCompile(`(?i)\b(authorization\s*:\s*(?:bearer|basic|token)\s+)\S+`), "${1}[redacted]"},
	// --password value, --api-key=value: a flag whose name ends in a secret word
	{regexp.MustCompile(`(?i)((?:^|\s)--[a-z0-9-]*` + secretWord + `[ =]+)` + secretVal), "${1}[redacted]"},
	// NAME=value, NAME: value and "name": "value" where NAME contains a secret word:
	// GITHUB_TOKEN=, AWS_SECRET_ACCESS_KEY=, "access_token": "..."
	{regexp.MustCompile(`(?i)\b([a-z0-9_]*` + secretWord + `[a-z0-9_]*["']?\s*[=:]\s*)` + secretVal), "${1}[redacted]"},
}

var (
	keyBegin = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----`)
	keyEnd   = regexp.MustCompile(`-----END [A-Z0-9 ]*PRIVATE KEY[A-Z ]*-----`)
)

// maxKeyLines ends a private key block that never shows its END line, so one stray BEGIN line
// does not blank the mirror for good.
const maxKeyLines = 400

// redactor masks secrets line by line, in the order the lines arrive. Its only state is how
// many more lines an open private key block may take; the zero value is ready to use, and a
// copy can redact a line that is not finished without moving the original.
type redactor struct{ inKey int }

// line returns s with its secrets masked. It is best effort: a secret in an unknown format, or
// one split over two lines, passes.
func (r *redactor) line(s string) string {
	if r.inKey > 0 {
		r.inKey--
		if loc := keyEnd.FindStringIndex(s); loc != nil {
			r.inKey = 0
			return "[redacted]" + r.line(s[loc[1]:])
		}
		return "[redacted]"
	}
	if loc := keyBegin.FindStringIndex(s); loc != nil {
		head := s[:loc[0]]
		r.inKey = maxKeyLines
		return maskTokens(head) + r.line(s[loc[0]:])
	}
	return maskTokens(s)
}

func maskTokens(s string) string {
	for _, p := range secrets {
		s = p.re.ReplaceAllString(s, p.repl)
	}
	return s
}

// Redact masks the secrets of a text of several lines.
func Redact(s string) string {
	var r redactor
	lines := strings.Split(s, "\n")
	for i, l := range lines {
		lines[i] = r.line(l)
	}
	return strings.Join(lines, "\n")
}
