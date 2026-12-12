package main

import (
	"math"
	"strings"
	"testing"
	"time"
)

// Tests for the pure decision function. Each subtest name starts with the
// requirement or outcome ID from specs/001-codex-budget/spec.md.

var cbT0 = time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC)

func cbWeekly(used int, resetAt time.Time) codexWindow {
	return codexWindow{Seconds: codexWeekSeconds, UsedPercent: used, ResetAt: resetAt}
}

func cbFiveHour(used int, resetAt time.Time) codexWindow {
	return codexWindow{Seconds: codexFiveHourSeconds, UsedPercent: used, ResetAt: resetAt}
}

func cbReadingAt(at time.Time, ws ...codexWindow) codexReading {
	return codexReading{At: at, By: "wizard", Windows: ws}
}

func cbTurn(user string, start, end time.Time) []codexTurnEvent {
	evs := []codexTurnEvent{{At: start, User: user, SessionID: "s-" + user, TurnID: start.Format(time.RFC3339), Event: "start"}}
	if !end.IsZero() {
		evs = append(evs, codexTurnEvent{At: end, User: user, SessionID: "s-" + user, TurnID: start.Format(time.RFC3339), Event: "end"})
	}
	return evs
}

func cbDecide(h codexHistory, now time.Time) codexVerdict {
	return decideCodexBudget(h, now, defaultCodexBudgetConfig())
}

func cbNear(t *testing.T, what string, got, want float64) {
	t.Helper()
	if math.Abs(got-want) > 0.01 {
		t.Fatalf("%s = %.4f, want %.4f", what, got, want)
	}
}

func cbWantOpen(t *testing.T, v codexVerdict) {
	t.Helper()
	if !v.Open {
		t.Fatalf("verdict closed (%s), want open", v.Rule)
	}
}

func cbWantClosed(t *testing.T, v codexVerdict, rule codexRule) {
	t.Helper()
	if v.Open {
		t.Fatalf("verdict open, want closed by %s", rule)
	}
	if v.Rule != rule {
		t.Fatalf("closed by %s, want %s", v.Rule, rule)
	}
}

func TestCodexBudget_gate_allowance(t *testing.T) {
	now := cbT0
	t.Run("gate.allowance/story1-1 weekly 20 with 6d left and 5h 10 runs", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute),
			cbFiveHour(10, now.Add(3*time.Hour)), cbWeekly(20, now.Add(6*24*time.Hour)))}}
		cbWantOpen(t, cbDecide(h, now))
	})
	t.Run("gate.allowance/story1-2 weekly 58 with 6d left is refused", func(t *testing.T) {
		reset := now.Add(6 * 24 * time.Hour)
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(58, reset))}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleAllowance)
		if v.Window != "weekly" || v.Used != 58 {
			t.Fatalf("window %q used %d, want weekly 58", v.Window, v.Used)
		}
		cbNear(t, "reserve", v.Reserve, 10+40*6.0/7)
		cbNear(t, "limit", v.Limit, 100-(10+40*6.0/7))
		if !v.ResetAt.Equal(reset) {
			t.Fatalf("reset %v, want %v", v.ResetAt, reset)
		}
		// It opens before the reset, when the Reserve has shrunk below 42.
		if !v.Until.After(now) || !v.Until.Before(reset) {
			t.Fatalf("until %v, want between now and the reset", v.Until)
		}
		cbNear(t, "reserve at until", codexWeeklyReserve(50, cbWeekly(58, reset), v.Until), 42)
	})
	t.Run("gate.allowance/story1-3 weekly 85 with 2h left runs", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(85, now.Add(2*time.Hour)))}}
		v := cbDecide(h, now)
		cbWantOpen(t, v)
		cbNear(t, "weekly reserve", v.Windows[0].Reserve, 10+40*2.0/168)
	})
	t.Run("gate.allowance/story1-4 5h 72 is refused at 70", func(t *testing.T) {
		reset := now.Add(2 * time.Hour)
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute),
			cbFiveHour(72, reset), cbWeekly(20, now.Add(6*24*time.Hour)))}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleAllowance)
		if v.Window != "5h" || v.Used != 72 {
			t.Fatalf("window %q used %d, want 5h 72", v.Window, v.Used)
		}
		cbNear(t, "limit", v.Limit, 70)
		if !v.Until.Equal(reset) {
			t.Fatalf("until %v, want the 5h reset %v", v.Until, reset)
		}
	})
	t.Run("gate.allowance/strict comparison refuses exactly at the Allowance", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(70, now.Add(time.Hour)))}}
		cbWantClosed(t, cbDecide(h, now), codexRuleAllowance)
		h = codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(69, now.Add(time.Hour)))}}
		cbWantOpen(t, cbDecide(h, now))
	})
	t.Run("gate.allowance/weekly only skips the 5h rule", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(30, now.Add(6*24*time.Hour)))}}
		v := cbDecide(h, now)
		cbWantOpen(t, v)
		if len(v.Windows) != 1 || v.Windows[0].Kind != "weekly" {
			t.Fatalf("windows %+v, want weekly only", v.Windows)
		}
	})
	t.Run("gate.allowance/story1-5 a running turn does not reopen the gate for the next prompt", func(t *testing.T) {
		h := codexHistory{
			Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(75, now.Add(time.Hour)))},
			Turns:    cbTurn("wizard", now.Add(-10*time.Minute), time.Time{}),
		}
		cbWantClosed(t, cbDecide(h, now), codexRuleAllowance)
	})
}

