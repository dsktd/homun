package main

import (
	"os"
	"testing"
	"time"
)

func TestLiveEmit(t *testing.T) {
	dir := t.TempDir()
	l := newLive(dir)
	j := NewJournal(8)
	now := time.Now()
	l.Emit(j, now) // no file yet
	os.WriteFile(l.file, []byte(`{"turn":1,"text":"Hello","state":"streaming","tool":"","at":1.5}`), 0o644)
	l.Emit(j, now)
	if len(j.ring) != 1 || j.ring[0].Kind != "live" {
		t.Fatalf("got %v", j.ring)
	}
	os.WriteFile(l.file, []byte(`{"turn":1,"text":"Hello!","state":"streaming","tool":"","at":1.6}`), 0o644)
	l.Emit(j, now.Add(time.Millisecond)) // too soon
	if l.at != 1.5 {
		t.Fatal("sent faster than liveEvery")
	}
	l.Emit(j, now.Add(liveEvery))
	if l.at != 1.6 {
		t.Fatal("the change was not sent")
	}
}
