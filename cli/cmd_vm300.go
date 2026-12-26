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
	"strings"
	"time"
)

// `homelab vm300 signin|status|signout` manages Emo's Windows session on VM 300,
// which is signed in on demand (specs/003-viber host.signin-on-demand,
// host.idle-signout; docs/architecture/t3-windows.md, "Emo's session on demand").
// Each verb is one SSH call to scripts/vm300/session.ps1 on the VM. wizard's
// devvm key may run anything there; emo's key is a forced command to that
// script, which takes the verb from the end of the command line, so both send
// the same line.

const (
	vm300Host       = "192.168.1.230"
	vm300SessionCmd = `& 'C:\ProgramData\second-signin\session.ps1' `
)

var (
	vm300SigninPoll  = 10 * time.Second
	vm300SigninLimit = 10 * time.Minute
)

// vm300Session runs one session.ps1 verb on VM 300 and returns its output.
// Tests replace it.
var vm300Session = func(verb string) (string, error) {
	args := []string{"-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
		"-o", "StrictHostKeyChecking=accept-new"}
	if h, err := os.UserHomeDir(); err == nil {
		args = append(args, "-o", "IdentitiesOnly=yes", "-i", filepath.Join(h, ".ssh", "id_ed25519"))
	}
	args = append(args, "wizard@"+vm300Host, vm300SessionCmd+verb)
	cmd := exec.Command("ssh", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("ssh to VM 300: %w: %s", err, strings.TrimSpace(stderr.String()))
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

func vm300Commands() []Command {
	return []Command{
		{Path: []string{"vm300", "signin"}, Tier: TierWrite,
			Summary: "sign Emo in on VM 300 (his Viber relay, Windows T3, Windows-MCP and iVMS start with it) and wait until he is; signs him out after 4 idle hours", Run: vm300SigninCmd},
		{Path: []string{"vm300", "status"}, Tier: TierRead,
			Summary: "is Emo signed in on VM 300, and when his session was last used", Run: vm300StatusCmd},
		{Path: []string{"vm300", "signout"}, Tier: TierWrite,
			Summary: "sign Emo out of VM 300 now (closes his Viber, relay, Windows T3, Windows-MCP and iVMS)", Run: vm300SignoutCmd},
	}
}

func vm300NoArgs(verb string, args []string) error {
	if len(args) > 0 {
		return fmt.Errorf("usage: homelab vm300 %s", verb)
	}
	return nil
}

func vm300StatusCmd(args []string) error {
	if err := vm300NoArgs("status", args); err != nil {
		return err
	}
	out, err := vm300Session("status")
	if err != nil {
		return err
	}
	fmt.Println(out)
	return nil
}

func vm300SignoutCmd(args []string) error {
	if err := vm300NoArgs("signout", args); err != nil {
		return err
	}
	out, err := vm300Session("signout")
	if err != nil {
		return err
	}
	fmt.Println(out)
	return nil
}

func vm300SigninCmd(args []string) error {
	if err := vm300NoArgs("signin", args); err != nil {
		return err
	}
	ready := func() bool {
		out, err := vm300Session("status")
		return err == nil && strings.HasPrefix(out, "signed-in")
	}
	if err := vm300SignIn(ready, os.Stderr, time.Now, time.Sleep); err != nil {
		return err
	}
	fmt.Println("signed-in")
	return nil
}

// vm300SignIn asks the VM to sign Emo in, then polls ready until it says yes or
// vm300SigninLimit passes. It returns at once when he is already signed in.
func vm300SignIn(ready func() bool, stderr io.Writer, now func() time.Time, sleep func(time.Duration)) error {
	out, err := vm300Session("signin")
	if err != nil {
		return err
	}
	if out == "signed-in" && ready() {
		return nil
	}
	if out != "signed-in" && out != "signing-in" {
		return fmt.Errorf("VM 300 answered %q to signin", out)
	}
	fmt.Fprintln(stderr, "signing Emo in on VM 300; this takes 1 to 5 minutes")
	deadline := now().Add(vm300SigninLimit)
	for !ready() {
		if !now().Before(deadline) {
			return errors.New("Emo is still not ready on VM 300 after 10 minutes; see C:\\ProgramData\\second-signin\\signin.log")
		}
		sleep(vm300SigninPoll)
	}
	return nil
}
