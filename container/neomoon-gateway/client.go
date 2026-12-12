package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The remote Neomoon's client files (design 3.6b): Neomoon's Elisp as this container ships
// it, widgetry and the apps (container/emacs/apps/) flat beside it, plus the ELPA packages it requires (copied from the Nix store),
// so a phone needs nothing but url.el and the pinned CA to fetch it all.
//
//	GET /client                  all the files, each framed by a "<sha256> <name> <length>" line
//	GET /client?files=a.el,b.el  only the named files, framed the same (unknown names are left out)
//	GET /client/manifest         one "<sha256> <name> <length>" line per file, no bodies
//	GET /client/changes?files=a.el,b.el[&since=EPOCH]  JSON {"subjects":[...]}: the newest commits (at
//	                             most 50), each "MM-DD subject", that touched those files in the live
//	                             worktree, newest first; with since only those committed after that
//	                             time (the phone's last update), all of them when there are none
//
// The phone's bootstrap block (homun-init.el) starts from its cache, then fetches the manifest and
// only the files whose hash differs.

// The Neomoon files a remote Neomoon has no use for: the host daemon's start-up and glue
var clientSkip = map[string]bool{"init.el": true, "cockpit.el": true, "neomoon.el": true, "neomoon-elc.el": true, "homun-elc.el": true, "claude-pair.el": true, "homun-init.el": true}

// ELPA packages Neomoon's Elisp requires (magit-section's own requirements included); markdown-mode gives the transcript its markdown faces
var clientDeps = []string{"magit-section", "markdown-mode", "consult", "timeout", "compat", "cond-let", "llama", "evil", "goto-chg"}

type Client struct {
	src   string   // Neomoon's Elisp directory
	ca    string   // the proxy's root certificate
	fonts []string // font files the phone installs (NEOMOON_FONTS), served by base name
	globs []string // patterns of src to serve flat; nil is the old client's set
	libs  []string // ELPA packages the new tree's bundle carries for the load-path
}

// files maps each client file's name to its path.
func (c Client) files() map[string]string {
	out := map[string]string{}
	pats := c.globs
	if pats == nil {
		pats = []string{"*.el", "widgetry/widgetry*.el", "apps/*.el"}
	}
	for _, pat := range pats {
		hits, _ := filepath.Glob(filepath.Join(c.src, pat))
		for _, f := range hits {
			if b := filepath.Base(f); !clientSkip[b] && !strings.HasPrefix(b, ".") {
				out[b] = f
			}
		}
	}
	// The block of init.el, as a file an already paired phone loads to get the current updater.
	if f := filepath.Join(c.src, bootSource); fileExists(f) {
		out[bootName] = f
	}
	for _, name := range clientDeps {
		dir := depDir(name)
		if dir == "" {
			continue
		}
		hits, _ := filepath.Glob(filepath.Join(dir, "*.el"))
		for _, f := range hits {
			if b := filepath.Base(f); !strings.HasPrefix(b, ".") && !strings.HasSuffix(b, "-autoloads.el") && !strings.HasSuffix(b, "-pkg.el") {
				out[b] = f
			}
		}
	}
	return out
}

var (
	depMu    sync.Mutex
	depDirs  = map[string]string{} // package name to its Nix store directory
	depMiss  = map[string]time.Time{}
	depRetry = 5 * time.Minute
)

// depDir is the newest Nix store directory of the ELPA package name, or "". Globbing /nix/store/*
// takes seconds on a big store, so a found directory is kept while it exists and a missing package
// is looked for again only every few minutes.
func depDir(name string) string {
	depMu.Lock()
	defer depMu.Unlock()
	if d := depDirs[name]; d != "" {
		if _, err := os.Stat(d); err == nil {
			return d
		}
		delete(depDirs, name)
	}
	if t, ok := depMiss[name]; ok && time.Since(t) < depRetry {
		return ""
	}
	dirs, _ := filepath.Glob("/nix/store/*/share/emacs/site-lisp/elpa/" + name + "-[0-9]*")
	if len(dirs) == 0 {
		depMiss[name] = time.Now()
		return ""
	}
	sort.Slice(dirs, func(i, j int) bool { return filepath.Base(dirs[i]) < filepath.Base(dirs[j]) })
	depDirs[name] = dirs[len(dirs)-1]
	delete(depMiss, name)
	return depDirs[name]
}

