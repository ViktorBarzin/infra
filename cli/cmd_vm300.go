package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// `homelab vm300 signin|status|signout|screen` manages Windows sessions on the
// shared Windows VM (docs/architecture/t3-windows.md). Emo's session is signed
// in on demand (specs/003-viber host.signin-on-demand, host.idle-signout).
// Each verb asks scripts/vm300/session.ps1 on the VM over SSH. wizard's devvm
// key may run anything there; emo's key is a forced command to that script,
// which takes the verb from the end of the command line, so both send the same
// line.
//
// Two kinds of Windows answer these verbs. VM 300 (Windows 10) shows one
// desktop: Emo is signed in by its second-signin task, and agents share the
// screen through console.ps1. VM 301 (Windows Server with RD Session Host)
// gives each session its own desktop: signin signs Emo in over RDP from the
// devvm, and `screen` keeps any user's session connected so an agent can
// drive it next to other sessions.

const (
	vm300DefaultHost = "192.168.1.230"
	vm300DevvmIP     = "10.0.10.10" // what the VM sees for every connection from the devvm
	vm300SessionCmd  = `& 'C:\ProgramData\second-signin\session.ps1' `
	vm300IdleDefault = 30 * time.Minute
)

// vm300Machine is one Windows machine the vm300 verbs act on.
type vm300Machine struct {
	name        string // for messages
	host        string
	ownDesktops bool // Windows Server with RD Session Host: a desktop per session
}

// vm300Machines is configuration, not detection: which Windows answers at each
// address. VM 301 (Windows Server) took over 192.168.1.230 from VM 300
// (Windows 10) on 2026-12-29 (docs/plans/2026-12-26-vm300-to-server-2025.md).
// The one-desktop behaviour stays for the plan's Rollback, which gives the
// address back to VM 300: its row then reads {"VM 300", "192.168.1.230", false}.
var vm300Machines = map[string]vm300Machine{
	"192.168.1.230": {name: "VM 301", host: "192.168.1.230", ownDesktops: true},
}

func vm300MachineFor(host string) (vm300Machine, error) {
	if host == "" {
		host = vm300DefaultHost
	}
	if m, ok := vm300Machines[host]; ok {
		return m, nil
	}
	known := make([]string, 0, len(vm300Machines))
	for h, m := range vm300Machines {
		known = append(known, h+" ("+m.name+")")
	}
	sort.Strings(known)
	return vm300Machine{}, fmt.Errorf("unknown --host %s; known: %s", host, strings.Join(known, ", "))
}

// vm300Account is a Windows account and the Vault path of its password, as in
// playbooks/vm300.yml vm300_accounts.
type vm300Account struct {
	win   string
	vault string
}

var vm300Accounts = map[string]vm300Account{
	"wizard": {win: "wizard", vault: "secret/vm300-windows"},
	"emo":    {win: "Emo", vault: "secret/emo/vm300-windows-emo"},
	"valia":  {win: "Valia", vault: "secret/vm300-windows-valia"},
}

var (
	vm300SigninPoll  = 10 * time.Second
	vm300SigninLimit = 10 * time.Minute
	vm300RDPSignin   = 5 * time.Minute // an RDP logon until the desktop is up
	vm300ConnectWait = 3 * time.Minute // `screen` until the session is connected
	vm300HoldPoll    = time.Minute
)

// vm300Session runs one session.ps1 command line on the machine and returns
// its output. Tests replace it.
var vm300Session = func(m vm300Machine, line string) (string, error) {
	args := []string{"-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
		"-o", "StrictHostKeyChecking=accept-new"}
	if h, err := os.UserHomeDir(); err == nil {
		args = append(args, "-o", "IdentitiesOnly=yes", "-i", filepath.Join(h, ".ssh", "id_ed25519"))
	}
	args = append(args, "wizard@"+m.host, vm300SessionCmd+line)
	cmd := exec.Command("ssh", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("ssh to %s: %w: %s", m.name, err, strings.TrimSpace(stderr.String()))
	}
	return strings.TrimSpace(string(out)), nil
}

