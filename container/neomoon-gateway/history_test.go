package main

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHistoryPagesBackwards(t *testing.T) {
	isolateDeps(t)
	dir := t.TempDir()
	file := filepath.Join(dir, "s1.jsonl")
	var b strings.Builder
	pad := strings.Repeat("x", 1000)
	for i := 0; i < 400; i++ {
		fmt.Fprintf(&b, `{"uuid":"u%d","parentUuid":"u%d","text":"%s"}`+"\n", i, i+1, pad)
	}
	b.WriteString("not json\n")
	b.WriteString(`{"uuid":"last"}` + "\n")
	os.WriteFile(file, []byte(b.String()), 0o600)
	j := NewJournal(1)
	j.Scan([]Source{{Kind: "transcript", Mode: "pinned", Glob: dir, Pin: filepath.Join(dir, "none")}})

	lines, more, ok := j.History("s1", "u5")
	if !ok || more || len(lines) != 5 || !strings.Contains(string(lines[0]), `"u0"`) {
		t.Fatalf("before u5: ok=%v more=%v n=%d", ok, more, len(lines))
	}
	lines, more, ok = j.History("s1", "last")
	if !ok || !more || len(lines) == 0 || len(lines) >= 400 {
		t.Fatalf("a page is bounded: ok=%v more=%v n=%d", ok, more, len(lines))
	}
	if !strings.Contains(string(lines[len(lines)-1]), `"u399"`) {
		t.Fatalf("the page ends next to the asked line: %s", lines[len(lines)-1][:20])
	}
	for _, q := range [][2]string{{"s1", "nope"}, {"s2", "u5"}, {"s1", ""}, {"../s1", "u5"}} {
		if _, _, ok := j.History(q[0], q[1]); ok {
			t.Fatalf("%v must not be served", q)
		}
	}
}

func TestHistoryRoute(t *testing.T) {
	s, key, home := setup(t)
	dir := filepath.Join(home, ".claude/projects/p")
	os.MkdirAll(dir, 0o700)
	os.WriteFile(filepath.Join(dir, "s9.jsonl"), []byte(`{"uuid":"a"}`+"\n"+`{"uuid":"b"}`+"\n"), 0o600)
	s.journal.Scan([]Source{{Kind: "transcript", Mode: "pinned", Glob: dir, Pin: filepath.Join(dir, "none")}})
	get := func(k, q string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("GET", "/history?"+q, nil)
		req.Header.Set(deviceKeyHeader, k)
		rec := httptest.NewRecorder()
		s.Handler().ServeHTTP(rec, req)
		return rec
	}
	if rec := get("nope", "source=s9&before=b"); rec.Code != 401 {
		t.Fatalf("key: %d", rec.Code)
	}
	rec := get(key, "source=s9&before=b")
	var out struct {
		Lines []json.RawMessage
		More  bool
	}
	if rec.Code != 200 || json.Unmarshal(rec.Body.Bytes(), &out) != nil || len(out.Lines) != 1 || out.More {
		t.Fatalf("route: %d %s", rec.Code, rec.Body)
	}
	if rec := get(key, "source=s9&before=zz"); rec.Code != 404 {
		t.Fatalf("unknown uuid: %d", rec.Code)
	}
}
