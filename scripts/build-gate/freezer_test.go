package main

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// infra#359: a held command in a job-control shell must not let the shell
// run the next step. Under SIGSTOP bash reported "Stopped", exit 147, and
// went on; under the freezer it waits for the thaw. Needs a cgroup this user
// may write (the devvm's agent scopes are delegated); skipped elsewhere.
func TestFreezeHoldsJobControlShell(t *testing.T) {
	f := newFreezer(cgroupRoot)
	self, err := f.cgroupOf(os.Getpid())
	if err != nil {
		t.Skip("no cgroup v2:", err)
	}
	probe := filepath.Join(cgroupRoot, self, holdPrefix+"probe")
	if err := os.Mkdir(probe, 0o755); err != nil {
		t.Skip("cgroup not writable here:", err)
	}
	_ = os.Remove(probe)

	var out bytes.Buffer
	sh := exec.Command("bash", "-c", `set -o monitor; sleep 0.5 && echo next; echo rc=$?`)
	sh.Stdout, sh.Stderr = &out, &out
	if err := sh.Start(); err != nil {
		t.Fatal(err)
	}
	var sleeper int
	for i := 0; i < 100 && sleeper == 0; i++ {
		time.Sleep(5 * time.Millisecond)
		if c := children(sh.Process.Pid); len(c) > 0 {
			sleeper = c[0]
		}
	}
	if sleeper == 0 {
		t.Fatal("no child of the shell")
	}
	if err := f.Hold(sleeper); err != nil {
		t.Fatal("hold:", err)
	}
	if !f.Held(sleeper) {
		t.Fatal("held process not reported as held")
	}
	time.Sleep(1500 * time.Millisecond) // three times the sleep
	if strings.Contains(out.String(), "next") || strings.Contains(out.String(), "Stopped") {
		t.Fatalf("the shell moved on while its child was held: %q", out.String())
	}
	if err := f.Resume(sleeper); err != nil {
		t.Fatal("resume:", err)
	}
	if err := sh.Wait(); err != nil {
		t.Fatal(err)
	}
	if got := out.String(); got != "next\nrc=0\n" {
		t.Fatalf("after the thaw the command finishes and the next step runs: %q", got)
	}
	// The hold is removed, or, when the command was still exiting at the
	// thaw, left empty and thawed.
	hold := filepath.Join(cgroupRoot, self, holdPrefix+strconv.Itoa(sleeper))
	if b, err := os.ReadFile(filepath.Join(hold, "cgroup.freeze")); err == nil {
		if strings.TrimSpace(string(b)) != "0" {
			t.Fatal("a hold left after the thaw is thawed")
		}
		_ = os.Remove(hold)
	}
}

// ThawAll lets every held process go, as release-all does when the daemon
// stops.
func TestThawAll(t *testing.T) {
	f := newFreezer(cgroupRoot)
	self, err := f.cgroupOf(os.Getpid())
	if err != nil {
		t.Skip("no cgroup v2:", err)
	}
	probe := filepath.Join(cgroupRoot, self, holdPrefix+"probe")
	if err := os.Mkdir(probe, 0o755); err != nil {
		t.Skip("cgroup not writable here:", err)
	}
	_ = os.Remove(probe)

	cmd := exec.Command("sleep", "0.2")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	if err := f.Hold(cmd.Process.Pid); err != nil {
		t.Fatal(err)
	}
	// ThawAll walks the whole mount; point it at this test's cgroup only.
	n, err := newFreezer(filepath.Join(cgroupRoot, self)).ThawAll()
	if err != nil || n < 1 {
		t.Fatalf("ThawAll: n=%d err=%v", n, err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("a thawed process finishes")
	}
}

// A process born inside a hold that was thawed but not removed must still be
// frozen. Until 2026-12-28 Hold took any build-gate-hold-* cgroup as "already
// held" and froze nothing: thaw unfroze a hold before moving its processes
// out, so a child forked in between stayed in the thawed hold, and every
// build its descendants started later ran without waiting.
func TestHoldInsideAThawedHold(t *testing.T) {
	f := newFreezer(cgroupRoot)
	self, err := f.cgroupOf(os.Getpid())
	if err != nil {
		t.Skip("no cgroup v2:", err)
	}
	stale := filepath.Join(cgroupRoot, self, holdPrefix+"stale")
	if err := os.Mkdir(stale, 0o755); err != nil {
		t.Skip("cgroup not writable here:", err)
	}
	cmd := exec.Command("sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	pid := cmd.Process.Pid
	defer func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		_ = os.Remove(stale)
	}()
	if err := os.WriteFile(filepath.Join(stale, "cgroup.procs"), []byte(strconv.Itoa(pid)), 0); err != nil {
		t.Fatal(err)
	}
	if err := f.Hold(pid); err != nil {
		t.Fatal("hold:", err)
	}
	if !f.Held(pid) {
		t.Fatal("a process in a thawed leftover hold is frozen like any other")
	}
	if err := f.Resume(pid); err != nil {
		t.Fatal("resume:", err)
	}
	if f.Held(pid) {
		t.Fatal("resume thaws it")
	}
}

// The hold of a waiter that died while frozen is removed when the gate
// forgets it, instead of staying behind as an empty frozen cgroup.
func TestDropRemovesADeadWaitersHold(t *testing.T) {
	f := newFreezer(cgroupRoot)
	self, err := f.cgroupOf(os.Getpid())
	if err != nil {
		t.Skip("no cgroup v2:", err)
	}
	probe := filepath.Join(cgroupRoot, self, holdPrefix+"probe")
	if err := os.Mkdir(probe, 0o755); err != nil {
		t.Skip("cgroup not writable here:", err)
	}
	_ = os.Remove(probe)
	cmd := exec.Command("sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	pid := cmd.Process.Pid
	if err := f.Hold(pid); err != nil {
		t.Fatal(err)
	}
	hold := filepath.Join(cgroupRoot, self, holdPrefix+strconv.Itoa(pid))
	_ = cmd.Process.Kill() // SIGKILL ends a frozen task
	_ = cmd.Wait()
	f.Drop(pid)
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(hold); os.IsNotExist(err) {
			return
		}
		time.Sleep(20 * time.Millisecond)
		f.Drop(pid)
	}
	t.Fatal("the dead waiter's hold is removed")
}
