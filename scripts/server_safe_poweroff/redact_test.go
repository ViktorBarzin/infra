package main

import (
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// TestRedactionsMatchShipper fails when a replace stage of
// scripts/pve-alloy.alloy is missing from redact.go, so the issue redaction
// never falls behind the Loki shipper's (issue.redact).
func TestRedactionsMatchShipper(t *testing.T) {
	src, err := os.ReadFile("../pve-alloy.alloy")
	if err != nil {
		t.Fatal(err)
	}
	// The shipper writes every expression and replacement as a raw string.
	stage := regexp.MustCompile("stage\\.replace \\{\\s*expression\\s*=\\s*`([^`]*)`\\s*replace\\s*=\\s*`([^`]*)`\\s*\\}")
	seen := map[string]bool{}
	for _, m := range stage.FindAllStringSubmatch(string(src), -1) {
		seen[m[1]+" => "+m[2]] = true
	}
	if n := strings.Count(string(src), "stage.replace {"); n != len(seen) || n == 0 {
		t.Fatalf("parsed %d of %d replace stages in scripts/pve-alloy.alloy", len(seen), n)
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
		t.Fatalf("redact.go lacks these replace stages of scripts/pve-alloy.alloy:\n%s", strings.Join(missing, "\n"))
	}
}

// Split so that secret scanners do not read the test's fake key as a key.
const (
	pemBegin = "-----BEGIN RSA PRIVATE " + "KEY-----"
	pemEnd   = "-----END RSA PRIVATE " + "KEY-----"
)

// redact rewrites only the captured secret, as the shipper's replace stage does.
func TestRedactKeepsContext(t *testing.T) {
	cases := map[string]string{
		`curl -H "Authorization: Bearer abc.def" http://x`: `curl -H "Authorization: Bearer [REDACTED]" http://x`,
		`GET /?token=s3cret&x=1`:                           `GET /?token=[REDACTED]&x=1`,
		`vault login --password=hunter2 -x`:                `vault login --password=[REDACTED] -x`,
		`no secret here`:                                   `no secret here`,
		// Shapes pod logs and config dumps use, which the shipper's list misses.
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
