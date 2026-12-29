package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

// `homelab vm300 screen <user>` on a Windows Server machine (VM 301). A
// disconnected Windows session has no input desktop, so an agent cannot see
// or click in it. This keeps the user's session connected through a headless
// RDP client on the devvm (xfreerdp3 under xvfb-run), in a transient systemd
// user unit, so agents can drive several users' desktops at once
// (docs/architecture/t3-windows.md, "The screen"). The unit runs this same
// verb with --hold. It disconnects after --idle with no screen use, measured
// as console.ps1 take and release in that session, or on --off. It never
// connects over another client: that would throw the client off.

// vm300Who is session.ps1 `who <user>`: one Windows user's session.
type vm300Who struct {
	User      string `json:"user"`
	Session   int    `json:"session"` // 0: not signed in
	State     string `json:"state"`   // Active or Disc
	Client    string `json:"client"`  // the connected client's IPv4 address; "" for the console
	Console   bool   `json:"console"`
	Idle      int    `json:"idle"`    // minutes since the client's last input
	Busy      bool   `json:"busy"`    // a person uses it: console.ps1 take waits too
	Desktop   bool   `json:"desktop"` // explorer runs in the session
	Locked    bool   `json:"locked"`  // a screen lock is held for the session
	Used      string `json:"used"`    // the last take or release in the session, RFC 3339
	RDPSHA256 string `json:"rdp_sha256"`
}

func (w vm300Who) active() bool    { return w.Session != 0 && w.State == "Active" }
func (w vm300Who) fromDevvm() bool { return w.active() && !w.Console && w.Client == vm300DevvmIP }

func vm300WhoFor(m vm300Machine, win string) (vm300Who, error) {
	var w vm300Who
	out, err := vm300Session(m, "who "+win)
	if err != nil {
		return w, err
	}
	if err := json.Unmarshal([]byte(out), &w); err != nil {
		return w, fmt.Errorf("%s answered %q to who %s", m.name, out, win)
	}
	return w, nil
}

// vm300ScreenPlan says what screen does with a session: connect a
// disconnected one, and never connect over another client, which would throw
// it off. A session some other client holds has its desktop already, so msg
// says to go ahead, unless a person uses it: then it refuses, as console.ps1
// take in that session would wait.
func vm300ScreenPlan(w vm300Who) (connect bool, msg string, err error) {
	switch {
	case !w.active():
		return true, "", nil
	case w.fromDevvm():
		return false, fmt.Sprintf("%s's session %d is already connected from the devvm", w.User, w.Session), nil
	}
	from := w.Client
	if w.Console {
		from = "the console"
	}
	if w.Busy {
		return false, "", fmt.Errorf("refused: %s is using session %d from %s (input %d min ago). A new connection would throw that client off, "+
			"and console.ps1 take there waits until %s has been idle for 30 minutes", w.User, w.Session, from, w.Idle, w.User)
	}
	return false, fmt.Sprintf("not connecting: %s's session %d is connected from %s (input %d min ago), and a new connection would throw that client off. "+
		"Its desktop is there already: take the screen in it with console.ps1 take", w.User, w.Session, from, w.Idle), nil
}

// vm300LastUse moves the last screen use forward: to now while a lock is held,
// or to the last take or release the VM recorded.
func vm300LastUse(w vm300Who, prev, now time.Time) time.Time {
	if w.Locked {
		return now
	}
	if t, err := time.Parse(time.RFC3339Nano, w.Used); err == nil && t.After(prev) {
		return t
	}
	return prev
}

// vm300Conn is a running headless RDP connection.
type vm300Conn interface {
	ended() bool // the client exited by itself: another client took the session, or the network failed
	stop()       // disconnect; the Windows session stays signed in
}