// warm finds the ELPA directories and hashes the manifest once, so the first check is as fast as
// the next.
func (c Client) warm() { c.write(discard{}, c.files(), false) }

type discard struct{}

func (discard) Header() http.Header         { return http.Header{} }
func (discard) Write(b []byte) (int, error) { return len(b), nil }
func (discard) WriteHeader(int)             {}

// fingerprint is the names, sizes and modification times of files: the manifest of an unchanged
// set is served from memory instead of hashing every file again.
func fingerprint(files map[string]string) string {
	names := make([]string, 0, len(files))
	for n := range files {
		names = append(names, n)
	}
	sort.Strings(names)
	var b strings.Builder
	for _, n := range names {
		fmt.Fprintf(&b, "%s|", n)
		if st, err := os.Stat(files[n]); err == nil {
			fmt.Fprintf(&b, "%d|%d", st.Size(), st.ModTime().UnixNano())
		}
		b.WriteByte('\n')
	}
	return b.String()
}

var (
	cacheMu       sync.Mutex
	manifestKey   string
	manifestBytes []byte
	changesCache  = map[string][]string{} // git HEAD and file list to subjects
)

// fontFiles maps the base name of each listed font that exists to its path.
func (c Client) fontFiles() map[string]string {
	out := map[string]string{}
	for _, f := range c.fonts {
		if _, err := os.Stat(f); err == nil {
			out[filepath.Base(f)] = f
		}
	}
	return out
}

// ServeFonts answers GET /fonts: desktop Neomoon's font files, framed like /client.
func (c Client) ServeFonts(w http.ResponseWriter, r *http.Request) {
	files := c.fontFiles()
	if len(files) == 0 {
		http.Error(w, "no fonts listed (NEOMOON_FONTS)", http.StatusNotFound)
		return
	}
	c.frame(w, files)
}

// Serve answers GET /client: every file as "<sha256> <name> <length>\n<bytes>\n", in name order. One
// request, because a phone pays a whole TLS handshake for each.
func (c Client) Serve(w http.ResponseWriter, r *http.Request) {
	files := c.files()
	if len(files) == 0 {
		http.Error(w, "no Elisp in "+c.src, http.StatusServiceUnavailable)
		return
	}
	if q := r.URL.Query().Get("files"); q != "" {
		picked := map[string]string{}
		for _, n := range strings.Split(q, ",") {
			if f, ok := files[n]; ok {
				picked[n] = f
			}
		}
		files = picked
	}
	c.frame(w, files)
}

// ServeManifest answers GET /client/manifest: the frame lines of /client without the bodies.
func (c Client) ServeManifest(w http.ResponseWriter, r *http.Request) {
	files := c.files()
	if len(files) == 0 {
		http.Error(w, "no Elisp in "+c.src, http.StatusServiceUnavailable)
		return
	}
	c.write(w, files, false)
}

// ServeChanges answers GET /client/changes: the subjects of the commits that touched the named
// client files, newest first. Files outside the git worktree (ELPA packages) and a failing git give
// an empty list, never an error: the phone then shows the file names.
func (c Client) ServeChanges(w http.ResponseWriter, r *http.Request) {
	all := c.files()
	args := []string{"-C", c.src, "log", "-n", "50", "--date=format:%m-%d", "--format=%cd %s"}
	since := 0
	if t, err := strconv.Atoi(r.URL.Query().Get("since")); err == nil && t > 0 {
		since = t
	}
	n := 0
	var paths []string
	for _, name := range strings.Split(r.URL.Query().Get("files"), ",") {
		if f, ok := all[name]; ok {
			paths = append(paths, f)
			n++
		}
	}
	subjects := []string{}
	if n > 0 {
		head, _ := exec.Command("git", "-C", c.src, "rev-parse", "HEAD").Output()
		key := string(head) + "\n" + strconv.Itoa(since) + "\n" + strings.Join(paths, "\n")
		cacheMu.Lock()
		cached, hit := changesCache[key]
		cacheMu.Unlock()
		if hit && len(head) > 0 {
			subjects = cached
		} else if got := gitSubjects(args, paths, since); got != nil {
			subjects = got
			if len(head) > 0 {
				cacheMu.Lock()
				if len(changesCache) > 64 {
					changesCache = map[string][]string{}
				}
				changesCache[key] = subjects
				cacheMu.Unlock()
			}
		}
	}
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string][]string{"subjects": subjects})
}

