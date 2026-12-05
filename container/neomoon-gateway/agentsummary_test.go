package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

const testAgent = "a2a9621589fa78630"

const agentTranscript = `{"type":"user","timestamp":"2026-11-28T10:00:00.000Z","message":{"role":"user","content":"Build it.\nGoal: x"}}
{"type":"assistant","timestamp":"2026-11-28T10:00:05.000Z","message":{"role":"assistant","model":"m1","content":[{"type":"text","text":"Reading first."},{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/a/b.el"}}]}}
{"type":"user","timestamp":"2026-11-28T10:00:06.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]}}
{"type":"assistant","timestamp":"2026-11-28T10:00:10.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"ls","description":"List files"}}]}}
`

func agentServer(t *testing.T, body string) *Server {
	dir := t.TempDir()
	sub := filepath.Join(dir, "proj", "sess", "subagents")
	os.MkdirAll(sub, 0o755)
	os.WriteFile(filepath.Join(sub, "agent-"+testAgent+".jsonl"), []byte(body), 0o600)
	os.WriteFile(filepath.Join(sub, "agent-"+testAgent+".meta.json"), []byte(`{"agentType":"implementer","description":"Fix it"}`), 0o600)
	links := filepath.Join(dir, "links.jsonl")
	os.WriteFile(links, []byte(`{"agent":"`+testAgent+`"}`+"\n"), 0o600)
	return &Server{projects: dir, actor: &Actor{links: links}}
}

func TestAgentSummary(t *testing.T) {
	s := agentServer(t, agentTranscript)
	file := findAgentFile(s.projects, testAgent)
	sum, err := summarizeAgent(file, testAgent, "")
	if err != nil || sum == nil {
		t.Fatal(err)
	}
	if sum.Title != "Fix it" || sum.Type != "implementer" || sum.Model != "m1" || sum.Done {
		t.Fatalf("%+v", sum)
	}
	if len(sum.Brief) != 2 || sum.Brief[0] != "Build it." {
		t.Fatalf("brief %q", sum.Brief)
	}
	if sum.Current != "Bash: List files" || len(sum.Steps) != 3 || sum.Steps[2].Text != "Reading first." {
		t.Fatalf("%q %+v", sum.Current, sum.Steps)
	}
	if again, _ := summarizeAgent(file, testAgent, sum.Rev); again != nil {
		t.Fatal("unchanged transcript should answer same")
	}
}

func TestAgentSummaryDone(t *testing.T) {
	s := agentServer(t, agentTranscript+`{"type":"assistant","timestamp":"2026-11-28T10:01:00.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"All done."}]}}`+"\n")
	sum, _ := summarizeAgent(findAgentFile(s.projects, testAgent), testAgent, "")
	if !sum.Done || sum.Report != "All done." {
		t.Fatalf("%+v", sum)
	}
}

func TestAgentRouteNeedsKey(t *testing.T) {
	s := agentServer(t, agentTranscript)
	w := httptest.NewRecorder()
	s.agentRoute(w, httptest.NewRequest("GET", "/agent?id="+testAgent, nil))
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("no key: %d", w.Code)
	}
}
