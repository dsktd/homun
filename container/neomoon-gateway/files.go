package main

import (
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

// GET /file?path=<absolute path>: serves one regular file under the claude root (~/claude),
// read-only, to an authenticated device, so a remote client can show a host file link. The path is
// resolved through symlinks before it is checked, so nothing outside the root can be reached.

const fileMax = 2 << 20

// fileDeniedDirs are path components that are never served; fileAllowed names the sub-trees of
// .services that are the exception.
var fileDeniedDirs = map[string]bool{".bare": true, ".services": true, ".git": true, ".config": true, ".claude": true}
var fileAllowed = []string{".services/reviews"}

// fileRefusal says why rel (a cleaned, symlink-free path below the root) may not be served, or "".
func fileRefusal(rel string) string {
	if rel == "." || rel == "" {
		return "not a file"
	}
	for _, a := range fileAllowed {
		if rel == a || strings.HasPrefix(rel, a+"/") {
			rel = strings.TrimPrefix(strings.TrimPrefix(rel, a), "/")
			break
		}
	}
	parts := strings.Split(rel, "/")
	for _, p := range parts {
		if fileDeniedDirs[p] {
			return "private path"
		}
	}
	base := parts[len(parts)-1]
	if strings.HasSuffix(base, ".token") || strings.HasSuffix(base, ".key") || base == ".env" || strings.HasPrefix(base, ".env.") {
		return "secret file"
	}
	return ""
}

// resolveFile maps the requested path to a real file under root, or returns the refusal status.
func resolveFile(root, path string) (string, int, string) {
	if path == "~" || strings.HasPrefix(path, "~/") {
		// the host's home, not the client's: the client sends the path as written
		if home, err := os.UserHomeDir(); err == nil {
			path = filepath.Join(home, path[1:])
		}
	}
	if path == "" || !filepath.IsAbs(path) || strings.ContainsRune(path, 0) {
		return "", http.StatusBadRequest, "file: an absolute path is needed"
	}
	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		return "", http.StatusNotFound, "file: no root"
	}
	real, err := filepath.EvalSymlinks(filepath.Clean(path))
	if err != nil {
		return "", http.StatusNotFound, "file: no such file"
	}
	rel, err := filepath.Rel(realRoot, real)
	if err != nil || rel == ".." || strings.HasPrefix(rel, "../") {
		return "", http.StatusForbidden, "file: outside the claude directory"
	}
	if why := fileRefusal(filepath.ToSlash(rel)); why != "" {
		return "", http.StatusForbidden, "file: " + why
	}
	return real, 0, ""
}

// fileIndexes are the files that stand for a directory, in this order.
// fileListingHeader is the first line of a listing, so a client can tell it from a file.
const fileListingHeader = "Directory listing"

var fileIndexes = []string{"README.md", "DESIGN.md", "index.md"}

// dirTarget returns the index file of directory dir, or writes a plain listing of its visible
// entries (each one checked as a request for it would be) and returns "".
func (s *Server) dirTarget(w http.ResponseWriter, dev, dir string) string {
	for _, n := range fileIndexes {
		if real, code, _ := resolveFile(s.fileRoot, filepath.Join(dir, n)); code == 0 {
			if fi, err := os.Stat(real); err == nil && fi.Mode().IsRegular() {
				return real
			}
		}
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		http.Error(w, "file: cannot list", http.StatusNotFound)
		return ""
	}
	b := strings.Builder{}
	b.WriteString(fileListingHeader + "\n")
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".") {
			continue
		}
		real, code, _ := resolveFile(s.fileRoot, filepath.Join(dir, e.Name()))
		if code != 0 {
			continue
		}
		if fi, err := os.Stat(real); err == nil && fi.IsDir() {
			b.WriteString(e.Name() + "/\n")
		} else {
			b.WriteString(e.Name() + "\n")
		}
	}
	log.Printf("file: %s listed %s", dev, dir)
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	io.WriteString(w, b.String())
	return ""
}

func (s *Server) fileRoute(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	dev, ok := s.auth(w, r)
	if !ok {
		return
	}
	path := r.URL.Query().Get("path")
	real, code, msg := resolveFile(s.fileRoot, path)
	if code != 0 {
		log.Printf("file: %s asked for %s: %s", dev.Name, path, msg)
		http.Error(w, msg, code)
		return
	}
	if fi, err := os.Stat(real); err == nil && fi.IsDir() {
		real = s.dirTarget(w, dev.Name, real)
		if real == "" {
			return
		}
	}
	f, err := os.Open(real)
	if err != nil {
		http.Error(w, "file: no such file", http.StatusNotFound)
		return
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		http.Error(w, "file: not a regular file", http.StatusNotFound)
		return
	}
	if fi.Size() > fileMax {
		http.Error(w, fmt.Sprintf("file: over the %d MB cap", fileMax>>20), http.StatusRequestEntityTooLarge)
		return
	}
	log.Printf("file: %s fetched %s (%d bytes)", dev.Name, real, fi.Size())
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Content-Length", fmt.Sprint(fi.Size()))
	io.Copy(w, io.LimitReader(f, fileMax))
}
