package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strings"
	"text/tabwriter"
	"time"
)

// homelab codex budget: the gate that keeps the Owner's Reserve on the Shared
// Codex account (specs/001-codex-budget, contracts/cli.md).

const (
	codexFreshFor = 2 * time.Minute // reading.schedule: refresh a Reading older than this
	// The gate answers within 2 s with a fresh Reading (outcome.gate-fast).
	// Its lock wait covers another caller's request in flight, which holds the
	// lock for at most codexHTTPTimeout; on contention the gate is slow rather
	// than refusing for no reason.
	codexGateHTTPTimeout = 1500 * time.Millisecond
	codexGateLockWait    = 4 * time.Second
	codexHTTPTimeout     = 3 * time.Second
	codexLockWait        = 30 * time.Second
	codexOverrideDefault = 2 * time.Hour
	codexOverrideMax     = 4 * time.Hour
)

func codexBudgetCommands() []Command {
	return []Command{
		{Path: []string{"codex", "budget"}, Tier: TierWrite,
			Summary: "how much of Anca's shared Codex account Borrowers may use now: codex budget [--json] | --override [2h] (max 4h) | --clear-stop (admins) | --owner-away | --owner-back (admins, the Owner)",
			Run:     codexBudgetViewMain},
		{Path: []string{"codex", "budget", "read"}, Tier: TierWrite,
			Summary: "take a Reading of the shared Codex account's usage, file an issue for a new Stop, trim old records (the 30-min timer)",
			Run: func(args []string) error {
				if len(args) > 0 {
					return fmt.Errorf("codex budget read takes no arguments")
				}
				env, err := codexBudgetEnvFromOS(codexHTTPTimeout, codexLockWait)
				if err != nil {
					return err
				}
				return runCodexRead(env)
			}},
		{Path: []string{"codex", "budget", "gate"}, Tier: TierWrite,
			Summary: "Codex UserPromptSubmit hook: prints {} to let a Borrower prompt run, or the stopped form with the reason; always exits 0",
			Run: func(args []string) error {
				env, err := codexBudgetEnvFromOS(codexGateHTTPTimeout, codexGateLockWait)
				if err != nil {
					codexWriteHook(os.Stdout, false, "Codex budget: gate error ("+err.Error()+"), so the prompt is held to protect Anca's Reserve. See: homelab codex budget")
					return nil
				}
				runCodexGate(env)
				return nil
			}},
		{Path: []string{"codex", "budget", "turn-end"}, Tier: TierWrite,
			Summary: "Codex Stop hook: records the end of a Borrower turn; prints nothing, always exits 0",
			Run: func(args []string) error {
				env, err := codexBudgetEnvFromOS(codexGateHTTPTimeout, codexGateLockWait)
				if err != nil {
					fmt.Fprintln(os.Stderr, "homelab codex budget turn-end: "+err.Error())
					return nil
				}
				runCodexTurnEnd(env)
				return nil
			}},
	}
}

func codexBudgetViewMain(args []string) error {
	env, err := codexBudgetEnvFromOS(codexHTTPTimeout, codexLockWait)
	if err != nil {
		return err
	}
	err = runCodexView(env, args)
	var tooLong *codexOverrideTooLongError
	if errors.As(err, &tooLong) {
		fmt.Fprintln(os.Stderr, "homelab: "+err.Error())
		os.Exit(2)
	}
	return err
}

// codexBudgetEnv is everything the verbs touch outside their own logic, so
// tests can swap each part.
type codexBudgetEnv struct {
	Store           codexStore
	AuthPath        string
	UsageURL        string
	HTTPTimeout     time.Duration
	LockWait        time.Duration
	User            string // from the uid, never $USER: hooks replay the session's env
	IsAdmin         func() (bool, error)
	Now             func() time.Time
	Loc             *time.Location
	Cfg             codexBudgetConfig
	ForgejoAPI      string
	CredentialsPath string
	Stdin           io.Reader
	Stdout          io.Writer
	Stderr          io.Writer
}

