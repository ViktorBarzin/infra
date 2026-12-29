package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// The `homelab restart` verbs: registry, help, flags and Main.

func restartCommands() []Command {
	return []Command{
		{Path: []string{"restart"}, Tier: TierRead, Summary: "restart waves after a Proxmox host restart: check|hold|release|status|auto (run `homelab restart` for help)", Run: restartHelp},
		{Path: []string{"restart", "check"}, Tier: TierRead, Summary: "list each restart group's namespaces and workload counts, and what would stop a hold; changes nothing", Run: restartCheckMain},
		{Path: []string{"restart", "status"}, Tier: TierRead, Summary: "print each held namespace with its end time and each group's Ready workloads; changes nothing", Run: restartStatusMain},
		{Path: []string{"restart", "hold"}, Tier: TierWrite, Summary: "before a host shutdown, hold groups 2 and 3 at 0: annotate their namespaces for GoKubeDownscaler and wait", Run: restartHoldMain},
		{Path: []string{"restart", "release"}, Tier: TierWrite, Summary: "after the boot, wait for group 1, then release groups 2, 3 and 4 in batches that wait for Ready", Run: restartReleaseMain},
		{Path: []string{"restart", "quiet"}, Tier: TierRead, Summary: "quiet mode for a planned restart: on|off|status (run `homelab restart quiet` for help)", Run: restartQuietMain},
		{Path: []string{"restart", "quiet", "on"}, Tier: TierWrite, Summary: "silence Alertmanager, put HetrixTools monitors in maintenance and stop the rpi-sofia uplink watcher, each until a time; scales nothing", Run: func(a []string) error { return restartQuietMain(append([]string{"on"}, a...)) }},
		{Path: []string{"restart", "quiet", "off"}, Tier: TierWrite, Summary: "lift the quiet mode that quiet on or hold --auto-release recorded", Run: func(a []string) error { return restartQuietMain(append([]string{"off"}, a...)) }},
		{Path: []string{"restart", "quiet", "status"}, Tier: TierRead, Summary: "print the recorded quiet mode and the live state of each piece; changes nothing", Run: func(a []string) error { return restartQuietMain(append([]string{"status"}, a...)) }},
		{Path: []string{"restart", "auto"}, Tier: TierWrite, Summary: "run by a devvm timer: after a hold --auto-release, run release once every node has booted again", Run: restartAutoMain},
	}
}

func restartHelp(args []string) error { return rsHelp(os.Stdout, args) }

func rsHelp(w io.Writer, args []string) error {
	fmt.Fprintln(w, "homelab restart: after a Proxmox host restart, apps come back in waves.")
	fmt.Fprintln(w)
	for _, c := range restartCommands() {
		if len(c.Path) < 2 {
			continue
		}
		fmt.Fprintf(w, "  homelab %-22s %s\n", c.name(), c.Summary)
	}
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Each namespace's group is its restart-group label. GoKubeDownscaler keeps the")
	fmt.Fprintln(w, "state; hold and release write only the downscaler/force-downtime namespace")
	fmt.Fprintln(w, "annotation in the cluster. Quiet mode writes to Alertmanager, HetrixTools and rpi-sofia.")
	fmt.Fprintln(w, "Steps: docs/runbooks/proxmox-host-restart.md. Decision: ADR-0058.")
	if len(args) == 0 {
		return nil
	}
	switch args[0] {
	case "-h", "--help", "help":
		return nil
	}
	return fmt.Errorf("restart: unknown verb %q", args[0])
}

