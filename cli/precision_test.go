package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
)

// A window's end leaves the Precision on while a T3 turn runs on it: no
// poweroff, the plug stays on, the window still closes.
func TestMaintenanceEnd_KeepsPrecisionOnForT3Turns(t *testing.T) {
	w, env, out := wfStarted(t)
	w.t3Turns = []string{"thread-a", "thread-b"}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfNone(t, w.log, "node systemctl poweroff")
	wfNone(t, w.log, "ha switch.turn_off")
	if w.plug != "on" || !w.nodeUp {
		t.Fatalf("plug %s, node up %t: the Precision must stay on", w.plug, w.nodeUp)
	}
	if w.closing != nil || w.markerState.VaultActive || w.markerState.KVActive {
		t.Fatalf("the window did not close: closing %v marker %+v", w.closing, w.markerState)
	}
	for _, want := range []string{"thread-a, thread-b", "homelab precision off", "Maintenance window closed. The Precision stays on for its T3 agents.\n"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("output lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "The Precision is off.") {
		t.Fatalf("output claims the Precision is off:\n%s", out.String())
	}
}

// With no T3 turn running, end asks and then powers off as before.
func TestMaintenanceEnd_PowersOffWithNoT3Turns(t *testing.T) {
	w, env, out := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.all, "node sh -c", "node systemctl poweroff", "ha switch.turn_off switch.precision", "closing clear")
	if w.plug != "off" || !strings.HasSuffix(out.String(), "Maintenance window closed. The Precision is off.\n") {
		t.Fatalf("plug %s, output:\n%s", w.plug, out.String())
	}
}

// When end cannot tell whether a turn runs, it keeps the Precision on and
// stops; the closing note lets the next end finish.
func TestMaintenanceEnd_T3ListErrorKeepsPrecisionOnAndStops(t *testing.T) {
	w, env, out := wfStarted(t)
	w.t3Err = wfExit(1)
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step precision-off (window)") || !strings.Contains(err.Error(), "could not tell whether a T3 turn is running") || !strings.Contains(err.Error(), "homelab maintenance end") {
		t.Fatalf("end: %v", err)
	}
	wfNone(t, w.log, "node systemctl poweroff")
	if w.plug != "on" || w.closing == nil {
		t.Fatalf("plug %s closing %v", w.plug, w.closing)
	}
	w.t3Err = nil
	out.Reset()
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("second end: %v\n%s", err, wfDump(w.log))
	}
	if w.plug != "off" || w.closing != nil || !strings.HasSuffix(out.String(), "The Precision is off.\n") {
		t.Fatalf("plug %s closing %v output:\n%s", w.plug, w.closing, out.String())
	}
}

// A missing t3-active-threads (the wrapper's exit 127) means no T3 there.
func TestMaintenanceEnd_T3NotInstalledPowersOff(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.t3Err = wfExit(mtT3NotInstalled)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	if w.plug != "off" {
		t.Fatalf("plug %s", w.plug)
	}
}

// wfExit is a failed command's error with its exit code, as
// *exec.ExitError carries it.
type wfExit int

func (e wfExit) Error() string { return fmt.Sprintf("exit status %d", int(e)) }
func (e wfExit) ExitCode() int { return int(e) }

type prStubNode struct {
	out  string
	err  error
	argv []string
}

func (n *prStubNode) Run(_ context.Context, argv ...string) (string, error) {
	n.argv = argv
	return n.out, n.err
}

func TestMtT3Turns(t *testing.T) {
	// The real ssh runner wraps *exec.ExitError with %w.
	exitErr := func(code int) error {
		err := exec.Command("sh", "-c", fmt.Sprintf("exit %d", code)).Run()
		return fmt.Errorf("ssh wizard@192.168.8.20 sh -c ...: %w: ", err)
	}
	cases := []struct {
		name    string
		user    string
		node    prStubNode
		want    []string
		wantErr bool
	}{
		{name: "turns", user: "wizard-agent", node: prStubNode{out: "thread-a\n\nthread-b\n"}, want: []string{"thread-a", "thread-b"}},
		{name: "none", user: "wizard-agent", node: prStubNode{}},
		{name: "unreachable", user: "wizard-agent", node: prStubNode{err: &mtNodeUnreachable{exitErr(255)}}},
		{name: "not installed", user: "wizard-agent", node: prStubNode{err: exitErr(127)}},
		{name: "read error", user: "wizard-agent", node: prStubNode{err: exitErr(1)}, wantErr: true},
		{name: "ssh other failure", user: "wizard-agent", node: prStubNode{err: errors.New("context deadline exceeded")}, wantErr: true},
		{name: "no agent user", user: "", node: prStubNode{out: "thread-a\n"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, err := mtT3Turns(context.Background(), &c.node, c.user)
			if (err != nil) != c.wantErr || !slices.Equal(got, c.want) {
				t.Fatalf("got %v, %v; want %v, error %t", got, err, c.want, c.wantErr)
			}
			if c.user != "" && c.node.argv[len(c.node.argv)-1] != c.user {
				t.Fatalf("argv %q does not pass the user", c.node.argv)
			}
		})
	}
}