func codexBudgetEnvFromOS(httpTimeout, lockWait time.Duration) (codexBudgetEnv, error) {
	u, err := user.Current()
	if err != nil {
		return codexBudgetEnv{}, fmt.Errorf("who is calling: %w", err)
	}
	dir := os.Getenv("CODEX_BUDGET_DIR")
	if dir == "" {
		dir = codexDefaultDir
	}
	return codexBudgetEnv{
		Store:       codexStore{Dir: dir},
		AuthPath:    codexSharedAuthPath,
		UsageURL:    codexUsageURL,
		HTTPTimeout: httpTimeout,
		LockWait:    lockWait,
		User:        u.Username,
		IsAdmin: func() (bool, error) {
			sudo, err := user.LookupGroup("sudo")
			if err != nil {
				return false, err
			}
			gids, err := u.GroupIds()
			if err != nil {
				return false, err
			}
			for _, g := range gids {
				if g == sudo.Gid {
					return true, nil
				}
			}
			return false, nil
		},
		Now:             time.Now,
		Loc:             time.Local,
		Cfg:             defaultCodexBudgetConfig(),
		ForgejoAPI:      codexForgejoAPI,
		CredentialsPath: filepath.Join(u.HomeDir, ".git-credentials"),
		Stdin:           os.Stdin,
		Stdout:          os.Stdout,
		Stderr:          os.Stderr,
	}, nil
}

// refreshLocked takes a Reading when the last one is older than maxAge and no
// Stop is in force, and adds it (or the Stop a refusal causes) to h. It
// returns whether it took one, and why a due Reading was skipped or failed.
// The caller holds the exclusive lock, so Borrowers prompting at once make
// one request between them (outcome.reading-budget). holdBack makes a failed
// request hold back the next one for maxAge; the timer passes false, so a
// gate request that timed out at the gate's shorter timeout never costs the
// scheduled Reading (reading.schedule).
func (e codexBudgetEnv) refreshLocked(h *codexHistory, maxAge time.Duration, holdBack bool) (bool, string) {
	now := e.Now()
	for _, s := range h.Stops {
		if s.ClearedAt == nil {
			return false, fmt.Sprintf("readings are stopped after HTTP %d at %s", s.Status, s.At.In(e.Loc).Format("2006-01-02 15:04"))
		}
	}
	if rs := codexSortedReadings(h.Readings, now); len(rs) > 0 && now.Sub(rs[len(rs)-1].At) < maxAge {
		return false, ""
	}
	// A request that failed without a refusal holds back the next one for
	// maxAge, so an outage costs one request per 2 min, not one per prompt.
	if a, ok := e.Store.lastFailedAttempt(); holdBack && ok && now.Sub(a.At) < maxAge && !a.At.After(now) {
		return false, fmt.Sprintf("the last request at %s failed (%s); the next try is after %s",
			a.At.In(e.Loc).Format("15:04:05 MST"), a.Error, a.At.Add(maxAge).In(e.Loc).Format("15:04:05 MST"))
	}
	auth, err := loadCodexAuth(e.AuthPath)
	if err != nil {
		return false, err.Error()
	}
	if !auth.Expires.IsZero() && !now.Before(auth.Expires) {
		return false, fmt.Sprintf("the shared sign-in expired at %s (its access token), so no Reading is taken. "+
			"Codex renews the token when a session on the shared sign-in next calls OpenAI. If Borrowers stay refused, "+
			"an admin renews it with one Owner prompt, which the gate does not hold: sudo -iu %s codex exec 'reply ok'",
			auth.Expires.In(e.Loc).Format("2006-01-02 15:04"), e.Cfg.Owner)
	}
	failed := func(err error) (bool, string) {
		if werr := e.Store.writeFailedAttempt(codexAttempt{At: now.UTC(), By: e.User, Error: err.Error()}); werr != nil {
			return false, err.Error() + "; recording the failure: " + werr.Error()
		}
		return false, err.Error()
	}
	ctx, cancel := context.WithTimeout(context.Background(), e.HTTPTimeout)
	defer cancel()
	body, err := fetchCodexUsage(ctx, &http.Client{Timeout: e.HTTPTimeout}, e.UsageURL, auth)
	var refused *codexRefusedError
	if errors.As(err, &refused) {
		stop := codexStop{At: now.UTC(), By: e.User, Status: refused.Status}
		if aerr := codexAppend(e.Store, codexStopsFile, stop); aerr != nil {
			return false, err.Error() + "; writing the Stop failed: " + aerr.Error()
		}
		h.Stops = append(h.Stops, stop)
		return false, err.Error()
	}
	if err != nil {
		return failed(err)
	}
	r, err := parseCodexUsage(body, now, e.User)
	if err != nil {
		return failed(err)
	}
	if err := codexAppend(e.Store, codexReadingsFile, r); err != nil {
		return false, "storing the Reading: " + err.Error()
	}
	h.Readings = append(h.Readings, r)
	return true, ""
}