var rsUsage = map[string]string{
	"check": `usage: homelab restart check

Lists each restart group with its namespaces and how many Deployments,
StatefulSets and CronJobs each has. kube-system, kube-public,
kube-node-lease, default and p-* count as group 1 when they have no label.
Then it says what would stop a hold: a namespace with no restart-group
label or an unknown value, the GoKubeDownscaler Deployment missing or not
Ready, or an open maintenance window, seen as a Deployment labelled
island-twin=true. It changes nothing and exits non-zero on any problem.
`,
	"status": `usage: homelab restart status

Prints each held namespace with its end time, and for each group how many
Deployments and StatefulSets are Ready out of how many. One the operator
still holds at 0 is not Ready. It changes nothing.
`,
	"hold": `usage: homelab restart hold [--for 6h] [--namespace <ns>]... [--auto-release] [--dry-run]

Run before a host shutdown. Annotates each namespace in groups 2 and 3 with
downscaler/force-downtime="until <now + --for>", and GoKubeDownscaler
scales their Deployments and StatefulSets to 0 and suspends their CronJobs,
keeping each count on the workload. Then it waits up to 5 min until all are
stopped, and names any that are not. A workload already at 0 stays at 0.
Run it again to move the end time. The hold ends by itself at that time.

  --for D           how long the hold lasts, 1m to 24h (default 6h)
  --namespace NS    hold only this namespace; repeat for more. Group 1 and
                    p-* namespaces are refused.
  --auto-release    after the hold, save each node's boot ID and the end
                    time in ~/.local/state/homelab/restart-auto-release.json,
                    so homelab restart auto releases after the restart. A
                    hold without it removes that file. Without --namespace,
                    it also starts quiet mode until the end time before it
                    holds anything (see homelab restart quiet --help); a
                    piece that fails is named and the hold goes on.
  --dry-run         print what it would annotate and change nothing

A full hold refuses while any namespace has no group: run check first.
While the operator is not Ready, hold holds no new namespace. It moves the
end time of the namespaces already held, without waiting, and refuses the
rest; with none held it refuses. After a boot, that moves the end time
before the operator comes up and starts every app at once. With
--auto-release it also moves the marker's end time and keeps its boot IDs.
Every hold refuses while a maintenance window is open, because the
operator would scale its Twins to 0. It holds the presence claim
infra:restart-waves.
`,
	"release": `usage: homelab restart release [--force] [--namespace <ns>]... [--dry-run]

Run after the boot. Waits up to 30 min for group 1: the GoKubeDownscaler
Deployment, the active Vault pod, the CNPG cluster and its primary, MySQL,
Technitium, Traefik and the Authentik server. Before each try it kills an
fstrim that has run over 1 min on a path that is not a mount point. Then
it removes the hold from group 2, then 3, then 4, in batches of at most 40
workloads by namespace name, forgejo first in its group and uptime-kuma
last, and waits up to 5 min for each batch to be Ready. It ends with the
workloads that are not Ready and exits non-zero when there are any. It
skips namespaces that are no longer held, so it can run again after a stop.
A full release that ends without an error removes the auto-release marker.
A full release that leaves nothing held lifts quiet mode.

While the API server does not answer, it reads again for up to 30 min. A
failed hold removal is tried again for up to 2 min. If it still fails,
release names the namespace, goes on with the next batch, and exits
non-zero with that namespace still held.

  --force           skip the group 1 wait
  --namespace NS    release only this namespace; repeat for more
  --dry-run         print the fstrim finds, the group 1 checks and each
                    batch, and change nothing

It holds the presence claim infra:restart-waves. presence keeps its
claims in beads-server, which a hold stops, so the claim is on the board
only once the batch with beads-server is Ready. hold and release also take
~/.local/state/homelab/restart.lock: while another hold or release of this
user runs, they fail at once.
`,
	"quiet": `usage: homelab restart quiet on [--for 6h] | off | status

Quiet mode for a planned host restart. A full hold --auto-release starts it
before it holds anything, and a full release that leaves nothing held
lifts it. These verbs do the same by hand; they hold and scale nothing.

  on     until now + --for (1m to 24h, default 6h):
           - an Alertmanager silence for every alert (alertname=~".+")
             that ends at that time;
           - a HetrixTools maintenance window without notifications for
             every uptime monitor, ending at that time rounded up to the
             minute;
           - on rpi-sofia, homelab-quiet-resume.timer set to start
             home-uplink-watch.timer at that time, then the watcher stopped.
         Each piece ends by itself at that time, on its own system, so a
         hung boot that takes the devvm down too still ends it. A piece
         that fails is named and the others go ahead; on exits non-zero.
         Run again, it moves all three to the new time.
  off    expire the silence, delete the windows, stop the resume timer and
         start the watcher. It tries all three; a piece it cannot lift
         stays recorded and off exits non-zero.
  status print the record and the live state of each piece. One
         HetrixTools call. Changes nothing.

What was set up is recorded in ~/.local/state/homelab/restart-quiet.json.
Gatus keeps posting to #alerts. The HetrixTools token is read from Vault,
secret/hetrixtools api_key; after a 401, 403 or 429 the run makes no more
HetrixTools calls.
`,
	"auto": `usage: homelab restart auto

A devvm timer runs it every minute. It does nothing unless hold
--auto-release saved a marker, and removes a marker whose hold has ended.
Then it reads each node's boot ID. Once every node in the marker has
booted again and is Ready, or 15 min after it first saw a new boot ID, it
runs release and removes the marker when release ends without an error.
That release lifts quiet mode when it leaves nothing held.
A release that fails leaves the marker, so the next run starts it again
and release skips what it already released. While another hold or release
of this user runs, it waits. The opportunistic node away from the R730 is
not waited for.
`,
}

