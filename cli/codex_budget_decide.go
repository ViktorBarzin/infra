package main

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"
)

// The Codex budget decides whether a Borrower may start a Codex turn on the
// Shared Codex account (specs/001-codex-budget). Everything here is pure: the
// verdict is derived from the stored history and the clock alone, so the Yield
// and the learned Reserve need no state of their own.

const (
	codexOwner           = "ancamilea"
	codexFiveHourSeconds = 5 * 60 * 60
	codexWeekSeconds     = 7 * 24 * 60 * 60
	// The weekly Reserve at the reset (reserve.weekly-shrinks).
	codexWeeklyEndReserve = 10
)

// codexWindow is one Usage window in a Reading.
type codexWindow struct {
	Seconds     int64     `json:"seconds"`
	UsedPercent int       `json:"used_percent"`
	ResetAt     time.Time `json:"reset_at"`
}

// Kind classifies a window by its length: a day or longer is the weekly kind,
// shorter is the 5h kind. OpenAI does not keep 5h in the primary slot.
func (w codexWindow) Kind() string {
	if w.Seconds >= 24*60*60 {
		return "weekly"
	}
	return "5h"
}

func (w codexWindow) length() time.Duration { return time.Duration(w.Seconds) * time.Second }

type codexReading struct {
	At           time.Time     `json:"at"`
	By           string        `json:"by"`
	Windows      []codexWindow `json:"windows"`
	LimitReached bool          `json:"limit_reached"`
}

func (r codexReading) window(kind string) (codexWindow, bool) {
	for _, w := range r.Windows {
		if w.Kind() == kind {
			return w, true
		}
	}
	return codexWindow{}, false
}

type codexTurnEvent struct {
	At        time.Time `json:"at"`
	User      string    `json:"user"`
	SessionID string    `json:"session_id"`
	TurnID    string    `json:"turn_id"`
	// AgentID is set on a subagent's turn. Its end comes from SubagentStop,
	// not Stop, so it pairs with its own start, never with the parent's.
	AgentID string `json:"agent_id,omitempty"`
	Event   string `json:"event"` // "start" or "end"
}

type codexOverride struct {
	At    time.Time `json:"at"`
	User  string    `json:"user"`
	Until time.Time `json:"until"`
}

type codexStop struct {
	At        time.Time  `json:"at"`
	By        string     `json:"by"`
	Status    int        `json:"status"`
	Issue     *int       `json:"issue"`
	ClearedAt *time.Time `json:"cleared_at"`
}

// codexOwnerSwitch records the Owner going away or coming back (away.switch).
type codexOwnerSwitch struct {
	At   time.Time `json:"at"`
	User string    `json:"user"`
	Away bool      `json:"away"`
}

type codexHistory struct {
	Readings  []codexReading
	Turns     []codexTurnEvent
	Overrides []codexOverride
	Stops     []codexStop
	Owner     []codexOwnerSwitch
}

type codexBudgetConfig struct {
	Owner           string
	FiveHourReserve float64
	DefaultStart    float64
	MinStart        float64
	MaxStart        float64
	LearnAfter      time.Duration
	CeilingWeekly   int
	CeilingFiveHour int
	StaleAfter      time.Duration
	TurnSlack       time.Duration
	OpenTurnCap     time.Duration
	YieldNoFiveHour time.Duration
}

func defaultCodexBudgetConfig() codexBudgetConfig {
	return codexBudgetConfig{
		Owner:           codexOwner,
		FiveHourReserve: 30,
		DefaultStart:    50,
		MinStart:        20,
		MaxStart:        90,
		LearnAfter:      28 * 24 * time.Hour,
		CeilingWeekly:   90,
		CeilingFiveHour: 80,
		StaleAfter:      30 * time.Minute,
		TurnSlack:       5 * time.Minute,
		OpenTurnCap:     2 * time.Hour,
		YieldNoFiveHour: 5 * time.Hour,
	}
}

type codexRule string

const (
	codexRuleNone      codexRule = ""
	codexRuleStop      codexRule = "stop"
	codexRuleStale     codexRule = "stale"
	codexRuleLimit     codexRule = "limit"
	codexRuleNoWindows codexRule = "no-windows"
	codexRuleCeiling   codexRule = "ceiling"
	codexRuleYield     codexRule = "yield"
	codexRuleAllowance codexRule = "allowance"
)

// codexYield is a period in which Borrowers wait for the Owner.
type codexYield struct {
	From   codexReading // earlier Reading of the rising pair
	To     codexReading // later Reading, which triggered the Yield
	Window string       // the window that rose most
	Before int
	After  int
	Until  time.Time
}