type codexHookInput struct {
	SessionID string `json:"session_id"`
	TurnID    string `json:"turn_id"`
	// AgentID is set on a subagent's prompt, and on its SubagentStop. A
	// subagent runs in its own thread, often after the parent turn ended, so
	// its turns are gated and recorded like any other.
	AgentID string `json:"agent_id"`
}

func codexReadHookInput(r io.Reader) (codexHookInput, error) {
	var in codexHookInput
	if r == nil {
		return in, nil
	}
	err := json.NewDecoder(io.LimitReader(r, 4<<20)).Decode(&in)
	if errors.Is(err, io.EOF) {
		return in, nil
	}
	if err != nil {
		return in, fmt.Errorf("hook input is not JSON: %w", err)
	}
	return in, nil
}

// codexWriteHook prints the one JSON object Codex reads from the hook. Any
// other stdout text would reach the model, so logs go to stderr only.
func codexWriteHook(w io.Writer, open bool, reason string) {
	if open {
		fmt.Fprintln(w, "{}")
		return
	}
	out, err := json.Marshal(struct {
		Continue   bool   `json:"continue"`
		StopReason string `json:"stopReason"`
	}{false, reason})
	if err != nil {
		out = []byte(`{"continue":false,"stopReason":"Codex budget: gate error"}`)
	}
	fmt.Fprintln(w, string(out))
}

// runCodexGate is the UserPromptSubmit hook. The Owner passes before anything
// else (gate.owner-exempt). For a Borrower every internal error refuses the
// prompt: the hook runs with onFailure=continue, so a crash must never be the
// way a Borrower gets past the gate.
func runCodexGate(e codexBudgetEnv) {
	if e.User == e.Cfg.Owner {
		codexWriteHook(e.Stdout, true, "")
		return
	}
	open, reason := codexGateVerdict(e)
	codexWriteHook(e.Stdout, open, reason)
}

func codexGateVerdict(e codexBudgetEnv) (open bool, reason string) {
	fail := func(err error) (bool, string) {
		fmt.Fprintln(e.Stderr, "homelab codex budget gate: "+err.Error())
		return false, "Codex budget: gate error (" + err.Error() + "), so the prompt is held to protect Anca's Reserve. See: homelab codex budget"
	}
	defer func() {
		if r := recover(); r != nil {
			open, reason = fail(fmt.Errorf("panic: %v", r))
		}
	}()
	in, err := codexReadHookInput(e.Stdin)
	if err != nil {
		return fail(err)
	}
	start := func(at time.Time) codexTurnEvent {
		return codexTurnEvent{At: at.UTC(), User: e.User, SessionID: in.SessionID, TurnID: in.TurnID, AgentID: in.AgentID, Event: "start"}
	}
	// The lock covers the refresh, so Borrowers prompting at once share one
	// request, but not the decision: other prompts need not wait for it.
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return fail(err)
	}
	h, _, err := e.Store.load()
	if err != nil {
		unlock()
		return fail(err)
	}
	if in.AgentID != "" && codexParentTurnRunning(h.Turns, e.User, e.Now(), e.Cfg) {
		// gate.every-prompt: a subagent prompt inside a running turn belongs
		// to a turn that has started, so it runs. It is still recorded, so
		// its usage is Borrower use even if it outlives the parent turn.
		defer unlock()
		if err := codexAppend(e.Store, codexTurnsFile, start(e.Now())); err != nil {
			return fail(fmt.Errorf("recording the turn: %w", err))
		}
		return true, ""
	}
	_, note := e.refreshLocked(&h, codexFreshFor, true)
	unlock()
	now := e.Now()
	v := decideCodexBudget(h, now, e.Cfg)
	if !v.Open {
		msg := v.StopReason(now, e.Loc)
		if v.Rule == codexRuleStale && note != "" {
			msg = strings.Replace(msg, " See:", " Last attempt: "+note+". See:", 1)
		}
		return false, msg
	}
	unlock, err = e.Store.lock(true, e.LockWait)
	if err != nil {
		return fail(fmt.Errorf("recording the turn: %w", err))
	}
	defer unlock()
	if err := codexAppend(e.Store, codexTurnsFile, start(now)); err != nil {
		return fail(fmt.Errorf("recording the turn: %w", err))
	}
	return true, ""
}

