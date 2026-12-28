package main

import (
	"errors"
	"fmt"
	"io"
	"reflect"
	"strings"
	"testing"
)

func TestRouterParseArgs(t *testing.T) {
	names := func(s []routerSite) []string {
		var out []string
		for _, x := range s {
			out = append(out, x.Name)
		}
		return out
	}
	for _, c := range []struct {
		args    []string
		want    []string
		wantErr string
	}{
		{[]string{"sofia"}, []string{"sofia"}, ""},
		{[]string{"london"}, []string{"london"}, ""},
		{[]string{"all"}, []string{"sofia", "london"}, ""},
		{nil, nil, "usage: homelab router apply <sofia|london|all>"},
		{[]string{"paris"}, nil, `unknown router "paris"`},
		{[]string{"sofia", "london"}, nil, "one argument"},
		// The provision scripts have no dry-run mode, so there is no --check
		// to fake: the flag is refused with the reason.
		{[]string{"sofia", "--check"}, nil, "no dry-run mode"},
		{[]string{"--force", "sofia"}, nil, "unknown flag --force"},
	} {
		got, err := routerParseArgs(c.args)
		if c.wantErr != "" {
			if err == nil || !strings.Contains(err.Error(), c.wantErr) {
				t.Errorf("routerParseArgs(%v) error = %v, want it to contain %q", c.args, err, c.wantErr)
			}
			continue
		}
		if err != nil || !reflect.DeepEqual(names(got), c.want) {
			t.Errorf("routerParseArgs(%v) = %v, %v; want %v", c.args, names(got), err, c.want)
		}
	}
}

// fakeRouter records what routerApply does through its deps.
type fakeRouter struct {
	calls    []string
	outputs  map[string]string // script -> output
	exits    map[string]int    // script -> exit code
	heldBy   map[string]string // label -> another session's claim
	pushes   []string
	out      strings.Builder
	released []string
}

func (f *fakeRouter) deps() routerDeps {
	return routerDeps{
		claim: func(label, purpose string) error {
			f.calls = append(f.calls, "claim "+label)
			if other, ok := f.heldBy[label]; ok {
				return fmt.Errorf("another session holds %s: %s", label, other)
			}
			return nil
		},
		release: func(label string) {
			f.released = append(f.released, label)
		},
		checkout: func() (string, string, func(), error) {
			f.calls = append(f.calls, "checkout")
			return "/tmp/clone", "485c7d187 Merge something", func() { f.calls = append(f.calls, "cleanup") }, nil
		},
		run: func(dir, script string, out io.Writer) (int, error) {
			f.calls = append(f.calls, "run "+dir+" "+script)
			io.WriteString(out, f.outputs[script])
			return f.exits[script], nil
		},
		push: func(host string, status int) error {
			f.pushes = append(f.pushes, fmt.Sprintf("%s=%d", host, status))
			return nil
		},
		out: &f.out,
	}
}

const sofiaOut = `changed: installed /usr/bin/site-agent
changed: site-agent restarted
he6: up
WARNING wifi: 2.4 GHz is on channel '1'; set channel 11 in GL's Wi-Fi page
forwards: 22 in GL's Port Forwarding page
`

func TestRouterApplyRunsBothFromOneCloneAndReportsChanges(t *testing.T) {
	f := &fakeRouter{
		outputs: map[string]string{
			"scripts/sofia-flint/provision.sh":  sofiaOut,
			"scripts/london-flint/provision.sh": "exporter packages present\n",
		},
	}
	sites, _ := routerParseArgs([]string{"all"})
	if err := routerApply(sites, f.deps()); err != nil {
		t.Fatalf("routerApply: %v", err)
	}
	wantCalls := []string{
		"claim host:flint-sofia",
		"claim host:flint-london",
		"checkout",
		"run /tmp/clone scripts/sofia-flint/provision.sh",
		"run /tmp/clone scripts/london-flint/provision.sh",
		"cleanup",
	}
	if !reflect.DeepEqual(f.calls, wantCalls) {
		t.Errorf("calls = %q\nwant %q", f.calls, wantCalls)
	}
	if want := []string{"flint-sofia=0", "flint-london=0"}; !reflect.DeepEqual(f.pushes, want) {
		t.Errorf("pushes = %v, want %v", f.pushes, want)
	}
	if want := []string{"host:flint-sofia", "host:flint-london"}; !reflect.DeepEqual(f.released, want) {
		t.Errorf("released = %v, want %v", f.released, want)
	}
	out := f.out.String()
	// The summary at the end repeats what changed and what warned, so it is
	// not lost in the checks the scripts print.
	summary := out[strings.LastIndex(out, "infra master 485c7d187"):]
	for _, want := range []string{
		"sofia: exit 0, 2 changed, 1 warning",
		"  changed: installed /usr/bin/site-agent",
		"  changed: site-agent restarted",
		"  WARNING wifi: 2.4 GHz is on channel '1'",
		"london: exit 0, nothing changed, 0 warnings",
	} {
		if !strings.Contains(summary, want) {
			t.Errorf("summary lacks %q:\n%s", want, summary)
		}
	}
	if strings.Contains(summary, "he6: up") {
		t.Errorf("summary repeats a plain check line:\n%s", summary)
	}
}