type codexWindowStatus struct {
	Kind        string
	UsedPercent int
	Reserve     float64
	Allowance   float64
	ResetAt     time.Time
}

type codexVerdict struct {
	Open bool
	Rule codexRule
	// The window, its percent used and the limit it hit (Allowance or Ceiling).
	Window  string
	Used    int
	Limit   float64
	Reserve float64
	// Until is when the gate opens again: the latest opening time of every
	// rule that fails now, zero when unknown. UntilApprox marks a weekly
	// Allowance estimate, which holds only if usage does not rise.
	Until       time.Time
	UntilApprox bool
	ResetAt     time.Time

	StartReserve float64
	Windows      []codexWindowStatus
	Latest       *codexReading
	Stop         *codexStop
	Yield        *codexYield
	Override     *codexOverride
	// Away is the switch that set the Owner away, nil while she is present.
	Away *codexOwnerSwitch
}

// codexWeeklyReserve falls in a straight line from start at the window's start
// to the end Reserve (10) at its reset (reserve.weekly-shrinks).
func codexWeeklyReserve(start float64, w codexWindow, t time.Time) float64 {
	const end = codexWeeklyEndReserve
	frac := 0.0
	if l := w.length(); l > 0 {
		frac = float64(w.ResetAt.Sub(t)) / float64(l)
	}
	frac = math.Max(0, math.Min(1, frac))
	return end + (start-end)*frac
}

// codexReserve is a window's Reserve at t. While the Owner is away it is 100
// minus the window's Ceiling, so the Ceiling is the only limit (away.ceiling-only).
func codexReserve(cfg codexBudgetConfig, start float64, w codexWindow, t time.Time, away bool) float64 {
	if away {
		return float64(100 - codexCeiling(cfg, w))
	}
	if w.Kind() == "5h" {
		return cfg.FiveHourReserve
	}
	return codexWeeklyReserve(start, w, t)
}

// decideCodexBudget returns the verdict for a Borrower prompt at now. The rules
// apply in the order of data-model.md: Stop or stale Reading, limit reached,
// Ceiling, Yield, Allowance (skipped by an Override), open. A Reading with no
// usage windows closes after the limit rule: the gate cannot check what it
// cannot see, and it fails closed for Borrowers.
func decideCodexBudget(h codexHistory, now time.Time, cfg codexBudgetConfig) (v codexVerdict) {
	readings := codexSortedReadings(h.Readings, now)
	yields := codexYields(readings, h.Turns, now, cfg)
	v = codexVerdict{StartReserve: codexLearnedStart(readings, yields, now, cfg), Away: codexOwnerAway(h.Owner, now)}
	if len(readings) > 0 {
		latest := readings[len(readings)-1]
		v.Latest = &latest
		for _, w := range latest.Windows {
			r := codexReserve(cfg, v.StartReserve, w, now, v.Away != nil)
			v.Windows = append(v.Windows, codexWindowStatus{Kind: w.Kind(), UsedPercent: w.UsedPercent, Reserve: r, Allowance: 100 - r, ResetAt: w.ResetAt})
		}
	}
	for i := range h.Overrides {
		o := h.Overrides[i]
		if !o.At.After(now) && now.Before(o.Until) && (v.Override == nil || o.Until.After(v.Override.Until)) {
			v.Override = &o
		}
	}
	for i := range yields {
		y := yields[i]
		if y.Until.After(now) && (v.Yield == nil || y.Until.After(v.Yield.Until)) {
			v.Yield = &y
		}
	}

	for i := range h.Stops {
		if h.Stops[i].ClearedAt == nil {
			s := h.Stops[i]
			v.Stop = &s
			v.Rule = codexRuleStop
			return v
		}
	}
	if v.Latest == nil || now.Sub(v.Latest.At) >= cfg.StaleAfter {
		v.Rule = codexRuleStale
		return v
	}
	latest := *v.Latest
	// The named result lets every closed verdict below get its opening time.
	defer func() {
		if !v.Open {
			v.Until, v.UntilApprox = codexOpensAt(v, latest, cfg)
		}
	}()
	if latest.LimitReached {
		v.Rule = codexRuleLimit
		return v
	}
	if len(latest.Windows) == 0 {
		v.Rule = codexRuleNoWindows
		return v
	}
	for _, w := range latest.Windows {
		if ceiling := codexCeiling(cfg, w); w.UsedPercent >= ceiling {
			v.Rule, v.Window, v.Used, v.Limit = codexRuleCeiling, w.Kind(), w.UsedPercent, float64(ceiling)
			v.ResetAt = w.ResetAt
			return v
		}
	}
	if v.Yield != nil {
		v.Rule, v.Window, v.Used = codexRuleYield, v.Yield.Window, v.Yield.After
		return v
	}
	if v.Override == nil {
		for i, w := range latest.Windows {
			st := v.Windows[i]
			if float64(w.UsedPercent) < st.Allowance {
				continue
			}
			v.Rule, v.Window, v.Used, v.Limit, v.Reserve = codexRuleAllowance, w.Kind(), w.UsedPercent, st.Allowance, st.Reserve
			v.ResetAt = w.ResetAt
			return v
		}
	}
	v.Open = true
	return v
}