// vm300Dial reports whether a TCP port answers. Tests replace it.
var vm300Dial = func(addr string) bool {
	c, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

// vm300Password reads an account's Windows password from Vault. Tests replace it.
var vm300Password = func(path string) (string, error) {
	out, err := exec.Command("vault", vaultKVGetFieldArgs(path, "password")...).Output()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(out)), nil
}

func vm300Commands() []Command {
	return []Command{
		{Path: []string{"vm300", "signin"}, Tier: TierWrite,
			Summary: "sign Emo in on VM 300 (his Viber relay, Windows T3, Windows-MCP and iVMS start with it) and wait until he is; signs him out after 4 idle hours [--host <addr>]", Run: vm300SigninCmd},
		{Path: []string{"vm300", "status"}, Tier: TierRead,
			Summary: "is Emo signed in on VM 300, and when his session was last used [--host <addr>]", Run: vm300StatusCmd},
		{Path: []string{"vm300", "signout"}, Tier: TierWrite,
			Summary: "sign Emo out of VM 300 now (closes his Viber, relay, Windows T3, Windows-MCP and iVMS) [--host <addr>]", Run: vm300SignoutCmd},
		{Path: []string{"vm300", "screen"}, Tier: TierWrite,
			Summary: "Windows Server only: keep <wizard|emo|valia>'s session connected from the devvm (headless RDP) so an agent can drive its desktop next to other sessions; refuses a session a person is connected to; disconnects after 30 minutes with no screen use, or with --off [--idle 30m] [--host <addr>]", Run: vm300ScreenCmd},
	}
}

// vm300Opts are a vm300 verb's arguments: --host on every verb, the rest on screen.
type vm300Opts struct {
	host      string
	off, hold bool
	idle      time.Duration
	args      []string
}

func vm300ParseOpts(verb string, args []string, screen bool) (vm300Opts, error) {
	o := vm300Opts{idle: vm300IdleDefault}
	usage := "usage: homelab vm300 " + verb + " [--host <addr>]"
	if screen {
		usage = "usage: homelab vm300 screen <wizard|emo|valia> [--off] [--idle 30m] [--host <addr>]"
	}
	value := func(i *int, name string) (string, error) {
		a := args[*i]
		if v, ok := strings.CutPrefix(a, name+"="); ok {
			return v, nil
		}
		if *i+1 >= len(args) {
			return "", errors.New(usage)
		}
		*i++
		return args[*i], nil
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		var err error
		switch {
		case a == "--host" || strings.HasPrefix(a, "--host="):
			o.host, err = value(&i, "--host")
		case screen && a == "--off":
			o.off = true
		case screen && a == "--hold": // the unit's own process, started by screen
			o.hold = true
		case screen && (a == "--idle" || strings.HasPrefix(a, "--idle=")):
			var v string
			if v, err = value(&i, "--idle"); err == nil {
				o.idle, err = time.ParseDuration(v)
			}
		case strings.HasPrefix(a, "-"):
			err = errors.New(usage)
		default:
			o.args = append(o.args, a)
		}
		if err != nil {
			return o, err
		}
	}
	want := 0
	if screen {
		want = 1
	}
	if len(o.args) != want {
		return o, errors.New(usage)
	}
	return o, nil
}

func vm300StatusCmd(args []string) error {
	o, err := vm300ParseOpts("status", args, false)
	if err != nil {
		return err
	}
	m, err := vm300MachineFor(o.host)
	if err != nil {
		return err
	}
	out, err := vm300Session(m, "status")
	if err != nil {
		return err
	}
	fmt.Println(out)
	return nil
}