func TestCodexBudget_gate_sharedAllowance(t *testing.T) {
	now := cbT0
	r := cbReadingAt(now.Add(-time.Minute), cbFiveHour(65, now.Add(time.Hour)))
	a := cbDecide(codexHistory{Readings: []codexReading{r}, Turns: cbTurn("wizard", now.Add(-time.Hour), now.Add(-50*time.Minute))}, now)
	b := cbDecide(codexHistory{Readings: []codexReading{r}, Turns: cbTurn("emo", now.Add(-time.Hour), now.Add(-50*time.Minute))}, now)
	t.Run("gate.shared-allowance/one Allowance whoever used it", func(t *testing.T) {
		if a.Open != b.Open || a.Windows[0].Allowance != b.Windows[0].Allowance {
			t.Fatalf("wizard %+v and emo %+v saw different Allowances", a.Windows, b.Windows)
		}
	})
}

func TestCodexBudget_reserve(t *testing.T) {
	reset := cbT0.Add(7 * 24 * time.Hour)
	w := cbWeekly(0, reset)
	t.Run("reserve.weekly-shrinks/start of window is the starting Reserve", func(t *testing.T) {
		cbNear(t, "reserve", codexWeeklyReserve(50, w, cbT0), 50)
	})
	t.Run("reserve.weekly-shrinks/halfway is halfway to 10", func(t *testing.T) {
		cbNear(t, "reserve", codexWeeklyReserve(50, w, cbT0.Add(84*time.Hour)), 30)
	})
	t.Run("reserve.weekly-shrinks/at reset it is 10", func(t *testing.T) {
		cbNear(t, "reserve", codexWeeklyReserve(50, w, reset), 10)
	})
	t.Run("reserve.five-hour-fixed/30 at any time", func(t *testing.T) {
		for _, left := range []time.Duration{5 * time.Hour, 2 * time.Hour, time.Minute} {
			h := codexHistory{Readings: []codexReading{cbReadingAt(cbT0.Add(-time.Minute), cbFiveHour(0, cbT0.Add(left)))}}
			cbNear(t, "5h reserve", cbDecide(h, cbT0).Windows[0].Reserve, 30)
		}
	})
}

func TestCodexBudget_outcome_quietWeekUsable(t *testing.T) {
	now := cbT0
	t.Run("outcome.quiet-week-usable/89 percent in the last hour runs", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(89, now.Add(59*time.Minute)))}}
		cbWantOpen(t, cbDecide(h, now))
	})
}