func TestRouterApplyGoesOnAfterAFailureAndFails(t *testing.T) {
	f := &fakeRouter{
		outputs: map[string]string{"scripts/sofia-flint/provision.sh": "ssh: connect to host 192.168.1.1 port 22: No route to host\n"},
		exits:   map[string]int{"scripts/sofia-flint/provision.sh": 255},
	}
	sites, _ := routerParseArgs([]string{"all"})
	err := routerApply(sites, f.deps())
	if err == nil || !strings.Contains(err.Error(), "sofia (exit 255)") {
		t.Fatalf("err = %v, want it to name sofia (exit 255)", err)
	}
	if !containsArg(f.calls, "run /tmp/clone scripts/london-flint/provision.sh") {
		t.Errorf("london did not run after sofia failed: %q", f.calls)
	}
	if want := []string{"flint-sofia=255", "flint-london=0"}; !reflect.DeepEqual(f.pushes, want) {
		t.Errorf("pushes = %v, want %v", f.pushes, want)
	}
}

// A run that found another provision run's lock on the router applied
// nothing, so it is a failure and pushes no status.
func TestRouterApplySkippedIsAFailure(t *testing.T) {
	f := &fakeRouter{
		outputs: map[string]string{"scripts/london-flint/provision.sh": "skipped: another provision run holds /tmp/provision.lock on the router\n"},
	}
	sites, _ := routerParseArgs([]string{"london"})
	err := routerApply(sites, f.deps())
	if err == nil || !strings.Contains(err.Error(), "london (skipped") {
		t.Fatalf("err = %v, want london skipped", err)
	}
	if len(f.pushes) != 0 {
		t.Errorf("pushed %v for a skipped run", f.pushes)
	}
}

func TestRouterApplyRefusesAClaimedRouter(t *testing.T) {
	f := &fakeRouter{heldBy: map[string]string{"host:flint-london": "emo@devvm@abc"}}
	sites, _ := routerParseArgs([]string{"all"})
	err := routerApply(sites, f.deps())
	if err == nil || !strings.Contains(err.Error(), "host:flint-london") {
		t.Fatalf("err = %v, want a refusal naming host:flint-london", err)
	}
	for _, c := range f.calls {
		if c == "checkout" || strings.HasPrefix(c, "run ") {
			t.Errorf("ran %q although london is claimed", c)
		}
	}
	// The claim it did get is given back.
	if want := []string{"host:flint-sofia"}; !reflect.DeepEqual(f.released, want) {
		t.Errorf("released = %v, want %v", f.released, want)
	}
}

func TestRouterApplyStopsWhenTheCloneFails(t *testing.T) {
	f := &fakeRouter{}
	d := f.deps()
	d.checkout = func() (string, string, func(), error) { return "", "", nil, errors.New("git clone: no route") }
	sites, _ := routerParseArgs([]string{"sofia"})
	if err := routerApply(sites, d); err == nil || !strings.Contains(err.Error(), "no route") {
		t.Fatalf("err = %v, want the clone error", err)
	}
	if len(f.pushes) != 0 || !reflect.DeepEqual(f.released, []string{"host:flint-sofia"}) {
		t.Errorf("pushes %v released %v", f.pushes, f.released)
	}
}

// The scripts take ROUTER, PVE and SSH_OPTS from the environment. A value
// left in the caller's shell must never point one site's script at another
// router, so the verb drops them.
func TestRouterScriptEnvDropsTargetOverrides(t *testing.T) {
	env := routerScriptEnv([]string{"PATH=/usr/bin", "ROUTER=root@10.3.2.6", "PVE=root@x", "SSH_OPTS=-o X=y", "VAULT_ADDR=https://v", "ROUTERS=keep"})
	want := []string{"PATH=/usr/bin", "VAULT_ADDR=https://v", "ROUTERS=keep"}
	if !reflect.DeepEqual(env, want) {
		t.Errorf("routerScriptEnv = %v, want %v", env, want)
	}
}
