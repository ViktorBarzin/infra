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

// homelab codex budget: Readings of the Shared Codex account's usage
// (specs/001-codex-budget, contracts/cli.md). It shows the numbers and
// gates nothing.

const (
	codexFreshFor    = 2 * time.Minute // reading.schedule: refresh a Reading older than this
	codexHTTPTimeout = 3 * time.Second
	codexLockWait    = 30 * time.Second
)

func codexBudgetCommands() []Command {
	return []Command{
		{Path: []string{"codex", "budget"}, Tier: TierWrite,
			Summary: "the shared Codex account's usage: both windows with percent used and reset time: codex budget [--json] | --clear-stop (admins)",
			Run: func(args []string) error {
				env, err := codexBudgetEnvFromOS()
				if err != nil {
					return err
				}
				return runCodexView(env, args)
			}},
		{Path: []string{"codex", "budget", "read"}, Tier: TierWrite,
			Summary: "take a Reading of the shared Codex account's usage, file an issue for a new Stop, trim old records (the 30-min timer)",
			Run: func(args []string) error {
				if len(args) > 0 {
					return fmt.Errorf("codex budget read takes no arguments")
				}
				env, err := codexBudgetEnvFromOS()
				if err != nil {
					return err
				}
				return runCodexRead(env)
			}},
	}
}

// codexBudgetEnv is everything the verbs touch outside their own logic, so
// tests can swap each part.
type codexBudgetEnv struct {
	Store           codexStore
	AuthPath        string
	UsageURL        string
	HTTPTimeout     time.Duration
	LockWait        time.Duration
	User            string // from the uid, never $USER
	IsAdmin         func() (bool, error)
	Now             func() time.Time
	Loc             *time.Location
	ForgejoAPI      string
	CredentialsPath string
	Stdout          io.Writer
	Stderr          io.Writer
}

func codexBudgetEnvFromOS() (codexBudgetEnv, error) {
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
		HTTPTimeout: codexHTTPTimeout,
		LockWait:    codexLockWait,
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
		ForgejoAPI:      codexForgejoAPI,
		CredentialsPath: filepath.Join(u.HomeDir, ".git-credentials"),
		Stdout:          os.Stdout,
		Stderr:          os.Stderr,
	}, nil
}

// refreshLocked takes a Reading when the last one is older than maxAge and no
// Stop is in force, and adds it (or the Stop a refusal causes) to h. It
// returns whether it took one, and why a due Reading was skipped or failed.
// The caller holds the exclusive lock, so views run at once make one request
// between them (outcome.reading-budget). holdBack makes a failed request hold
// back the next one for maxAge; the timer passes false, so a failed view
// request never costs the scheduled Reading (reading.schedule).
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
	// maxAge, so an outage costs one request per 2 min, not one per view.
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
			"Codex renews the token when a session on the shared sign-in next calls OpenAI, for example: codex exec 'reply ok'",
			auth.Expires.In(e.Loc).Format("2006-01-02 15:04"))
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

// runCodexView is `codex budget`: the usage view, or clearing a Stop.
func runCodexView(e codexBudgetEnv, args []string) error {
	var asJSON, clearStop bool
	for _, a := range args {
		switch a {
		case "--json", "-json":
			asJSON = true
		case "--clear-stop", "-clear-stop":
			clearStop = true
		default:
			return fmt.Errorf("unknown argument %q (codex budget [--json] | --clear-stop)", a)
		}
	}
	if clearStop {
		return e.clearStops()
	}
	return e.view(asJSON)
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
	ResetAt     time.Time `json:"reset_at"`
}

type codexViewJSON struct {
	Windows           []codexViewWindow `json:"windows"`
	LimitReached      bool              `json:"limit_reached"`
	ReadingAt         *time.Time        `json:"reading_at"`
	ReadingAgeSeconds *float64          `json:"reading_age_seconds"`
	RefreshError      string            `json:"refresh_error,omitempty"`
	Stop              *codexStop        `json:"stop"`
}

// view prints the latest Reading, taking a new one first when it is over
// 2 min old.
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
	out := codexViewJSON{Windows: []codexViewWindow{}, RefreshError: note, Stop: h.activeStop()}
	var latest *codexReading
	if rs := codexSortedReadings(h.Readings, now); len(rs) > 0 {
		latest = &rs[len(rs)-1]
		at := latest.At
		age := now.Sub(at).Seconds()
		out.ReadingAt, out.ReadingAgeSeconds, out.LimitReached = &at, &age, latest.LimitReached
		for _, w := range latest.Windows {
			out.Windows = append(out.Windows, codexViewWindow{Kind: w.Kind(), Seconds: w.Seconds, UsedPercent: w.UsedPercent, ResetAt: w.ResetAt})
		}
	}
	if asJSON {
		enc := json.NewEncoder(e.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(out)
	}

	w := e.Stdout
	fmt.Fprintln(w, "Codex usage of Anca's shared Codex account")
	if len(out.Windows) == 0 {
		fmt.Fprintln(w, "No usage windows in the last Reading.")
	} else {
		tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
		fmt.Fprintln(tw, "WINDOW\tUSED\tRESETS")
		for _, win := range out.Windows {
			fmt.Fprintf(tw, "%s\t%d%%\t%s\n", win.Kind, win.UsedPercent, win.ResetAt.In(e.Loc).Format("Mon 2 Jan 15:04"))
		}
		_ = tw.Flush()
	}
	if latest != nil {
		fmt.Fprintf(w, "Reading: %s old (%s, by %s)\n", codexAge(now.Sub(latest.At)), latest.At.In(e.Loc).Format("Mon 2 Jan 15:04"), latest.By)
		if latest.LimitReached {
			fmt.Fprintln(w, "OpenAI reports a limit reached")
		}
	} else {
		fmt.Fprintln(w, "Reading: none stored")
	}
	if note != "" {
		fmt.Fprintln(w, "Last refresh: "+note)
	}
	if st := out.Stop; st != nil {
		s := fmt.Sprintf("Readings stopped after HTTP %d at %s", st.Status, codexClock(st.At, now, e.Loc))
		if st.Issue != nil {
			s += fmt.Sprintf(" (issue #%d)", *st.Issue)
		}
		fmt.Fprintln(w, s+"; an admin clears it with: homelab codex budget --clear-stop")
	}
	return nil
}