func vm300SignoutCmd(args []string) error {
	o, err := vm300ParseOpts("signout", args, false)
	if err != nil {
		return err
	}
	m, err := vm300MachineFor(o.host)
	if err != nil {
		return err
	}
	out, err := vm300Session(m, "signout")
	if err != nil {
		return err
	}
	fmt.Println(out)
	return nil
}

func vm300SigninCmd(args []string) error {
	o, err := vm300ParseOpts("signin", args, false)
	if err != nil {
		return err
	}
	m, err := vm300MachineFor(o.host)
	if err != nil {
		return err
	}
	ready := func() bool {
		out, err := vm300Session(m, "status")
		return err == nil && strings.HasPrefix(out, "signed-in")
	}
	if err := vm300SignInOn(m, ready, os.Stderr, time.Now, time.Sleep); err != nil {
		return err
	}
	fmt.Println("signed-in")
	return nil
}

// vm300SignIn signs Emo in on the default machine and polls ready until it
// says yes or vm300SigninLimit passes. `message --via viber` calls it.
func vm300SignIn(ready func() bool, stderr io.Writer, now func() time.Time, sleep func(time.Duration)) error {
	m, err := vm300MachineFor("")
	if err != nil {
		return err
	}
	return vm300SignInOn(m, ready, stderr, now, sleep)
}

// vm300SignInOn asks the machine to sign Emo in, then polls ready. It returns
// at once when he is already signed in and ready. session.ps1 signin records a
// use either way, which restarts his idle clock. On Windows 10 it starts the
// second-signin task; on Windows Server it answers signed-out and the devvm
// signs him in over RDP.
func vm300SignInOn(m vm300Machine, ready func() bool, stderr io.Writer, now func() time.Time, sleep func(time.Duration)) error {
	out, err := vm300Session(m, "signin")
	if err != nil {
		return err
	}
	if out == "signed-in" && ready() {
		return nil
	}
	switch {
	case out == "signed-in" || (out == "signing-in" && !m.ownDesktops):
		fmt.Fprintf(stderr, "signing Emo in on %s; this takes 1 to 5 minutes\n", m.name)
	case out == "signed-out" && m.ownDesktops:
		fmt.Fprintf(stderr, "signing Emo in on %s over RDP; this takes 1 to 5 minutes\n", m.name)
		if err := vm300SignInOverRDP(m, vm300Accounts["emo"], now, sleep); err != nil {
			return err
		}
	default:
		return fmt.Errorf("%s answered %q to signin", m.name, out)
	}
	deadline := now().Add(vm300SigninLimit)
	for !ready() {
		if !now().Before(deadline) {
			if m.ownDesktops {
				return fmt.Errorf("Emo is still not ready on %s after 10 minutes; see homelab vm300 status --host %s", m.name, m.host)
			}
			return errors.New("Emo is still not ready on VM 300 after 10 minutes; see C:\\ProgramData\\second-signin\\signin.log")
		}
		sleep(vm300SigninPoll)
	}
	return nil
}

// vm300SignInOverRDP connects as the account until its desktop is up, then
// disconnects: the session stays signed in and its logon tasks run on.
func vm300SignInOverRDP(m vm300Machine, a vm300Account, now func() time.Time, sleep func(time.Duration)) error {
	w, err := vm300WhoFor(m, a.win)
	if err != nil {
		return err
	}
	conn, err := vm300Connect(m, a, w.RDPSHA256)
	if err != nil {
		return err
	}
	defer conn.stop()
	deadline := now().Add(vm300RDPSignin)
	for {
		if conn.ended() {
			return fmt.Errorf("the RDP sign-in to %s as %s ended before the desktop was up", m.name, a.win)
		}
		if w, err := vm300WhoFor(m, a.win); err == nil && w.Session != 0 && w.Desktop {
			return nil
		}
		if !now().Before(deadline) {
			return fmt.Errorf("%s's desktop on %s was not up after %s", a.win, m.name, vm300RDPSignin)
		}
		sleep(5 * time.Second)
	}
}
