package main

import (
	"bufio"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// GET /agent?id=<agent id>[&rev=<rev>]: a compact summary of one subagent for the phone's detail
// view, read from its transcript (~/.claude/projects/*/*/subagents/agent-<id>.jsonl) and its
// .meta.json. The phone never downloads the raw transcript. The id must be a row of the links
// store. rev is the one the phone has: when the transcript has not grown, the answer is only
// {"same":true}, so a refresh costs a stat.

const (
	agentBriefLines = 30  // lines of the brief sent; the phone folds them
	agentStepMax    = 15  // steps sent, newest first
	agentTextMax    = 200 // characters of one line
	agentReportMax  = 4000
	agentReadMax    = 1 << 20 // bytes read from the end of a transcript
)

var agentIDRe = regexp.MustCompile(`^[a-f0-9]{8,40}$`)

// AgentStep is one step of the agent: a tool call (Tool, Arg) or what it said (Text).
type AgentStep struct {
	T    int64  `json:"t,omitempty"`
	Tool string `json:"tool,omitempty"`
	Arg  string `json:"arg,omitempty"`
	Text string `json:"text,omitempty"`
}

// AgentSummary is the answer of /agent.
type AgentSummary struct {
	ID      string      `json:"id"`
	Rev     string      `json:"rev"`
	Title   string      `json:"title,omitempty"`
	Type    string      `json:"type,omitempty"`
	Model   string      `json:"model,omitempty"`
	Start   int64       `json:"start,omitempty"`
	Last    int64       `json:"last,omitempty"`
	Done    bool        `json:"done"`
	Brief   []string    `json:"brief,omitempty"`
	Current string      `json:"current,omitempty"`
	Steps   []AgentStep `json:"steps,omitempty"`
	Report  string      `json:"report,omitempty"`
}

func (s *Server) agentRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	if _, ok := s.auth(w, r); !ok {
		return
	}
	id := r.URL.Query().Get("id")
	if !agentIDRe.MatchString(id) || s.actor == nil || !s.actor.agentKnown(id) {
		http.Error(w, "agent: unknown agent", http.StatusNotFound)
		return
	}
	file := findAgentFile(s.projects, id)
	if file == "" {
		http.Error(w, "agent: no transcript", http.StatusNotFound)
		return
	}
	sum, err := summarizeAgent(file, id, r.URL.Query().Get("rev"))
	if err != nil {
		http.Error(w, "agent: "+err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if sum == nil {
		w.Write([]byte(`{"same":true}`))
		return
	}
	json.NewEncoder(w).Encode(sum)
}

func findAgentFile(projects, id string) string {
	hits, _ := filepath.Glob(filepath.Join(projects, "*", "*", "subagents", "agent-"+id+".jsonl"))
	if len(hits) == 0 {
		return ""
	}
	return hits[0]
}

// summarizeAgent returns nil when the transcript is as the phone's rev says.
func summarizeAgent(file, id, rev string) (*AgentSummary, error) {
	f, err := os.Open(file)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	now := fi.Size()
	cur := itoa(now) + "-" + itoa(fi.ModTime().Unix())
	if rev == cur {
		return nil, nil
	}
	sum := &AgentSummary{ID: id, Rev: cur}
	var meta struct {
		Type, Description, Model string
		Finished                 *bool
	}
	meta.Type = ""
	if raw, err := os.ReadFile(strings.TrimSuffix(file, ".jsonl") + ".meta.json"); err == nil {
		var m struct {
			AgentType   string `json:"agentType"`
			Description string `json:"description"`
			Model       string `json:"model"`
			Finished    *bool  `json:"finished"`
		}
		if json.Unmarshal(raw, &m) == nil {
			meta.Type, meta.Description, meta.Model, meta.Finished = m.AgentType, m.Description, m.Model, m.Finished
		}
	}
	sum.Title, sum.Type, sum.Model = meta.Description, meta.Type, meta.Model

	// the head: the first record is the brief
	head := bufio.NewReader(io.LimitReader(f, 256<<10))
	if line, _ := head.ReadBytes('\n'); len(line) > 0 {
		if rec, ok := parseRecord(line); ok {
			sum.Brief = firstLines(recordText(rec), agentBriefLines)
			sum.Start = recordTime(rec)
		}
	}
	// the tail
	start := int64(0)
	if now > agentReadMax {
		start = now - agentReadMax
	}
	buf := make([]byte, now-start)
	if _, err := f.ReadAt(buf, start); err != nil && err != io.EOF {
		return nil, err
	}
	if start > 0 {
		if i := strings.IndexByte(string(buf), '\n'); i >= 0 {
			buf = buf[i+1:]
		}
	}
	var lastStop, lastText string
	for _, line := range strings.Split(string(buf), "\n") {
		rec, ok := parseRecord([]byte(line))
		if !ok {
			continue
		}
		if t := recordTime(rec); t > 0 {
			sum.Last = t
		}
		if m := rec.Message.Model; m != "" {
			sum.Model = m
		}
		if rec.Message.Role != "assistant" {
			continue
		}
		lastStop = rec.Message.StopReason
		for _, b := range rec.Message.blocks() {
			switch b.Type {
			case "tool_use":
				sum.Steps = append(sum.Steps, AgentStep{T: recordTime(rec), Tool: b.Name, Arg: toolArg(b.Input)})
			case "text":
				if t := strings.TrimSpace(b.Text); t != "" {
					lastText = t
					sum.Steps = append(sum.Steps, AgentStep{T: recordTime(rec), Text: clip(firstLine(t), agentTextMax)})
				}
			}
		}
	}
	// newest first, bounded
	for i, j := 0, len(sum.Steps)-1; i < j; i, j = i+1, j-1 {
		sum.Steps[i], sum.Steps[j] = sum.Steps[j], sum.Steps[i]
	}
	if len(sum.Steps) > agentStepMax {
		sum.Steps = sum.Steps[:agentStepMax]
	}
	if len(sum.Steps) > 0 {
		st := sum.Steps[0]
		sum.Current = st.Tool
		if st.Arg != "" {
			sum.Current += ": " + st.Arg
		}
		if st.Tool == "" {
			sum.Current = st.Text
		}
		// the latest tool call and the latest words, as one line
		if st.Tool != "" && lastText != "" && len(sum.Steps) > 1 && sum.Steps[1].Text != "" && sum.Steps[1].T == st.T {
			sum.Current = clip(firstLine(lastText), 80) + " > " + sum.Current
		}
	}
	sum.Done = lastStop == "end_turn" || (meta.Finished != nil && *meta.Finished)
	if sum.Done {
		sum.Report = clip(lastText, agentReportMax)
	}
	return sum, nil
}

type agentBlock struct {
	Type  string          `json:"type"`
	Text  string          `json:"text"`
	Name  string          `json:"name"`
	Input json.RawMessage `json:"input"`
}

type agentMessage struct {
	Role       string          `json:"role"`
	Model      string          `json:"model"`
	StopReason string          `json:"stop_reason"`
	Content    json.RawMessage `json:"content"`
}

func (m agentMessage) blocks() []agentBlock {
	var bs []agentBlock
	if json.Unmarshal(m.Content, &bs) != nil {
		return nil
	}
	return bs
}

type agentRecord struct {
	Timestamp string       `json:"timestamp"`
	Message   agentMessage `json:"message"`
}

func parseRecord(line []byte) (agentRecord, bool) {
	var r agentRecord
	if len(strings.TrimSpace(string(line))) == 0 || json.Unmarshal(line, &r) != nil {
		return r, false
	}
	return r, true
}

func recordTime(r agentRecord) int64 {
	t, err := time.Parse(time.RFC3339Nano, r.Timestamp)
	if err != nil {
		return 0
	}
	return t.Unix()
}

// recordText is a message's text: a string content, or the text blocks of a list.
func recordText(r agentRecord) string {
	var s string
	if json.Unmarshal(r.Message.Content, &s) == nil {
		return s
	}
	var parts []string
	for _, b := range r.Message.blocks() {
		if b.Type == "text" {
			parts = append(parts, b.Text)
		}
	}
	return strings.Join(parts, "\n")
}

// toolArg is a short summary of a tool call's input: the path, pattern, URL or the command's
// description, else the command.
func toolArg(raw json.RawMessage) string {
	var in map[string]any
	if json.Unmarshal(raw, &in) != nil {
		return ""
	}
	for _, k := range []string{"file_path", "path", "pattern", "url", "description", "command", "prompt"} {
		if v, ok := in[k].(string); ok && v != "" {
			return clip(firstLine(v), 80)
		}
	}
	return ""
}

func firstLines(text string, n int) []string {
	var out []string
	for _, l := range strings.Split(text, "\n") {
		if l = strings.TrimSpace(l); l != "" {
			out = append(out, clip(l, agentTextMax))
			if len(out) == n {
				break
			}
		}
	}
	return out
}

func firstLine(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	return s
}

func clip(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

func itoa(n int64) string {
	b, _ := json.Marshal(n)
	return string(b)
}