// runCodexTurnEnd is the Stop hook: it records a Borrower turn's end
// (turn.recorded). Wired to SubagentStop too, it records a subagent's end
// under its agent_id; without that hook a subagent turn counts as running
// for at most 2h. It prints nothing and never fails the turn.
func runCodexTurnEnd(e codexBudgetEnv) {
	if e.User == e.Cfg.Owner {
		return
	}
	logErr := func(err error) { fmt.Fprintln(e.Stderr, "homelab codex budget turn-end: "+err.Error()) }
	in, err := codexReadHookInput(e.Stdin)
	if err != nil {
		logErr(err)
		return
	}
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		logErr(err)
		return
	}
	defer unlock()
	end := codexTurnEvent{At: e.Now().UTC(), User: e.User, SessionID: in.SessionID, TurnID: in.TurnID, AgentID: in.AgentID, Event: "end"}
	if err := codexAppend(e.Store, codexTurnsFile, end); err != nil {
		logErr(err)
	}
}

// runCodexRead is the timer's verb: trim, take a Reading, file issues for new
// Stops. It fails (exit 1) while a Stop is in force.
func runCodexRead(e codexBudgetEnv) error {
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	now := e.Now()
	if err := e.Store.trim(now.Add(-codexRetention)); err != nil {
		unlock()
		return fmt.Errorf("trim: %w", err)
	}
	h, bad, err := e.Store.load()
	if err != nil {
		unlock()
		return err
	}
	taken, note := e.refreshLocked(&h, codexFreshFor, false)
	unlock()

	if bad > 0 {
		fmt.Fprintf(e.Stderr, "homelab codex budget read: skipped %d malformed line(s)\n", bad)
	}
	switch {
	case taken:
		r := h.Readings[len(h.Readings)-1]
		var parts []string
		for _, w := range r.Windows {
			parts = append(parts, fmt.Sprintf("%s %d%% (resets %s)", w.Kind(), w.UsedPercent, codexClock(w.ResetAt, now, e.Loc)))
		}
		if len(parts) == 0 {
			parts = append(parts, "no usage windows reported")
		}
		if r.LimitReached {
			parts = append(parts, "limit reached")
		}
		fmt.Fprintln(e.Stdout, "reading: "+strings.Join(parts, ", "))
	case note == "":
		fmt.Fprintln(e.Stdout, "skipped: the last Reading is under 2 min old")
	default:
		fmt.Fprintln(e.Stdout, "skipped: "+note)
	}

	var active *codexStop
	for i := range h.Stops {
		if h.Stops[i].ClearedAt == nil {
			active = &h.Stops[i]
			break
		}
	}
	if active == nil {
		return nil
	}
	if err := e.fileStopIssues(h.Stops); err != nil {
		fmt.Fprintln(e.Stderr, "homelab codex budget read: filing the Stop issue: "+err.Error())
	}
	return fmt.Errorf("codex budget readings are stopped after HTTP %d; an admin clears it with: homelab codex budget --clear-stop", active.Status)
}