// rsArgs are the parsed flags of one verb.
type rsArgs struct {
	Help        bool
	DryRun      bool
	Force       bool
	AutoRelease bool
	For         time.Duration
	Namespaces  []string
}

// rsFlags lists the flags each verb takes, and whether each takes a value.
var rsFlags = map[string]map[string]bool{
	"check":        {},
	"status":       {},
	"hold":         {"for": true, "namespace": true, "auto-release": false, "dry-run": false},
	"quiet on":     {"for": true},
	"quiet off":    {},
	"quiet status": {},
	"release":      {"force": false, "namespace": true, "dry-run": false},
	"auto":         {},
}

func rsParseArgs(verb string, args []string) (rsArgs, error) {
	a := rsArgs{For: rsDefaultFor}
	for i := 0; i < len(args); i++ {
		tok := args[i]
		if !strings.HasPrefix(tok, "-") {
			return a, fmt.Errorf("restart %s: unexpected argument %q", verb, tok)
		}
		name, value, hasValue := flagToken(tok)
		if name == "h" || name == "help" {
			a.Help = true
			continue
		}
		takesValue, ok := rsFlags[verb][name]
		switch {
		case !ok:
			return a, fmt.Errorf("restart %s: unknown flag %q", verb, tok)
		case takesValue && !hasValue:
			if i+1 >= len(args) {
				return a, fmt.Errorf("restart %s: --%s needs a value", verb, name)
			}
			i++
			value = args[i]
		case !takesValue && hasValue:
			return a, fmt.Errorf("restart %s: --%s takes no value", verb, name)
		}
		switch name {
		case "dry-run":
			a.DryRun = true
		case "force":
			a.Force = true
		case "auto-release":
			a.AutoRelease = true
		case "namespace":
			if value == "" {
				return a, fmt.Errorf("restart %s: --namespace needs a name", verb)
			}
			a.Namespaces = append(a.Namespaces, value)
		case "for":
			d, err := time.ParseDuration(value)
			if err != nil {
				return a, fmt.Errorf("restart %s: --for %q: %v", verb, value, err)
			}
			if d < rsMinFor || d > rsMaxFor {
				return a, fmt.Errorf("restart %s: --for must be between %s and %s, got %s", verb, rsMinFor, rsMaxFor, d)
			}
			a.For = d
		}
	}
	return a, nil
}

func restartCheckMain(args []string) error {
	a, err := rsParseArgs("check", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["check"])
		}
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	rep, err := rsRunCheck(ctx, newRsKubectl())
	if err != nil {
		return err
	}
	if err := rsRenderCheck(os.Stdout, rep); err != nil {
		return err
	}
	return restartCheckExit(rep)
}

func restartStatusMain(args []string) error {
	a, err := rsParseArgs("status", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["status"])
		}
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	return rsStatus(ctx, newRsKubectl(), time.Now(), os.Stdout)
}

