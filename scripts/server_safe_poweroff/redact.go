package main

// issue.redact: the host's Loki shipper's secret redaction, applied to every
// excerpt before it leaves the NAS, because viktor/infra and its issues are
// public. The expressions are the replace stages of scripts/pve-promtail.yaml;
// redact_test.go fails when the two lists differ.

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
	}
	for i := range rs {
		rs[i].re = regexp.MustCompile(rs[i].expr)
	}
	return rs
}()

// redact replaces what each expression's capture groups match, and only
// that, as promtail's replace stage does.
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