// The wrapper's own exit codes: 127 only when the tool is missing, 1 for
// any failure of the tool, the tool's output otherwise.
func TestMtT3TurnsArgvWrapper(t *testing.T) {
	dir := t.TempDir()
	run := func(tool string) (string, int) {
		argv := mtT3TurnsArgv("wizard-agent")
		argv[2] = strings.ReplaceAll(argv[2], mtT3ActiveThreads, tool)
		out, err := exec.Command(argv[0], argv[1:]...).Output()
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return string(out), exit.ExitCode()
		}
		if err != nil {
			t.Fatal(err)
		}
		return string(out), 0
	}
	if _, code := run(dir + "/missing"); code != mtT3NotInstalled {
		t.Fatalf("missing tool: exit %d", code)
	}
	write := func(name, body string) string {
		p := dir + "/" + name
		if err := os.WriteFile(p, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
		return p
	}
	if _, code := run(write("fails127", "exit 127\n")); code != 1 {
		t.Fatalf("a tool failing with 127 must read as a failure: exit %d", code)
	}
	if out, code := run(write("lists", `echo "thread-for-$1"`+"\n")); code != 0 || out != "thread-for-wizard-agent\n" {
		t.Fatalf("exit %d out %q", code, out)
	}
}

// ---- homelab precision off ---------------------------------------------------

func prWorld(t *testing.T) (*wfWorld, prEnv, *bytes.Buffer) {
	w := newWfWorld(t)
	w.plug, w.nodeUp, w.joined = "on", true, true
	var out bytes.Buffer
	return w, prEnv{Win: w.env(&out)}, &out
}

func TestPrecisionOff_Refuses(t *testing.T) {
	cases := []struct {
		name string
		edit func(*wfWorld)
		want string
	}{
		{"window open", func(w *wfWorld) { w.markerState.VaultActive = true }, "maintenance window or Drill batch is open"},
		{"kv marker alone", func(w *wfWorld) { w.markerState.KVActive = true }, "maintenance window or Drill batch is open"},
		{"closing note", func(w *wfWorld) { w.closing = &mtWindow{} }, "run `homelab maintenance end`"},
		{"turns running", func(w *wfWorld) { w.t3Turns = []string{"thread-a", "thread-b"} }, "T3 turns are running on the Precision (thread-a, thread-b)"},
		{"list error", func(w *wfWorld) { w.t3Err = wfExit(1) }, "could not tell whether a T3 turn is running"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			w, env, _ := prWorld(t)
			c.edit(w)
			err := prOff(context.Background(), env)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err %v, want %q", err, c.want)
			}
			wfNone(t, w.log, "node systemctl poweroff")
			wfNone(t, w.log, "ha switch.turn_off")
			if w.plug != "on" {
				t.Fatalf("plug %s", w.plug)
			}
		})
	}
}

func TestPrecisionOff_ShutsDownThenPlugOff(t *testing.T) {
	w, env, out := prWorld(t)
	w.plugLag = 2
	if err := prOff(context.Background(), env); err != nil {
		t.Fatalf("off: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.all, "node sh -c", "node systemctl poweroff", "ha switch.turn_off switch.precision")
	if w.plug != "off" || w.nodeUp || !strings.HasSuffix(out.String(), "The Precision is off.\n") {
		t.Fatalf("plug %s up %t output:\n%s", w.plug, w.nodeUp, out.String())
	}
	// Idempotent: a second run finds the plug off.
	w.log = nil
	out.Reset()
	if err := prOff(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if len(w.log) != 0 || !strings.Contains(out.String(), "already off") {
		t.Fatalf("writes %v output:\n%s", w.log, out.String())
	}
}

// ---- homelab precision on ----------------------------------------------------

func prT3Fake(w *wfWorld, failFirst int, calls *int) mtPublicGet {
	return func(_ context.Context, u string) (int, string, error) {
		*calls++
		if u != "https://t3-precision.example/.well-known/t3/environment" {
			w.t.Fatalf("GET %s", u)
		}
		if !w.nodeUp || *calls <= failFirst {
			return 0, "", errors.New("connection refused")
		}
		return 200, `{"environmentId":"env-1","label":"Precision"}`, nil
	}
}

func TestPrecisionOn_WakesAndWaitsForT3(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	calls := 0
	env := prEnv{Win: w.env(&out), T3: prT3Fake(w, 3, &calls)}
	if err := prOn(context.Background(), env); err != nil {
		t.Fatalf("on: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.log, "ha switch.turn_on switch.precision")
	if w.plug != "on" || calls < 4 || !strings.Contains(out.String(), "The Precision is on") {
		t.Fatalf("plug %s, %d T3 calls, output:\n%s", w.plug, calls, out.String())
	}
	// Idempotent: on again only confirms.
	w.log = nil
	out.Reset()
	if err := prOn(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if len(w.log) != 0 || strings.Count(out.String(), "already done") != 2 {
		t.Fatalf("writes %v output:\n%s", w.log, out.String())
	}
}

func TestPrecisionOn_T3NeverAnswers(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := prEnv{Win: w.env(&out), T3: func(context.Context, string) (int, string, error) { return 502, "bad gateway", nil }}
	err := prOn(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step t3") || !strings.Contains(err.Error(), "answered 502") {
		t.Fatalf("on: %v", err)
	}
}
