package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Router apply (GLOSSARY.md): the site routers' configuration lives in the
// repo and reaches a router only when a person runs this verb. Until
// 2026-12-28 an hourly Woodpecker pipeline ran the same scripts; in its last
// week it repaired something once, so Viktor moved the runs to the devvm.
// The scripts read secret/viktor and the other router secrets with the
// caller's own Vault token and log in with the caller's own SSH key, so only
// an admin can run it.

func routerCommands() []Command {
	return []Command{
		{Path: []string{"router", "apply"}, Tier: TierWrite,
			Summary: "apply the repo's router config to <sofia|london|all>: runs scripts/<site>-flint/provision.sh from a fresh clone of infra master, prints what changed", Run: routerApplyCmd},
	}
}

// routerSite is one site router and its provision script.
type routerSite struct {
	Name   string // the argument: sofia, london
	Script string // relative to the infra root
	Host   string // the router's hostname: presence label host:<Host>, Pushgateway instance
}

var routerSites = []routerSite{
	{Name: "sofia", Script: "scripts/sofia-flint/provision.sh", Host: "flint-sofia"},
	{Name: "london", Script: "scripts/london-flint/provision.sh", Host: "flint-london"},
}

const routerUsage = "usage: homelab router apply <sofia|london|all>"

func routerParseArgs(args []string) ([]routerSite, error) {
	var name string
	for _, a := range args {
		switch {
		case a == "--check" || a == "--dry-run":
			return nil, fmt.Errorf("%s is not supported: the provision scripts have no dry-run mode, every step checks and repairs in one go. "+
				"To see what a run would change, read `git diff` of scripts/sofia-flint, scripts/london-flint and scripts/site-agent since the last apply\n%s", a, routerUsage)
		case strings.HasPrefix(a, "-"):
			return nil, fmt.Errorf("unknown flag %s\n%s", a, routerUsage)
		case name != "":
			return nil, fmt.Errorf("one argument: sofia, london or all\n%s", routerUsage)
		default:
			name = a
		}
	}
	if name == "" {
		return nil, errors.New(routerUsage)
	}
	if name == "all" {
		return routerSites, nil
	}
	for _, s := range routerSites {
		if s.Name == name {
			return []routerSite{s}, nil
		}
	}
	return nil, fmt.Errorf("unknown router %q\n%s", name, routerUsage)
}

// routerResult is what one script run did, read from its output: each repair
// prints a "changed:" line, each setting a web UI owns that differs or check
// that fails prints a line with WARNING, and a run that found another run's
// lock on the router prints "skipped:" and does nothing.
type routerResult struct {
	Site     routerSite
	Exit     int
	Changed  []string
	Warnings []string
	Skipped  string
}

func routerSummarize(site routerSite, exit int, output string) routerResult {
	r := routerResult{Site: site, Exit: exit}
	for _, line := range strings.Split(output, "\n") {
		switch {
		case strings.HasPrefix(line, "changed:"):
			r.Changed = append(r.Changed, line)
		case strings.HasPrefix(line, "skipped:"):
			r.Skipped = strings.TrimSpace(strings.TrimPrefix(line, "skipped:"))
		case strings.Contains(line, "WARNING"):
			r.Warnings = append(r.Warnings, line)
		}
	}
	return r
}

func (r routerResult) headline() string {
	if r.Skipped != "" {
		return fmt.Sprintf("%s: skipped, %s", r.Site.Name, r.Skipped)
	}
	changed := "nothing changed"
	if n := len(r.Changed); n > 0 {
		changed = fmt.Sprintf("%d changed", n)
	}
	return fmt.Sprintf("%s: exit %d, %s, %d %s", r.Site.Name, r.Exit, changed, len(r.Warnings), plural(len(r.Warnings), "warning"))
}

func plural(n int, word string) string {
	if n == 1 {
		return word
	}
	return word + "s"
}