// fileStopIssues files one issue for each uncleared Stop without one and
// records its number.
func (e codexBudgetEnv) fileStopIssues(stops []codexStop) error {
	var unfiled []codexStop
	for _, s := range stops {
		if s.ClearedAt == nil && s.Issue == nil {
			unfiled = append(unfiled, s)
		}
	}
	if len(unfiled) == 0 {
		return nil
	}
	token, err := codexForgejoToken(e.CredentialsPath)
	if err != nil {
		return err
	}
	client := &http.Client{Timeout: 20 * time.Second}
	filed := map[string]int{}
	for _, s := range unfiled {
		n, err := fileCodexStopIssue(client, e.ForgejoAPI, token, s)
		if err != nil {
			return err
		}
		filed[codexStopKey(s)] = n
		fmt.Fprintf(e.Stdout, "filed issue #%d for the Stop after HTTP %d\n", n, s.Status)
	}
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	defer unlock()
	h, _, err := e.Store.load()
	if err != nil {
		return err
	}
	for i := range h.Stops {
		if n, ok := filed[codexStopKey(h.Stops[i])]; ok && h.Stops[i].Issue == nil {
			num := n
			h.Stops[i].Issue = &num
		}
	}
	return e.Store.writeStops(h.Stops)
}

func codexStopKey(s codexStop) string {
	return fmt.Sprintf("%s|%s|%d", s.At.UTC().Format(time.RFC3339Nano), s.By, s.Status)
}

// codexOverrideTooLongError makes `codex budget --override` exit 2.
type codexOverrideTooLongError struct{ D time.Duration }

func (e *codexOverrideTooLongError) Error() string {
	return fmt.Sprintf("an Override lasts at most %s; %s is too long", codexDur(codexOverrideMax), codexDur(e.D))
}

func codexDur(d time.Duration) string {
	s := strings.TrimSuffix(d.Round(time.Minute).String(), "0s")
	if strings.HasSuffix(s, "h0m") {
		s = strings.TrimSuffix(s, "0m")
	}
	return s
}

// runCodexView is `codex budget`: the budget table, or an Override, or
// clearing a Stop.
func runCodexView(e codexBudgetEnv, args []string) error {
	var (
		asJSON, clearStop, override bool
		ownerAway, ownerBack        bool
		dur                         = codexOverrideDefault
	)
	for i := 0; i < len(args); i++ {
		if !strings.HasPrefix(args[i], "-") {
			return fmt.Errorf("unexpected argument %q", args[i])
		}
		name, value, hasValue := flagToken(args[i])
		switch name {
		case "json":
			asJSON = true
		case "clear-stop":
			clearStop = true
		case "owner-away", "owner-back":
			// A value would read as a direction (--owner-away=false) and be lost.
			if hasValue {
				return fmt.Errorf("--%s takes no value; use --owner-away or --owner-back", name)
			}
			ownerAway, ownerBack = ownerAway || name == "owner-away", ownerBack || name == "owner-back"
		case "override":
			override = true
			if !hasValue && i+1 < len(args) && !strings.HasPrefix(args[i+1], "-") {
				i++
				value, hasValue = args[i], true
			}
			if hasValue {
				d, err := time.ParseDuration(value)
				if err != nil || d <= 0 {
					return fmt.Errorf("--override needs a duration like 2h or 90m, not %q", value)
				}
				dur = d
			}
		default:
			return fmt.Errorf("unknown flag %q (codex budget [--json] | --override [D] | --clear-stop | --owner-away | --owner-back)", args[i])
		}
	}
	actions := 0
	for _, on := range []bool{override, clearStop, ownerAway, ownerBack} {
		if on {
			actions++
		}
	}
	switch {
	case actions > 1:
		return fmt.Errorf("--override, --clear-stop, --owner-away and --owner-back are separate actions; run them one at a time")
	case ownerAway || ownerBack:
		return e.setOwnerAway(ownerAway, asJSON)
	case override:
		return e.setOverride(dur, asJSON)
	case clearStop:
		return e.clearStops()
	}
	return e.view(asJSON)
}

func (e codexBudgetEnv) setOverride(d time.Duration, asJSON bool) error {
	if d > codexOverrideMax {
		return &codexOverrideTooLongError{D: d}
	}
	now := e.Now().UTC()
	o := codexOverride{At: now, User: e.User, Until: now.Add(d)}
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	defer unlock()
	if err := codexAppend(e.Store, codexOverridesFile, o); err != nil {
		return err
	}
	if asJSON {
		b, err := json.Marshal(o)
		if err != nil {
			return err
		}
		fmt.Fprintln(e.Stdout, string(b))
		return nil
	}
	fmt.Fprintf(e.Stdout, "Override by %s for %s, until %s. Borrowers may go past the Allowance until then; the Ceiling and any Yield still apply.\n",
		o.User, codexDur(d), codexClock(o.Until, now, e.Loc))
	return nil
}

