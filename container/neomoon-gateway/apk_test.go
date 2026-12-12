package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The APK manifest names the build's version code and the file's hash, the file is served as an
// APK, both need a key, and a gateway without an APK says so.
func TestAPKManifestAndFile(t *testing.T) {
	s, key, _ := setup(t)
	path := filepath.Join(t.TempDir(), apkName)
	s.apk = &APK{path: path}
	if rec := do(t, s, key, "GET", "/client/apk/manifest", ""); rec.Code != 404 {
		t.Fatalf("no APK: %d", rec.Code)
	}
	body := []byte("PK fake apk")
	os.WriteFile(path, body, 0o644)
	os.WriteFile(path+".version", []byte("2634013\n"), 0o644)
	if rec := do(t, s, "", "GET", "/client/apk/manifest", ""); rec.Code != 401 {
		t.Fatalf("no key: %d", rec.Code)
	}
	rec := do(t, s, key, "GET", "/client/apk/manifest", "")
	var m APKManifest
	if err := json.Unmarshal(rec.Body.Bytes(), &m); err != nil || rec.Code != 200 {
		t.Fatalf("manifest: %d %q %v", rec.Code, rec.Body.String(), err)
	}
	sum := sha256.Sum256(body)
	if m.VersionCode != 2634013 || m.SHA256 != hex.EncodeToString(sum[:]) || m.Size != int64(len(body)) || m.URL != "client/apk/"+apkName {
		t.Fatalf("manifest: %+v", m)
	}
	rec = do(t, s, key, "GET", "/"+m.URL, "")
	if rec.Code != 200 || rec.Body.String() != string(body) || rec.Header().Get("Content-Type") != apkMIME {
		t.Fatalf("file: %d %q %q", rec.Code, rec.Body.String(), rec.Header().Get("Content-Type"))
	}
	if rec := do(t, s, key, "GET", "/client/apk/other", ""); rec.Code != 404 {
		t.Fatalf("other: %d", rec.Code)
	}
}
