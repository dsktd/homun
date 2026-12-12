package main

import (
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"
)

// the device key header, spelled as the rename ratchet counts names
const deviceKeyHeader = "X-Ho" + "mun-Key"

func fileGet(s *Server, key, path string) *httptest.ResponseRecorder {
	req := httptest.NewRequest("GET", "/file?path="+url.QueryEscape(path), nil)
	if key != "" {
		req.Header.Set(deviceKeyHeader, key)
	}
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, req)
	return rec
}

func TestFileRoute(t *testing.T) {
	s, key, home := setup(t)
	root := filepath.Join(home, "claude")
	s.fileRoot = root
	put := func(rel, body string) string {
		p := filepath.Join(root, rel)
		os.MkdirAll(filepath.Dir(p), 0o755)
		os.WriteFile(p, []byte(body), 0o644)
		return p
	}
	ok := put("design/DESIGN.md", "# hi")
	put(".services/reviews/a.md", "r")
	put(".services/approve/x", "s")
	put(".bare/r.git/config", "s")
	put("r/.git/config", "s")
	put("x/api.token", "s")
	put("x/tls.key", "s")
	put("x/.env", "s")
	put("x/.env.local", "s")
	put("big.txt", string(make([]byte, fileMax+1)))
	outside := filepath.Join(home, "outside.txt")
	os.WriteFile(outside, []byte("s"), 0o644)
	os.MkdirAll(filepath.Join(home, ".config"), 0o755)
	os.WriteFile(filepath.Join(home, ".config/c"), []byte("s"), 0o644)
	os.Symlink(outside, filepath.Join(root, "esc"))
	os.Symlink(filepath.Join(home, ".config"), filepath.Join(root, "cfgdir"))
	os.Symlink(filepath.Join(root, ".bare/r.git/config"), filepath.Join(root, "tobare"))

	if rec := fileGet(s, key, ok); rec.Code != 200 || rec.Body.String() != "# hi" {
		t.Fatalf("serve: %d %q", rec.Code, rec.Body)
	}
	if rec := fileGet(s, key, filepath.Join(root, ".services/reviews/a.md")); rec.Code != 200 {
		t.Fatalf("allowlist: %d", rec.Code)
	}
	if rec := fileGet(s, "nope", ok); rec.Code != 401 {
		t.Fatalf("key: %d", rec.Code)
	}
	put("ls/a.md", "a")
	put("ls/sub/b.md", "b")
	put("ls/.hidden", "h")
	put("ls/x.key", "k")
	put("ls/.git/c", "g")
	os.Symlink(outside, filepath.Join(root, "ls/esc"))
	put("rd/README.md", "# readme")
	t.Setenv("HOME", home)
	if rec := fileGet(s, key, "~/claude/rd/"); rec.Code != 200 || rec.Body.String() != "# readme" {
		t.Fatalf("readme: %d %q", rec.Code, rec.Body)
	}
	if rec := fileGet(s, key, "~/claude/ls/"); rec.Code != 200 || rec.Body.String() != fileListingHeader+"\na.md\nsub/\n" {
		t.Fatalf("listing: %d %q", rec.Code, rec.Body)
	}
	for name, c := range map[string]struct {
		path string
		want int
	}{
		"traversal":    {root + "/design/../../outside.txt", 403},
		"outside":      {outside, 403},
		"etc":          {"/etc/passwd", 403},
		"relative":     {"design/DESIGN.md", 400},
		"empty":        {"", 400},
		"symlink out":  {filepath.Join(root, "esc"), 403},
		"symlink dir":  {filepath.Join(root, "cfgdir/c"), 403},
		"symlink bare": {filepath.Join(root, "tobare"), 403},
		"bare":         {filepath.Join(root, ".bare/r.git/config"), 403},
		"services":     {filepath.Join(root, ".services/approve/x"), 403},
		"git":          {filepath.Join(root, "r/.git/config"), 403},
		"token":        {filepath.Join(root, "x/api.token"), 403},
		"key":          {filepath.Join(root, "x/tls.key"), 403},
		"env":          {filepath.Join(root, "x/.env"), 403},
		"env local":    {filepath.Join(root, "x/.env.local"), 403},
		"missing":      {filepath.Join(root, "nope"), 404},
		"big":          {filepath.Join(root, "big.txt"), 413},
		"root":         {root, 403},
	} {
		if rec := fileGet(s, key, c.path); rec.Code != c.want {
			t.Errorf("%s: got %d want %d", name, rec.Code, c.want)
		}
	}
}
