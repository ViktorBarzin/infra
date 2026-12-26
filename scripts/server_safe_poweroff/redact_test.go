package main

import (
	"bufio"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// TestRedactionsMatchPromtail fails when redact.go and the replace stages of
// scripts/pve-promtail.yaml differ, so the issue redaction cannot drift from
// the Loki shipper's (issue.redact).
func TestRedactionsMatchPromtail(t *testing.T) {
	f, err := os.Open("../pve-promtail.yaml")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	stage := regexp.MustCompile(`^\s*-?\s*(&\S+\s+)?replace:\s*$`)
	field := regexp.MustCompile(`^\s*(expression|replace):\s*'(.*)'\s*$`)
	yamlUnquote := func(s string) string { return strings.ReplaceAll(s, "''", "'") }

	seen := map[string]bool{}
	inStage, expr := false, ""
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		if stage.MatchString(line) {
			inStage, expr = true, ""
			continue
		}
		m := field.FindStringSubmatch(line)
		switch {
		case !inStage || m == nil:
		case m[1] == "expression":
			expr = yamlUnquote(m[2])
		case expr != "":
			seen[expr+" => "+yamlUnquote(m[2])] = true
			inStage = false
		}
	}
	var promtail, ours []string
	for k := range seen {
		promtail = append(promtail, k)
	}
	for _, r := range redactions {
		ours = append(ours, r.expr+" => "+r.replace)
	}
	sort.Strings(promtail)
	sort.Strings(ours)
	if strings.Join(promtail, "\n") != strings.Join(ours, "\n") {
		t.Fatalf("redactions differ from scripts/pve-promtail.yaml\npromtail:\n%s\nredact.go:\n%s", strings.Join(promtail, "\n"), strings.Join(ours, "\n"))
	}
}

// redact rewrites only the captured secret, as promtail's replace stage does.
func TestRedactKeepsContext(t *testing.T) {
	cases := map[string]string{
		`curl -H "Authorization: Bearer abc.def" http://x`: `curl -H "Authorization: Bearer [REDACTED]" http://x`,
		`GET /?token=s3cret&x=1`:                           `GET /?token=[REDACTED]&x=1`,
		`vault login --password=hunter2 -x`:                `vault login --password=[REDACTED] -x`,
		`no secret here`:                                   `no secret here`,
	}
	for in, want := range cases {
		if got := redact(in); got != want {
			t.Errorf("redact(%q) = %q, want %q", in, got, want)
		}
	}
}
