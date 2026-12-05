package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"mvdan.cc/sh/v3/syntax"
)

// nuTimeout bounds one Nushell parse (both of its runs).
const nuTimeout = 2 * time.Second

// Risk is a part of a command that deserves a second look. Start and End are byte offsets in
// Command.Text. The list is an aid, never a verdict: it misses things.
type Risk struct {
	Kind       string
	Start, End int
}

// Command is one command (a whole pipeline counts as one) of a proposal.
type Command struct {
	Text  string
	Risks []Risk
}

var shells = map[string]bool{"sh": true, "bash": true, "zsh": true, "dash": true, "ksh": true, "fish": true, "nu": true}
var downloaders = map[string]bool{"curl": true, "wget": true, "fetch": true, "http": true}
var plainRisks = map[string]bool{
	"rm": true, "sudo": true, "doas": true, "eval": true, "dd": true, "shred": true,
	"mkfs": true, "su": true,
}

// ParseBash splits text into commands with mvdan/sh. Lists joined by ; && || or newlines are
// split; a pipeline stays one command.
func ParseBash(text string) ([]Command, error) {
	f, err := syntax.NewParser().Parse(strings.NewReader(text), "")
	if err != nil {
		return nil, err
	}
	var out []Command
	var add func(s *syntax.Stmt)
	add = func(s *syntax.Stmt) {
		if b, ok := s.Cmd.(*syntax.BinaryCmd); ok && (b.Op == syntax.AndStmt || b.Op == syntax.OrStmt) {
			add(b.X)
			add(b.Y)
			return
		}
		out = append(out, bashUnit(text, s))
	}
	for _, s := range f.Stmts {
		add(s)
	}
	return out, nil
}

func bashUnit(text string, s *syntax.Stmt) Command {
	lo, hi := int(s.Pos().Offset()), int(s.End().Offset())
	if hi > len(text) {
		hi = len(text)
	}
	c := Command{Text: strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(text[lo:hi]), ";"))}
	rel := func(n syntax.Node) (int, int) { return int(n.Pos().Offset()) - lo, int(n.End().Offset()) - lo }
	add := func(kind string, n syntax.Node) {
		a, b := rel(n)
		c.Risks = append(c.Risks, Risk{kind, a, b})
	}
	syntax.Walk(s, func(n syntax.Node) bool {
		switch n := n.(type) {
		case *syntax.CallExpr:
			if kind := callRisk(wordsOf(n.Args)); kind != "" {
				add(kind, n.Args[0])
			}
		case *syntax.Redirect:
			if (n.Op == syntax.RdrOut || n.Op == syntax.RdrClob || n.Op == syntax.RdrAll) &&
				n.Word != nil && n.Word.Lit() != "/dev/null" {
				add("redirect over a file", n)
			}
		case *syntax.BinaryCmd:
			if n.Op == syntax.Pipe || n.Op == syntax.PipeAll {
				var stmts []*syntax.Stmt
				var flat func(s *syntax.Stmt)
				flat = func(s *syntax.Stmt) {
					if b, ok := s.Cmd.(*syntax.BinaryCmd); ok && (b.Op == syntax.Pipe || b.Op == syntax.PipeAll) {
						flat(b.X)
						flat(b.Y)
						return
					}
					stmts = append(stmts, s)
				}
				flat(&syntax.Stmt{Cmd: n})
				var first syntax.Node
				for _, st := range stmts {
					call, ok := st.Cmd.(*syntax.CallExpr)
					if !ok || len(call.Args) == 0 {
						continue
					}
					wi := 0
					for wi+1 < len(call.Args) && (call.Args[wi].Lit() == "sudo" || call.Args[wi].Lit() == "doas") {
						wi++
					}
					name := filepath.Base(call.Args[wi].Lit())
					if downloaders[name] && first == nil {
						first = call.Args[wi]
					}
					if first != nil && shells[name] && st != stmts[0] {
						a, _ := rel(first)
						_, b := rel(call.Args[wi])
						c.Risks = append(c.Risks, Risk{"download piped to a shell", a, b})
					}
				}
			}
		}
		return true
	})
	sortRisks(c.Risks)
	return c
}