func TestCodexBudget_yield(t *testing.T) {
	ten := time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC)
	reset := time.Date(2026, 12, 12, 14, 0, 0, 0, time.UTC)
	week := ten.Add(5 * 24 * time.Hour)
	pair := func(a, b int) []codexReading {
		return []codexReading{
			cbReadingAt(ten, cbFiveHour(a, reset), cbWeekly(20, week)),
			cbReadingAt(ten.Add(30*time.Minute), cbFiveHour(b, reset), cbWeekly(20, week)),
		}
	}
	at1035 := ten.Add(35 * time.Minute)

	t.Run("yield.owner-activity/story2-2 a rise with no Borrower turn yields until the 5h reset", func(t *testing.T) {
		v := cbDecide(codexHistory{Readings: pair(4, 12)}, at1035)
		cbWantClosed(t, v, codexRuleYield)
		if !v.Until.Equal(reset) {
			t.Fatalf("until %v, want %v", v.Until, reset)
		}
		if v.Yield == nil || !v.Yield.Until.Equal(reset) {
			t.Fatalf("yield %+v, want one ending %v", v.Yield, reset)
		}
	})
	t.Run("yield.owner-activity/story2-3 a Borrower turn in between means no Yield", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Turns: cbTurn("emo", ten.Add(10*time.Minute), ten.Add(20*time.Minute))}
		cbWantOpen(t, cbDecide(h, at1035))
	})
	t.Run("yield.owner-activity/a Borrower turn ending 5 min before the first Reading counts as Borrower use", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Turns: cbTurn("wizard", ten.Add(-20*time.Minute), ten.Add(-4*time.Minute))}
		cbWantOpen(t, cbDecide(h, at1035))
	})
	t.Run("yield.owner-activity/a Borrower turn ending 6 min before the first Reading does not", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Turns: cbTurn("wizard", ten.Add(-20*time.Minute), ten.Add(-6*time.Minute))}
		cbWantClosed(t, cbDecide(h, at1035), codexRuleYield)
	})
	t.Run("yield.owner-activity/an open turn counts as running for at most 2h", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Turns: cbTurn("wizard", ten.Add(-time.Hour), time.Time{})}
		cbWantOpen(t, cbDecide(h, at1035))
		h = codexHistory{Readings: pair(4, 12), Turns: cbTurn("wizard", ten.Add(-3*time.Hour), time.Time{})}
		cbWantClosed(t, cbDecide(h, at1035), codexRuleYield)
	})
	t.Run("yield.owner-activity/the Owner's own devvm turns are not Borrower turns", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Turns: cbTurn("ancamilea", ten.Add(10*time.Minute), ten.Add(20*time.Minute))}
		cbWantClosed(t, cbDecide(h, at1035), codexRuleYield)
	})
	t.Run("yield.owner-activity/no rise means no Yield", func(t *testing.T) {
		cbWantOpen(t, cbDecide(codexHistory{Readings: pair(4, 4)}, at1035))
	})
	t.Run("yield.owner-activity/a weekly rise alone also yields", func(t *testing.T) {
		rs := []codexReading{
			cbReadingAt(ten, cbFiveHour(4, reset), cbWeekly(20, week)),
			cbReadingAt(ten.Add(30*time.Minute), cbFiveHour(4, reset), cbWeekly(21, week)),
		}
		cbWantClosed(t, cbDecide(codexHistory{Readings: rs}, at1035), codexRuleYield)
	})
	t.Run("yield.owner-activity/story2-4 the Yield ends when the 5h window resets", func(t *testing.T) {
		h := codexHistory{Readings: append(pair(4, 12),
			cbReadingAt(reset.Add(time.Minute), cbFiveHour(0, reset.Add(5*time.Hour)), cbWeekly(20, week)))}
		cbWantOpen(t, cbDecide(h, reset.Add(2*time.Minute)))
	})
	t.Run("yield.owner-activity/weekly only: the Yield lasts 5h from the later Reading", func(t *testing.T) {
		later := ten.Add(30 * time.Minute)
		rs := []codexReading{cbReadingAt(ten, cbWeekly(20, week)), cbReadingAt(later, cbWeekly(23, week))}
		v := cbDecide(codexHistory{Readings: rs}, at1035)
		cbWantClosed(t, v, codexRuleYield)
		if !v.Until.Equal(later.Add(5 * time.Hour)) {
			t.Fatalf("until %v, want %v", v.Until, later.Add(5*time.Hour))
		}
	})
	t.Run("yield.owner-activity/the weekly window resetting does not end the Yield", func(t *testing.T) {
		wReset := ten.Add(40 * time.Minute)
		rs := []codexReading{
			cbReadingAt(ten, cbFiveHour(4, reset), cbWeekly(20, wReset)),
			cbReadingAt(ten.Add(30*time.Minute), cbFiveHour(12, reset), cbWeekly(24, wReset)),
			cbReadingAt(ten.Add(45*time.Minute), cbFiveHour(12, reset), cbWeekly(0, wReset.Add(7*24*time.Hour))),
		}
		cbWantClosed(t, cbDecide(codexHistory{Readings: rs}, ten.Add(50*time.Minute)), codexRuleYield)
	})
	t.Run("yield.owner-activity/a Reading with no windows in between is not a rise from 0", func(t *testing.T) {
		rs := []codexReading{
			cbReadingAt(ten, cbFiveHour(12, reset), cbWeekly(58, week)),
			cbReadingAt(ten.Add(30 * time.Minute)),
			cbReadingAt(ten.Add(32*time.Minute), cbFiveHour(12, reset), cbWeekly(58, week)),
		}
		if ys := codexYields(rs, nil, ten.Add(33*time.Minute), defaultCodexBudgetConfig()); len(ys) != 0 {
			t.Fatalf("yields %+v, want none", ys)
		}
	})
	t.Run("yield.owner-activity/a rise across a Reading with no windows still counts", func(t *testing.T) {
		rs := []codexReading{
			cbReadingAt(ten, cbFiveHour(4, reset), cbWeekly(20, week)),
			cbReadingAt(ten.Add(30 * time.Minute)),
			cbReadingAt(ten.Add(32*time.Minute), cbFiveHour(12, reset), cbWeekly(20, week)),
		}
		ys := codexYields(rs, nil, ten.Add(33*time.Minute), defaultCodexBudgetConfig())
		if len(ys) != 1 || ys[0].Before != 4 || ys[0].After != 12 {
			t.Fatalf("yields %+v, want one 4 -> 12", ys)
		}
	})
	t.Run("yield.owner-activity/a Borrower turn across a Reading with no windows blocks the Yield", func(t *testing.T) {
		rs := []codexReading{
			cbReadingAt(ten, cbFiveHour(4, reset), cbWeekly(20, week)),
			cbReadingAt(ten.Add(30 * time.Minute)),
			cbReadingAt(ten.Add(32*time.Minute), cbFiveHour(12, reset), cbWeekly(20, week)),
		}
		turns := cbTurn("wizard", ten.Add(10*time.Minute), ten.Add(20*time.Minute))
		if ys := codexYields(rs, turns, ten.Add(33*time.Minute), defaultCodexBudgetConfig()); len(ys) != 0 {
			t.Fatalf("yields %+v, want none", ys)
		}
	})
	t.Run("yield.owner-activity/a subagent still running after its parent turn ended counts as Borrower use", func(t *testing.T) {
		turns := []codexTurnEvent{
			{At: ten.Add(-20 * time.Minute), User: "wizard", SessionID: "s1", TurnID: "t1", Event: "start"},
			{At: ten.Add(-19 * time.Minute), User: "wizard", SessionID: "s1", TurnID: "t1", AgentID: "a1", Event: "start"},
			{At: ten.Add(-15 * time.Minute), User: "wizard", SessionID: "s1", TurnID: "t1", Event: "end"},
		}
		cbWantOpen(t, cbDecide(codexHistory{Readings: pair(4, 12), Turns: turns}, at1035))
	})
	t.Run("override.yield-applies/story4-3 a Yield refuses during an Override", func(t *testing.T) {
		h := codexHistory{Readings: pair(4, 12), Overrides: []codexOverride{{At: ten, User: "wizard", Until: ten.Add(2 * time.Hour)}}}
		cbWantClosed(t, cbDecide(h, at1035), codexRuleYield)
	})
}

