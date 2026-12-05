package main

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeSignin answers like the broker and records every request it got.
func fakeSignin(t *testing.T) (string, *[]map[string]any) {
	dir, err := os.MkdirTemp("/tmp", "signin")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	var got []map[string]any
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			var req map[string]any
			line, _ := bufio.NewReader(c).ReadBytes('\n')
			json.Unmarshal(line, &req)
			got = append(got, req)
			reply := map[string]any{"state": "open", "url": "https://claude.ai/x"}
			if req["op"] == "start" {
				reply["nonce"] = "n0nce"
			}
			json.NewEncoder(c).Encode(reply)
			c.Close()
		}
	}()
	return sock, &got
}

func TestSigninKeepsTheNonceAndForwardsTheCode(t *testing.T) {
	sock, got := fakeSignin(t)
	a := &Actor{now: time.Now, done: map[string]Result{}, signin: &Signin{sock: sock}, logFile: filepath.Join(t.TempDir(), "actions.jsonl")}
	dev := Device{Name: "phone", Approve: true}
	r := a.Do(dev, Action{ID: "s1", Kind: "signin", Args: map[string]string{"op": "start"}})
	if !r.OK || strings.Contains(r.Reply, "n0nce") {
		t.Fatalf("start: %+v", r)
	}
	r = a.Do(dev, Action{ID: "s2", Kind: "signin", Args: map[string]string{"op": "code", "code": "c0de"}})
	if !r.OK || strings.Contains(r.Reply, "c0de") {
		t.Fatalf("code: %+v", r)
	}
	last := (*got)[len(*got)-1]
	if last["nonce"] != "n0nce" || last["code"] != "c0de" || (*got)[0]["restart"] != true {
		t.Fatalf("requests: %v", *got)
	}
	if log, _ := os.ReadFile(a.logFile); strings.Contains(string(log), "c0de") {
		t.Fatalf("the action log has the code: %s", log)
	}
}

func TestSigninNeedsAnApproveDevice(t *testing.T) {
	sock, _ := fakeSignin(t)
	a := &Actor{now: time.Now, done: map[string]Result{}, signin: &Signin{sock: sock}, logFile: filepath.Join(t.TempDir(), "actions.jsonl")}
	if r := a.Do(Device{Name: "tab"}, Action{ID: "s1", Kind: "signin", Args: map[string]string{"op": "get"}}); r.OK {
		t.Fatalf("a device without approve signed in: %+v", r)
	}
}
