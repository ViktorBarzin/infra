package main

import (
	"bufio"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// TestRedactionsMatchPromtail fails when a replace stage of
// scripts/pve-promtail.yaml is missing from redact.go, so the issue redaction
// never falls behind the Loki shipper's (issue.redact).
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
	if len(seen) == 0 {
		t.Fatal("no replace stage found in scripts/pve-promtail.yaml")
	}
	ours := map[string]bool{}
	for _, r := range redactions {
		ours[r.expr+" => "+r.replace] = true
	}
	var missing []string
	for k := range seen {
		if !ours[k] {
			missing = append(missing, k)
		}
	}
	sort.Strings(missing)
	if len(missing) > 0 {
		t.Fatalf("redact.go lacks these replace stages of scripts/pve-promtail.yaml:\n%s", strings.Join(missing, "\n"))
	}
}

// Split so that secret scanners do not read the test's fake key as a key.
const (
	pemBegin = "-----BEGIN RSA PRIVATE " + "KEY-----"
	pemEnd   = "-----END RSA PRIVATE " + "KEY-----"
)

// redact rewrites only the captured secret, as promtail's replace stage does.
func TestRedactKeepsContext(t *testing.T) {
	cases := map[string]string{
		`curl -H "Authorization: Bearer abc.def" http://x`: `curl -H "Authorization: Bearer [REDACTED]" http://x`,
		`GET /?token=s3cret&x=1`:                           `GET /?token=[REDACTED]&x=1`,
		`vault login --password=hunter2 -x`:                `vault login --password=[REDACTED] -x`,
		`no secret here`:                                   `no secret here`,
		// Shapes pod logs and config dumps use, which promtail's list misses.
		`{"password":"hunter2","user":"app"}`:            `{"password":"[REDACTED]","user":"app"}`,
		`  password: hunter2`:                            `  password: [REDACTED]`,
		`dsn=postgres://app:S3cretPw@pg:5432/db`:         `dsn=postgres://app:[REDACTED]@pg:5432/db`,
		`SECRET_KEY=abc123`:                              `SECRET_KEY=[REDACTED]`,
		`X-Api-Key: abc123def`:                           `X-Api-Key: [REDACTED]`,
		`sent Bearer abcdefgh12345`:                      `sent Bearer [REDACTED]`,
		`slack xoxb-1234567890-abcdef`:                   `slack [REDACTED]`,
		pemBegin + "\nMIIEow\n" + pemEnd:                 pemBegin + "[REDACTED]" + pemEnd,
		`{"password": "correct horse battery"}`:          `{"password": "[REDACTED]"}`,
		`PGPASSWORD='p@ss w0rd' psql`:                    `PGPASSWORD='[REDACTED]' psql`,
		`DB_PASS=abc123`:                                 `DB_PASS=[REDACTED]`,
		`url=https://u:p@ss@h/x`:                         `url=https://u:[REDACTED]@h/x`,
		"curl " + "-u admin:s3cret https://x":            `curl -u admin:[REDACTED] https://x`,
		`Cookie: session=abc; csrf=def`:                  `Cookie: [REDACTED]`,
		`VAULT_TOKEN hvs.CAESIabcdefghijklmnop seen`:     `VAULT_TOKEN [REDACTED] seen`,
		`token 0123456789abcdef0123456789abcdef01234567`: `token [REDACTED]`,
		`tskey-auth-kAbCdEf123456 used`:                  `[REDACTED] used`,
		`postgres://app:Ab3/xY+zQ9@pg/db`:                `postgres://app:[REDACTED]@pg/db`,
		`pvedaemon[1]: authentication failure; rhost=::ffff:10.0.0.9 user=hunter2@pam msg=no such user`: `pvedaemon[1]: authentication failure; rhost=::ffff:10.0.0.9 user=[REDACTED] msg=no such user`,
		`{"secret":"ab\"cd","x":1}`:                         `{"secret":"[REDACTED]","x":1}`,
		`{"auths":{"r":{"auth":"dXNlcjpwYXNz"}}}`:           `{"auths":{"r":{"auth":"[REDACTED]"}}}`,
		`mysql -uroot -pS3cret db`:                          `mysql -uroot -p[REDACTED] db`,
		`{"Authorization":"Basic dXNlcjpwYXNz"}`:            `{"Authorization":"[REDACTED]"}`,
		`PVEAuthCookie=PVE:root@pam:ABC::sig`:               `PVEAuthCookie=[REDACTED]`,
		`hook https://hooks.slack.com/services/T0/B0/xyz`:   `hook https://hooks.slack.com/services/[REDACTED]`,
		`bot 123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsawQ`: `bot [REDACTED]`,
		`redis://:S3cret@cache:6379`:                        `redis://:[REDACTED]@cache:6379`,
		"curl " + "-sfu admin:pw https://x":                 "curl " + "-sfu admin:[REDACTED] https://x",
		`vault s.AbCdEfGhIjKlMnOpQrStUvWx used`:             `vault [REDACTED] used`,
	}
	for in, want := range cases {
		if got := redact(in); got != want {
			t.Errorf("redact(%q) = %q, want %q", in, got, want)
		}
	}
}