func wordsOf(ws []*syntax.Word) []string {
	var out []string
	for _, w := range ws {
		out = append(out, w.Lit())
	}
	return out
}

// callRisk names why a call (its literal words) is risky, or "".
func callRisk(w []string) string {
	if len(w) == 0 {
		return ""
	}
	name := filepath.Base(w[0])
	if name == "sudo" || name == "doas" {
		return name
	}
	if shells[name] {
		for _, a := range w[1:] {
			if strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && strings.Contains(a, "c") {
				return name + " -c"
			}
		}
	}
	if name == "xargs" {
		for _, a := range w[1:] {
			if shells[filepath.Base(a)] {
				return "xargs " + filepath.Base(a)
			}
		}
	}
	if plainRisks[name] || strings.HasPrefix(name, "mkfs.") {
		return name
	}
	return ""
}

func sortRisks(r []Risk) {
	sort.Slice(r, func(i, j int) bool { return r[i].Start < r[j].Start })
}

type nuToken struct {
	Span    struct{ Start, End int } `json:"span"`
	Shape   string                   `json:"shape"`
	Content string                   `json:"content"`
}

// ParseNu splits text the way Nushell reads it: `nu --ide-check` says whether it parses and
// `nu --ide-ast` gives every call with its span. Statements end at a top-level ; or newline;
// a pipeline stays one command.
func ParseNu(text, nu string) ([]Command, error) {
	if nu == "" {
		nu = "nu"
	}
	dir, err := os.MkdirTemp("", "neomoon-term")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	file := filepath.Join(dir, "p.nu")
	if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
		return nil, err
	}
	// nu parses text a container wrote: bounded in time, with no environment and a throwaway
	// working directory.
	ctx, cancel := context.WithTimeout(context.Background(), nuTimeout)
	defer cancel()
	run := func(args ...string) ([]byte, error) {
		c := exec.CommandContext(ctx, nu, args...)
		c.Env = []string{"HOME=" + dir}
		c.Dir = dir
		return c.Output()
	}
	chk, _ := run("--no-config-file", "--ide-check", "50", file)
	for _, line := range strings.Split(string(chk), "\n") {
		if strings.Contains(line, `"type":"diagnostic"`) && strings.Contains(line, `"severity":"Error"`) {
			return nil, errors.New("nu parse error")
		}
	}
	raw, err := run("--no-config-file", "--ide-ast", file)
	if err != nil {
		return nil, err
	}
	var toks []nuToken
	if err := json.Unmarshal(raw, &toks); err != nil {
		return nil, err
	}
	var out []Command
	for _, seg := range splitTop(text) {
		c := Command{Text: text[seg[0]:seg[1]]}
		var calls []nuToken
		for _, t := range toks {
			if t.Span.Start >= seg[0] && t.Span.End <= seg[1] &&
				(t.Shape == "shape_internalcall" || t.Shape == "shape_external") {
				calls = append(calls, t)
			}
		}
		seenDownload := -1
		for i, t := range calls {
			w := []string{t.Content}
			for _, a := range toks {
				if a.Span.Start >= t.Span.End && a.Span.End <= seg[1] &&
					(a.Shape == "shape_flag" || a.Shape == "shape_string" || a.Shape == "shape_externalarg") {
					w = append(w, strings.Trim(a.Content, `"'`))
				}
			}
			rel := Risk{Start: t.Span.Start - seg[0], End: t.Span.End - seg[0]}
			switch k := callRisk(w); {
			case k != "":
				rel.Kind = k
				c.Risks = append(c.Risks, rel)
			case t.Content == "save" && !contains(w, "--append") && !contains(w, "-a"):
				rel.Kind = "save over a file"
				c.Risks = append(c.Risks, rel)
			}
			head, _, _ := strings.Cut(t.Content, " ")
			if downloaders[head] && seenDownload < 0 {
				seenDownload = i
			}
			if seenDownload >= 0 && i > seenDownload && shells[head] {
				c.Risks = append(c.Risks, Risk{"download piped to a shell", calls[seenDownload].Span.Start - seg[0], rel.End})
			}
		}
		sortRisks(c.Risks)
		out = append(out, c)
	}
	return out, nil
}

