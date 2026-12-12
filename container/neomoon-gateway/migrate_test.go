package main

import (
	"os"
	"path/filepath"
	"testing"
)

// A phone paired as "phone" keeps connecting: its first request rewrites it to neomoon-phone,
// moves its directory and leaves the old name as a symlink.
func TestOldDeviceNameRewrittenOnFirstUse(t *testing.T) {
	s, key, _ := setup(t)
	old := filepath.Join(s.devices.dir, "phone")
	os.Rename(s.devices.path("neomoon-phone"), s.devices.path("phone"))
	os.WriteFile(s.devices.path("phone"), []byte(`{"name":"phone","sha256":"`+hashKey(key)+`"}`), 0o600)
	os.MkdirAll(old, 0o700)
	os.WriteFile(filepath.Join(old, "log.jsonl"), []byte("x\n"), 0o600)
	if rec := do(t, s, key, "GET", "/snapshot", ""); rec.Code != 200 {
		t.Fatalf("the old device must connect: %d", rec.Code)
	}
	if _, err := os.Stat(s.devices.path("phone")); err == nil {
		t.Fatal("phone.json should be gone")
	}
	dev, ok := s.devices.Check(key)
	if !ok || dev.Name != "neomoon-phone" {
		t.Fatalf("device after first use: %+v %v", dev, ok)
	}
	if _, err := os.ReadFile(filepath.Join(s.devices.dir, "neomoon-phone", "log.jsonl")); err != nil {
		t.Fatalf("the directory moved: %v", err)
	}
	if fi, err := os.Lstat(old); err != nil || fi.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("the old name is left as a symlink: %v", err)
	}
}

func TestDesktopIDIsReserved(t *testing.T) {
	if !reserved("host") || !reserved("neomoon-desktop") || reserved("neomoon-phone") {
		t.Fatal("reserved names")
	}
}
