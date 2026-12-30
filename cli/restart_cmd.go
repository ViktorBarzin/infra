package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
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
		{Path: []string{"restart"}, Tier: TierRead, Summary: "restart waves after a Cold start: check|status|rehearse|quiet (run `homelab restart` for help)", Run: restartHelp},
		{Path: []string{"restart", "check"}, Tier: TierRead, Summary: "list each restart group's namespaces and workload counts, and what would stop the Cold-start controller's Hold and Release; changes nothing", Run: restartCheckMain},
		{Path: []string{"restart", "status"}, Tier: TierRead, Summary: "print the Cold-start controller's phase, budget and progress per group, and each held namespace with its end time; changes nothing", Run: restartStatusMain},
		{Path: []string{"restart", "rehearse"}, Tier: TierWrite, Summary: "ask the Cold-start controller to hold and release groups 2 and 3, or --namespace NS only, with every VM running, and follow it to the end", Run: restartRehearseMain},
		{Path: []string{"restart", "quiet"}, Tier: TierRead, Summary: "quiet mode for a planned restart: on|off|status (run `homelab restart quiet` for help)", Run: restartQuietMain},
		{Path: []string{"restart", "quiet", "on"}, Tier: TierWrite, Summary: "silence Alertmanager, put HetrixTools monitors in maintenance and stop the rpi-sofia uplink watcher, each until a time; scales nothing", Run: func(a []string) error { return restartQuietMain(append([]string{"on"}, a...)) }},
		{Path: []string{"restart", "quiet", "off"}, Tier: TierWrite, Summary: "lift the quiet mode that quiet on recorded", Run: func(a []string) error { return restartQuietMain(append([]string{"off"}, a...)) }},
		{Path: []string{"restart", "quiet", "status"}, Tier: TierRead, Summary: "print the recorded quiet mode and the live state of each piece; changes nothing", Run: func(a []string) error { return restartQuietMain(append([]string{"status"}, a...)) }},
	}
}

func restartHelp(args []string) error { return rsHelp(os.Stdout, args) }

func rsHelp(w io.Writer, args []string) error {
	fmt.Fprintln(w, "homelab restart: after a Cold start, apps come back in waves.")
	fmt.Fprintln(w)
	for _, c := range restartCommands() {
		if len(c.Path) < 2 {
			continue
		}
		fmt.Fprintf(w, "  homelab %-22s %s\n", c.name(), c.Summary)
	}
	fmt.Fprintln(w)
	fmt.Fprintln(w, "Each namespace's group is its restart-group label. After every Cold start the")
	fmt.Fprintln(w, "Cold-start controller in the cluster holds groups 2 and 3 and releases them in")
	fmt.Fprintln(w, "dependency order; GoKubeDownscaler keeps each workload's count and restores it.")
	fmt.Fprintln(w, "Nothing runs on the devvm. rehearse writes only the controller's trigger")
	fmt.Fprintln(w, "ConfigMap. Quiet mode writes to Alertmanager, HetrixTools and rpi-sofia.")
	fmt.Fprintln(w, "Steps: docs/runbooks/proxmox-host-restart.md. Decision: ADR-0068.")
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
Then it names the problems: a namespace with no restart-group label or an
unknown value, which the controller never holds; the GoKubeDownscaler
Deployment or the Cold-start controller Deployment missing or not Ready;
or an open maintenance window, seen as a Deployment labelled
island-twin=true. It changes nothing and exits non-zero on any problem.
`,
	"status": `usage: homelab restart status

Prints the Cold-start controller's state from ConfigMap
cold-start-controller/cold-start-state: its phase (idle, holding,
releasing), the Cold start or Rehearsal time, when the Hold was applied and
when it ends, the budget of namespaces that may be starting at once,
while releasing the count in flight (released under 30 min ago and not
Ready), each group's namespaces released, Ready and released on the
30 min deadline, the next release units and the last Rehearsal. Then
each held namespace with its end time, and for
each group how many Deployments and StatefulSets are Ready out of how many.
One the operator still holds at 0 is not Ready. It changes nothing.
`,
	"rehearse": `usage: homelab restart rehearse [--namespace <ns>]...

Asks the Cold-start controller for a Rehearsal: a Hold and a Release as
after a Cold start, with every VM left running. It creates ConfigMap
cold-start-controller/rehearsal, with the namespaces in key namespaces,
then reads cold-start-state every 10 s and prints each change, until the
controller records the end and deletes the trigger. It exits non-zero
unless the result is "released". The controller refuses a Rehearsal during
a maintenance window. The Hold ends by itself 90 min after it starts.

  --namespace NS    rehearse only this namespace; repeat for more. Group 1,
                    p-*, a missing namespace or one with no group is refused.

It refuses while the controller is not Ready or not idle, or a trigger
already exists. These checks run before the presence claim.
Stopping it stops only the following; the Rehearsal goes on. It follows
for up to 2 h, under the presence claim infra:restart-waves.
`,
	"quiet": `usage: homelab restart quiet on [--for 6h] | off | status

Quiet mode for a planned host restart: run quiet on before the shutdown.
It holds and scales nothing.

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
}

// rsArgs are the parsed flags of one verb.
type rsArgs struct {
	Help       bool
	For        time.Duration
	Namespaces []string
}

// rsFlags lists the flags each verb takes, and whether each takes a value.
var rsFlags = map[string]map[string]bool{
	"check":        {},
	"status":       {},
	"rehearse":     {"namespace": true},
	"quiet on":     {"for": true},
	"quiet off":    {},
	"quiet status": {},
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

func restartRehearseMain(args []string) error {
	a, err := rsParseArgs("rehearse", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["rehearse"])
		}
		return err
	}
	return rsRehearseVerb(rsRealEnv(os.Stdout), a.Namespaces)
}

// rsClaimTTL is how long each write verb's presence claim lasts, where
// presence's own default is 15 min: rehearse follows for up to 2 h.
var rsClaimTTL = map[string]time.Duration{"rehearse": rsRehearseTimeout}

// rsReclaimEvery is how often a write verb claims again. presence keeps
// its claims in Dolt in beads-server, a group 2 namespace, which a full
// Rehearsal holds. A claim writes the row again once Dolt answers. It also
// sets the end back to the full TTL, which an agent session's heartbeat
// hook cuts to 15 min after the last tool call.
const rsReclaimEvery = 5 * time.Minute

// rsRunWrite runs a write verb under the presence claim infra:restart-waves.
func rsRunWrite(verb string, env rsEnv, run func(context.Context, rsEnv) error) error {
	purpose, ttl := "homelab restart "+verb, rsClaimTTL[verb]
	if err := env.Claim(rsPresence, purpose, ttl); err != nil {
		return fmt.Errorf("presence claim failed: %w", err)
	}
	defer func() { _ = env.Unclaim(rsPresence) }()
	defer rsEvery(rsReclaimEvery, func() { env.Reclaim(rsPresence, purpose, ttl) })()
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
