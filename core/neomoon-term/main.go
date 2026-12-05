// neomoon-term runs the user's shell under a pty so the manager can read it and pre-type a
// command. Usage:
//
//	neomoon-term run [name] [shell [args...]]   start (default name "main", shell $SHELL)
//	neomoon-term private [name]                 toggle the private mode of a running one
//	neomoon-term off [name]                     stop it: no mirror, pending proposals dropped
//
// The spool is ~/claude/.services/host-term (NEOMOON_TERM_SPOOL overrides): containers write
// requests/term-<id>.json ({"term","text","why"}); the mirror is <name>/screen.txt and state.json.
package main

import (
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func pidFile(name string) string {
	d := os.Getenv("XDG_RUNTIME_DIR")
	if d == "" {
		d = os.TempDir()
	}
	return filepath.Join(d, "neomoon-term-"+name+".pid")
}

// writePid replaces the pid file: whatever is there (a stale file or a planted symlink) is
// unlinked, never followed, and the new file is created exclusively.
func writePid(path string, pid int) error {
	_ = os.Remove(path)
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.WriteString(strconv.Itoa(pid))
	return err
}

func main() {
	args := os.Args[1:]
	if len(args) == 0 {
		args = []string{"run"}
	}
	name := "main"
	if len(args) > 1 {
		name = args[1]
	}
	switch args[0] {
	case "private", "off":
		raw, err := os.ReadFile(pidFile(name))
		pid, _ := strconv.Atoi(strings.TrimSpace(string(raw)))
		if err != nil || pid == 0 {
			fmt.Fprintln(os.Stderr, "neomoon-term: no terminal named", name)
			os.Exit(1)
		}
		sig := syscall.SIGUSR1
		if args[0] == "off" {
			sig = syscall.SIGTERM
		}
		if err := syscall.Kill(pid, sig); err != nil {
			fmt.Fprintln(os.Stderr, "neomoon-term:", err)
			os.Exit(1)
		}
	case "run":
		os.Exit(run(args[1:]))
	default:
		fmt.Fprintln(os.Stderr, "usage: neomoon-term run [name] [shell...] | private [name] | off [name]")
		os.Exit(2)
	}
}

func run(args []string) int {
	name := "main"
	if len(args) > 0 {
		name, args = args[0], args[1:]
	}
	if len(args) == 0 {
		sh := os.Getenv("SHELL")
		if sh == "" {
			sh = "/bin/sh"
		}
		args = []string{sh}
	}
	spool := os.Getenv("NEOMOON_TERM_SPOOL")
	if spool == "" {
		home, _ := os.UserHomeDir()
		spool = filepath.Join(home, "claude", ".services", "host-term")
	}
	mirror := os.Getenv("NEOMOON_TERM_MIRROR")
	if mirror == "" {
		home, _ := os.UserHomeDir()
		mirror = filepath.Join(home, ".local", "state", "neomoon-term", "mirror")
	}
	if err := os.MkdirAll(mirror, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "neomoon-term:", err)
		return 1
	}
	t := &Term{Name: name, Argv: args, Spool: spool, Mirror: mirror, In: os.Stdin, Out: os.Stdout, Color: true}
	if err := writePid(pidFile(name), os.Getpid()); err != nil {
		fmt.Fprintln(os.Stderr, "neomoon-term:", err)
		return 1
	}
	defer os.Remove(pidFile(name))

	sigs := make(chan os.Signal, 4)
	signal.Notify(sigs, syscall.SIGUSR1, syscall.SIGTERM, syscall.SIGHUP)
	stop := make(chan struct{})
	go func() {
		priv := false
		for s := range sigs {
			if s == syscall.SIGUSR1 {
				priv = !priv
				t.SetPrivate(priv)
				continue
			}
			close(stop)
			return
		}
	}()
	if err := t.Run(stop); err != nil {
		fmt.Fprintln(os.Stderr, "neomoon-term:", err)
		return 1
	}
	return 0
}
