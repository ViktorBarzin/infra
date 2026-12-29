package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// fakeVM300 stands in for session.ps1 over SSH, Vault, the RDP client and the
// systemd unit, so the vm300 verbs run with no VM.
type fakeVM300 struct {
	t        *testing.T
	sent     []string            // session.ps1 command lines, in order
	answers  map[string][]string // verb (first word) -> answers, the last one repeats
	who      []vm300Who          // answers to `who`, the last one repeats
	rdp      []string            // host|user|password|sha256 of each RDP start
	rdpEnded bool                // the RDP client exits by itself
	stopped  int                 // RDP connections stopped (disconnected)
	units    map[string]bool     // active systemd units
	started  [][]string          // systemd-run argument lists
}

func newFakeVM300(t *testing.T) *fakeVM300 {
	f := &fakeVM300{t: t, answers: map[string][]string{}, units: map[string]bool{}}
	saved := []any{vm300Session, vm300Password, vm300StartRDP, vm300UnitActive, vm300StartUnit, vm300StopUnit}
	savedMachines := vm300Machines
	// The live table has only the Windows Server machine; a Windows 10 one is
	// added so the one-desktop behaviour (kept for the rollback) stays tested.
	vm300Machines = map[string]vm300Machine{vm301: savedMachines[vm301], win10: {name: "VM 300", host: win10}}
	t.Cleanup(func() {
		vm300Machines = savedMachines
		vm300Session = saved[0].(func(vm300Machine, string) (string, error))
		vm300Password = saved[1].(func(string) (string, error))
		vm300StartRDP = saved[2].(func(string, string, string, string) (vm300Conn, error))
		vm300UnitActive = saved[3].(func(string) bool)
		vm300StartUnit = saved[4].(func(string, []string) error)
		vm300StopUnit = saved[5].(func(string) error)
	})
	vm300Session = func(m vm300Machine, line string) (string, error) {
		f.sent = append(f.sent, m.host+" "+line)
		verb := strings.Fields(line)[0]
		if verb == "who" {
			if len(f.who) == 0 {
				t.Fatalf("unexpected who: %s", line)
			}
			w := f.who[0]
			if len(f.who) > 1 {
				f.who = f.who[1:]
			}
			return vm300WhoJSON(w), nil
		}
		a := f.answers[verb]
		if len(a) == 0 {
			t.Fatalf("unexpected session.ps1 %s", line)
		}
		out := a[0]
		if len(a) > 1 {
			f.answers[verb] = a[1:]
		}
		return out, nil
	}
	vm300Password = func(path string) (string, error) { return "pw-for-" + path, nil }
	vm300StartRDP = func(host, user, password, sha string) (vm300Conn, error) {
		f.rdp = append(f.rdp, strings.Join([]string{host, user, password, sha}, "|"))
		return &fakeConn{f: f}, nil
	}
	vm300UnitActive = func(unit string) bool { return f.units[unit] }
	vm300StartUnit = func(unit string, args []string) error {
		f.units[unit] = true
		f.started = append(f.started, append([]string{unit}, args...))
		return nil
	}
	vm300StopUnit = func(unit string) error { f.units[unit] = false; return nil }
	return f
}

type fakeConn struct{ f *fakeVM300 }

func (c *fakeConn) ended() bool { return c.f.rdpEnded }
func (c *fakeConn) stop()       { c.f.stopped++ }

const (
	vm301 = "192.168.1.230"
	win10 = "10.0.10.99" // a Windows 10 machine in the fake's table only
)

func vm300WhoJSON(w vm300Who) string {
	b, err := json.Marshal(w)
	if err != nil {
		panic(err)
	}
	return string(b)
}

func activeFromDevvm(id int) vm300Who {
	return vm300Who{User: "valia", Session: id, State: "Active", Client: vm300DevvmIP, Desktop: true, RDPSHA256: "abc123"}
}

func disconnected(id int) vm300Who {
	return vm300Who{User: "valia", Session: id, State: "Disc", RDPSHA256: "abc123"}
}

func TestVM300MachinesAreConfiguredPerHost(t *testing.T) {
	m, err := vm300MachineFor("")
	if err != nil || m.host != vm301 || !m.ownDesktops || m.name != "VM 301" {
		t.Errorf("default = %+v, %v; want VM 301 at 192.168.1.230 with a desktop per session", m, err)
	}
	if _, err := vm300MachineFor("10.0.10.100"); err == nil || !strings.Contains(err.Error(), "192.168.1.230") {
		t.Errorf("VM 301's old address must be refused, naming the known ones; err = %v", err)
	}
}

