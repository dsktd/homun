package main

import (
	"strings"
	"testing"
)

// A phone paired before the updater existed fetches the block as neomoon-boot.el, its start-up lines
// turned into comments; the block itself is never served under its own name.
func TestClientServesTheBlockAsBootFile(t *testing.T) {
	s, key, _ := setup(t)
	body := do(t, s, key, "GET", "/client?files=neomoon-boot.el,homun-init.el", "").Body.String()
	if !strings.Contains(body, " neomoon-boot.el ") || strings.Contains(body, " homun-init.el ") {
		t.Fatal("neomoon-boot.el is served, homun-init.el is not")
	}
	if strings.Contains(body, "(homun-start)\n") || strings.Contains(body, "(setq homun-conf nil)") ||
		!strings.Contains(body, ";; neomoon-start-line\n") || !strings.Contains(body, ";; neomoon-conf-line") ||
		!strings.Contains(body, "(defun neomoon--check ") {
		t.Fatal("the boot file defines the updater and does not start it")
	}
}
