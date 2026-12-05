package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"testing"
)

// The phone contract: what the gateway sends the phone, recorded as tests/contract/*.json. The
// ERT file tests/el/claude-remote-contract-test.el feeds the same files to the phone's Elisp, so a
// change on either side fails there or here. A deliberate change: CONTRACT_UPDATE=1 go test -run
// TestContract, then fix whichever side the other test names.

const contractDir = "../../tests/contract"

// fixture compares v, as indented JSON, with tests/contract/name.json (CONTRACT_UPDATE=1 writes it).
func fixture(t *testing.T, name string, v any) {
	t.Helper()
	got, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	got = append(got, '\n')
	path := filepath.Join(contractDir, name+".json")
	if os.Getenv("CONTRACT_UPDATE") != "" {
		os.MkdirAll(contractDir, 0o755)
		if err := os.WriteFile(path, got, 0o644); err != nil {
			t.Fatal(err)
		}
		return
	}
	want, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(want, got) {
		t.Fatalf("%s differs from the recorded contract (CONTRACT_UPDATE=1 re-records it, and the phone's test must still pass):\n%s", path, got)
	}
}

func contractRaw(rec *httptest.ResponseRecorder) map[string]any {
	body := regexp.MustCompile(`"reply":"\d{12,}"`).ReplaceAllString(rec.Body.String(), `"reply":"ID"`)
	return map[string]any{"status": rec.Code, "type": rec.Header().Get("Content-Type"), "body": body}
}

// contractSetup is a gateway with fixed names, over a journal holding one record of every kind.
func contractSetup(t *testing.T) (*Server, string) {
	s, key, home := setup(t)
	t.Setenv("HOME", home)
	reg := filepath.Join(home, "roles.json")
	os.WriteFile(reg, []byte(`{"user":{"name":"User"},"manager":{"name":"Manager"}}`), 0o600)
	t.Setenv("ROLES_FILE", reg)
	write := func(rel, body string) {
		p := filepath.Join(home, rel)
		os.MkdirAll(filepath.Dir(p), 0o700)
		os.WriteFile(p, []byte(body), 0o600)
	}
	write("claude/.services/identities/agent.json", `{"name":"Placeholder","emoji":"P"}`)
	write("claude/.homun/state/stage/note.json", `{"id":"note","title":"Note","owner_role":"cal","lifetime":"turn","root":{"type":"text","text":"hello"}}`)
	write("claude/.homun/state/stage/closed/note.json", `{"id":"note"}`)
	write("claude/.homun/state/phone/glance.json", `{"tasks":[{"id":"t1","desc":"Fix it","state":"running"}],"for_you":[],"time":1}`)
	write("claude/.homun/state/widgets/uuid1/ok", `[clicked ok on uuid1]`)
	srcs, _ := ParseSources(defaultSources, home)
	s.journal.Scan(srcs)
	s.journal.ScanWidgets(filepath.Join(home, "claude/.homun/state/widgets"))
	s.journal.add("transcript", "sess", []byte(`{"type":"assistant","uuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"hi"}]}}`))
	s.journal.put("live", "manager", []byte(`{"turn":"t","text":"typing","state":"text","tool":"","at":1}`))
	s.journal.add("reload", "claude-x.el", []byte(`{"file":"claude-x.el","sha256":"00"}`))
	return s, key
}

// sse reads n events of the stream from cursor, as the bytes the phone parses.
func sse(t *testing.T, s *Server, key, cursor string, n int) string {
	srv := httptest.NewServer(s.Handler())
	defer srv.Close()
	req, _ := http.NewRequest("GET", srv.URL+"/stream?since="+cursor, nil)
	req.Header.Set("X-Homun-Key", key)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out strings.Builder
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(nil, 1<<20)
	for blanks := 0; blanks < n && sc.Scan(); {
		out.WriteString(sc.Text() + "\n")
		if sc.Text() == "" {
			blanks++
		}
	}
	return out.String()
}