func restartHoldMain(args []string) error {
	a, err := rsParseArgs("hold", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["hold"])
		}
		return err
	}
	opts := rsHoldOpts{For: a.For, Namespaces: a.Namespaces, DryRun: a.DryRun}
	// quiet.on: a full hold --auto-release is a planned restart.
	quiet := a.AutoRelease && len(a.Namespaces) == 0
	if quiet && a.DryRun {
		fmt.Printf("With --auto-release, hold would first start quiet mode until its end time: an Alertmanager silence, HetrixTools maintenance for every uptime monitor, and the rpi-sofia uplink watcher stopped until then.\n")
	}
	if quiet && !a.DryRun {
		qenv, err := rsQuietRealEnv(os.Stdout)
		if err != nil {
			return err
		}
		opts.BeforeAnnotate = func(ctx context.Context, until time.Time) {
			if problems := rsQuietOn(ctx, qenv, until); len(problems) > 0 {
				rsPrintQuietProblems(os.Stdout, problems)
				fmt.Println("The hold goes on; `homelab restart quiet on --for <time left>` tries the failed pieces again.")
			}
		}
	}
	return rsWriteMain("hold", a.DryRun, rsRealEnv(os.Stdout), func(ctx context.Context, env rsEnv) error {
		extended, err := rsHold(ctx, env, opts)
		if a.DryRun || errors.Is(err, errRsRefused) {
			return err
		}
		// A hold without --auto-release takes the restart back by hand, so it
		// drops any marker an earlier hold left (hold.auto).
		if !a.AutoRelease {
			return errors.Join(err, rsDisarmAutoRelease(env.Out))
		}
		// Its own context: an interrupted hold wait leaves the namespaces
		// held, and they still need the marker.
		armCtx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		now := time.Now()
		return errors.Join(err, rsArmAutoRelease(armCtx, env.Out, now, now.Add(a.For), extended))
	})
}

func restartReleaseMain(args []string) error {
	a, err := rsParseArgs("release", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["release"])
		}
		return err
	}
	return rsWriteMain("release", a.DryRun, rsRealEnv(os.Stdout), func(ctx context.Context, env rsEnv) error {
		err := rsRelease(ctx, env, rsReleaseOpts{Namespaces: a.Namespaces, Force: a.Force, DryRun: a.DryRun})
		if a.DryRun || len(a.Namespaces) > 0 {
			return err
		}
		quietErr := rsLiftQuiet(env)
		if err != nil {
			return errors.Join(err, quietErr)
		}
		// Still under the lock, so a hold cannot write a new marker between.
		return errors.Join(quietErr, rsDisarmQuietly())
	})
}

// rsLiftQuiet lifts quiet mode after a full release when nothing is held
// any more (quiet.off). Its own context: an interrupted release must not
// stop the lift half way, and the pieces end by themselves anyway.
func rsLiftQuiet(env rsEnv) error {
	qenv, err := rsQuietRealEnv(env.Out)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	return rsQuietAfterRelease(ctx, env.Kube, qenv)
}

// rsClaimTTL is how long each write verb's presence claim lasts, where
// presence's own default is 15 min. hold waits up to 5 min. release waits
// up to 30 min for group 1 and up to 5 min for each of about 10 batches,
// and 6 h is also the default hold, after which the operator restores
// every workload anyway.
var rsClaimTTL = map[string]time.Duration{"hold": 30 * time.Minute, "release": 6 * time.Hour}

// rsReclaimEvery is how often a write verb claims again. presence keeps
// its claims in Dolt in beads-server, a group 2 namespace. After a hold,
// release's first claim finds Dolt down: presence warns, exits 0 and
// writes no row, so a heartbeat would have no row to extend. A claim
// writes the row once Dolt answers. It also sets the end back to the full
// TTL, which an agent session's heartbeat hook cuts to 15 min after the
// last tool call.
const rsReclaimEvery = 5 * time.Minute

// rsWriteMain runs a write verb under the presence claim
// infra:restart-waves (cli.presence). A dry run claims nothing.
func rsWriteMain(verb string, dryRun bool, env rsEnv, run func(context.Context, rsEnv) error) error {
	if !dryRun {
		unlock, err := rsLock()
		if err != nil {
			return fmt.Errorf("restart %s: %w", verb, err)
		}
		defer unlock()
	}
	return rsRunWrite(verb, dryRun, env, run)
}

