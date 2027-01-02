package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

// `homelab precision on|off|status`: the Dell Precision (node dell-worker)
// is a T3 Linked environment that is off by default. on wakes it through
// its HA London plug and waits for its T3 server; off shuts it down and
// switches the plug off, unless a Maintenance window holds it or a T3 turn
// runs on it. They share the window verbs' adapters and steps.

func precisionCommands() []Command {
	return []Command{
		{Path: []string{"precision"}, Tier: TierRead, Summary: "the Precision laptop as a T3 Linked environment: on|off|status (run `homelab precision` for help)", Run: precisionHelp},
		{Path: []string{"precision", "on"}, Tier: TierWrite, Summary: "switch the Precision's plug on, wait until its node is Ready and its T3 server answers", Run: precisionOnMain},
		{Path: []string{"precision", "off"}, Tier: TierWrite, Summary: "shut the Precision down and switch its plug off; refuses while a maintenance window is open or a T3 turn runs on it", Run: precisionOffMain},
		{Path: []string{"precision", "status"}, Tier: TierRead, Summary: "plug state, node Ready, whether T3 answers and the T3 turns running on the Precision; changes nothing", Run: precisionStatusMain},
	}
}

func precisionHelp(args []string) error { return prHelp(os.Stdout, args) }

func prHelp(w io.Writer, args []string) error {
	fmt.Fprintln(w, "homelab precision: the Dell Precision laptop, a T3 Linked environment that is off by default.")
	fmt.Fprintln(w)
	for _, c := range precisionCommands() {
		if len(c.Path) < 2 {
			continue
		}
		fmt.Fprintf(w, "  homelab %-18s %s\n", c.name(), c.Summary)
	}
	fmt.Fprintln(w)
	fmt.Fprintln(w, "It reads the precision block of maintenance-apps.yaml. A maintenance window's end")
	fmt.Fprintln(w, "leaves the Precision on while a T3 turn runs on it; its agents then run `homelab precision off`.")
	if len(args) == 0 {
		return nil
	}
	switch args[0] {
	case "-h", "--help", "help":
		return nil
	}
	return fmt.Errorf("precision: unknown verb %q", args[0])
}

// ---- running T3 turns -------------------------------------------------------

// mtT3ActiveThreads is installed on the Precision by playbooks: it prints
// one active top-level T3 thread id per line for a user, nothing when none
// runs, and exits non-zero when it cannot read T3's database.
const mtT3ActiveThreads = "/usr/local/bin/t3-active-threads"

// mtT3NotInstalled is the exit code of mtT3TurnsArgv's wrapper alone when
// the tool is missing. sudo answers 1 for a missing command, so the wrapper
// checks, and it turns any failure of the tool itself into 1.
const mtT3NotInstalled = 127

func mtT3TurnsArgv(user string) []string {
	script := fmt.Sprintf(`[ -x %[1]s ] || exit %[2]d; %[1]s "$1" || exit 1`, mtT3ActiveThreads, mtT3NotInstalled)
	return []string{"sh", "-c", script, "t3-active-threads", user}
}

// mtT3Turns lists the T3 threads with a turn running on the Precision.
// None when no agent user is configured, when ssh cannot reach the
// Precision (it is down) or when the tool is not installed (no T3 there).
// Any other failure is an error, so callers keep the Precision on.
func mtT3Turns(ctx context.Context, node mtNode, agentUser string) ([]string, error) {
	if strings.TrimSpace(agentUser) == "" {
		return nil, nil
	}
	out, err := node.Run(ctx, mtT3TurnsArgv(agentUser)...)
	var unreachable *mtNodeUnreachable
	var exit interface{ ExitCode() int }
	switch {
	case err == nil:
	case errors.As(err, &unreachable):
		return nil, nil
	case errors.As(err, &exit) && exit.ExitCode() == mtT3NotInstalled:
		return nil, nil
	default:
		return nil, fmt.Errorf("list the T3 turns of %s on the Precision: %w", agentUser, err)
	}
	var turns []string
	for _, l := range strings.Split(out, "\n") {
		if l = strings.TrimSpace(l); l != "" {
			turns = append(turns, l)
		}
	}
	return turns, nil
}

// ---- the verbs ----------------------------------------------------------------

// prEnv is what the precision verbs touch: the window env (HA, node,
// cluster, marker, closing note) and a GET that reaches the Precision's T3
// server through the devvm's own resolver (its host is internal DNS).
type prEnv struct {
	Win mtWindowEnv
	T3  mtPublicGet
}