func TestContractStreamAndSnapshot(t *testing.T) {
	s, key := contractSetup(t)
	kinds := len(s.journal.Snapshot(1000, 1<<20))
	fixture(t, "stream", map[string]any{
		"events": kinds, "sse": sse(t, s, key, "42-0", kinds),
		"reset": sse(t, s, key, "41-9", 1),
	})
	fixture(t, "snapshot", contractRaw(do(t, s, key, "GET", "/snapshot", "")))
}

func TestContractClient(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "claude-a.el"), []byte("(provide 'claude-a)\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "claude-b.el"), []byte("(provide 'claude-b)\n"), 0o644)
	git := func(args ...string) {
		cmd := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@t"}, args...)...)
		cmd.Env = append(os.Environ(), "GIT_AUTHOR_DATE=2026-01-02T03:04:05Z", "GIT_COMMITTER_DATE=2026-01-02T03:04:05Z", "TZ=UTC")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Skipf("git: %v %s", err, out)
		}
	}
	git("init", "-q")
	git("add", ".")
	git("commit", "-qm", "first change")
	s, key, _ := setup(t)
	s.client = Client{src: dir}
	// no ELPA packages: they come from this host's Nix store, not from the gateway's own code
	depMu.Lock()
	saved := depMiss
	depMiss = map[string]time.Time{}
	for _, d := range clientDeps {
		depMiss[d] = time.Now()
	}
	depMu.Unlock()
	defer func() { depMu.Lock(); depMiss = saved; depMu.Unlock() }()
	manifestKey = ""
	out := map[string]any{}
	for name, path := range map[string]string{
		"manifest": "/client/manifest", "client": "/client", "files": "/client?files=claude-b.el",
		"changes": "/client/changes?files=claude-a.el,claude-b.el",
	} {
		out[name] = contractRaw(do(t, s, key, "GET", path, ""))
	}
	fixture(t, "client", out)
}

func TestContractAgentAndApi(t *testing.T) {
	s, key, _ := setup(t)
	as := agentServer(t, agentTranscript+`{"type":"assistant","timestamp":"2026-11-28T10:01:00.000Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"All done."}]}}`+"\n")
	fixed := time.Unix(1796000000, 0)
	files, _ := filepath.Glob(filepath.Join(as.projects, "*", "*", "subagents", "*"))
	for _, f := range files {
		os.Chtimes(f, fixed, fixed)
	}
	s.projects, s.actor.links = as.projects, as.actor.links
	out := map[string]any{}
	full := do(t, s, key, "GET", "/agent?id="+testAgent, "")
	out["agent"] = contractRaw(full)
	var sum struct{ Rev string }
	json.Unmarshal(full.Body.Bytes(), &sum)
	out["agent_same"] = contractRaw(do(t, s, key, "GET", "/agent?id="+testAgent+"&rev="+sum.Rev, ""))
	out["agent_unknown"] = contractRaw(do(t, s, key, "GET", "/agent?id=abcdef0123456789", ""))

	// the api entries answer what emacsclient printed: a Lisp string "ok\nBODY" or "err KIND\nMESSAGE"
	body := `{"agent":"` + testAgent + `","known":true,"title":"Fix it","status":"running","model":"m1","elapsed":5}`
	api := func(id, cmd string) map[string]any {
		s.actor.emacs = []string{"sh", "-c", cmd, "sh"}
		return contractRaw(do(t, s, key, "POST", "/act", `{"id":"`+id+`","kind":"api","argv":["agent","info","id","`+testAgent+`"]}`))
	}
	out["api_ok"] = api("c1", "printf '%s\\n' '"+body+"'")
	out["api_err"] = api("c2", "echo 'neomoon-api-error: no such agent' >&2; exit 1")
	out["api_denied"] = contractRaw(do(t, s, key, "POST", "/act", `{"id":"c3","kind":"api","argv":["load","file","x"]}`))
	act := `{"id":"c4","kind":"compose","args":{"role":"manager","text":"hello"}}`
	out["compose"] = contractRaw(do(t, s, key, "POST", "/act", act))
	out["compose_again"] = contractRaw(do(t, s, key, "POST", "/act", act))
	fixture(t, "agent-api", out)
}