// vm300RDPArgs is the client's command line, after xvfb-run: -a picks a free
// display and xvfb-run makes an X cookie for it, so other devvm users cannot
// attach to the display. The password comes on stdin, never on the command
// line. The certificate is pinned to the sha256 the VM reported over SSH, so
// a host that is not the VM never gets the password.
func vm300RDPArgs(host, user, sha256 string) ([]string, error) {
	if sha256 == "" {
		return nil, fmt.Errorf("no RDP certificate fingerprint from %s; refusing to send a password unpinned", host)
	}
	return []string{"-a", "-s", "-screen 0 1280x800x24", // xvfb-run adds -nolisten tcp
		"xfreerdp3", "/v:" + host, "/u:" + user, "/from-stdin:force",
		"/cert:fingerprint:sha256:" + strings.ToLower(sha256),
		"/size:1280x800", "-clipboard", "/audio-mode:none", "/log-level:WARN"}, nil
}

type vm300Proc struct {
	cmd  *exec.Cmd
	done chan struct{}
}

func (p *vm300Proc) ended() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

// stop ends xvfb-run, Xvfb and xfreerdp3 together: they share a process group.
func (p *vm300Proc) stop() {
	if p.ended() {
		return
	}
	syscall.Kill(-p.cmd.Process.Pid, syscall.SIGTERM)
	select {
	case <-p.done:
	case <-time.After(10 * time.Second):
		syscall.Kill(-p.cmd.Process.Pid, syscall.SIGKILL)
		<-p.done
	}
}

// vm300StartRDP starts the headless client. Tests replace it.
var vm300StartRDP = func(host, user, password, sha256 string) (vm300Conn, error) {
	args, err := vm300RDPArgs(host, user, sha256)
	if err != nil {
		return nil, err
	}
	cmd := exec.Command("xvfb-run", args...)
	cmd.Stdin = strings.NewReader(password + "\n")
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start xvfb-run xfreerdp3 (freerdp3-x11, playbooks/devvm.yml): %w", err)
	}
	p := &vm300Proc{cmd: cmd, done: make(chan struct{})}
	go func() { cmd.Wait(); close(p.done) }()
	return p, nil
}

func vm300Connect(m vm300Machine, a vm300Account, sha256 string) (vm300Conn, error) {
	pw, err := vm300Password(a.vault)
	if err != nil {
		return nil, fmt.Errorf("read %s's password from %s#password (vault login -method=oidc?): %w", a.win, a.vault, err)
	}
	return vm300StartRDP(m.host, a.win, pw, sha256)
}

func vm300ScreenUnit(m vm300Machine, user string) string {
	return "homelab-vm300-screen-" + user + "-" + strings.ReplaceAll(m.host, ".", "-")
}

// The transient user unit that holds a connection. Tests replace these.
var (
	vm300UnitActive = func(unit string) bool {
		return exec.Command("systemctl", "--user", "is-active", "--quiet", unit).Run() == nil
	}
	vm300StartUnit = func(unit string, args []string) error {
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		run := []string{"--user", "--quiet", "--collect", "--unit=" + unit,
			"--description=homelab vm300 screen (docs/architecture/t3-windows.md)"}
		if v := os.Getenv("VAULT_ADDR"); v != "" {
			run = append(run, "--setenv=VAULT_ADDR="+v)
		}
		run = append(append(run, "--", exe), args...)
		if out, err := exec.Command("systemd-run", run...).CombinedOutput(); err != nil {
			return fmt.Errorf("systemd-run: %w: %s", err, strings.TrimSpace(string(out)))
		}
		return nil
	}
	vm300StopUnit = func(unit string) error {
		if out, err := exec.Command("systemctl", "--user", "stop", unit).CombinedOutput(); err != nil {
			return fmt.Errorf("systemctl --user stop %s: %w: %s", unit, err, strings.TrimSpace(string(out)))
		}
		return nil
	}
)

