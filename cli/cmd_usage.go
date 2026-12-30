package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"sort"
	"strconv"
	"time"
)

func usageCommands() []Command {
	return []Command{
		{Path: []string{"usage", "top"}, Tier: TierRead,
			Summary: "rank homelab verb usage across users (from Prometheus): usage top [--since 30d] [--user U] [--loki] [--json]", Run: usageTop},
	}
}

// The Loki ruler records the usage stream into Prometheus every 5 minutes
// (group "homelab CLI usage" in stacks/monitoring/modules/monitoring/loki.tf).
// Counting 30 days in Loki took 14-16 s cold, past the CLI's 20 s limit under
// load; the same answer from Prometheus takes ~30 ms.
const (
	usageCountSeries   = "homelab:usage_invocations:count5m"
	usageCoveredSeries = "homelab:usage_rule:covered_seconds"
)

func usageUserMatcher(user string) string {
	if user == "" {
		return ""
	}
	return "{user=" + strconv.Quote(user) + "}"
}

// usagePromQuery counts invocations per verb from the recorded series.
func usagePromQuery(window time.Duration, user string) string {
	return fmt.Sprintf(`sum by (verb) (sum_over_time(%s%s[%ds]))`,
		usageCountSeries, usageUserMatcher(user), int64(window.Seconds()))
}

// usageCoverageQuery sums the seconds the recording rule covered in the window.
func usageCoverageQuery(window time.Duration) string {
	return fmt.Sprintf(`sum(sum_over_time(%s[%ds]))`, usageCoveredSeries, int64(window.Seconds()))
}

// usageLokiQuery is the same count read from the raw Loki stream.
func usageLokiQuery(window time.Duration, user string) string {
	sel := `job="` + usageJob + `"`
	if user != "" {
		sel += `, user=` + strconv.Quote(user)
	}
	return fmt.Sprintf(`sum by (verb) (count_over_time({%s}[%ds]))`, sel, int64(window.Seconds()))
}

// usageCoverageNote says plainly when the recorded counts cover less of the
// window than was asked: before the rule was deployed, or across a ruler
// outage, there are no counts, and a smaller total must not read as the whole
// window. Two missed evaluations of slack absorb the rounding at the edges.
func usageCoverageNote(window time.Duration, coveredSeconds float64, now time.Time) string {
	days := window.Hours() / 24
	if coveredSeconds >= window.Seconds()-600 {
		return ""
	}
	loki := fmt.Sprintf("For the whole window from Loki (slow, 15 s or more for 30d): homelab usage top --since %s --loki", formatWindow(window))
	if coveredSeconds <= 0 {
		return fmt.Sprintf("note: Prometheus has no counts in the last %.1f days: the recording rule is not deployed or not running.\n%s", days, loki)
	}
	start := now.Add(-time.Duration(coveredSeconds * float64(time.Second))).UTC()
	return fmt.Sprintf("note: counts cover %.1f of the %.1f days asked. They start about %s, when the recording rule was deployed, unless a ruler outage left gaps.\n%s",
		coveredSeconds/86400, days, start.Format("2006-01-02 15:04 UTC"), loki)
}

// formatWindow prints a window in whole days when it is one, for the hint.
func formatWindow(d time.Duration) string {
	if d%(24*time.Hour) == 0 {
		return strconv.FormatInt(int64(d/(24*time.Hour)), 10) + "d"
	}
	return d.String()
}

type promVector struct {
	Data struct {
		Result []struct {
			Metric map[string]string `json:"metric"`
			Value  []interface{}     `json:"value"`
		} `json:"result"`
	} `json:"data"`
}

func usageTop(args []string) error {
	window := 30 * 24 * time.Hour
	if s := flagValue(args, "--since"); s != "" {
		d, err := parseWindow(s)
		if err != nil {
			return fmt.Errorf("--since: %w", err)
		}
		window = d
	}
	user := flagValue(args, "--user")
	asJSON := containsArg(args, "--json")

	var body []byte
	var note string
	if containsArg(args, "--loki") {
		b, err := lbGetBody(lokiHost, "/loki/api/v1/query", url.Values{"query": {usageLokiQuery(window, user)}})
		if err != nil {
			return err
		}
		body = b
	} else {
		cov, err := lbGetBody(promHost, "/api/v1/query", url.Values{"query": {usageCoverageQuery(window)}})
		if err != nil {
			return err
		}
		var c promVector
		if err := json.Unmarshal(cov, &c); err != nil {
			return fmt.Errorf("cannot read coverage result: %w", err)
		}
		covered := 0.0
		if len(c.Data.Result) == 1 && len(c.Data.Result[0].Value) == 2 {
			covered, _ = strconv.ParseFloat(fmt.Sprint(c.Data.Result[0].Value[1]), 64)
		}
		note = usageCoverageNote(window, covered, time.Now())
		if body, err = lbGetBody(promHost, "/api/v1/query", url.Values{"query": {usagePromQuery(window, user)}}); err != nil {
			return err
		}
	}

	if asJSON {
		if note != "" {
			fmt.Fprintln(os.Stderr, note)
		}
		fmt.Println(string(body))
		return nil
	}
	if note != "" {
		fmt.Println(note)
		fmt.Println()
	}
	var r promVector
	if err := json.Unmarshal(body, &r); err != nil {
		fmt.Println(string(body))
		return nil
	}
	type row struct {
		verb string
		n    int
	}
	var rows []row
	for _, s := range r.Data.Result {
		n := 0
		if len(s.Value) == 2 {
			if f, e := strconv.ParseFloat(fmt.Sprint(s.Value[1]), 64); e == nil {
				n = int(f)
			}
		}
		rows = append(rows, row{s.Metric["verb"], n})
	}
	if len(rows) == 0 {
		fmt.Println("(no usage recorded in this window)")
		return nil
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].n > rows[j].n })
	for _, r := range rows {
		fmt.Printf("%6d  %s\n", r.n, r.verb)
	}
	return nil
}