// codexOwnerAway returns the switch that started the current away period, or
// nil when the latest switch at or before now says the Owner is present. With
// no switch she is present (away.switch). A repeated --owner-away does not
// move the start (away.shown).
func codexOwnerAway(switches []codexOwnerSwitch, now time.Time) *codexOwnerSwitch {
	past := make([]codexOwnerSwitch, 0, len(switches))
	for _, s := range switches {
		if !s.At.After(now) {
			past = append(past, s)
		}
	}
	sort.SliceStable(past, func(i, j int) bool { return past[i].At.Before(past[j].At) })
	if len(past) == 0 || !past[len(past)-1].Away {
		return nil
	}
	start := len(past) - 1
	for start > 0 && past[start-1].Away {
		start--
	}
	return &past[start]
}

func codexCeiling(cfg codexBudgetConfig, w codexWindow) int {
	if w.Kind() == "5h" {
		return cfg.CeilingFiveHour
	}
	return cfg.CeilingWeekly
}

// codexOpensAt is when a closed gate opens again if usage does not rise: the
// latest opening time over every rule that fails now (gate.explains-refusal).
// A 5h window over its Allowance opens at its reset, but a weekly window over
// its Allowance may hold the gate shut long after that. approx is true when
// the answer is the weekly Allowance estimate.
func codexOpensAt(v codexVerdict, latest codexReading, cfg codexBudgetConfig) (until time.Time, approx bool) {
	later := func(t time.Time, est bool) {
		if t.After(until) {
			until, approx = t, est
		}
	}
	if latest.LimitReached {
		later(codexLimitReset(latest), false)
	}
	for _, w := range latest.Windows {
		if w.UsedPercent >= codexCeiling(cfg, w) {
			later(w.ResetAt, false)
		}
	}
	if v.Yield != nil {
		later(v.Yield.Until, false)
	}
	// An Override skips the Allowance only while it lasts. While the Owner is
	// away the Allowance is the Ceiling, handled above.
	if v.Away != nil || (v.Override != nil && v.Override.Until.After(until)) {
		return until, approx
	}
	for i, w := range latest.Windows {
		if float64(w.UsedPercent) < v.Windows[i].Allowance {
			continue
		}
		if w.Kind() == "weekly" {
			t := codexWeeklyOpensAt(v.StartReserve, w)
			later(t, t.Before(w.ResetAt))
		} else {
			later(w.ResetAt, false)
		}
	}
	return until, approx
}

// codexWeeklyOpensAt is when the shrinking weekly Reserve lets used% through,
// if usage does not rise: the first t with used < 100 - reserve(t).
func codexWeeklyOpensAt(start float64, w codexWindow) time.Time {
	headroom := 100 - codexWeeklyEndReserve - float64(w.UsedPercent) // reserve(t) - 10 must fall below this
	if headroom <= 0 || start <= codexWeeklyEndReserve {
		return w.ResetAt
	}
	frac := headroom / (start - codexWeeklyEndReserve)
	if frac >= 1 {
		return w.ResetAt.Add(-w.length())
	}
	// Strictly below: one minute past the crossing point.
	return w.ResetAt.Add(-time.Duration(frac * float64(w.length()))).Truncate(time.Minute).Add(time.Minute)
}

func codexLimitReset(r codexReading) time.Time {
	var full, soonest time.Time
	for _, w := range r.Windows {
		if w.UsedPercent >= 100 && w.ResetAt.After(full) {
			full = w.ResetAt
		}
		if soonest.IsZero() || w.ResetAt.Before(soonest) {
			soonest = w.ResetAt
		}
	}
	if !full.IsZero() {
		return full
	}
	return soonest
}