// prT3Timeout is how long on waits for T3 to answer once the node is Ready.
const prT3Timeout = 5 * time.Minute

func (e prEnv) session() *mtSession { return &mtSession{env: e.Win, list: e.Win.List} }

// t3Answers says whether the Precision's T3 server answers its environment
// descriptor. A refused connection or another code is "not yet"; the last
// reason is kept for the timeout message.
func (e prEnv) t3Answers(last *string) func(context.Context) (bool, error) {
	u := strings.TrimRight(e.Win.List.Precision.T3URL, "/") + "/.well-known/t3/environment"
	return func(ctx context.Context) (bool, error) {
		code, body, err := e.T3(ctx, u)
		switch {
		case err != nil:
			*last = err.Error()
			return false, nil
		case code != 200:
			*last = fmt.Sprintf("GET %s answered %d", u, code)
			return false, nil
		}
		var d struct {
			EnvironmentID string `json:"environmentId"`
		}
		if err := json.Unmarshal([]byte(body), &d); err != nil || d.EnvironmentID == "" {
			*last = fmt.Sprintf("GET %s answered 200 without an environmentId", u)
			return false, nil
		}
		return true, nil
	}
}

// prOn wakes the Precision (start's wake step) and waits for T3. Both
// steps skip what is already true, so on is idempotent.
func prOn(ctx context.Context, e prEnv) error {
	p := e.Win.List.Precision
	if strings.TrimSpace(p.T3URL) == "" {
		return fmt.Errorf("precision.t3_url is empty in %s", mtListFile)
	}
	s := e.session()
	var last string
	answers := e.t3Answers(&last)
	wake := s.wakeStep()
	wake.App = p.Node
	t3 := mtStep{
		Name: "t3",
		App:  p.Node,
		Done: answers,
		Check: func(ctx context.Context) error {
			if err := s.poll(ctx, prT3Timeout, "T3 at "+p.T3URL, answers); err != nil {
				return fmt.Errorf("%w (last: %s)", err, last)
			}
			return nil
		},
	}
	fmt.Fprintf(e.Win.Out, "Waking the Precision: %s on, %s Ready, T3 at %s answering.\n", p.PlugEntity, p.Node, p.T3URL)
	if err := mtRunSteps(ctx, []mtStep{wake, t3}, nil, e.Win.Out); err != nil {
		return err
	}
	fmt.Fprintf(e.Win.Out, "The Precision is on: %s is Ready and T3 answers at %s.\n", p.Node, p.T3URL)
	return nil
}

// prOff shuts the Precision down unless a window holds it or a T3 turn runs
// on it. It refuses when it cannot tell either.
func prOff(ctx context.Context, e prEnv) error {
	p := e.Win.List.Precision
	st, err := e.Win.Marker.Read(ctx)
	if err != nil {
		return fmt.Errorf("read the window marker: %w", err)
	}
	if st.VaultActive || st.KVActive {
		return errors.New("a maintenance window or Drill batch is open (the marker is set): it runs on the Precision, and `homelab maintenance end` switches it off when the window closes")
	}
	closing, err := e.Win.Closing.Read(ctx)
	if err != nil {
		return err
	}
	if closing != nil {
		return errors.New("a maintenance window has not finished closing: run `homelab maintenance end`, which switches the Precision off")
	}
	s := e.session()
	if off, err := s.plugOff(ctx); err != nil {
		return fmt.Errorf("read %s: %w", p.PlugEntity, err)
	} else if off {
		fmt.Fprintf(e.Win.Out, "The Precision is already off: %s is off.\n", p.PlugEntity)
		return nil
	}
	turns, err := mtT3Turns(ctx, e.Win.Node, p.AgentUser)
	if err != nil {
		return fmt.Errorf("could not tell whether a T3 turn is running on the Precision, so it stays on: %w", err)
	}
	if len(turns) > 0 {
		return fmt.Errorf("T3 turns are running on the Precision (%s): it stays on until they finish", strings.Join(turns, ", "))
	}
	fmt.Fprintf(e.Win.Out, "Shutting the Precision down, then switching %s off.\n", p.PlugEntity)
	if err := s.powerOff(ctx, "`homelab precision off`"); err != nil {
		return err
	}
	if err := s.plugOffCheck(ctx, "`homelab precision off`"); err != nil {
		return err
	}
	fmt.Fprintln(e.Win.Out, "The Precision is off.")
	return nil
}

