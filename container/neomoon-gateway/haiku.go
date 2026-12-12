package main

// A device's quick Haiku call (actions at point, the haiku completion style): the gateway
// forwards it to the manager's haiku service (container/services/haiku/serve.py) over its Unix
// socket, as the desktop Neomoon does itself. The service makes the call, fixes the model and
// checks the request; only its text and latency come back. Any device that may act may ask (the
// answer is text, nothing is done with it here), at most haikuPerMinute calls a minute each.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"time"
)

const haikuPerMinute = 20

type Haiku struct {
	sock  string // ~/claude/.services/haiku/sock
	now   func() time.Time
	mu    sync.Mutex
	calls map[string][]time.Time // per device, the calls of the last minute
}

func (h *Haiku) allow(device string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.now()
	kept := h.calls[device][:0]
	for _, t := range h.calls[device] {
		if now.Sub(t) < time.Minute {
			kept = append(kept, t)
		}
	}
	if len(kept) >= haikuPerMinute {
		h.calls[device] = kept
		return false
	}
	if h.calls == nil {
		h.calls = map[string][]time.Time{}
	}
	h.calls[device] = append(kept, now)
	return true
}

// Do sends one request of the device; the reply is the service's {"text", "latency_ms"}.
func (h *Haiku) Do(device string, args map[string]string) (string, error) {
	if !h.allow(device) {
		return "", fmt.Errorf("over %d haiku requests a minute", haikuPerMinute)
	}
	req := map[string]any{"kind": args["kind"], "prompt": args["prompt"]}
	if s := args["system"]; s != "" {
		req["system"] = s
	}
	if s := args["max_tokens"]; s != "" {
		n, err := strconv.Atoi(s)
		if err != nil {
			return "", errors.New("haiku: max_tokens is a number")
		}
		req["max_tokens"] = n
	}
	body, _ := json.Marshal(req)
	client := http.Client{Timeout: 25 * time.Second, Transport: &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, "unix", h.sock)
		},
	}}
	resp, err := client.Post("http://haiku/", "application/json", bytes.NewReader(body))
	if err != nil {
		return "", errors.New("the haiku service is not running")
	}
	defer resp.Body.Close()
	var reply struct {
		Text    string `json:"text"`
		Latency int    `json:"latency_ms"`
		Error   string `json:"error"`
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if json.Unmarshal(raw, &reply) != nil || (resp.StatusCode == 200) != (reply.Text != "") {
		return "", errors.New("the haiku service gave no answer")
	}
	if resp.StatusCode != 200 {
		if reply.Error == "" {
			reply.Error = fmt.Sprintf("haiku service %d", resp.StatusCode)
		}
		return "", errors.New(reply.Error)
	}
	out, _ := json.Marshal(map[string]any{"text": reply.Text, "latency_ms": reply.Latency})
	return string(out), nil
}