func TestCodexBudget_override(t *testing.T) {
	now := cbT0
	ov := []codexOverride{{At: now.Add(-10 * time.Minute), User: "wizard", Until: now.Add(110 * time.Minute)}}
	t.Run("override.time-boxed/story4-1 70 percent with 5d left runs under an Override", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(70, now.Add(5*24*time.Hour)))}
		cbWantClosed(t, cbDecide(codexHistory{Readings: r}, now), codexRuleAllowance)
		v := cbDecide(codexHistory{Readings: r, Overrides: ov}, now)
		cbWantOpen(t, v)
		if v.Override == nil || v.Override.User != "wizard" {
			t.Fatalf("override %+v, want wizard's", v.Override)
		}
	})
	t.Run("override.time-boxed/an ended Override no longer applies", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(70, now.Add(5*24*time.Hour)))}
		old := []codexOverride{{At: now.Add(-3 * time.Hour), User: "wizard", Until: now.Add(-time.Hour)}}
		cbWantClosed(t, cbDecide(codexHistory{Readings: r, Overrides: old}, now), codexRuleAllowance)
	})
	t.Run("override.ceiling/story4-2 weekly 91 is refused at the Ceiling", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(91, now.Add(time.Hour)))}
		v := cbDecide(codexHistory{Readings: r, Overrides: ov}, now)
		cbWantClosed(t, v, codexRuleCeiling)
		cbNear(t, "limit", v.Limit, 90)
	})
	t.Run("override.ceiling/5h 80 is refused at the Ceiling", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(80, now.Add(time.Hour)))}
		cbWantClosed(t, cbDecide(codexHistory{Readings: r, Overrides: ov}, now), codexRuleCeiling)
	})
	t.Run("override.ceiling/limit reached refuses even during an Override", func(t *testing.T) {
		r := cbReadingAt(now.Add(-time.Minute), cbWeekly(40, now.Add(time.Hour)))
		r.LimitReached = true
		cbWantClosed(t, cbDecide(codexHistory{Readings: []codexReading{r}, Overrides: ov}, now), codexRuleLimit)
	})
}