// prStatus prints each part on its own line, then fails when any read
// failed. T3 not answering is a state, not a failure.
func prStatus(ctx context.Context, e prEnv) error {
	p := e.Win.List.Precision
	s := e.session()
	var errs []error
	plug, err := e.Win.HA.State(ctx, p.PlugEntity)
	if err != nil {
		plug = "unknown"
		errs = append(errs, fmt.Errorf("read %s: %w", p.PlugEntity, err))
	}
	fmt.Fprintf(e.Win.Out, "plug    %s %s\n", p.PlugEntity, plug)
	ready, err := s.nodeReady(ctx)
	if err != nil {
		errs = append(errs, fmt.Errorf("read node %s: %w", p.Node, err))
	}
	fmt.Fprintf(e.Win.Out, "node    %s Ready %t\n", p.Node, ready)
	if strings.TrimSpace(p.T3URL) != "" {
		var last string
		up, _ := e.t3Answers(&last)(ctx)
		if up {
			fmt.Fprintf(e.Win.Out, "t3      %s answers\n", p.T3URL)
		} else {
			fmt.Fprintf(e.Win.Out, "t3      %s does not answer: %s\n", p.T3URL, last)
		}
	}
	turns, err := mtT3Turns(ctx, e.Win.Node, p.AgentUser)
	if err != nil {
		errs = append(errs, err)
		fmt.Fprintln(e.Win.Out, "turns   unknown")
	} else if len(turns) == 0 {
		fmt.Fprintln(e.Win.Out, "turns   none running")
	} else {
		fmt.Fprintf(e.Win.Out, "turns   %s\n", strings.Join(turns, ", "))
	}
	return errors.Join(errs...)
}

// ---- wiring -------------------------------------------------------------------

const prUsage = `usage: homelab precision %s

%s

It reads the precision block of maintenance-apps.yaml from the infra checkout.
`

var prVerbHelp = map[string]string{
	"on": `Switches the Precision's HA London plug on (WakeOnAc boots it), waits up to
15 minutes for node dell-worker to be Ready, then up to 5 minutes for its T3
server to answer GET <t3_url>/.well-known/t3/environment. When the Precision
is already on it only confirms both.`,
	"off": `Shuts the Precision down over ssh, waits until it is down, then switches its
plug off and waits for HA London to report it off. It refuses while a
maintenance window or Drill batch is open or a window has not finished
closing (run ` + "`homelab maintenance end`" + `), while a T3 turn runs on the Precision,
and when it cannot tell whether one does. With the plug already off it says
so and exits 0.`,
	"status": `Prints the plug state, whether the node is Ready, whether T3 answers and
the T3 turns running on the Precision. It changes nothing.`,
}

var prVerbs = map[string]func(context.Context, prEnv) error{"on": prOn, "off": prOff, "status": prStatus}

func precisionOnMain(args []string) error     { return prMain("on", args) }
func precisionOffMain(args []string) error    { return prMain("off", args) }
func precisionStatusMain(args []string) error { return prMain("status", args) }

// prMain is the shared Main of the precision verbs: it takes only -h/--help,
// builds the env from the window verbs' real adapters and claims the node's
// presence label for on and off.
func prMain(verb string, args []string) error {
	for _, a := range args {
		name, _, _ := flagToken(a)
		if strings.HasPrefix(a, "-") && (name == "h" || name == "help") {
			fmt.Printf(prUsage, verb, prVerbHelp[verb])
			return nil
		}
		return fmt.Errorf("precision %s: unknown argument %q (it takes none)", verb, a)
	}
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	home, _ := os.UserHomeDir()
	list, raw, err := mtReadList(cwd, home)
	if err != nil {
		return err
	}
	mtPrepareVault()
	env := prEnv{Win: mtRealWindowEnv(list, raw, os.Stdout), T3: mtPublicGetWith(prSystemResolver, 10*time.Second)}
	if verb != "status" {
		label := "host:" + list.Precision.Node
		if err := presenceClaim(label, "homelab precision "+verb); err != nil {
			return fmt.Errorf("presence claim failed: %w", err)
		}
		defer func() { _ = presenceRelease(label) }()
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := prVerbs[verb](ctx, env); err != nil {
		return fmt.Errorf("precision %s: %w", verb, err)
	}
	return nil
}

// prSystemResolver resolves through the devvm's own DNS, which knows the
// internal host of the Precision's T3 server.
func prSystemResolver(ctx context.Context, host string) ([]net.IP, error) {
	return net.DefaultResolver.LookupIP(ctx, "ip", host)
}
