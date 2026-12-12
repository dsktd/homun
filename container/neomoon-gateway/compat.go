package main

import (
	"os"
	"strings"
)

// Rename compat (exempt from bin/neomoon-rename-check): the old names of the phone's init.el block.
//
// A phone paired before the updater existed has an old copy of the block (homun-init.el) in its
// init.el. The gateway also serves the block as bootName, with its two start-up lines turned into
// comments (bootLines), so loading it on the phone only defines functions and variables and an old
// phone upgrades itself (neomoon-compat.el).
const (
	bootSource = "homun-init.el"
	bootName   = "neomoon-boot.el"
	// The block's configuration line: empty as shipped, and as a tunnel device gets it
	// (tunnel.go: its address, a placeholder key, the CA's pin, its name)
	bootConfEmpty  = "(setq homun-conf nil)"
	bootConfTunnel = `(setq homun-conf '(:url "http://%s/" :key "tunnel" :pin %q :device %q))`
	// The header a device's key comes in
	keyHeader = "X-Homun-Key"
)

var bootLines = strings.NewReplacer("(setq homun-conf nil)", ";; neomoon-conf-line", "\n(homun-start)\n", "\n;; neomoon-start-line\n")

func fileExists(f string) bool { _, err := os.Stat(f); return err == nil }
