package main

import (
	"bytes"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// The watch must end when the verb closes stdin, whatever the time: a process
// that reads its request from stdin (cat here, etcdctl watch -i live) sees EOF.
func TestRunWithBoundedStdinClosesAfterDuration(t *testing.T) {
	cmd := exec.Command("cat")
	var out bytes.Buffer
	cmd.Stdout = &out
	start := time.Now()
	if err := runWithBoundedStdin(cmd, "watch --prefix /\n", 300*time.Millisecond, nil); err != nil {
		t.Fatal(err)
	}
	if el := time.Since(start); el < 300*time.Millisecond || el > 5*time.Second {
		t.Fatalf("ran %v, want about 300ms", el)
	}
	if out.String() != "watch --prefix /\n" {
		t.Fatalf("stdin got %q", out.String())
	}
}

func TestRunWithBoundedStdinStopsOnSignal(t *testing.T) {
	stop := make(chan os.Signal, 1)
	stop <- os.Interrupt
	start := time.Now()
	if err := runWithBoundedStdin(exec.Command("cat"), "x\n", time.Hour, stop); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatal("did not stop on signal")
	}
}

func TestEtcdWatchResult(t *testing.T) {
	eof := exec.Command("sh", "-c", "exit 3").Run()
	if err := etcdWatchResult(eof, "Error: error reading watch request line: EOF\ncommand terminated with exit code 3"); err != nil {
		t.Fatalf("EOF end should be success: %v", err)
	}
	if err := etcdWatchResult(eof, "Error: context deadline exceeded"); err == nil {
		t.Fatal("exit 3 without the EOF message must fail")
	}
}

func TestEtcdWatchArgsAreInteractive(t *testing.T) {
	a := strings.Join(etcdWatchArgs(), " ")
	if !strings.Contains(a, "exec -i etcd-k8s-master") || !strings.HasSuffix(a, "watch -i") {
		t.Fatalf("args %q", a)
	}
}

func TestEtcdWatchRejectsUnboundedSeconds(t *testing.T) {
	for _, s := range []string{"0", "3601", "-5"} {
		if err := etcdWatch([]string{"--seconds", s}); err == nil {
			t.Fatalf("--seconds %s accepted", s)
		}
	}
}