func vm300ScreenCmd(args []string) error {
	o, err := vm300ParseOpts("screen", args, true)
	if err != nil {
		return err
	}
	m, err := vm300MachineFor(o.host)
	if err != nil {
		return err
	}
	if !m.ownDesktops {
		return fmt.Errorf("%s shows one desktop at a time: take the screen with console.ps1 take in the session instead (homelab how \"drive the windows vm desktop\")", m.name)
	}
	user := strings.ToLower(o.args[0])
	a, ok := vm300Accounts[user]
	if !ok {
		return fmt.Errorf("unknown user %q: wizard, emo or valia", o.args[0])
	}
	unit := vm300ScreenUnit(m, user)
	switch {
	case o.hold:
		return vm300Hold(m, a, o.idle, os.Stderr, time.Now, time.Sleep)
	case o.off:
		return vm300ScreenOff(m, a, unit, time.Sleep)
	}
	w, err := vm300WhoFor(m, a.win)
	if err != nil {
		return err
	}
	connect, msg, err := vm300ScreenPlan(w)
	if err != nil {
		return err
	}
	if !connect {
		fmt.Println(msg)
		return nil
	}
	if !vm300UnitActive(unit) {
		hold := []string{"vm300", "screen", user, "--hold", "--host", m.host, "--idle", o.idle.String()}
		if err := vm300StartUnit(unit, hold); err != nil {
			return err
		}
	}
	deadline := time.Now().Add(vm300ConnectWait)
	for {
		w, err := vm300WhoFor(m, a.win)
		if err == nil && w.fromDevvm() && w.Desktop {
			fmt.Printf("connected: %s's session %d on %s has its desktop, from the devvm. Take the screen in it with console.ps1 take as usual. "+
				"It disconnects after %s with no take or release there, or with homelab vm300 screen %s --off --host %s\n",
				a.win, w.Session, m.name, o.idle, user, m.host)
			return nil
		}
		if !vm300UnitActive(unit) {
			return fmt.Errorf("the connection to %s's session did not come up: journalctl --user-unit=%s -n 30", a.win, unit)
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("%s's session on %s is not connected after %s: journalctl --user-unit=%s -n 30", a.win, m.name, vm300ConnectWait, unit)
		}
		time.Sleep(3 * time.Second)
	}
}

func vm300ScreenOff(m vm300Machine, a vm300Account, unit string, sleep func(time.Duration)) error {
	was := vm300UnitActive(unit)
	if was {
		if err := vm300StopUnit(unit); err != nil {
			return err
		}
	}
	var w vm300Who
	var err error
	for i := 0; i < 5; i++ {
		if w, err = vm300WhoFor(m, a.win); err != nil || !w.fromDevvm() || !was {
			break
		}
		sleep(2 * time.Second)
	}
	if err != nil {
		return err
	}
	switch {
	case !was && w.fromDevvm():
		fmt.Printf("no connection of yours: %s's session %d is connected from the devvm by another user's homelab vm300 screen\n", a.win, w.Session)
	case !was:
		fmt.Printf("no connection of yours to %s's session\n", a.win)
	case w.Session == 0:
		fmt.Printf("disconnected; %s is not signed in\n", a.win)
	default:
		fmt.Printf("disconnected; %s stays signed in (session %d, %s)\n", a.win, w.Session, w.State)
	}
	return nil
}

// vm300Hold is the unit's process: connect, then disconnect after idle with
// no screen use in the session, or end when the client is thrown off.
func vm300Hold(m vm300Machine, a vm300Account, idle time.Duration, log io.Writer, now func() time.Time, sleep func(time.Duration)) error {
	w, err := vm300WhoFor(m, a.win)
	if err != nil {
		return err
	}
	connect, msg, err := vm300ScreenPlan(w) // again: a client may have connected since screen looked
	if err != nil {
		return err
	}
	if !connect {
		fmt.Fprintln(log, msg)
		return nil
	}
	conn, err := vm300Connect(m, a, w.RDPSHA256)
	if err != nil {
		return err
	}
	defer conn.stop()
	last := now()
	for {
		if conn.ended() {
			fmt.Fprintf(log, "the RDP connection to %s's session ended: another client took it, or the network failed\n", a.win)
			return nil
		}
		sleep(vm300HoldPoll)
		w, err := vm300WhoFor(m, a.win)
		if err != nil {
			fmt.Fprintln(log, err) // a missed poll counts as no use
		} else {
			last = vm300LastUse(w, last, now())
		}
		if now().Sub(last) >= idle {
			fmt.Fprintf(log, "no screen use in %s's session for %s: disconnecting\n", a.win, idle)
			return nil
		}
	}
}