func TestVM300ScreenRefusesAOneDesktopMachine(t *testing.T) {
	f := newFakeVM300(t)
	err := vm300ScreenCmd([]string{"valia", "--host", win10})
	if err == nil || !strings.Contains(err.Error(), "console.ps1 take") {
		t.Errorf("err = %v; want a pointer to console.ps1 take", err)
	}
	if len(f.sent) > 0 || len(f.started) > 0 {
		t.Errorf("touched the VM: sent %v, started %v", f.sent, f.started)
	}
}

func TestVM300ScreenPlan(t *testing.T) {
	cases := []struct {
		name    string
		w       vm300Who
		connect bool
		refuse  string
	}{
		{"not signed in: connecting signs her in", vm300Who{User: "valia"}, true, ""},
		{"disconnected", vm300Who{User: "valia", Session: 3, State: "Disc"}, true, ""},
		{"already connected from the devvm", activeFromDevvm(3), false, ""},
		{"a person on their RDP client", vm300Who{User: "valia", Session: 3, State: "Active", Client: "192.168.1.50", Idle: 2, Busy: true}, false, "192.168.1.50"},
		{"a person on the console", vm300Who{User: "emo", Session: 2, State: "Active", Console: true, Idle: 4, Busy: true}, false, "the console"},
		{"an idle client: its desktop is there", vm300Who{User: "valia", Session: 3, State: "Active", Client: "192.168.1.50", Idle: 90}, false, ""},
		{"wizard autologged on the console", vm300Who{User: "wizard", Session: 1, State: "Active", Console: true}, false, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			connect, _, err := vm300ScreenPlan(c.w)
			if connect != c.connect {
				t.Errorf("connect = %v, want %v", connect, c.connect)
			}
			if c.refuse == "" && err != nil {
				t.Errorf("err = %v, want none", err)
			}
			if c.refuse != "" && (err == nil || !strings.Contains(err.Error(), c.refuse) || !strings.Contains(err.Error(), "refused")) {
				t.Errorf("err = %v, want a refusal naming %q", err, c.refuse)
			}
		})
	}
}

func TestVM300ScreenConnectsThroughAUserUnit(t *testing.T) {
	f := newFakeVM300(t)
	f.who = []vm300Who{disconnected(3), activeFromDevvm(3)}
	if err := vm300ScreenCmd([]string{"valia", "--host", vm301}); err != nil {
		t.Fatal(err)
	}
	if len(f.started) != 1 {
		t.Fatalf("started %v, want one unit", f.started)
	}
	got := strings.Join(f.started[0], " ")
	if !strings.HasPrefix(got, "homelab-vm300-screen-valia-192-168-1-230 ") || !strings.Contains(got, "vm300 screen valia --hold --host 192.168.1.230") {
		t.Errorf("unit = %q", got)
	}
	if strings.Contains(got, "pw-for") {
		t.Errorf("the password reached the unit's command line: %q", got)
	}
}

func TestVM300ScreenStartsNothingForAConnectedSession(t *testing.T) {
	t.Run("already connected from the devvm", func(t *testing.T) {
		f := newFakeVM300(t)
		f.who = []vm300Who{activeFromDevvm(3)}
		if err := vm300ScreenCmd([]string{"valia", "--host", vm301}); err != nil {
			t.Fatal(err)
		}
		if len(f.started) > 0 {
			t.Errorf("started %v", f.started)
		}
	})
	t.Run("a person holds it", func(t *testing.T) {
		f := newFakeVM300(t)
		f.who = []vm300Who{{User: "valia", Session: 3, State: "Active", Client: "192.168.1.50", Idle: 1, Busy: true}}
		if err := vm300ScreenCmd([]string{"valia", "--host", vm301}); err == nil {
			t.Error("want a refusal")
		}
		if len(f.started) > 0 {
			t.Errorf("started %v", f.started)
		}
	})
}

func TestVM300LastUse(t *testing.T) {
	prev := time.Date(2026, 12, 29, 14, 0, 0, 0, time.UTC)
	now := prev.Add(10 * time.Minute)
	cases := []struct {
		name string
		w    vm300Who
		want time.Time
	}{
		{"a lock held now", vm300Who{Locked: true}, now},
		{"a release since", vm300Who{Used: "2026-12-29T14:05:00.1234567Z"}, prev.Add(5*time.Minute + 123456700)},
		{"nothing since", vm300Who{Used: "2026-12-29T13:00:00.0000000Z"}, prev},
		{"never used", vm300Who{}, prev},
	}
	for _, c := range cases {
		if got := vm300LastUse(c.w, prev, now); !got.Equal(c.want) {
			t.Errorf("%s: %v, want %v", c.name, got, c.want)
		}
	}
}