func contains(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

// splitTop returns the byte ranges of the statements of text, split at ; and newlines that are
// outside quotes and brackets. Empty statements are skipped.
func splitTop(text string) [][2]int {
	var out [][2]int
	depth, start := 0, 0
	var quote byte
	flush := func(end int) {
		seg := text[start:end]
		lead := len(seg) - len(strings.TrimLeft(seg, " \t"))
		seg = strings.TrimSpace(seg)
		if seg != "" {
			out = append(out, [2]int{start + lead, start + lead + len(seg)})
		}
		start = end + 1
	}
	for i := 0; i < len(text); i++ {
		ch := text[i]
		switch {
		case quote != 0:
			if ch == '\\' && quote == '"' {
				i++
			} else if ch == quote {
				quote = 0
			}
		case ch == '"' || ch == '\'' || ch == '`':
			quote = ch
		case ch == '(' || ch == '[' || ch == '{':
			depth++
		case ch == ')' || ch == ']' || ch == '}':
			depth--
		case (ch == ';' || ch == '\n') && depth <= 0:
			flush(i)
		}
	}
	flush(len(text))
	return out
}

// Parse picks the parser by the shell: Nushell's for a verified nu, else bash's.
func Parse(text, shell, nu string) ([]Command, error) {
	if verifiedNu(shell) {
		return ParseNu(text, nu)
	}
	return ParseBash(text)
}

// Preview renders the numbered commands for the line above the prompt. Risky parts are
// wrapped in reverse video when color is set, else in [[ ]]. It says "review", never "safe",
// and "a container", never who: any container that can write the spool can propose.
func Preview(why string, cmds []Command, perr error, color bool) string {
	var b strings.Builder
	b.WriteString("a container proposes")
	if why = SanitizeWhy(why); why != "" {
		b.WriteString(": " + visible(why))
	}
	b.WriteString("\r\n")
	if perr != nil {
		b.WriteString("  could not parse: read it yourself\r\n")
		return b.String()
	}
	n := len(cmds)
	if n > 1 {
		b.WriteString("  ! " + itoa(n) + " commands, review:\r\n")
	}
	for i, c := range cmds {
		b.WriteString("  " + itoa(i+1) + ". " + mark(c, color) + "\r\n")
	}
	return b.String()
}

func mark(c Command, color bool) string {
	open, close := "[[", "]]"
	if color {
		open, close = "\x1b[1;7;31m", "\x1b[0m"
	}
	var b strings.Builder
	pos := 0
	for _, r := range c.Risks {
		if r.Start < pos || r.End > len(c.Text) {
			continue
		}
		b.WriteString(visible(c.Text[pos:r.Start]) + open + visible(c.Text[r.Start:r.End]) + close)
		pos = r.End
	}
	b.WriteString(visible(c.Text[pos:]))
	return b.String()
}

var longSpaces = regexp.MustCompile(` {3,}`)

// visible shows every non-ASCII rune as [[U+XXXX]], so a look-alike letter cannot pass as ASCII
// in the preview, and a run of three or more spaces as [[N spaces]], so padding cannot push the
// rest of a command to the far side of the screen.
func visible(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r > 0x7e {
			fmt.Fprintf(&b, "[[U+%04X]]", r)
		} else {
			b.WriteRune(r)
		}
	}
	return longSpaces.ReplaceAllStringFunc(b.String(), func(m string) string {
		return "[[" + itoa(len(m)) + " spaces]]"
	})
}

// previewRows is how many terminal rows the preview and the pasted text take on a terminal
// cols wide: every line wraps, and the text shares its first row with the prompt (one more row
// is counted for it). The plain rendering is measured, which is never narrower than the
// coloured one.
func previewRows(why, text string, cmds []Command, perr error, cols int) int {
	if cols < 1 {
		cols = 1
	}
	wrap := func(n int) int { return max(1, (n+cols-1)/cols) }
	rows := 1 // the blank line before the preview
	for _, l := range strings.Split(strings.TrimSuffix(Preview(why, cmds, perr, false), "\r\n"), "\r\n") {
		rows += wrap(len(l))
	}
	return rows + 1 + wrap(len([]rune(text)))
}

func itoa(n int) string { return strconv.Itoa(n) }
