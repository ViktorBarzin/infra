package main

// issue.redact: the host's Loki shipper's secret redaction, and more, applied
// to every excerpt and Slack post before it leaves the watchdog host, because
// viktor/infra and its issues are public. The first four expressions are the
// replace stages of scripts/pve-alloy.alloy, written for command lines
// behind Loki's login; redact_test.go fails when one of them is missing. The
// rest cover the shapes a log line takes in a public issue.

import (
	"regexp"
	"strings"
)

type redaction struct {
	expr    string
	replace string
	re      *regexp.Regexp
}

var redactions = func() []redaction {
	rs := []redaction{
		{expr: `(?i)authorization:\s*(?:bearer|basic|token)\s+([^\s"']+)`, replace: `[REDACTED]`},
		{expr: `(eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})`, replace: `[REDACTED-JWT]`},
		{expr: `(?i)(?:password|passwd|secret|token|api[_-]?key|access[_-]?key)=([^\s&"']+)`, replace: `[REDACTED]`},
		{expr: `(?i)--(?:password|passwd|token|secret|api-key|access-key)[= ]([^\s"']+)`, replace: `[REDACTED]`},
		// Beyond the shipper's:
		{expr: `(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----(.*?)(?:-----END [A-Z ]*PRIVATE KEY-----|\z)`, replace: `[REDACTED]`},
		{expr: `[a-zA-Z][a-zA-Z0-9+.-]*://[^\s:/@]*:(\S+)@`, replace: `[REDACTED]`},
		{expr: `[a-zA-Z][a-zA-Z0-9+.-]*://([0-9a-fA-F]{32,})@`, replace: `[REDACTED]`},
		{expr: `(?i)[a-z0-9_.-]*(?:pass|pwd|secret|token|psk|api[_-]?key|access[_-]?key|private[_-]?key|credential|_key)[a-z0-9_.-]*["']?\s*[:=]\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([^\s"',{}\[\]]+))`, replace: `[REDACTED]`},
		{expr: `(?i)"(?:auth|authorization)"\s*:\s*"((?:[^"\\]|\\.)*)"`, replace: `[REDACTED]`},
		{expr: `(?i)\bPVEAuthCookie=([^\s;]+)`, replace: `[REDACTED]`},
		{expr: `(?i)\b(?:set-)?cookie:\s*([^\r\n]+)`, replace: `[REDACTED]`},
		{expr: `(?i)authentication failure[^\n]*?\buser=(\S+)`, replace: `[REDACTED]`},
		{expr: `(?:^|\s)(?:-[A-Za-z]*u\s*|--user[= ])[^\s:]+:([^\s"']+)`, replace: `[REDACTED]`},
		{expr: `(?i)\b(?:mysql|mysqldump|mysqladmin|mariadb)\b[^\n]*?\s-p([^\s'"]+)`, replace: `[REDACTED]`},
		{expr: `(?i)\bbearer\s+([A-Za-z0-9._~+/=-]{8,})`, replace: `[REDACTED]`},
		{expr: `(?i)\btoken\s+([0-9a-f]{32,})`, replace: `[REDACTED]`},
		{expr: `hooks\.slack\.com/(?:services|workflows)/(\S+)`, replace: `[REDACTED]`},
		{expr: `\b(\d{8,10}:[A-Za-z0-9_-]{35})\b`, replace: `[REDACTED]`},
		{expr: `\b((?:gh[pousr]_|github_pat_|glpat-|glsa_|xox[abposr]-|xapp-|tskey-|sk-|hv[sb]\.)[A-Za-z0-9_-]{10,}|s\.[A-Za-z0-9]{24}|AKIA[0-9A-Z]{16})`, replace: `[REDACTED]`},
	}
	for i := range rs {
		rs[i].re = regexp.MustCompile(rs[i].expr)
	}
	return rs
}()

// redact replaces what each expression's capture groups match, and only
// that, as the shipper's replace stage does.
func redact(s string) string {
	for _, r := range redactions {
		matches := r.re.FindAllStringSubmatchIndex(s, -1)
		if matches == nil {
			continue
		}
		var b strings.Builder
		last := 0
		for _, m := range matches {
			for g := 2; g+1 < len(m); g += 2 {
				if m[g] < 0 || m[g] < last {
					continue
				}
				b.WriteString(s[last:m[g]])
				b.WriteString(r.replace)
				last = m[g+1]
			}
		}
		b.WriteString(s[last:])
		s = b.String()
	}
	return s
}