func TestCodexBudget_gate_staleReading(t *testing.T) {
	now := cbT0
	t.Run("gate.stale-reading/a 29 min old Reading is used", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-29*time.Minute), cbWeekly(20, now.Add(24*time.Hour)))}
		cbWantOpen(t, cbDecide(codexHistory{Readings: r}, now))
	})
	t.Run("gate.stale-reading/a 31 min old Reading closes", func(t *testing.T) {
		r := []codexReading{cbReadingAt(now.Add(-31*time.Minute), cbWeekly(20, now.Add(24*time.Hour)))}
		cbWantClosed(t, cbDecide(codexHistory{Readings: r}, now), codexRuleStale)
	})
	t.Run("gate.stale-reading/no Reading at all closes", func(t *testing.T) {
		cbWantClosed(t, cbDecide(codexHistory{}, now), codexRuleStale)
	})
}

func TestCodexBudget_reading_stopOnRefusal(t *testing.T) {
	now := cbT0
	r := []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(20, now.Add(24*time.Hour)))}
	issue := 312
	t.Run("reading.stop-on-refusal/an uncleared Stop closes", func(t *testing.T) {
		st := []codexStop{{At: now.Add(-time.Hour), By: "emo", Status: 429, Issue: &issue}}
		v := cbDecide(codexHistory{Readings: r, Stops: st}, now)
		cbWantClosed(t, v, codexRuleStop)
		if !strings.Contains(v.Line(now, time.UTC), "stop: 429") || !strings.Contains(v.Line(now, time.UTC), "issue #312") {
			t.Fatalf("line %q, want the stop status and issue", v.Line(now, time.UTC))
		}
	})
	t.Run("reading.stop-on-refusal/a cleared Stop does not", func(t *testing.T) {
		cleared := now.Add(-time.Minute)
		st := []codexStop{{At: now.Add(-time.Hour), By: "emo", Status: 429, Issue: &issue, ClearedAt: &cleared}}
		cbWantOpen(t, cbDecide(codexHistory{Readings: r, Stops: st}, now))
	})
}

// cbMonth builds weekly-only Readings every 6 hours from start for days days.
// ownerRises maps a week index to the rises (each in its own pair of Readings,
// with no Borrower turn); borrowerRises are rises covered by a Borrower turn.
func cbMonth(start time.Time, days int, ownerRises, borrowerRises map[int][]int) codexHistory {
	var h codexHistory
	for week := 0; week*7 < days; week++ {
		wStart := start.Add(time.Duration(week) * 7 * 24 * time.Hour)
		reset := wStart.Add(7 * 24 * time.Hour)
		used := 0
		step := 0
		next := func() time.Time {
			at := wStart.Add(time.Duration(step) * 6 * time.Hour)
			step++
			return at
		}
		add := func(at time.Time) {
			if at.Sub(start) < time.Duration(days)*24*time.Hour {
				h.Readings = append(h.Readings, cbReadingAt(at, cbWeekly(used, reset)))
			}
		}
		add(next())
		for _, r := range ownerRises[week] {
			used += r
			add(next())
		}
		for _, r := range borrowerRises[week] {
			at := next()
			h.Turns = append(h.Turns, cbTurn("emo", at.Add(-3*time.Hour), at.Add(-2*time.Hour))...)
			used += r
			add(at)
		}
		for step < 28 {
			add(next())
		}
	}
	return h
}

