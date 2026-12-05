package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// The tunnel door (docs/iroh-tunnel.md): a second Unix socket, `tunnel` in the service directory,
// for a local service that has already authenticated the far end itself (neomoon-iroh: the far
// end's iroh node id is on its allowlist). The proxy has no route to it. Every connection starts
// with one line from that service, before any byte of the remote client:
//
//	neomoon-tunnel 1 <device> <flags>\n    flags: readonly,secrets,approve,alarms in any order, or -
//
// and goes on as plain HTTP. A request on such a connection is that device's: no key is asked
// and a device key it sends is ignored. The line is read from the connection, never from the
// request, so nothing the remote client sends can name a device, and a request on the proxy's
// socket can never claim one. Whoever can open the socket (0600, as devices/ is) can be any
// device, exactly as whoever can write devices/ can.

const tunnelMagic = "neomoon-tunnel"

type tunnelKey struct{}

// tunnelConn is a tunnel connection whose first line named the device DEV.
type tunnelConn struct {
	net.Conn
	dev Device
}

// tunnelDevice is the device of a request that came in through the tunnel door.
func tunnelDevice(r *http.Request) (Device, bool) {
	dev, ok := r.Context().Value(tunnelKey{}).(Device)
	return dev, ok
}

func tunnelContext(ctx context.Context, c net.Conn) context.Context {
	if tc, ok := c.(tunnelConn); ok {
		return context.WithValue(ctx, tunnelKey{}, tc.dev)
	}
	return ctx
}

// parseTunnelLine is the device a connection's first line names.
func parseTunnelLine(line string) (Device, error) {
	f := strings.Fields(line)
	if len(f) != 4 || f[0] != tunnelMagic || f[1] != "1" {
		return Device{}, errors.New("not a tunnel line")
	}
	dev := Device{Name: canonDevice(f[2])}
	if !deviceName.MatchString(f[2]) || reserved(f[2]) {
		return Device{}, fmt.Errorf("bad device name %q", f[2])
	}
	if f[3] != "-" {
		for _, flag := range strings.Split(f[3], ",") {
			switch flag {
			case "readonly":
				dev.ReadOnly = true
			case "secrets":
				dev.Secrets = true
			case "approve":
				dev.Approve = true
			case "alarms":
				dev.Alarms = true
			default:
				return Device{}, fmt.Errorf("unknown flag %q", flag)
			}
		}
	}
	return dev, nil
}

// readTunnelLine reads the first line of C, a byte at a time so that nothing of the request
// after it is taken.
func readTunnelLine(c net.Conn) (Device, error) {
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer c.SetReadDeadline(time.Time{})
	var line []byte
	for b := make([]byte, 1); ; {
		if _, err := c.Read(b); err != nil {
			return Device{}, err
		}
		if b[0] == '\n' {
			return parseTunnelLine(string(line))
		}
		if line = append(line, b[0]); len(line) > 128 {
			return Device{}, errors.New("tunnel line too long")
		}
	}
}

// tunnelListener hands out the connections of LN once their first line is read; one without a
// good line is closed. A slow first line never holds up the others.
type tunnelListener struct {
	net.Listener
	conns chan net.Conn
	done  chan struct{}
	err   error
}

func newTunnelListener(ln net.Listener) *tunnelListener {
	t := &tunnelListener{Listener: ln, conns: make(chan net.Conn), done: make(chan struct{})}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				t.err = err
				close(t.done)
				return
			}
			go func() {
				dev, err := readTunnelLine(c)
				if err != nil {
					log.Printf("neomoon-gateway: tunnel connection refused: %v", err)
					c.Close()
					return
				}
				select {
				case t.conns <- tunnelConn{c, dev}:
				case <-t.done:
					c.Close()
				}
			}()
		}
	}()
	return t
}

func (t *tunnelListener) Accept() (net.Conn, error) {
	select {
	case c := <-t.conns:
		return c, nil
	case <-t.done:
		return nil, t.err
	}
}

// listenTunnel opens the tunnel door at PATH, never readable by anyone but the owner.
func listenTunnel(path string) (net.Listener, error) {
	os.Remove(path)
	old := syscall.Umask(0o177)
	ln, err := net.Listen("unix", path)
	syscall.Umask(old)
	if err != nil {
		return nil, err
	}
	return newTunnelListener(ln), nil
}

func (s *Server) serveTunnel(ln net.Listener) error {
	return (&http.Server{Handler: s.Handler(), ConnContext: tunnelContext}).Serve(ln)
}

var tunnelHost = regexp.MustCompile(`^[A-Za-z0-9.-]+(:[0-9]+)?$`)

// caPin is the pin of the root certificate FILE as the client computes it: the SHA-256 of its DER.
func caPin(file string) string {
	body, _ := os.ReadFile(file)
	block, _ := pem.Decode(body)
	if block == nil {
		return ""
	}
	sum := sha256.Sum256(block.Bytes)
	return hex.EncodeToString(sum[:])
}

// bootstrap serves a tunnel device its whole init.el: the start-up block (bootSource)
// configured for the address the client asked on, so a tunnel client starts with no pairing.
// The key in it is a placeholder the old client insists on having; nothing accepts it.
func (s *Server) bootstrap(w http.ResponseWriter, r *http.Request) {
	dev, ok := tunnelDevice(r)
	if !ok || !tunnelHost.MatchString(r.Host) {
		http.NotFound(w, r)
		return
	}
	body, err := os.ReadFile(filepath.Join(s.client.src, bootSource))
	if err != nil || !strings.Contains(string(body), bootConfEmpty) {
		http.Error(w, "no start-up block in "+s.client.src, http.StatusServiceUnavailable)
		return
	}
	conf := fmt.Sprintf(bootConfTunnel, r.Host, caPin(s.client.ca), dev.Name)
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	fmt.Fprint(w, strings.Replace(string(body), bootConfEmpty, conf, 1))
}