// setOwnerAway records the Owner going away or coming back (away.switch).
// Only an admin or the Owner herself may switch.
func (e codexBudgetEnv) setOwnerAway(away, asJSON bool) error {
	if e.User != e.Cfg.Owner {
		admin, err := e.IsAdmin()
		if err != nil {
			return fmt.Errorf("checking admin rights: %w", err)
		}
		if !admin {
			return fmt.Errorf("only an admin (group sudo) or %s sets the Owner away or back; %s is neither", e.Cfg.Owner, e.User)
		}
	}
	sw := codexOwnerSwitch{At: e.Now().UTC(), User: e.User, Away: away}
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	defer unlock()
	if err := codexAppend(e.Store, codexOwnerFile, sw); err != nil {
		return err
	}
	if asJSON {
		b, err := json.Marshal(sw)
		if err != nil {
			return err
		}
		fmt.Fprintln(e.Stdout, string(b))
		return nil
	}
	if away {
		fmt.Fprintf(e.Stdout, "Owner away, set by %s. Borrowers may use up to the Ceiling (%d%% weekly, %d%% 5h) until --owner-back; the Yield still applies.\n",
			sw.User, e.Cfg.CeilingWeekly, e.Cfg.CeilingFiveHour)
		return nil
	}
	fmt.Fprintf(e.Stdout, "Owner back, set by %s. The Reserve rules apply again.\n", sw.User)
	return nil
}

func (e codexBudgetEnv) clearStops() error {
	admin, err := e.IsAdmin()
	if err != nil {
		return fmt.Errorf("checking admin rights: %w", err)
	}
	if !admin {
		return fmt.Errorf("only an admin (group sudo) clears a Stop; %s is not one", e.User)
	}
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	defer unlock()
	h, _, err := e.Store.load()
	if err != nil {
		return err
	}
	now := e.Now().UTC()
	cleared := 0
	for i := range h.Stops {
		if h.Stops[i].ClearedAt == nil {
			t := now
			h.Stops[i].ClearedAt = &t
			cleared++
		}
	}
	if cleared == 0 {
		fmt.Fprintln(e.Stdout, "no Stop to clear")
		return nil
	}
	if err := e.Store.writeStops(h.Stops); err != nil {
		return err
	}
	fmt.Fprintf(e.Stdout, "cleared %d Stop(s); Readings resume with the next prompt or timer run\n", cleared)
	return nil
}

type codexViewWindow struct {
	Kind        string    `json:"kind"`
	Seconds     int64     `json:"seconds"`
	UsedPercent int       `json:"used_percent"`
	Reserve     float64   `json:"reserve"`
	Allowance   float64   `json:"allowance"`
	ResetAt     time.Time `json:"reset_at"`
}

type codexViewYield struct {
	Window string    `json:"window"`
	Before int       `json:"before"`
	After  int       `json:"after"`
	Since  time.Time `json:"since"`
	Until  time.Time `json:"until"`
}

type codexViewJSON struct {
	Open              bool              `json:"open"`
	Rule              string            `json:"rule"`
	Verdict           string            `json:"verdict"`
	Reason            string            `json:"reason,omitempty"`
	Until             *time.Time        `json:"until"`
	UntilApprox       bool              `json:"until_approx"`
	Windows           []codexViewWindow `json:"windows"`
	StartReserve      float64           `json:"start_reserve"`
	ReadingAt         *time.Time        `json:"reading_at"`
	ReadingAgeSeconds *float64          `json:"reading_age_seconds"`
	RefreshError      string            `json:"refresh_error,omitempty"`
	Yield             *codexViewYield   `json:"yield"`
	Override          *codexOverride    `json:"override"`
	OwnerAway         *codexOwnerSwitch `json:"owner_away"`
	Stop              *codexStop        `json:"stop"`
}

