package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The phone app's runtime update (#439, step 4): the gateway serves the newest Neomoon APK the
// host built, so a phone can see that its runtime is older and hand the file to the system's
// installer. The APK and its version code are the build's output: NEOMOON_APK names the file
// (default apk/neomoon.apk in the service directory) and the build writes the version code beside
// it, as <apk>.version. The signing key never comes here; Android installs an update only over
// an APK signed with the same key.
//
//	GET /client/apk/manifest   JSON {"version_code", "sha256", "size", "url"}; 404 when no APK is there
//	GET /client/apk/neomoon.apk  the APK itself
const (
	apkName = "neomoon.apk"
	apkMIME = "application/vnd.android.package-archive"
)

// APK is the served APK file and the hash of its last seen state.
type APK struct {
	path string
	mu   sync.Mutex
	seen apkSeen
}

type apkSeen struct {
	size int64
	mod  time.Time
	sum  string
}

// APKManifest is what /client/apk/manifest answers.
type APKManifest struct {
	VersionCode int64  `json:"version_code"`
	SHA256      string `json:"sha256"`
	Size        int64  `json:"size"`
	URL         string `json:"url"`
}

// manifest reads the version code and hashes the APK, again only when its size or time changed.
func (a *APK) manifest() (APKManifest, error) {
	st, err := os.Stat(a.path)
	if err != nil {
		return APKManifest{}, err
	}
	text, err := os.ReadFile(a.path + ".version")
	if err != nil {
		return APKManifest{}, err
	}
	code, err := strconv.ParseInt(strings.TrimSpace(string(text)), 10, 64)
	if err != nil {
		return APKManifest{}, err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.seen.size != st.Size() || !a.seen.mod.Equal(st.ModTime()) || a.seen.sum == "" {
		body, err := os.ReadFile(a.path)
		if err != nil {
			return APKManifest{}, err
		}
		sum := sha256.Sum256(body)
		a.seen = apkSeen{size: st.Size(), mod: st.ModTime(), sum: hex.EncodeToString(sum[:])}
	}
	return APKManifest{VersionCode: code, SHA256: a.seen.sum, Size: a.seen.size, URL: "client/apk/" + apkName}, nil
}

func (s *Server) apkRoute(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.auth(w, r); !ok {
		return
	}
	if s.apk == nil {
		http.Error(w, "no APK is served", http.StatusNotFound)
		return
	}
	switch strings.TrimPrefix(r.URL.Path, "/client/apk/") {
	case "manifest":
		m, err := s.apk.manifest()
		if err != nil {
			http.Error(w, "no APK is served", http.StatusNotFound)
			return
		}
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(m)
	case apkName:
		f, err := os.Open(s.apk.path)
		if err != nil {
			http.Error(w, "no APK is served", http.StatusNotFound)
			return
		}
		defer f.Close()
		st, err := f.Stat()
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", apkMIME)
		http.ServeContent(w, r, apkName, st.ModTime(), f)
	default:
		http.NotFound(w, r)
	}
}