func TestCodexBudget_reserve_learned(t *testing.T) {
	start := time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC)
	cfg := defaultCodexBudgetConfig()
	t.Run("reserve.learned/story5-1 fewer than 28 days keeps 50", func(t *testing.T) {
		h := cbMonth(start, 27, map[int][]int{1: {14}}, nil)
		cbNear(t, "start reserve", codexStartReserve(h, start.Add(27*24*time.Hour), cfg), 50)
	})
	t.Run("reserve.learned/story5-2 an Owner peak week of 14 gives 24", func(t *testing.T) {
		h := cbMonth(start, 35, map[int][]int{0: {3}, 1: {5, 5, 4}, 2: {2}}, map[int][]int{3: {30}})
		cbNear(t, "start reserve", codexStartReserve(h, start.Add(35*24*time.Hour), cfg), 24)
	})
	t.Run("reserve.learned/story5-3 no Owner use gives 20", func(t *testing.T) {
		h := cbMonth(start, 35, nil, map[int][]int{1: {40}})
		cbNear(t, "start reserve", codexStartReserve(h, start.Add(35*24*time.Hour), cfg), 20)
	})
	t.Run("reserve.learned/at most 90", func(t *testing.T) {
		h := cbMonth(start, 35, map[int][]int{2: {40, 45}}, nil)
		cbNear(t, "start reserve", codexStartReserve(h, start.Add(35*24*time.Hour), cfg), 90)
	})
	t.Run("reserve.learned/the learned start drives the weekly Reserve", func(t *testing.T) {
		now := start.Add(35 * 24 * time.Hour)
		h := cbMonth(start, 35, map[int][]int{1: {5, 5, 4}}, nil)
		reset := now.Add(7 * 24 * time.Hour)
		h.Readings = append(h.Readings, cbReadingAt(now.Add(-time.Minute), cbWeekly(70, reset)))
		h.Turns = append(h.Turns, cbTurn("wizard", now.Add(-2*time.Hour), now.Add(-30*time.Minute))...)
		v := decideCodexBudget(h, now, cfg)
		cbNear(t, "start", v.StartReserve, 24)
		cbWantOpen(t, v) // 70 < 100 - 24
	})
}

func TestCodexBudget_gate_explainsRefusal(t *testing.T) {
	now := cbT0
	reset := time.Date(2026, 12, 18, 9, 12, 0, 0, time.UTC)
	t.Run("gate.explains-refusal/weekly Allowance names window, used, limit, Reserve and reset", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(58, reset))}}
		got := cbDecide(h, now).StopReason(now, time.UTC)
		for _, want := range []string{"Codex budget: weekly window 58% used", "Allowance 56%", "Reserve for Anca 44%", "Fri 18 Dec 09:12", "homelab codex budget"} {
			if !strings.Contains(got, want) {
				t.Fatalf("stop reason %q lacks %q", got, want)
			}
		}
	})
	t.Run("gate.explains-refusal/verdict line for the weekly Allowance", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(58, reset))}}
		got := cbDecide(h, now).Line(now, time.UTC)
		if !strings.HasPrefix(got, "closed: weekly over Allowance until ~") {
			t.Fatalf("line %q", got)
		}
	})
	t.Run("gate.explains-refusal/Yield line", func(t *testing.T) {
		r5 := time.Date(2026, 12, 12, 15, 42, 0, 0, time.UTC)
		h := codexHistory{Readings: []codexReading{
			cbReadingAt(now.Add(-40*time.Minute), cbFiveHour(4, r5)),
			cbReadingAt(now.Add(-10*time.Minute), cbFiveHour(12, r5)),
		}}
		v := cbDecide(h, now)
		if got := v.Line(now, time.UTC); got != "closed: Yield to Anca until 15:42 UTC" {
			t.Fatalf("line %q", got)
		}
		for _, want := range []string{"Yield", "5h window", "4%", "12%", "15:42"} {
			if !strings.Contains(v.StopReason(now, time.UTC), want) {
				t.Fatalf("stop reason %q lacks %q", v.StopReason(now, time.UTC), want)
			}
		}
	})
	t.Run("gate.explains-refusal/the opening time names its zone", func(t *testing.T) {
		r5 := time.Date(2026, 12, 12, 15, 42, 0, 0, time.UTC)
		h := codexHistory{Readings: []codexReading{
			cbReadingAt(now.Add(-40*time.Minute), cbFiveHour(4, r5)),
			cbReadingAt(now.Add(-10*time.Minute), cbFiveHour(12, r5)),
		}}
		v := cbDecide(h, now)
		eet := time.FixedZone("EET", 2*60*60)
		if got := v.Line(now, eet); got != "closed: Yield to Anca until 17:42 EET" {
			t.Fatalf("line %q", got)
		}
		if got := v.StopReason(now, eet); !strings.Contains(got, "17:42 EET") {
			t.Fatalf("stop reason %q lacks the zone", got)
		}
	})
	t.Run("gate.explains-refusal/Ceiling, limit and stale name their rule", func(t *testing.T) {
		ceil := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(91, reset))}}
		if got := cbDecide(ceil, now).StopReason(now, time.UTC); !strings.Contains(got, "Ceiling") || !strings.Contains(got, "91%") || !strings.Contains(got, "90%") {
			t.Fatalf("ceiling reason %q", got)
		}
		lr := cbReadingAt(now.Add(-time.Minute), cbFiveHour(100, now.Add(time.Hour)))
		lr.LimitReached = true
		if got := cbDecide(codexHistory{Readings: []codexReading{lr}}, now).StopReason(now, time.UTC); !strings.Contains(got, "limit reached") {
			t.Fatalf("limit reason %q", got)
		}
		stale := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-45*time.Minute), cbWeekly(1, reset))}}
		if got := cbDecide(stale, now).Line(now, time.UTC); !strings.HasPrefix(got, "closed: no fresh reading") {
			t.Fatalf("stale line %q", got)
		}
	})
	t.Run("gate.explains-refusal/open line", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(1, reset))}}
		if got := cbDecide(h, now).Line(now, time.UTC); got != "open" {
			t.Fatalf("line %q, want open", got)
		}
	})
}