func (e codexBudgetEnv) view(asJSON bool) error {
	unlock, err := e.Store.lock(true, e.LockWait)
	if err != nil {
		return err
	}
	h, bad, err := e.Store.load()
	if err != nil {
		unlock()
		return err
	}
	_, note := e.refreshLocked(&h, codexFreshFor, true)
	unlock()
	if bad > 0 {
		fmt.Fprintf(e.Stderr, "homelab codex budget: skipped %d malformed line(s)\n", bad)
	}
	now := e.Now()
	v := decideCodexBudget(h, now, e.Cfg)

	out := codexViewJSON{Open: v.Open, Rule: string(v.Rule), Verdict: v.Line(now, e.Loc), StartReserve: v.StartReserve,
		RefreshError: note, Override: v.Override, OwnerAway: v.Away, Stop: v.Stop, Windows: []codexViewWindow{}}
	if out.Rule == "" {
		out.Rule = "open"
	}
	if !v.Open {
		out.Reason = v.StopReason(now, e.Loc)
	}
	if !v.Until.IsZero() {
		u := v.Until
		out.Until, out.UntilApprox = &u, v.UntilApprox
	}
	if v.Latest != nil {
		at := v.Latest.At
		age := now.Sub(at).Seconds()
		out.ReadingAt, out.ReadingAgeSeconds = &at, &age
		for i, w := range v.Latest.Windows {
			st := v.Windows[i]
			out.Windows = append(out.Windows, codexViewWindow{Kind: st.Kind, Seconds: w.Seconds, UsedPercent: st.UsedPercent,
				Reserve: st.Reserve, Allowance: st.Allowance, ResetAt: st.ResetAt})
		}
	}
	if v.Yield != nil {
		out.Yield = &codexViewYield{Window: v.Yield.Window, Before: v.Yield.Before, After: v.Yield.After, Since: v.Yield.To.At, Until: v.Yield.Until}
	}
	if asJSON {
		enc := json.NewEncoder(e.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(out)
	}

	w := e.Stdout
	fmt.Fprintln(w, "Codex budget: what Borrowers may use of Anca's shared Codex account")
	if len(out.Windows) == 0 {
		fmt.Fprintln(w, "No usage windows in the last Reading.")
	} else {
		tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
		fmt.Fprintln(tw, "WINDOW\tUSED\tRESERVE\tALLOWANCE\tRESETS")
		for _, win := range out.Windows {
			fmt.Fprintf(tw, "%s\t%d%%\t%s\t%s\t%s\n", win.Kind, win.UsedPercent, codexPct(win.Reserve), codexPct(win.Allowance),
				win.ResetAt.In(e.Loc).Format("Mon 2 Jan 15:04"))
		}
		_ = tw.Flush()
	}
	if v.Latest != nil {
		fmt.Fprintf(w, "Reading: %s old (%s, by %s)\n", codexAge(now.Sub(v.Latest.At)), v.Latest.At.In(e.Loc).Format("Mon 2 Jan 15:04"), v.Latest.By)
	} else {
		fmt.Fprintln(w, "Reading: none stored")
	}
	if note != "" {
		fmt.Fprintln(w, "Last refresh: "+note)
	}
	if v.Away != nil {
		fmt.Fprintf(w, "Owner away since %s, set by %s: the Reserve is 100 minus the Ceiling until --owner-back\n",
			codexClock(v.Away.At, now, e.Loc), v.Away.User)
	} else {
		learned := "the default until 28 days of Readings"
		if v.StartReserve != e.Cfg.DefaultStart {
			learned = "learned from Anca's highest week + 10"
		}
		fmt.Fprintf(w, "Weekly Reserve starts at %s (%s) and falls to 10%% at the reset\n", codexPct(v.StartReserve), learned)
	}
	if v.Yield != nil {
		fmt.Fprintf(w, "Yield to Anca until %s (%s window %d%% -> %d%% at %s)\n", codexClock(v.Yield.Until, now, e.Loc),
			v.Yield.Window, v.Yield.Before, v.Yield.After, codexClock(v.Yield.To.At, now, e.Loc))
	}
	if v.Override != nil {
		fmt.Fprintf(w, "Override by %s until %s\n", v.Override.User, codexClock(v.Override.Until, now, e.Loc))
	}
	fmt.Fprintln(w, "Verdict: "+out.Verdict)
	return nil
}
