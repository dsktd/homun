package main

import (
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The transcript's markdown faces come from markdown-mode: without it a phone shows raw markdown.
func TestClientDepsCarryMarkdownMode(t *testing.T) {
	for _, d := range clientDeps {
		if d == "markdown-mode" {
			return
		}
	}
	t.Fatal("markdown-mode missing from clientDeps")
}

func TestClientManifestAndSelective(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "claude-a.el"), []byte("(a)"), 0o644)
	os.WriteFile(filepath.Join(dir, "claude-b.el"), []byte("(bb)"), 0o644)
	os.WriteFile(filepath.Join(dir, "init.el"), []byte("(skip)"), 0o644)
	c := Client{src: dir}

	w := httptest.NewRecorder()
	c.ServeManifest(w, httptest.NewRequest("GET", "/client/manifest", nil))
	m := w.Body.String()
	if strings.Contains(m, "(a)") || strings.Contains(m, "init.el") || strings.Contains(m, "(bb)") ||
		!strings.Contains(m, " claude-a.el 3\n") || !strings.Contains(m, " claude-b.el 4\n") {
		t.Fatalf("manifest: %q", m)
	}

	w = httptest.NewRecorder()
	c.Serve(w, httptest.NewRequest("GET", "/client?files=claude-b.el,nope.el,init.el", nil))
	b := w.Body.String()
	if !strings.Contains(b, " claude-b.el 4\n(bb)\n") || strings.Contains(b, "claude-a.el") || strings.Contains(b, "skip") {
		t.Fatalf("selective: %q", b)
	}

	w = httptest.NewRecorder()
	c.Serve(w, httptest.NewRequest("GET", "/client", nil))
	if !strings.Contains(w.Body.String(), "(a)") || !strings.Contains(w.Body.String(), "(bb)") {
		t.Fatal("plain /client changed")
	}
}

func TestClientManifestOrdersRequiresFirst(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "a-caller.el"), []byte("(require 'z-sched)\n(z-sched-retime)"), 0o644)
	os.WriteFile(filepath.Join(dir, "z-sched.el"), []byte("(defun z-sched-retime ())"), 0o644)
	c := Client{src: dir}
	w := httptest.NewRecorder()
	c.ServeManifest(w, httptest.NewRequest("GET", "/client/manifest", nil))
	m := w.Body.String()
	if strings.Index(m, " z-sched.el ") < 0 || strings.Index(m, " z-sched.el ") > strings.Index(m, " a-caller.el ") {
		t.Fatalf("a required file must come first: %q", m)
	}
}

func TestClientChangesListsCommitSubjectsNewestFirst(t *testing.T) {
	dir := t.TempDir()
	git := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@t"}, args...)...)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Skipf("git unavailable: %v %s", err, out)
		}
	}
	git("init", "-q")
	os.WriteFile(filepath.Join(dir, "claude-a.el"), []byte("(a)"), 0o644)
	os.WriteFile(filepath.Join(dir, "claude-b.el"), []byte("(b)"), 0o644)
	git("add", ".")
	git("commit", "-q", "-m", "first a and b")
	os.WriteFile(filepath.Join(dir, "claude-a.el"), []byte("(a2)"), 0o644)
	git("commit", "-q", "-am", "second a")
	c := Client{src: dir}
	w := httptest.NewRecorder()
	c.ServeChanges(w, httptest.NewRequest("GET", "/client/changes?files=claude-a.el,nope.el", nil))
	day := time.Now().Format("01-02")
	if got := w.Body.String(); got != `{"subjects":["`+day+` second a","`+day+` first a and b"]}`+"\n" {
		t.Fatalf("changes: %q", got)
	}
	// since a time in the future finds nothing, so all of them come back; since the past finds both
	for _, since := range []string{"1", "99999999999"} {
		w = httptest.NewRecorder()
		c.ServeChanges(w, httptest.NewRequest("GET", "/client/changes?files=claude-a.el&since="+since, nil))
		if !strings.Contains(w.Body.String(), "second a") || !strings.Contains(w.Body.String(), "first a") {
			t.Fatalf("since %s: %q", since, w.Body.String())
		}
	}
	w = httptest.NewRecorder()
	c.ServeChanges(w, httptest.NewRequest("GET", "/client/changes?files=nope.el", nil))
	if got := w.Body.String(); got != `{"subjects":[]}`+"\n" {
		t.Fatalf("none: %q", got)
	}
}