// routerDeps are routerApply's side effects, faked in the tests.
type routerDeps struct {
	claim    func(label, purpose string) error
	release  func(label string)
	checkout func() (dir, commit string, cleanup func(), err error)
	run      func(dir, script string, out io.Writer) (exit int, err error)
	push     func(host string, status int) error
	out      io.Writer
}

// routerApply claims every router named, clones infra master once, runs each
// site's script from it in turn, and ends with a summary of what changed. A
// failed site does not stop the next one; any failure fails the command.
func routerApply(sites []routerSite, d routerDeps) error {
	var claimed []string
	defer func() {
		for _, l := range claimed {
			d.release(l)
		}
	}()
	for _, s := range sites {
		label := "host:" + s.Host
		if err := d.claim(label, "homelab router apply "+s.Name+": run "+s.Script+" from infra master"); err != nil {
			return err
		}
		claimed = append(claimed, label)
	}

	dir, commit, cleanup, err := d.checkout()
	if err != nil {
		return err
	}
	defer cleanup()
	fmt.Fprintf(d.out, "homelab: infra master %s\n", commit)

	var results []routerResult
	for _, s := range sites {
		fmt.Fprintf(d.out, "\n== %s: %s\n", s.Name, s.Script)
		var buf bytes.Buffer
		exit, err := d.run(dir, s.Script, io.MultiWriter(d.out, &buf))
		if err != nil {
			fmt.Fprintf(d.out, "homelab: %v\n", err)
			exit = -1
		}
		r := routerSummarize(s, exit, buf.String())
		if r.Skipped == "" {
			if err := d.push(s.Host, r.Exit); err != nil {
				fmt.Fprintf(d.out, "homelab: WARNING: could not push the run's status to the Pushgateway: %v\n", err)
			}
		}
		results = append(results, r)
	}

	fmt.Fprintf(d.out, "\n== router apply, infra master %s\n", commit)
	var failed []string
	for _, r := range results {
		fmt.Fprintln(d.out, r.headline())
		for _, l := range append(append([]string{}, r.Changed...), r.Warnings...) {
			fmt.Fprintln(d.out, "  "+strings.TrimSpace(l))
		}
		switch {
		case r.Skipped != "":
			failed = append(failed, fmt.Sprintf("%s (skipped: %s)", r.Site.Name, r.Skipped))
		case r.Exit != 0:
			failed = append(failed, fmt.Sprintf("%s (exit %d)", r.Site.Name, r.Exit))
		}
	}
	if len(failed) > 0 {
		return fmt.Errorf("router apply did not finish on %s; the router keeps what the run got to, rerun when the cause is fixed", strings.Join(failed, ", "))
	}
	return nil
}

// routerScriptEnv is the caller's environment without the scripts' target
// overrides (ROUTER, PVE, SSH_OPTS): a value left in a shell must never send
// one site's script to another router. Running a script by hand still takes
// them, as the scripts' headers describe for London over IPv6.
func routerScriptEnv(env []string) []string {
	var out []string
	for _, kv := range env {
		k, _, _ := strings.Cut(kv, "=")
		if k == "ROUTER" || k == "PVE" || k == "SSH_OPTS" {
			continue
		}
		out = append(out, kv)
	}
	return out
}

const (
	routerInfraURL    = "https://forgejo.viktorbarzin.me/viktor/infra.git"
	routerPushgateway = "http://10.0.20.100:30091"
	routerClaimTTL    = "3600"
)

// routerClaim claims label on the presence board. presence exits 0 even
// when another session holds the label and prints "ALSO CLAIMED BY"; then
// ours goes back and the run is refused.
func routerClaim(label, purpose string) error {
	out, err := exec.Command(presenceScript(), "claim", label, "--ttl", routerClaimTTL, "--purpose", purpose).CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		return fmt.Errorf("presence claim %s: %w: %s", label, err, text)
	}
	if strings.Contains(text, "ALSO CLAIMED BY") {
		_ = presenceRelease(label)
		return fmt.Errorf("refusing: another session holds %s; ask its owner first:\n%s", label, text)
	}
	return nil
}

