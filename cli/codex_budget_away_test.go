package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Owner away (specs/001-codex-budget, user story 6). Subtest names cite the IDs.

func cbAway(at time.Time, user string, away bool) codexOwnerSwitch {
	return codexOwnerSwitch{At: at, User: user, Away: away}
}

func TestCodexBudget_away_decide(t *testing.T) {
	now := cbT0
	week := now.Add(6 * 24 * time.Hour)
	reading := func(used int) codexReading { return cbReadingAt(now.Add(-time.Minute), cbWeekly(used, week)) }

	t.Run("away.ceiling-only/story6-1 85% weekly with 6d left runs while away", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{reading(85)}, Owner: []codexOwnerSwitch{cbAway(now.Add(-time.Hour), "wizard", true)}}
		v := cbDecide(h, now)
		cbWantOpen(t, v)
		if v.Away == nil || !v.Away.Away {
			t.Fatalf("verdict does not report the Owner away: %+v", v.Away)
		}
		cbNear(t, "weekly reserve", v.Windows[0].Reserve, 10)
		cbNear(t, "weekly allowance", v.Windows[0].Allowance, 90)
	})
	t.Run("away.ceiling-only/story6-2 90% weekly is refused at the Ceiling", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{reading(90)}, Owner: []codexOwnerSwitch{cbAway(now.Add(-time.Hour), "wizard", true)}}
		cbWantClosed(t, cbDecide(h, now), codexRuleCeiling)
	})
	t.Run("away.ceiling-only/5h Reserve is 20 while away", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Minute), cbFiveHour(75, now.Add(2*time.Hour)), cbWeekly(10, week))},
			Owner: []codexOwnerSwitch{cbAway(now.Add(-time.Hour), "wizard", true)}}
		v := cbDecide(h, now)
		cbWantOpen(t, v)
		cbNear(t, "5h reserve", v.Windows[0].Reserve, 20)
	})
	t.Run("away.other-rules-apply/story6-3 a Yield still refuses while away", func(t *testing.T) {
		r1 := cbReadingAt(now.Add(-40*time.Minute), cbFiveHour(4, now.Add(3*time.Hour)), cbWeekly(10, week))
		r2 := cbReadingAt(now.Add(-10*time.Minute), cbFiveHour(12, now.Add(3*time.Hour)), cbWeekly(12, week))
		h := codexHistory{Readings: []codexReading{r1, r2}, Owner: []codexOwnerSwitch{cbAway(now.Add(-2*time.Hour), "wizard", true)}}
		cbWantClosed(t, cbDecide(h, now), codexRuleYield)
	})
	t.Run("away.other-rules-apply/a stale Reading and a Stop still refuse while away", func(t *testing.T) {
		away := []codexOwnerSwitch{cbAway(now.Add(-2*time.Hour), "wizard", true)}
		stale := codexHistory{Readings: []codexReading{cbReadingAt(now.Add(-time.Hour), cbWeekly(10, week))}, Owner: away}
		cbWantClosed(t, cbDecide(stale, now), codexRuleStale)
		stopped := codexHistory{Readings: []codexReading{reading(10)}, Owner: away, Stops: []codexStop{{At: now.Add(-time.Minute), By: "wizard", Status: 429}}}
		cbWantClosed(t, cbDecide(stopped, now), codexRuleStop)
	})
	t.Run("away.switch/story6-4 away then back restores the Allowance", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{reading(60)}, Owner: []codexOwnerSwitch{
			cbAway(now.Add(-3*time.Hour), "wizard", true), cbAway(now.Add(-time.Hour), "ancamilea", false)}}
		v := cbDecide(h, now)
		cbWantClosed(t, v, codexRuleAllowance)
		if v.Away != nil {
			t.Fatalf("Owner reported away after the back switch: %+v", v.Away)
		}
	})
	t.Run("away.switch/no switch means present", func(t *testing.T) {
		cbWantClosed(t, cbDecide(codexHistory{Readings: []codexReading{reading(60)}}, now), codexRuleAllowance)
	})
	t.Run("away.shown/a repeated away keeps the first start", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{reading(60)}, Owner: []codexOwnerSwitch{
			cbAway(now.Add(-5*time.Hour), "wizard", true), cbAway(now.Add(-time.Hour), "ancamilea", true)}}
		v := cbDecide(h, now)
		if v.Away == nil || v.Away.User != "wizard" || !v.Away.At.Equal(now.Add(-5*time.Hour)) {
			t.Fatalf("away start %+v, want wizard's switch 5h ago", v.Away)
		}
	})
	t.Run("away.switch/the latest switch wins whatever the file order", func(t *testing.T) {
		h := codexHistory{Readings: []codexReading{reading(60)}, Owner: []codexOwnerSwitch{
			cbAway(now.Add(-time.Hour), "wizard", true), cbAway(now.Add(-3*time.Hour), "wizard", false)}}
		cbWantOpen(t, cbDecide(h, now))
	})
}

