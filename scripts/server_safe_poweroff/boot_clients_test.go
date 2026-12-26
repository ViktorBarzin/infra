package main

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
)

// Slack answers most refusals with HTTP 200 and ok:false, so the client must
// read the body to stop on them (report.kept-until-posted).
func TestSlackClientRefusals(t *testing.T) {
	cases := []struct {
		status int
		body   string
		refuse bool
	}{
		{429, ``, true},
		{200, `{"ok":false,"error":"invalid_auth"}`, true},
		{200, `{"ok":false,"error":"channel_not_found"}`, false},
	}
	for _, c := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(c.status)
			_, _ = w.Write([]byte(c.body))
		}))
		_, _, err := slackClient{base: srv.URL, token: "x", http: srv.Client()}.post("alerts", "", "hi")
		srv.Close()
		if err == nil || errors.Is(err, errRefused) != c.refuse {
			t.Errorf("HTTP %d %s: err %v, want refused=%v", c.status, c.body, err, c.refuse)
		}
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"ok":true,"channel":"C1","ts":"1.2"}`))
	}))
	defer srv.Close()
	ch, ts, err := slackClient{base: srv.URL, token: "x", http: srv.Client()}.post("alerts", "", "hi")
	if err != nil || ch != "C1" || ts != "1.2" {
		t.Fatalf("post = %q %q %v", ch, ts, err)
	}
}

func TestForgejoClientRefusal(t *testing.T) { // issue.queue
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
	}))
	defer srv.Close()
	_, err := forgejoClient{base: srv.URL, repo: "viktor/infra", token: "x", http: srv.Client()}.create("t", "b", nil)
	if !errors.Is(err, errRefused) {
		t.Fatalf("403: err %v, want refused", err)
	}
}

// Only Forgejo's own JSON 404 means an issue is gone; Traefik's plain-text 404
// while Forgejo starts is an outage, so the queue keeps the issue's number.
func TestForgejoClientNotFound(t *testing.T) { // issue.repeat
	for _, c := range []struct {
		ctype string
		gone  bool
	}{
		{"application/json;charset=utf-8", true},
		{"text/plain; charset=utf-8", false},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", c.ctype)
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`404 page not found`))
		}))
		_, err := forgejoClient{base: srv.URL, repo: "viktor/infra", token: "x", http: srv.Client()}.issueOpen(7)
		srv.Close()
		if err == nil || errors.Is(err, errGone) != c.gone {
			t.Errorf("404 %s: err %v, want gone=%v", c.ctype, err, c.gone)
		}
	}
}

// The job list as this R730's iDRAC 8 returns it for
// Jobs?$expand=*($levels=1): only a running firmware, BIOS or RAID job holds
// the host heal, and a list with no job states is an error, not "no job".
func TestRunningJobOf(t *testing.T) { // watchdog.idrac-job
	done := idracJob{ID: "JID_981279827466", Name: "Firmware Update: iDRAC with Lifecycle Controller", JobType: "FirmwareUpdate", JobState: "Completed"}
	cases := []struct {
		jobs    []idracJob
		want    string
		wantErr bool
	}{
		{[]idracJob{done}, "", false},
		{[]idracJob{done, {ID: "JID_2", Name: "Firmware Update: BIOS", JobType: "FirmwareUpdate", JobState: "Running"}}, "JID_2 Firmware Update: BIOS (Running)", false},
		{[]idracJob{{ID: "JID_3", Name: "Export: Server Configuration Profile", JobType: "ExportConfiguration", JobState: "Running"}}, "", false},
		{[]idracJob{{ID: "JID_4", Name: "Firmware Update: BIOS", JobType: "FirmwareUpdate", JobState: "Scheduled"}}, "", false},
		{[]idracJob{{ID: "JID_6", Name: "Firmware Update: BIOS", JobType: "FirmwareUpdate", JobState: "Downloading"}}, "", false},
		{[]idracJob{{ID: "JID_5"}}, "", true},
	}
	for _, c := range cases {
		got, err := runningJobOf(c.jobs)
		if got != c.want || (err != nil) != c.wantErr {
			t.Errorf("runningJobOf(%v) = %q, %v; want %q, error %v", c.jobs, got, err, c.want, c.wantErr)
		}
	}
}