// routerCheckout clones infra master, depth 1, into a fresh directory under
// $TMPDIR (a tmpfs on the devvm), never the caller's checkout or worktree.
func routerCheckout() (string, string, func(), error) {
	tmp, err := os.MkdirTemp("", "homelab-router-")
	if err != nil {
		return "", "", nil, err
	}
	cleanup := func() { os.RemoveAll(tmp) }
	dir := filepath.Join(tmp, "infra")
	cmd := exec.Command("git", "clone", "--quiet", "--depth", "1", "--single-branch", "--branch", "master", routerInfraURL, dir)
	cmd.Env = gitRemoteEnv("")
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	if out, err := cmd.CombinedOutput(); err != nil {
		cleanup()
		return "", "", nil, fmt.Errorf("git clone %s: %v %s", routerInfraURL, err, strings.TrimSpace(string(out)))
	}
	commit, err := gitOutput(dir, "log", "-1", "--format=%h %s")
	if err != nil {
		cleanup()
		return "", "", nil, err
	}
	return dir, commit, cleanup, nil
}

func routerRun(dir, script string, out io.Writer) (int, error) {
	cmd := exec.Command("sh", script)
	cmd.Dir = dir
	cmd.Env = routerScriptEnv(os.Environ())
	cmd.Stdout, cmd.Stderr = out, out // stdin stays /dev/null: ssh must not read the caller's terminal
	err := cmd.Run()
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode(), nil
	}
	if err != nil {
		return 0, err
	}
	return 0, nil
}

// routerPush replaces the router's group on the Pushgateway (job
// router-provision, instance <host>) with the run's exit status, which
// RouterProvisionFailing reads.
func routerPush(host string, status int) error {
	body := fmt.Sprintf("# TYPE router_provision_last_status gauge\nrouter_provision_last_status %d\n", status)
	req, err := http.NewRequest(http.MethodPut, routerPushgateway+"/metrics/job/router-provision/instance/"+host, strings.NewReader(body))
	if err != nil {
		return err
	}
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		return err
	}
	resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("PUT %s: %s", req.URL, resp.Status)
	}
	return nil
}

func routerApplyCmd(args []string) error {
	sites, err := routerParseArgs(args)
	if err != nil {
		return err
	}
	ensureVaultAddr()
	if out, err := exec.Command("vault", "token", "lookup").CombinedOutput(); err != nil {
		return fmt.Errorf("no usable Vault token (run `vault login -method=oidc`): %v %s", err, strings.TrimSpace(string(out)))
	}

	// Claims and the clone go back on Ctrl-C too, as in tf apply.
	var mu sync.Mutex
	held := map[string]bool{}
	var cleanups []func()
	release := func(label string) {
		mu.Lock()
		delete(held, label)
		mu.Unlock()
		_ = presenceRelease(label)
	}
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sig)
	go func() {
		if _, ok := <-sig; !ok {
			return
		}
		mu.Lock()
		for l := range held {
			_ = presenceRelease(l)
		}
		for _, c := range cleanups {
			c()
		}
		mu.Unlock()
		os.Exit(130)
	}()

	return routerApply(sites, routerDeps{
		claim: func(label, purpose string) error {
			if err := routerClaim(label, purpose); err != nil {
				return err
			}
			mu.Lock()
			held[label] = true
			mu.Unlock()
			return nil
		},
		release: release,
		checkout: func() (string, string, func(), error) {
			dir, commit, cleanup, err := routerCheckout()
			if err == nil {
				mu.Lock()
				cleanups = append(cleanups, cleanup)
				mu.Unlock()
			}
			return dir, commit, cleanup, err
		},
		run:  routerRun,
		push: routerPush,
		out:  os.Stdout,
	})
}