func TestCodexBudget_away_cli(t *testing.T) {
	t.Run("away.switch/an admin sets away and back, each recorded", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		if err := runCodexView(r.env, []string{"--owner-away"}); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(r.out.String(), "away") {
			t.Fatalf("confirmation %q", r.out.String())
		}
		r.env.Now = func() time.Time { return cbT0.Add(time.Hour) }
		if err := runCodexView(r.env, []string{"--owner-back"}); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Owner) != 2 || !h.Owner[0].Away || h.Owner[1].Away || h.Owner[0].User != "wizard" || !h.Owner[1].At.Equal(cbT0.Add(time.Hour)) {
			t.Fatalf("owner switches %+v", h.Owner)
		}
	})
	t.Run("away.switch/the Owner may switch, though not an admin", func(t *testing.T) {
		r := newCBRig(t, "ancamilea", nil)
		if err := runCodexView(r.env, []string{"--owner-back"}); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Owner) != 1 || h.Owner[0].User != "ancamilea" {
			t.Fatalf("owner switches %+v", h.Owner)
		}
	})
	t.Run("away.switch/story6-5 emo is refused and nothing changes", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		if err := runCodexView(r.env, []string{"--owner-away"}); err == nil {
			t.Fatal("emo set the Owner away")
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Owner) != 0 {
			t.Fatalf("owner switches %+v", h.Owner)
		}
	})
	t.Run("away.switch/away and back together is an error", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		if err := runCodexView(r.env, []string{"--owner-away", "--owner-back"}); err == nil {
			t.Fatal("both switches accepted")
		}
		if err := runCodexView(r.env, []string{"--owner-away=false"}); err == nil {
			t.Fatal("--owner-away=false accepted")
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Owner) != 0 {
			t.Fatalf("owner switches %+v", h.Owner)
		}
	})
	t.Run("away.shown/the view and --json show the Owner away", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		r.seed(t, codexReadingsFile, cbReadingAt(cbT0.Add(-time.Minute), cbWeekly(85, cbT0.Add(6*24*time.Hour))))
		cbAppend(t, r.env.Store, codexOwnerFile, cbAway(cbT0.Add(-time.Hour), "wizard", true))
		if err := runCodexView(r.env, nil); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(r.out.String(), "Owner away since 09:00 UTC, set by wizard") || !strings.Contains(r.out.String(), "Verdict: open") {
			t.Fatalf("view:\n%s", r.out.String())
		}
		r.out.Reset()
		if err := runCodexView(r.env, []string{"--json"}); err != nil {
			t.Fatal(err)
		}
		var got struct {
			OwnerAway *codexOwnerSwitch `json:"owner_away"`
		}
		if err := json.Unmarshal(r.out.Bytes(), &got); err != nil || got.OwnerAway == nil || got.OwnerAway.User != "wizard" {
			t.Fatalf("json owner_away %+v err %v:\n%s", got.OwnerAway, err, r.out.String())
		}
	})
	t.Run("away.kept/story6-6 trim keeps the latest switch whatever its age", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		old := cbT0.Add(-13 * 7 * 24 * time.Hour)
		cbAppend(t, r.env.Store, codexOwnerFile, cbAway(old.Add(-time.Hour), "wizard", false))
		cbAppend(t, r.env.Store, codexOwnerFile, cbAway(old, "wizard", true))
		if err := r.env.Store.trim(cbT0.Add(-12 * 7 * 24 * time.Hour)); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Owner) != 1 || !h.Owner[0].Away {
			t.Fatalf("owner switches after trim %+v", h.Owner)
		}
	})
}