// gitSubjects runs git log (args) over paths; since > 0 limits it to commits committed after that
// time, falling back to all of them when there are none (a clock that differs). nil when git fails.
func gitSubjects(args, paths []string, since int) []string {
	run := func(a []string) []string {
		out, err := exec.Command("git", append(a, append([]string{"--"}, paths...)...)...).Output()
		if err != nil {
			return nil
		}
		lines := []string{}
		for _, l := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			if l != "" {
				lines = append(lines, l)
			}
		}
		return lines
	}
	if since > 0 {
		if l := run(append(append([]string{}, args...), "--since="+strconv.Itoa(since))); len(l) > 0 {
			return l
		}
	}
	return run(append([]string{}, args...))
}

func (c Client) frame(w http.ResponseWriter, files map[string]string) { c.write(w, files, true) }

func (c Client) write(w http.ResponseWriter, files map[string]string, bodies bool) {
	var key string
	if !bodies {
		key = c.src + "\n" + fingerprint(files)
		cacheMu.Lock()
		if key == manifestKey {
			b := manifestBytes
			cacheMu.Unlock()
			writeBlob(w, b)
			return
		}
		cacheMu.Unlock()
	}
	names := make([]string, 0, len(files))
	for n := range files {
		names = append(names, n)
	}
	names = requireOrder(names, files)
	var buf bytes.Buffer
	for _, n := range names {
		body, err := os.ReadFile(files[n])
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if n == bootName {
			body = []byte(bootLines.Replace(string(body)))
		}
		sum := sha256.Sum256(body)
		if bodies {
			fmt.Fprintf(&buf, "%s %s %d\n%s\n", hex.EncodeToString(sum[:]), n, len(body), body)
		} else {
			fmt.Fprintf(&buf, "%s %s %d\n", hex.EncodeToString(sum[:]), n, len(body))
		}
	}
	if !bodies {
		cacheMu.Lock()
		manifestKey, manifestBytes = key, buf.Bytes()
		cacheMu.Unlock()
	}
	writeBlob(w, buf.Bytes())
}

var requireRe = regexp.MustCompile(`\(require[ \t\n]+'([^ \t\n()]+)`)

// requireOrder sorts names, then moves each file after the listed files it requires, so the phone,
// which loads changed files in manifest order, defines a function before a file that calls it.
func requireOrder(names []string, files map[string]string) []string {
	sort.Strings(names)
	byFeature := map[string]string{}
	for _, n := range names {
		byFeature[strings.TrimSuffix(n, ".el")] = n
	}
	seen := map[string]bool{}
	out := make([]string, 0, len(names))
	var visit func(n string)
	visit = func(n string) {
		if seen[n] {
			return
		}
		seen[n] = true
		if src, err := os.ReadFile(files[n]); err == nil && strings.HasSuffix(n, ".el") {
			for _, m := range requireRe.FindAllSubmatch(src, -1) {
				if dep, ok := byFeature[string(m[1])]; ok {
					visit(dep)
				}
			}
		}
		out = append(out, n)
	}
	for _, n := range names {
		visit(n)
	}
	return out
}

func writeBlob(w http.ResponseWriter, b []byte) {
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Write(b)
}

func (c Client) serveCA(w http.ResponseWriter, r *http.Request) {
	body, err := os.ReadFile(c.ca)
	if err != nil {
		http.Error(w, "no root certificate yet: the proxy copies it on its next config", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/x-pem-file")
	w.Write(body)
}