func TestCodexBudget_gate_noWindows(t *testing.T) {
	now := cbT0
	t.Run("gate.allowance/a fresh Reading with no usage windows closes", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute))}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleNoWindows)
		if got := v.Line(now, time.UTC); !strings.HasPrefix(got, "closed: no usage windows") {
			t.Fatalf("line %q", got)
		}
		if got := v.StopReason(now, time.UTC); !strings.Contains(got, "no usage windows") {
			t.Fatalf("stop reason %q", got)
		}
	})
	t.Run("gate.allowance/an Override does not open a Reading with no windows", func(t *testing.T) {
		h := codexHistory{
			Readings:  []codexReading{cbReadingAt(now.Add(-time.Minute))},
			Overrides: []codexOverride{{At: now.Add(-time.Minute), User: "wizard", Until: now.Add(time.Hour)}},
		}
		cbWantClosed(t, cbDecide(h, now), codexRuleNoWindows)
	})
}

func TestCodexBudget_gate_explainsOpeningTime(t *testing.T) {
	now := cbT0
	weekReset := now.Add(6 * 24 * time.Hour)
	t.Run("gate.explains-refusal/5h over Allowance and weekly over Allowance opens at the weekly estimate", func(t *testing.T) {
		fiveReset := now.Add(30 * time.Minute)
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(72, fiveReset), cbWeekly(58, weekReset))}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleAllowance)
		want := codexWeeklyOpensAt(50, cbWeekly(58, weekReset))
		if !v.Until.Equal(want) || !v.UntilApprox {
			t.Fatalf("until %v approx %v, want ~%v", v.Until, v.UntilApprox, want)
		}
		if got := v.Line(now, time.UTC); got != "closed: 5h over Allowance until ~"+codexClock(want, now, time.UTC) {
			t.Fatalf("line %q", got)
		}
		reason := v.StopReason(now, time.UTC)
		if !strings.Contains(reason, codexClock(want, now, time.UTC)) || strings.Contains(reason, "Opens at reset "+codexClock(fiveReset, now, time.UTC)) {
			t.Fatalf("stop reason %q names the 5h reset, want the weekly estimate %s", reason, codexClock(want, now, time.UTC))
		}
	})
	t.Run("gate.explains-refusal/weekly Allowance: the gate and the view name the same opening time", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbWeekly(58, weekReset))}}
		v := cbDecide(h, now)
		est := codexClock(v.Until, now, time.UTC)
		if !strings.Contains(v.Line(now, time.UTC), "~"+est) || !strings.Contains(v.StopReason(now, time.UTC), est) {
			t.Fatalf("line %q and reason %q disagree on %s", v.Line(now, time.UTC), v.StopReason(now, time.UTC), est)
		}
	})
	t.Run("gate.explains-refusal/a 5h Ceiling with the weekly over its Allowance opens at the later time", func(t *testing.T) {
		fiveReset := now.Add(30 * time.Minute)
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(85, fiveReset), cbWeekly(58, weekReset))}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleCeiling)
		if !v.Until.After(fiveReset) {
			t.Fatalf("until %v, want after the 5h reset %v", v.Until, fiveReset)
		}
	})
	t.Run("gate.explains-refusal/a lone 5h Allowance opens at its reset, not approximate", func(t *testing.T) {
		fiveReset := now.Add(30 * time.Minute)
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(72, fiveReset), cbWeekly(20, weekReset))}}
		v := cbDecide(h, now)
		if !v.Until.Equal(fiveReset) || v.UntilApprox {
			t.Fatalf("until %v approx %v, want %v exact", v.Until, v.UntilApprox, fiveReset)
		}
	})
}

