package main

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// tunnelSetup serves the test server on a tunnel door and returns the socket's path.
func tunnelSetup(t *testing.T) (*Server, string) {
	t.Helper()
	s, _, _ := setup(t)
	dir, err := os.MkdirTemp("", "tun") // a short path: a Unix socket's is limited
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	path := filepath.Join(dir, "tunnel")
	ln, err := listenTunnel(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go s.serveTunnel(ln)
	return s, path
}

// tunnelGet sends FIRST (the service's line) and one request over a new connection.
func tunnelGet(t *testing.T, path, first, method, target string, headers ...string) (*http.Response, string) {
	t.Helper()
	c, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	req := first + method + " " + target + " HTTP/1.1\r\nHost: 127.0.0.1:18443\r\nConnection: close\r\nContent-Length: 2\r\n"
	for _, h := range headers {
		req += h + "\r\n"
	}
	io.WriteString(c, req+"\r\n{}")
	res, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		return nil, ""
	}
	body, _ := io.ReadAll(res.Body)
	return res, string(body)
}

func TestTunnelLineNamesTheDevice(t *testing.T) {
	_, path := tunnelSetup(t)
	st, err := os.Stat(path)
	if err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("tunnel socket mode: %v %v", st.Mode(), err)
	}
	res, body := tunnelGet(t, path, "neomoon-tunnel 1 laptop -\n", "GET", "/snapshot")
	if res == nil || res.StatusCode != 200 || !strings.Contains(body, `"name":"laptop"`) {
		t.Fatalf("a tunnel device needs no key: %v %s", res, body)
	}
	// a key the client sends changes nothing, not even a real device's
	res, body = tunnelGet(t, path, "neomoon-tunnel 1 laptop readonly\n", "GET", "/snapshot", keyHeader+": k3y")
	if res == nil || !strings.Contains(body, `"name":"laptop"`) || !strings.Contains(body, `"readonly":true`) {
		t.Fatalf("the line, not the key, names the device: %s", body)
	}
	res, _ = tunnelGet(t, path, "neomoon-tunnel 1 laptop readonly\n", "POST", "/upload?name=a.txt")
	if res == nil || res.StatusCode != http.StatusForbidden {
		t.Fatalf("a read-only tunnel device uploaded: %v", res)
	}
}

func TestTunnelRefusesABadLine(t *testing.T) {
	_, path := tunnelSetup(t)
	for _, first := range []string{
		"", // the remote client's bytes first: no line from the service
		"neomoon-tunnel 2 laptop -\n",
		"neomoon-tunnel 1 Laptop -\n",
		"neomoon-tunnel 1 neomoon-desktop -\n",
		"neomoon-tunnel 1 host -\n",
		"neomoon-tunnel 1 laptop root\n",
		"neomoon-tunnel 1 laptop\n",
		"neomoon-tunnel 1 " + strings.Repeat("a", 200) + " -\n",
	} {
		if res, body := tunnelGet(t, path, first, "GET", "/snapshot"); res != nil {
			t.Errorf("line %q was served: %d %s", first, res.StatusCode, body)
		}
	}
}

func TestProxySocketCannotClaimATunnelDevice(t *testing.T) {
	s, key, _ := setup(t)
	if rec := do(t, s, "tunnel", "GET", "/snapshot", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("the placeholder key was accepted: %d", rec.Code)
	}
	if rec := do(t, s, key, "GET", "/bootstrap", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("/bootstrap answered a key device: %d", rec.Code)
	}
}

func TestBootstrapConfiguresTheBlock(t *testing.T) {
	s, path := tunnelSetup(t)
	os.WriteFile(s.client.ca, []byte("-----BEGIN CERTIFICATE-----\nAAEC\n-----END CERTIFICATE-----\n"), 0o600)
	res, body := tunnelGet(t, path, "neomoon-tunnel 1 laptop -\n", "GET", "/bootstrap")
	// the pin is the SHA-256 of the certificate's DER, here the bytes 0, 1, 2
	want := fmt.Sprintf(bootConfTunnel, "127.0.0.1:18443", "ae4b3280e56e2faf83f414a6e3dabe9d5fbe18976544c05fed121accb85b53fc", "laptop")
	if res == nil || res.StatusCode != 200 || !strings.Contains(body, want) || strings.Contains(body, bootConfEmpty) {
		t.Fatalf("bootstrap: %v\n%.300s", res, body)
	}
	if res, _ := tunnelGet(t, path, "neomoon-tunnel 1 laptop -\n", "GET", "/ca.crt"); res == nil || res.StatusCode != 200 {
		t.Fatalf("the certificate is the tunnel device's to read: %v", res)
	}
}