// codexSortedReadings drops Readings from the future and sorts by time.
func codexSortedReadings(rs []codexReading, now time.Time) []codexReading {
	out := make([]codexReading, 0, len(rs))
	for _, r := range rs {
		if !r.At.After(now) {
			out = append(out, r)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].At.Before(out[j].At) })
	return out
}

type codexSpan struct{ from, to time.Time }

// codexBorrowerSpans pairs Borrower turn starts with their ends. A start with
// no end runs until min(start + 2h, now); an end with no start is a moment.
// The spans come back sorted by start.
func codexBorrowerSpans(turns []codexTurnEvent, now time.Time, cfg codexBudgetConfig) []codexSpan {
	type key struct{ user, session, turn, agent string }
	starts := map[key]time.Time{}
	ends := map[key]time.Time{}
	for _, e := range turns {
		if e.User == cfg.Owner {
			continue
		}
		k := key{e.User, e.SessionID, e.TurnID, e.AgentID}
		switch e.Event {
		case "start":
			if s, ok := starts[k]; !ok || e.At.Before(s) {
				starts[k] = e.At
			}
		case "end":
			if s, ok := ends[k]; !ok || e.At.After(s) {
				ends[k] = e.At
			}
		}
	}
	spans := make([]codexSpan, 0, len(starts)+len(ends))
	for k, s := range starts {
		e, ok := ends[k]
		if !ok || e.Before(s) {
			e = s.Add(cfg.OpenTurnCap)
			if e.After(now) {
				e = now
			}
		}
		spans = append(spans, codexSpan{s, e})
	}
	for k, e := range ends {
		if _, ok := starts[k]; !ok {
			spans = append(spans, codexSpan{e, e})
		}
	}
	sort.Slice(spans, func(i, j int) bool { return spans[i].from.Before(spans[j].from) })
	return spans
}

// codexParentTurnRunning reports whether user has a main (non-subagent) turn
// that started and has not ended, within the 2h cap. A subagent prompt sent
// while it runs belongs to a turn that has started, which must finish
// (gate.every-prompt). A subagent runs in its own thread with its own
// session_id, so the match is by user, not by session.
func codexParentTurnRunning(turns []codexTurnEvent, user string, now time.Time, cfg codexBudgetConfig) bool {
	var main []codexTurnEvent
	for _, e := range turns {
		if e.User == user && e.AgentID == "" {
			main = append(main, e)
		}
	}
	for _, s := range codexBorrowerSpans(main, now, cfg) {
		if !s.to.Before(now) {
			return true
		}
	}
	return false
}

// codexSpanIndex answers "does any Borrower span touch [from, to]?" in
// O(log n): spans sorted by start, with the running latest end.
type codexSpanIndex struct {
	spans  []codexSpan
	maxEnd []time.Time
}

func newCodexSpanIndex(spans []codexSpan) codexSpanIndex {
	idx := codexSpanIndex{spans: spans, maxEnd: make([]time.Time, len(spans))}
	for i, s := range spans {
		idx.maxEnd[i] = s.to
		if i > 0 && idx.maxEnd[i-1].After(s.to) {
			idx.maxEnd[i] = idx.maxEnd[i-1]
		}
	}
	return idx
}

func (idx codexSpanIndex) overlaps(from, to time.Time) bool {
	// n is the count of spans that start at or before to.
	n := sort.Search(len(idx.spans), func(i int) bool { return idx.spans[i].from.After(to) })
	return n > 0 && !idx.maxEnd[n-1].Before(from)
}

// codexRise is how far a window rose from a to b. A window that reset in
// between started again from 0. When either Reading lacks the window there
// is no rise: a Reading with rate_limit null says nothing about usage.
func codexRise(a, b codexReading, kind string) (before, after int, ok bool) {
	wb, okb := b.window(kind)
	wa, oka := a.window(kind)
	if !okb || !oka {
		return 0, 0, false
	}
	d := wb.ResetAt.Sub(wa.ResetAt)
	if d < 0 {
		d = -d
	}
	if d > 5*time.Minute {
		return 0, wb.UsedPercent, true
	}
	return wa.UsedPercent, wb.UsedPercent, true
}

