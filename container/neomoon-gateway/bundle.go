package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// The new client's bundle (design/neomoon-next/PLAN.md, "Update that cannot half-load"): the
// files of emacs-next/ and emacs-next/phone/, flat, as one version with one load order.
//
//	GET /client/bundle/manifest   "neomoon-bundle 1 <version>", then one "<sha256> <name> <length>"
//	                              line per file, in load order
//	GET /client/bundle            every file framed as /client frames them, in load order;
//	                              ?files=a.el,b.el only those
//	GET /client/boot.el           nm-boot.el alone: the file the init.el block loads
//	GET /client/boot              the init.el block; configured (address, device) on the tunnel door
//
// The load order is phone/bundle.order, written by bin/neomoon-next-bundle with the dependency
// sort the desktop's reload uses (nm-reload-order) and held current by the gate. The gateway
// never sorts: a tree whose files and order disagree is not served, because a device loads the
// whole set in that order. The version is the first 12 hex digits of the SHA-256 of the file
// lines, so a device can check a manifest against the version it names.

const (
	bundleOrder = "phone/bundle.order"
	bundleMagic = "neomoon-bundle 1 "
	bootFile    = "nm-boot.el"
	// The init.el block as nm-boot.el writes it (nm-boot-block there; the two are held equal by
	// tests/contract/nm-boot-block.txt). The verbs: the address and the device's name.
	bootBlock = `;; -*- lexical-binding: t; -*-
;; nm-boot begin: Neomoon's remote client.  Delete this block to remove it.
(setq nm-boot-conf '(:url %q :device %q))
(let ((file (locate-user-emacs-file "nm-remote/nm-boot.el")))
  (condition-case err
      (progn
        (unless (or (file-exists-p file)
                    (not (string-prefix-p "http:" (plist-get nm-boot-conf :url))))
          (make-directory (file-name-directory file) t)
          (url-copy-file (concat (plist-get nm-boot-conf :url) "client/boot.el") file))
        (load file nil t)
        (nm-boot))
    (error (message "nm-boot: %%s" (error-message-string err)))))
;; nm-boot end
`
)

// next is the client of the new tree, beside the old one's directory.
func (c Client) next() Client {
	c.src = filepath.Join(filepath.Dir(c.src), "emacs-next")
	c.globs = []string{"*.el", "phone/*.el"}
	return c
}

// bundle is the new tree's files by name and their names in load order.
func (c Client) bundle() (map[string]string, []string, error) {
	files := map[string]string{}
	for _, pat := range c.globs {
		hits, _ := filepath.Glob(filepath.Join(c.src, pat))
		for _, f := range hits {
			if b := filepath.Base(f); !clientSkip[b] && !strings.HasPrefix(b, ".") {
				files[b] = f
			}
		}
	}
	body, err := os.ReadFile(filepath.Join(c.src, bundleOrder))
	if err != nil {
		return nil, nil, errors.New("no load order in " + c.src + ": run bin/neomoon-next-bundle")
	}
	order := strings.Fields(string(body))
	seen := map[string]bool{}
	for _, n := range order {
		if _, ok := files[n]; !ok || seen[n] {
			return nil, nil, fmt.Errorf("the load order names %s, which is no file or is named twice: run bin/neomoon-next-bundle", n)
		}
		seen[n] = true
	}
	if len(order) != len(files) {
		var missing []string
		for n := range files {
			if !seen[n] {
				missing = append(missing, n)
			}
		}
		sort.Strings(missing)
		return nil, nil, fmt.Errorf("the load order lacks %s: run bin/neomoon-next-bundle", strings.Join(missing, ", "))
	}
	return files, order, nil
}

// bundleWrite writes the frame lines of NAMES, with the bodies when BODIES.
func bundleWrite(buf *bytes.Buffer, files map[string]string, names []string, bodies bool) error {
	for _, n := range names {
		body, err := os.ReadFile(files[n])
		if err != nil {
			return err
		}
		sum := sha256.Sum256(body)
		fmt.Fprintf(buf, "%s %s %d\n", hex.EncodeToString(sum[:]), n, len(body))
		if bodies {
			buf.Write(body)
			buf.WriteByte('\n')
		}
	}
	return nil
}

func (s *Server) bundleRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); !ok {
		return
	}
	files, order, err := s.client.next().bundle()
	if err != nil {
		http.Error(w, err.Error(), http.StatusServiceUnavailable)
		return
	}
	var buf bytes.Buffer
	switch strings.TrimPrefix(r.URL.Path, "/client/bundle") {
	case "/manifest":
		if err = bundleWrite(&buf, files, order, false); err == nil {
			sum := sha256.Sum256(buf.Bytes())
			writeBlob(w, append([]byte(bundleMagic+hex.EncodeToString(sum[:])[:12]+"\n"), buf.Bytes()...))
			return
		}
	case "":
		names := order
		if q := r.URL.Query().Get("files"); q != "" {
			want := map[string]bool{}
			for _, n := range strings.Split(q, ",") {
				want[n] = true
			}
			names = nil
			for _, n := range order {
				if want[n] {
					names = append(names, n)
				}
			}
		}
		if err = bundleWrite(&buf, files, names, true); err == nil {
			writeBlob(w, buf.Bytes())
			return
		}
	default:
		http.NotFound(w, r)
		return
	}
	http.Error(w, err.Error(), http.StatusInternalServerError)
}

// bootFileRoute serves nm-boot.el as it is in the tree.
func (s *Server) bootFileRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); !ok {
		return
	}
	body, err := os.ReadFile(filepath.Join(s.client.next().src, "phone", bootFile))
	if err != nil {
		http.Error(w, "no "+bootFile+" in the tree", http.StatusServiceUnavailable)
		return
	}
	writeBlob(w, body)
}

// bootRoute serves the init.el block of the new client. A tunnel device gets it configured for
// the address it asked on, with no key: the connection is its login. A device with a key gets
// the address as it asked for it too, but its key is its own to add (nm-boot-install).
func (s *Server) bootRoute(w http.ResponseWriter, r *http.Request) {
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	if !tunnelHost.MatchString(r.Host) {
		http.Error(w, "bad Host", http.StatusBadRequest)
		return
	}
	url := "http://" + r.Host + "/"
	if _, tunnel := tunnelDevice(r); !tunnel {
		url = "https://" + r.Host + "/neomoon-gateway/"
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	fmt.Fprintf(w, bootBlock, url, dev.Name)
}