// rsRunWrite runs a write verb under its presence claim. The caller holds
// the lock: rsWriteMain, or `auto`, which takes it before it reads the
// marker.
func rsRunWrite(verb string, dryRun bool, env rsEnv, run func(context.Context, rsEnv) error) error {
	if !dryRun {
		purpose, ttl := "homelab restart "+verb, rsClaimTTL[verb]
		if err := env.Claim(rsPresence, purpose, ttl); err != nil {
			return fmt.Errorf("presence claim failed: %w", err)
		}
		defer func() { _ = env.Unclaim(rsPresence) }()
		defer rsEvery(rsReclaimEvery, func() { env.Reclaim(rsPresence, purpose, ttl) })()
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, env); err != nil {
		return fmt.Errorf("restart %s: %w", verb, err)
	}
	return nil
}

// rsPresenceCLI runs presence for one write verb with one session id for
// the whole run. In an agent, presence takes the id from the harness's
// variables, the same in every run. In a plain shell it gives each run a
// new one-shot id, so a second claim would add a row and not renew the
// first. There Session is set, and each run gets it as CLAUDE_SESSION_ID.
type rsPresenceCLI struct{ Session string }

// rsPresenceSessionVars are the variables presence names a session from.
// With none set, presence is in a plain shell.
var rsPresenceSessionVars = []string{"CLAUDE_SESSION_ID", "PRESENCE_SESSION_ID", "AGENT_SESSION_ID",
	"CLAUDE_CODE_SESSION_ID", "PI_SESSION_ID", "CODEX_THREAD_ID", "CODEX_SESSION_ID"}

func newRsPresenceCLI(getenv func(string) string) rsPresenceCLI {
	for _, v := range rsPresenceSessionVars {
		if getenv(v) != "" {
			return rsPresenceCLI{}
		}
	}
	return rsPresenceCLI{Session: rsShellSession(getenv)}
}

// rsShellSession is an id in presence's own plain-shell form,
// <user>@<host>@shell-<8 hex>, so `presence release` from a plain shell
// still drops it. The user is found as Python's getpass finds it.
func rsShellSession(getenv func(string) string) string {
	name := ""
	for _, v := range []string{"LOGNAME", "USER", "LNAME", "USERNAME"} {
		if name = getenv(v); name != "" {
			break
		}
	}
	if u, err := user.Current(); name == "" && err == nil {
		name = u.Username
	}
	host, _ := os.Hostname()
	host, _, _ = strings.Cut(host, ".")
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	return name + "@" + host + "@shell-" + hex.EncodeToString(b)
}

func (p rsPresenceCLI) cmd(args ...string) *exec.Cmd {
	c := exec.Command(presenceScript(), args...)
	if p.Session != "" {
		c.Env = append(os.Environ(), "CLAUDE_SESSION_ID="+p.Session)
	}
	return c
}

func rsClaimArgs(label, purpose string, ttl time.Duration) []string {
	return []string{"claim", label, "--ttl", strconv.Itoa(int(ttl.Seconds())), "--purpose", purpose}
}

// Claim takes the claim and prints presence's output.
func (p rsPresenceCLI) Claim(label, purpose string, ttl time.Duration) error {
	if err := validateLabel(label); err != nil {
		return err
	}
	c := p.cmd(rsClaimArgs(label, purpose, ttl)...)
	c.Stdout, c.Stderr = os.Stdout, os.Stderr
	return c.Run()
}

// Reclaim claims again and discards the output, so a down Dolt does not
// print a warning every 5 min.
func (p rsPresenceCLI) Reclaim(label, purpose string, ttl time.Duration) {
	_ = p.cmd(rsClaimArgs(label, purpose, ttl)...).Run()
}

func (p rsPresenceCLI) Release(label string) error {
	if err := validateLabel(label); err != nil {
		return err
	}
	c := p.cmd("release", label)
	c.Stdout, c.Stderr = os.Stdout, os.Stderr
	return c.Run()
}

// rsEvery calls f every d until the returned stop is called. stop waits
// for a running f, so a reclaim cannot land after the release.
func rsEvery(d time.Duration, f func()) (stop func()) {
	done, fin := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(fin)
		t := time.NewTicker(d)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				f()
			}
		}
	}()
	return func() { close(done); <-fin }
}
