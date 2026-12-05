package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// bundleTree writes a new tree beside an old one and points the server at it.
func bundleTree(t *testing.T, s *Server, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	for name, body := range files {
		os.MkdirAll(filepath.Dir(filepath.Join(root, "emacs-next", name)), 0o755)
		os.WriteFile(filepath.Join(root, "emacs-next", name), []byte(body), 0o644)
	}
	s.client = Client{src: filepath.Join(root, "emacs")}
	return root
}

var bundleFiles = map[string]string{"nm-a.el": "(a)", "nm-b.el": "(bb)", "phone/nm-boot.el": "(boot)",
	"init.el": "(skip)", "apps/nm-app.el": "(app)", "phone/bundle.order": "nm-b.el\nnm-boot.el\nnm-a.el\n"}

func sum(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }

// The manifest lists the files in the order of phone/bundle.order, under a version made of them.
func TestBundleManifestIsInLoadOrderUnderItsVersion(t *testing.T) {
	s, key, _ := setup(t)
	bundleTree(t, s, bundleFiles)
	lines := fmt.Sprintf("%s nm-b.el 4\n%s nm-boot.el 6\n%s nm-a.el 3\n", sum("(bb)"), sum("(boot)"), sum("(a)"))
	want := "neomoon-bundle 1 " + sum(lines)[:12] + "\n" + lines
	if rec := do(t, s, key, "GET", "/client/bundle/manifest", ""); rec.Code != 200 || rec.Body.String() != want {
		t.Fatalf("manifest: %d %q, want %q", rec.Code, rec.Body.String(), want)
	}
	if rec := do(t, s, "", "GET", "/client/bundle/manifest", ""); rec.Code != 401 {
		t.Fatalf("no key: %d", rec.Code)
	}
}

func TestBundleServesFramesInLoadOrder(t *testing.T) {
	s, key, _ := setup(t)
	bundleTree(t, s, bundleFiles)
	all := do(t, s, key, "GET", "/client/bundle", "").Body.String()
	want := fmt.Sprintf("%s nm-b.el 4\n(bb)\n%s nm-boot.el 6\n(boot)\n%s nm-a.el 3\n(a)\n", sum("(bb)"), sum("(boot)"), sum("(a)"))
	if all != want {
		t.Fatalf("bundle: %q", all)
	}
	some := do(t, s, key, "GET", "/client/bundle?files=nm-a.el,nm-b.el,nope.el", "").Body.String()
	if some != fmt.Sprintf("%s nm-b.el 4\n(bb)\n%s nm-a.el 3\n(a)\n", sum("(bb)"), sum("(a)")) {
		t.Fatalf("picked: %q", some)
	}
	if rec := do(t, s, key, "GET", "/client/bundle/other", ""); rec.Code != 404 {
		t.Fatalf("other: %d", rec.Code)
	}
}

// A device loads the whole set in the served order, so an order that is not the tree's is refused.
func TestBundleRefusesAStaleLoadOrder(t *testing.T) {
	for name, order := range map[string]string{"lacks a file": "nm-b.el\nnm-a.el\n", "names no file": "nm-b.el\nnm-boot.el\nnm-a.el\nnm-gone.el\n",
		"names one twice": "nm-b.el\nnm-b.el\nnm-boot.el\nnm-a.el\n"} {
		s, key, _ := setup(t)
		files := map[string]string{}
		for k, v := range bundleFiles {
			files[k] = v
		}
		files["phone/bundle.order"] = order
		bundleTree(t, s, files)
		for _, path := range []string{"/client/bundle/manifest", "/client/bundle"} {
			if rec := do(t, s, key, "GET", path, ""); rec.Code != 503 || !strings.Contains(rec.Body.String(), "neomoon-next-bundle") {
				t.Errorf("%s, %s: %d %q", name, path, rec.Code, rec.Body.String())
			}
		}
	}
	s, key, _ := setup(t)
	root := bundleTree(t, s, bundleFiles)
	os.Remove(filepath.Join(root, "emacs-next/phone/bundle.order"))
	if rec := do(t, s, key, "GET", "/client/bundle/manifest", ""); rec.Code != 503 {
		t.Fatalf("no order: %d", rec.Code)
	}
}

// The order checked in is the order of the files checked in.
func TestBundleOfThisTreeIsServed(t *testing.T) {
	s, key, _ := setup(t)
	if rec := do(t, s, key, "GET", "/client/bundle/manifest", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), " nm-boot.el ") {
		t.Fatalf("this tree: %d %.300s", rec.Code, rec.Body.String())
	}
}

func TestBootFileAndBlock(t *testing.T) {
	s, key, _ := setup(t)
	bundleTree(t, s, bundleFiles)
	if rec := do(t, s, key, "GET", "/client/boot.el", ""); rec.Code != 200 || rec.Body.String() != "(boot)" {
		t.Fatalf("boot.el: %d %q", rec.Code, rec.Body.String())
	}
	if rec := do(t, s, "", "GET", "/client/boot.el", ""); rec.Code != 401 {
		t.Fatalf("boot.el without a key: %d", rec.Code)
	}
	rec := do(t, s, key, "GET", "/client/boot", "")
	if !strings.HasPrefix(rec.Body.String(), ";; -*- lexical-binding: t; -*-\n") {
		t.Fatalf("boot block lacks the lexical-binding cookie: %q", rec.Body.String())
	}
	if rec.Code != 200 || !strings.Contains(rec.Body.String(), `(setq nm-boot-conf '(:url "https://example.com/neomoon-gateway/" :device "neomoon-phone"))`) {
		t.Fatalf("boot: %d %q", rec.Code, rec.Body.String())
	}
}

// The block a tunnel device gets is the one nm-boot.el writes (the same fixture is its test's).
func TestBootBlockOfATunnelDeviceIsTheContract(t *testing.T) {
	_, path := tunnelSetup(t)
	want, err := os.ReadFile("../../tests/contract/nm-boot-block.txt")
	if err != nil {
		t.Fatal(err)
	}
	res, body := tunnelGet(t, path, "neomoon-tunnel 1 laptop -\n", "GET", "/client/boot")
	if res == nil || res.StatusCode != 200 || body != string(want) {
		t.Fatalf("boot over the tunnel: %v\n%s\nwant\n%s", res, body, want)
	}
}