// The manifest of an unchanged set comes from memory and follows an edit; a found ELPA directory is
// not globbed for again.
func TestClientManifestCachedAndFollowsEdits(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "claude-x.el")
	os.WriteFile(f, []byte("(old)"), 0o644)
	c := Client{src: dir}
	get := func() string {
		w := httptest.NewRecorder()
		c.ServeManifest(w, httptest.NewRequest("GET", "/client/manifest", nil))
		return w.Body.String()
	}
	first := get()
	cacheMu.Lock()
	manifestBytes = append([]byte("marker "), manifestBytes...)
	cacheMu.Unlock()
	if !strings.HasPrefix(get(), "marker ") {
		t.Fatal("unchanged files were hashed again")
	}
	os.WriteFile(f, []byte("(newer)"), 0o644)
	if m := get(); m == first || strings.HasPrefix(m, "marker ") || !strings.Contains(m, " claude-x.el 7\n") {
		t.Fatalf("stale manifest: %q", m)
	}

	depMu.Lock()
	depDirs["zz-pkg"] = dir
	depMu.Unlock()
	if depDir("zz-pkg") != dir {
		t.Fatal("found dependency directory not kept")
	}
}

func TestClientChangesCachedPerHead(t *testing.T) {
	dir := t.TempDir()
	git := func(args ...string) {
		if out, err := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@t"}, args...)...).CombinedOutput(); err != nil {
			t.Skipf("git: %v %s", err, out)
		}
	}
	git("init", "-q")
	os.WriteFile(filepath.Join(dir, "a.el"), []byte("1"), 0o644)
	git("add", ".")
	git("commit", "-qm", "first")
	c := Client{src: dir}
	get := func() string {
		w := httptest.NewRecorder()
		c.ServeChanges(w, httptest.NewRequest("GET", "/client/changes?files=a.el", nil))
		return w.Body.String()
	}
	if !strings.Contains(get(), "first") {
		t.Fatal("no subject")
	}
	cacheMu.Lock()
	for k := range changesCache {
		changesCache[k] = []string{"cached"}
	}
	cacheMu.Unlock()
	if !strings.Contains(get(), "cached") {
		t.Fatal("same HEAD ran git log again")
	}
	os.WriteFile(filepath.Join(dir, "a.el"), []byte("2"), 0o644)
	git("commit", "-qam", "second")
	if b := get(); !strings.Contains(b, "second") || strings.Contains(b, "cached") {
		t.Fatalf("new HEAD served stale: %s", b)
	}
}

func TestClientServesEditedFileWithoutRestart(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "claude-x.el")
	os.WriteFile(f, []byte("(old)"), 0o644)
	c := Client{src: dir}
	get := func() string {
		w := httptest.NewRecorder()
		c.Serve(w, httptest.NewRequest("GET", "/client", nil))
		return w.Body.String()
	}
	if !strings.Contains(get(), "(old)") {
		t.Fatal("first body missing")
	}
	os.WriteFile(f, []byte("(new)"), 0o644)
	if b := get(); !strings.Contains(b, "(new)") || strings.Contains(b, "(old)") {
		t.Fatalf("stale: %q", b)
	}
}

// The new client's files come from emacs-next/ and its phone/ directory, flat, beside the old set.
func TestClientNextServesTheNewTreeFlat(t *testing.T) {
	root := t.TempDir()
	for name, body := range map[string]string{"emacs/old.el": "(old)", "emacs-next/nm-a.el": "(a)",
		"emacs-next/phone/nm-phone.el": "(p)", "emacs-next/init.el": "(skip)", "emacs-next/apps/nm-app.el": "(app)"} {
		os.MkdirAll(filepath.Dir(filepath.Join(root, name)), 0o755)
		os.WriteFile(filepath.Join(root, name), []byte(body), 0o644)
	}
	s, key, _ := setup(t)
	s.client = Client{src: filepath.Join(root, "emacs")}
	// no ELPA packages: they come from this host's Nix store, not from the tree under test
	depMu.Lock()
	saved := depMiss
	depMiss = map[string]time.Time{}
	for _, d := range clientDeps {
		depMiss[d] = time.Now()
	}
	depMu.Unlock()
	defer func() { depMu.Lock(); depMiss = saved; depMu.Unlock() }()
	r := httptest.NewRequest("GET", "/client/next", nil)
	r.Header.Set("X-Homun-Key", key)
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	b := w.Body.String()
	if !strings.Contains(b, " nm-a.el 3\n(a)\n") || !strings.Contains(b, " nm-phone.el 3\n(p)\n") ||
		strings.Contains(b, "old.el") || strings.Contains(b, "skip") || strings.Contains(b, "nm-app") {
		t.Fatalf("next: %q", b)
	}
	w = httptest.NewRecorder()
	s.Handler().ServeHTTP(w, httptest.NewRequest("GET", "/client/next", nil))
	if w.Code != 401 {
		t.Fatalf("no key: %d", w.Code)
	}
}