// codexYields finds every Yield (yield.owner-activity) in readings, which are
// sorted: a rise of 1 point or more in either window between consecutive
// Readings with no Borrower turn in [earlier - 5 min, later]. A Reading that
// lacks a window is skipped for that window, so the rise is measured from the
// last Reading that reported it. It lasts until the later Reading's 5h reset,
// or 5h after it when no 5h window is reported. The cost is
// O((readings + turns) log turns), so 12 weeks of history stay well inside
// the gate's 2 s (outcome.gate-fast).
func codexYields(readings []codexReading, turns []codexTurnEvent, now time.Time, cfg codexBudgetConfig) []codexYield {
	spans := newCodexSpanIndex(codexBorrowerSpans(turns, now, cfg))
	kinds := []string{"5h", "weekly"}
	last := map[string]int{}
	var out []codexYield
	for i, b := range readings {
		y := codexYield{To: b}
		best := 0
		for _, kind := range kinds {
			j, seen := last[kind]
			if !seen {
				continue
			}
			before, after, ok := codexRise(readings[j], b, kind)
			if ok && after-before >= 1 && after-before > best {
				best = after - before
				y.From, y.Window, y.Before, y.After = readings[j], kind, before, after
			}
		}
		for _, kind := range kinds {
			if _, ok := b.window(kind); ok {
				last[kind] = i
			}
		}
		if best == 0 || spans.overlaps(y.From.At.Add(-cfg.TurnSlack), b.At) {
			continue
		}
		if w, ok := b.window("5h"); ok {
			y.Until = w.ResetAt
		} else {
			y.Until = b.At.Add(cfg.YieldNoFiveHour)
		}
		out = append(out, y)
	}
	return out
}

// codexStartReserve is the starting weekly Reserve (reserve.learned): 50 until
// there are 28 days of Readings, then the Owner's highest attributed use in a
// complete weekly window plus 10, clamped to [20, 90]. Attributed use is the
// sum of the weekly rises that started a Yield.
func codexStartReserve(h codexHistory, now time.Time, cfg codexBudgetConfig) float64 {
	readings := codexSortedReadings(h.Readings, now)
	return codexLearnedStart(readings, codexYields(readings, h.Turns, now, cfg), now, cfg)
}

// codexLearnedStart is codexStartReserve from sorted Readings and their Yields.
func codexLearnedStart(readings []codexReading, yields []codexYield, now time.Time, cfg codexBudgetConfig) float64 {
	if len(readings) == 0 || now.Sub(readings[0].At) < cfg.LearnAfter {
		return cfg.DefaultStart
	}
	first := readings[0].At
	type week struct {
		reset time.Time
		start time.Time
		used  int
	}
	var weeks []week
	for _, y := range yields {
		before, after, ok := codexRise(y.From, y.To, "weekly")
		if !ok || after <= before {
			continue
		}
		w, _ := y.To.window("weekly")
		found := false
		for i := range weeks {
			if d := weeks[i].reset.Sub(w.ResetAt); d > -time.Hour && d < time.Hour {
				weeks[i].used += after - before
				found = true
				break
			}
		}
		if !found {
			weeks = append(weeks, week{reset: w.ResetAt, start: w.ResetAt.Add(-w.length()), used: after - before})
		}
	}
	peak := 0
	for _, w := range weeks {
		complete := !w.reset.After(now) && !w.start.Before(first.Add(-time.Hour))
		if complete && w.used > peak {
			peak = w.used
		}
	}
	return math.Max(cfg.MinStart, math.Min(cfg.MaxStart, float64(peak)+10))
}

// codexClock formats t in loc: the time alone on now's day, else with the day.
// The zone is always named, since the devvm clock runs in UTC.
func codexClock(t, now time.Time, loc *time.Location) string {
	t, now = t.In(loc), now.In(loc)
	if t.Year() == now.Year() && t.YearDay() == now.YearDay() {
		return t.Format("15:04 MST")
	}
	return t.Format("Mon 2 Jan 15:04 MST")
}

func codexPct(f float64) string { return fmt.Sprintf("%.0f%%", f) }

// Line is the one-line verdict of the budget view (contracts/cli.md).
func (v codexVerdict) Line(now time.Time, loc *time.Location) string {
	switch v.Rule {
	case codexRuleNone:
		return "open"
	case codexRuleStop:
		s := fmt.Sprintf("closed: no fresh reading (stop: %d at %s", v.Stop.Status, codexClock(v.Stop.At, now, loc))
		if v.Stop.Issue != nil {
			s += fmt.Sprintf(", issue #%d", *v.Stop.Issue)
		}
		return s + ")"
	case codexRuleStale:
		if v.Latest == nil {
			return "closed: no fresh reading (none stored)"
		}
		return fmt.Sprintf("closed: no fresh reading (last %s old)", codexAge(now.Sub(v.Latest.At)))
	case codexRuleLimit:
		return "closed: OpenAI reports a limit reached" + v.until(now, loc)
	case codexRuleNoWindows:
		return "closed: no usage windows in the last reading"
	case codexRuleCeiling:
		return fmt.Sprintf("closed: %s at the Ceiling%s", v.Window, v.until(now, loc))
	case codexRuleYield:
		return "closed: Yield to Anca" + v.until(now, loc)
	case codexRuleAllowance:
		return fmt.Sprintf("closed: %s over Allowance%s", v.Window, v.until(now, loc))
	}
	return "closed: " + string(v.Rule)
}

