package main

import (
	"regexp"
	"strings"
)

// MaxProposal is the longest proposal, in characters, that is accepted: a longer one is refused,
// never cut, because a long line pushes its preview off the screen. MaxWhy is where the reason
// is cut. maxSanitized bounds the work on any input.
const (
	MaxProposal  = 400
	MaxWhy       = 120
	maxSanitized = 2000
)

var spaceRun = regexp.MustCompile(` {2,}`)

// SanitizeWhy is Sanitize for the reason line: runs of spaces collapse to one and the text is
// cut at MaxWhy characters, so the reason cannot push the commands out of sight.
func SanitizeWhy(s string) string {
	r := []rune(spaceRun.ReplaceAllString(Sanitize(s), " "))
	if len(r) > MaxWhy {
		return strings.TrimSpace(string(r[:MaxWhy])) + "..."
	}
	return string(r)
}

var escapes = regexp.MustCompile(
	"\x1b\\[[0-?]*[ -/]*[@-~]" + // CSI
		"|\x1b\\][^\x07\x1b]*(?:\x07|\x1b\\\\)?" + // OSC
		"|\x1b[PX^_][^\x1b]*(?:\x1b\\\\)?" + // DCS, SOS, PM, APC
		"|\x1b[ -/]*[0-~]?") // two-character escapes and a stray ESC

// Sanitize makes text safe to put at a prompt: ANSI escapes are removed, newlines, carriage
// returns and tabs become a space, and every other control, bidirectional or zero-width
// character is dropped, so nothing in the result can run a command or complete anything.
// It is the security boundary of the host terminal: the pty only ever sees its output.
func Sanitize(s string) string {
	s = escapes.ReplaceAllString(s, "")
	var b strings.Builder
	n := 0
	for _, r := range s {
		switch {
		case r == '\n' || r == '\r' || r == '\t' || r == 0x2028 || r == 0x2029 || r == 0x85:
			r = ' '
		case r < 0x20, r >= 0x7f && r <= 0x9f, r == 0xFFFD,
			r >= 0x202A && r <= 0x202E, r >= 0x2066 && r <= 0x2069,
			r == 0x200E, r == 0x200F, r == 0x061C,
			r >= 0x200B && r <= 0x200D, r == 0x2060, r == 0xFEFF, r == 0xAD,
			// invisible fillers and modifiers that can hide text or fake spacing
			r >= 0xE0000 && r <= 0xE007F,                             // tag characters
			r >= 0xFE00 && r <= 0xFE0F, r >= 0xE0100 && r <= 0xE01EF, // variation selectors
			r == 0x2800, r == 0x3164, r == 0xFFA0, r == 0x115F, r == 0x1160, r == 0x180E,
			r >= 0x2061 && r <= 0x2064, r == 0x034F:
			continue
		}
		if n++; n > maxSanitized {
			break
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}
