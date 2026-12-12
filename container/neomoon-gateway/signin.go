package main

// The phone's Sign in: the gateway itself talks to the manager's signin service
// (container/services/signin/broker.py) over its Unix socket, so the code from the sign-in page
// goes from the device's POST /act to that socket in memory only: no outbox, no claude-emacs
// argv, no log (the action log has no args). The login's nonce stays here, never on the device.

import (
	"bufio"
	"encoding/json"
	"errors"
	"net"
	"sync"
	"time"
)

type Signin struct {
	sock  string // ~/claude/.services/signin/sock
	mu    sync.Mutex
	nonce string
}

func (s *Signin) Do(op, code string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	req := map[string]any{"op": op}
	switch op {
	case "start":
		req["restart"] = true
	case "get":
	case "code", "cancel":
		req["nonce"] = s.nonce
		if op == "code" {
			req["code"] = code
		}
	default:
		return "", errors.New("signin: op is start, get, code or cancel")
	}
	conn, err := net.DialTimeout("unix", s.sock, 2*time.Second)
	if err != nil {
		return "", errors.New("the signin service is not running")
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		return "", err
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil {
		return "", errors.New("the signin service gave no answer")
	}
	var reply map[string]any
	if err := json.Unmarshal(line, &reply); err != nil {
		return "", errors.New("the signin service gave no answer")
	}
	if n, ok := reply["nonce"].(string); ok {
		s.nonce = n
	}
	delete(reply, "nonce")
	out, _ := json.Marshal(reply)
	return string(out), nil
}
