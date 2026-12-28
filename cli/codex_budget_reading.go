package main

import (
	"fmt"
	"sort"
	"time"
)

// The Codex budget records the Shared Codex account's usage (specs/001-codex-budget):
// a Reading of both Usage windows every 30 minutes, kept 12 weeks. Nothing
// here gates Codex; Viktor manages the account by hand (2026-12-27).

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

type codexReading struct {
	At           time.Time     `json:"at"`
	By           string        `json:"by"`
	Windows      []codexWindow `json:"windows"`
	LimitReached bool          `json:"limit_reached"`
}

type codexStop struct {
	At        time.Time  `json:"at"`
	By        string     `json:"by"`
	Status    int        `json:"status"`
	Issue     *int       `json:"issue"`
	ClearedAt *time.Time `json:"cleared_at"`
}

type codexHistory struct {
	Readings []codexReading
	Stops    []codexStop
}

// activeStop returns the first uncleared Stop, or nil.
func (h codexHistory) activeStop() *codexStop {
	for i := range h.Stops {
		if h.Stops[i].ClearedAt == nil {
			return &h.Stops[i]
		}
	}
	return nil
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

// codexClock formats t in loc: the time alone on now's day, else with the day.
// The zone is always named, since the devvm clock runs in UTC.
func codexClock(t, now time.Time, loc *time.Location) string {
	t, now = t.In(loc), now.In(loc)
	if t.Year() == now.Year() && t.YearDay() == now.YearDay() {
		return t.Format("15:04 MST")
	}
	return t.Format("Mon 2 Jan 15:04 MST")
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
