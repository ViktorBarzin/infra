package main

import (
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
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

// The lifecycle log as this R730's iDRAC 8 returns it: newest first, the
// entry number a string, 50 a page. resetsAfter finds a host reset logged
// after the mark, on any page, and only after it.
func TestResetsAfter(t *testing.T) { // watchdog.not-a-network-cut
	page1 := `{"Members":[
		{"Id":"1083928","Created":"2026-12-26T09:25:44+02:00","MessageId":"LOG007","Message":"The previous log entry was repeated 1 times."},
		{"Id":"1083927","Created":"2026-12-26T09:25:43+02:00","MessageId":"NIC100","Message":"The NIC Integrated 1 Port 1 network link is down."}],
		"Members@odata.nextLink":"/redfish/v1/Managers/iDRAC.Embedded.1/Logs/Lclog?$skip=2"}`
	page2 := `{"Members":[
		{"Id":"1083926","Created":"2026-12-26T09:20:45+02:00","MessageId":"SYS1003","Message":"System CPU Resetting."},
		{"Id":"1083925","Created":"2026-12-26T09:20:44+02:00","MessageId":"SYS1000","Message":"System is turning on."},
		{"Id":"1083924","Created":"2026-12-26T09:20:37+02:00","MessageId":"RAC0702","Message":"Requested system powercycle."}]}`
	status := http.StatusOK
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(status)
		if r.URL.Query().Get("$skip") == "2" {
			_, _ = w.Write([]byte(page2))
			return
		}
		_, _ = w.Write([]byte(page1))
	}))
	defer srv.Close()
	c := idracClient{cred: idracCredentials{url: srv.URL, username: "u", password: "p"}}
	for _, tc := range []struct {
		mark      int64
		wantReset string
		wantErr   error
	}{
		{0, "", nil},
		{1083924, "SYS1003", nil}, // on the second page
		{1083926, "", nil},
		{1083990, "", errLCRenumbered}, // the newest entry is below the mark
	} {
		newest, reset, err := c.resetsAfter(tc.mark)
		if !errors.Is(err, tc.wantErr) || !strings.HasPrefix(reset, tc.wantReset) || (tc.wantReset == "") != (reset == "") {
			t.Errorf("resetsAfter(%d) = %d, %q, %v; want a reset starting %q, error %v", tc.mark, newest, reset, err, tc.wantReset, tc.wantErr)
		}
	}
	status = http.StatusServiceUnavailable
	if _, _, err := c.resetsAfter(1083924); err == nil {
		t.Error("a 503 read as a known answer")
	}
}

// tcpRefused counts only a refused connect: the kernel answered and sshd is
// not listening. An accepted connect means sshd runs.
func TestTCPRefused(t *testing.T) { // watchdog.not-a-network-cut
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	open := l.Addr().String()
	if (netProber{}).tcpRefused(open) {
		t.Errorf("an accepted connect counts as refused")
	}
	l.Close()
	if !(netProber{}).tcpRefused(open) {
		t.Errorf("a refused connect does not count")
	}
}
