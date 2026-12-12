package main

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// A box role (lib/roles.nu) runs one program and no Claude session. When its registry entry names
// box.chat, the host path of a JSON-lines control socket, a phone's compose goes there: the turn is
// logged at once, the request runs in the background and its answer is logged too, as
// {ts, who: user|bot|error, text} in <services>/<role>-chat/<device>.jsonl, the log the desktop
// writes for its own client (container/emacs/neomoon-box-chat.el). The journal streams the log.

var boxChatTimeout = 130 * time.Second

// roleEntry is what the gateway reads of a role registry entry.
type roleEntry struct {
	Name string
	Box  struct{ Chat string }
}

// rolesRegistry is the role registry (the merged copy when the entrypoint made one), or nil.
func rolesRegistry() map[string]roleEntry {
	for _, f := range []string{os.Getenv("ROLES_FILE"), "/dev/shm/homun/roles.json", "/opt/homun/roles.json"} {
		raw, err := os.ReadFile(f)
		var reg map[string]roleEntry
		if f != "" && err == nil && json.Unmarshal(raw, &reg) == nil {
			return reg
		}
	}
	return nil
}

// boxChats maps each role with a box.chat to its socket path ("@root" is ~/claude).
func boxChats() map[string]string {
	home, _ := os.UserHomeDir()
	out := map[string]string{}
	for k, v := range rolesRegistry() {
		if p := v.Box.Chat; p != "" {
			out[k] = strings.Replace(p, "@root", filepath.Join(home, "claude"), 1)
		}
	}
	return out
}

// boxChatRoles lists the roles with a chat, for the phone's snapshot.
func boxChatRoles() []string {
	out := []string{}
	for k := range boxChats() {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// boxTurn appends one turn of the chat of ROLE with DEVICE to its log.
func (a *Actor) boxTurn(role, device, who, text string) {
	dir := filepath.Join(filepath.Dir(a.bus), role+"-chat")
	line, _ := json.Marshal(map[string]string{"ts": a.now().Format("2006-01-02T15:04:05-0700"), "who": who, "text": text})
	os.MkdirAll(dir, 0o700)
	if f, err := os.OpenFile(filepath.Join(dir, device+".jsonl"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
		f.Write(append(line, '\n'))
		f.Close()
	}
}

// boxChat logs the user's turn and asks SOCKET in the background; every outcome is a turn.
func (a *Actor) boxChat(socket, role, device, text string) {
	a.boxTurn(role, device, "user", text)
	go func() {
		who, reply := "bot", ""
		lines, err := boxAsk(socket, device, text)
		if err != nil {
			who, reply = "error", err.Error()
		} else {
			reply = strings.Join(lines, "\n")
		}
		a.boxTurn(role, device, who, reply)
	}()
}

// boxAsk sends the chat request and reads the one-line answer: its lines, or why not.
func boxAsk(socket, session, text string) ([]string, error) {
	conn, err := net.DialTimeout("unix", socket, 5*time.Second)
	if err != nil {
		return nil, errString("cannot reach the program: " + err.Error())
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(boxChatTimeout))
	req, _ := json.Marshal(map[string]string{"cmd": "chat", "session": session, "text": text})
	if _, err := conn.Write(append(req, '\n')); err != nil {
		return nil, errString("cannot reach the program: " + err.Error())
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil && len(line) == 0 {
		if ne, ok := err.(net.Error); ok && ne.Timeout() {
			return nil, errString("no reply in " + boxChatTimeout.String())
		}
		return nil, errString("the program closed the connection")
	}
	var ans struct {
		OK    bool
		Lines []string
		Error string
	}
	if json.Unmarshal(line, &ans) != nil {
		return nil, errString("the program answered with something that is not JSON")
	}
	if !ans.OK {
		if ans.Error == "" {
			ans.Error = "the program refused"
		}
		return nil, errString(ans.Error)
	}
	return ans.Lines, nil
}

type errString string

func (e errString) Error() string { return string(e) }
