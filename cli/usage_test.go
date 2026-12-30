package main

import (
	"strings"
	"testing"
	"time"
)

func TestUsageQueries(t *testing.T) {
	month := 30 * 24 * time.Hour
	if got, want := usagePromQuery(month, ""),
		`sum by (verb) (sum_over_time(homelab:usage_invocations:count5m[2592000s]))`; got != want {
		t.Errorf("usagePromQuery(30d, \"\") = %q, want %q", got, want)
	}
	if got := usagePromQuery(7*24*time.Hour, "emo"); !strings.Contains(got, `{user="emo"}`) || !strings.Contains(got, "[604800s]") {
		t.Errorf("usagePromQuery with user missing filter or range: %q", got)
	}
	if got, want := usageLokiQuery(month, ""),
		`sum by (verb) (count_over_time({job="homelab-usage"}[2592000s]))`; got != want {
		t.Errorf("usageLokiQuery(30d, \"\") = %q, want %q", got, want)
	}
	// A quote in --user must not break out of the label matcher.
	if got := usagePromQuery(month, `a"b`); !strings.Contains(got, `{user="a\"b"}`) {
		t.Errorf("usagePromQuery did not escape the user: %q", got)
	}
}

// The recording rule has no history before it is deployed. A window that
// starts earlier must say so instead of printing a smaller total as if it
// were the whole window.
func TestUsageCoverageNote(t *testing.T) {
	month := 30 * 24 * time.Hour
	now := time.Date(2027, 1, 10, 12, 0, 0, 0, time.UTC)

	if n := usageCoverageNote(month, month.Seconds(), now); n != "" {
		t.Errorf("full coverage should print no note, got %q", n)
	}
	// Up to two evaluations missing at the window edges is still full.
	if n := usageCoverageNote(month, month.Seconds()-600, now); n != "" {
		t.Errorf("edge rounding should print no note, got %q", n)
	}

	n := usageCoverageNote(month, (10 * 24 * time.Hour).Seconds(), now)
	for _, want := range []string{"10.0 of the 30.0 days", "2026-12-31", "--loki"} {
		if !strings.Contains(n, want) {
			t.Errorf("partial coverage note missing %q: %q", want, n)
		}
	}

	if n := usageCoverageNote(month, 0, now); !strings.Contains(n, "no counts") || !strings.Contains(n, "--loki") {
		t.Errorf("zero coverage note should say there are no counts and name --loki: %q", n)
	}
}