// cbHeavyHistory is 12 weeks of Readings every few minutes with a Borrower
// turn between most pairs, the shape of a busy devvm.
func cbHeavyHistory(now time.Time, readings, turns int) codexHistory {
	start := now.Add(-codexRetention)
	step := codexRetention / time.Duration(readings)
	var h codexHistory
	for i := 0; i < readings; i++ {
		at := start.Add(time.Duration(i) * step)
		wReset := start.Add((at.Sub(start)/(7*24*time.Hour) + 1) * 7 * 24 * time.Hour)
		fReset := start.Add((at.Sub(start)/(5*time.Hour) + 1) * 5 * time.Hour)
		h.Readings = append(h.Readings, cbReadingAt(at, cbFiveHour(i%60, fReset), cbWeekly(i%85, wReset)))
	}
	tstep := codexRetention / time.Duration(turns)
	for i := 0; i < turns; i++ {
		at := start.Add(time.Duration(i) * tstep)
		user := "wizard"
		if i%2 == 1 {
			user = "emo"
		}
		end := at.Add(3 * time.Minute)
		if i%7 == 0 {
			end = time.Time{}
		}
		h.Turns = append(h.Turns, cbTurn(user, at, end)...)
	}
	return h
}

func TestCodexBudget_outcome_gateFast(t *testing.T) {
	now := cbT0
	t.Run("outcome.gate-fast/deciding on 12 weeks of heavy history takes well under the 2 s budget", func(t *testing.T) {
		h := cbHeavyHistory(now, 24000, 10000)
		start := time.Now()
		cbDecide(h, now)
		if d := time.Since(start); d > 250*time.Millisecond {
			t.Fatalf("decide took %s on %d Readings and %d turn events", d, len(h.Readings), len(h.Turns))
		}
	})
}

func TestCodexBudget_gate_parentTurnRunning(t *testing.T) {
	cfg := defaultCodexBudgetConfig()
	now := cbT0
	parent := codexTurnEvent{At: now.Add(-10 * time.Minute), User: "emo", SessionID: "s1", TurnID: "t1", Event: "start"}
	ended := parent
	ended.Event, ended.At = "end", now.Add(-time.Minute)
	sub := parent
	sub.AgentID = "a1"
	cases := []struct {
		name  string
		turns []codexTurnEvent
		want  bool
	}{
		{"gate.every-prompt/a parent turn with no end is running", []codexTurnEvent{parent}, true},
		{"gate.every-prompt/an ended parent turn is not", []codexTurnEvent{parent, ended}, false},
		{"gate.every-prompt/a parent turn past the 2h cap is not", []codexTurnEvent{{At: now.Add(-3 * time.Hour), User: "emo", SessionID: "s1", TurnID: "t1", Event: "start"}}, false},
		{"gate.every-prompt/an open subagent turn is not a parent turn", []codexTurnEvent{sub}, false},
		{"gate.every-prompt/another Borrower's turn does not count", []codexTurnEvent{{At: parent.At, User: "wizard", SessionID: "s2", TurnID: "t2", Event: "start"}}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := codexParentTurnRunning(c.turns, "emo", now, cfg); got != c.want {
				t.Fatalf("got %v, want %v", got, c.want)
			}
		})
	}
}