func (v codexVerdict) until(now time.Time, loc *time.Location) string {
	if v.Until.IsZero() {
		return ""
	}
	return " until " + v.opensClock(now, loc)
}

// opensClock is v.Until as the verdict line and the refusal show it, with ~
// when it is the weekly Allowance estimate.
func (v codexVerdict) opensClock(now time.Time, loc *time.Location) string {
	if v.UntilApprox {
		return "~" + codexClock(v.Until, now, loc)
	}
	return codexClock(v.Until, now, loc)
}

// opens is the refusal's "when the gate opens again" sentence.
func (v codexVerdict) opens(now time.Time, loc *time.Location) string {
	switch {
	case v.Until.IsZero():
		return ""
	case v.UntilApprox:
		return fmt.Sprintf(" Opens at about %s as the weekly Reserve shrinks, if usage does not rise.", codexClock(v.Until, now, loc))
	default:
		return fmt.Sprintf(" Opens at %s.", codexClock(v.Until, now, loc))
	}
}

func codexAge(d time.Duration) string {
	switch {
	case d < time.Minute:
		return fmt.Sprintf("%ds", int(d.Seconds()))
	case d < 2*time.Hour:
		return fmt.Sprintf("%d min", int(d.Minutes()))
	default:
		return fmt.Sprintf("%.1f h", d.Hours())
	}
}

// StopReason is the message a refused prompt shows (gate.explains-refusal).
func (v codexVerdict) StopReason(now time.Time, loc *time.Location) string {
	const see = " See: homelab codex budget"
	var b strings.Builder
	b.WriteString("Codex budget: ")
	switch v.Rule {
	case codexRuleStop:
		fmt.Fprintf(&b, "usage readings are stopped after HTTP %d at %s", v.Stop.Status, codexClock(v.Stop.At, now, loc))
		if v.Stop.Issue != nil {
			fmt.Fprintf(&b, " (issue #%d)", *v.Stop.Issue)
		}
		b.WriteString(". The gate stays closed until an admin runs: homelab codex budget --clear-stop.")
	case codexRuleStale:
		if v.Latest == nil {
			b.WriteString("no fresh reading of the account's usage, and none stored.")
		} else {
			fmt.Fprintf(&b, "no fresh reading of the account's usage; the last one is %s old.", codexAge(now.Sub(v.Latest.At)))
		}
		b.WriteString(" The gate opens after the next good reading.")
	case codexRuleLimit:
		b.WriteString("OpenAI reports a usage limit reached on the account.")
		b.WriteString(v.opens(now, loc))
	case codexRuleNoWindows:
		b.WriteString("the last usage reading reports no usage windows, so the gate cannot check the Allowance. It opens after a reading that has them.")
	case codexRuleCeiling:
		fmt.Fprintf(&b, "%s window %d%% used, at the Ceiling of %s, which holds even during an Override. The window resets %s.",
			v.Window, v.Used, codexPct(v.Limit), codexClock(v.ResetAt, now, loc))
		b.WriteString(v.opens(now, loc))
	case codexRuleYield:
		y := v.Yield
		fmt.Fprintf(&b, "Yield to Anca: the %s window rose from %d%% to %d%% between %s and %s with no Borrower turn, so she is using the account.",
			y.Window, y.Before, y.After, codexClock(y.From.At, now, loc), codexClock(y.To.At, now, loc))
		b.WriteString(v.opens(now, loc))
	case codexRuleAllowance:
		fmt.Fprintf(&b, "%s window %d%% used, Allowance %s (Reserve for Anca %s). The window resets %s.",
			v.Window, v.Used, codexPct(v.Limit), codexPct(v.Reserve), codexClock(v.ResetAt, now, loc))
		b.WriteString(v.opens(now, loc))
	default:
		b.WriteString("open.")
	}
	b.WriteString(see)
	return b.String()
}