// The held connection ends after idle with no screen use, not before.
func TestVM300HoldDisconnectsWhenIdle(t *testing.T) {
	f := newFakeVM300(t)
	locked := activeFromDevvm(3)
	locked.Locked = true
	f.who = []vm300Who{disconnected(3), activeFromDevvm(3), locked, locked, activeFromDevvm(3)}
	m, _ := vm300MachineFor(vm301)
	clock := time.Date(2026, 12, 29, 14, 0, 0, 0, time.UTC)
	polls := 0
	now := func() time.Time { return clock }
	sleep := func(d time.Duration) { clock = clock.Add(d); polls++ }
	var log bytes.Buffer
	if err := vm300Hold(m, vm300Accounts["valia"], 30*time.Minute, &log, now, sleep); err != nil {
		t.Fatal(err)
	}
	if len(f.rdp) != 1 || f.rdp[0] != "192.168.1.230|Valia|pw-for-secret/vm300-windows-valia|abc123" {
		t.Errorf("rdp = %v", f.rdp)
	}
	if f.stopped != 1 {
		t.Errorf("stopped %d connections, want 1", f.stopped)
	}
	// Polls 2 and 3 saw a lock, so 30 minutes run from poll 3.
	if want := 3 + int(30*time.Minute/vm300HoldPoll); polls != want {
		t.Errorf("%d polls before the disconnect, want %d", polls, want)
	}
}

func TestVM300HoldEndsWhenTheClientIsThrownOff(t *testing.T) {
	f := newFakeVM300(t)
	f.who = []vm300Who{disconnected(3)}
	f.rdpEnded = true
	m, _ := vm300MachineFor(vm301)
	var log bytes.Buffer
	err := vm300Hold(m, vm300Accounts["valia"], 30*time.Minute, &log, time.Now, func(time.Duration) {})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(log.String(), "ended") {
		t.Errorf("log = %q", log.String())
	}
}

func TestVM300RDPArgs(t *testing.T) {
	args, err := vm300RDPArgs(vm301, "Valia", "abc123")
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Join(args, " ")
	for _, want := range []string{"-a", "xfreerdp3", "/v:192.168.1.230", "/u:Valia", "/from-stdin:force", "/cert:fingerprint:sha256:abc123"} {
		if !strings.Contains(got, want) {
			t.Errorf("args lack %q: %s", want, got)
		}
	}
	if _, err := vm300RDPArgs(vm301, "Valia", ""); err == nil {
		t.Error("connecting without the certificate's fingerprint must be refused")
	}
}

func TestVM300SigninOnOwnDesktopsSignsInOverRDP(t *testing.T) {
	f := newFakeVM300(t)
	f.answers["signin"] = []string{"signed-out"}
	f.who = []vm300Who{{User: "emo", RDPSHA256: "abc123"}, {User: "emo"}, {User: "emo", Session: 4, State: "Active", Client: vm300DevvmIP, Desktop: true}}
	m, _ := vm300MachineFor(vm301)
	var stderr bytes.Buffer
	ready := func() bool { return true }
	if err := vm300SignInOn(m, ready, &stderr, time.Now, func(time.Duration) {}); err != nil {
		t.Fatal(err)
	}
	if len(f.rdp) != 1 || !strings.HasPrefix(f.rdp[0], "192.168.1.230|Emo|pw-for-secret/emo/vm300-windows-emo|") {
		t.Errorf("rdp = %v", f.rdp)
	}
	if f.stopped != 1 {
		t.Errorf("the sign-in connection was not disconnected (stopped %d)", f.stopped)
	}
	if f.sent[0] != "192.168.1.230 signin" {
		t.Errorf("first call %q, want signin, which records a use", f.sent[0])
	}
}

func TestVM300SigninOnWindows10StartsSecondSignin(t *testing.T) {
	f := newFakeVM300(t)
	f.answers["signin"] = []string{"signing-in"}
	m, _ := vm300MachineFor(win10)
	n := 0
	ready := func() bool { n++; return n > 2 }
	var stderr bytes.Buffer
	if err := vm300SignInOn(m, ready, &stderr, time.Now, func(time.Duration) {}); err != nil {
		t.Fatal(err)
	}
	if len(f.rdp) > 0 {
		t.Errorf("Windows 10 refuses a second RDP user; rdp = %v", f.rdp)
	}
}
