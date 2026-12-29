package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"
)

// A Run now waiting for the apply lock gives way to a newer one
// (scripts/ci-run superseded, infra#368); the CLI follows the newer one.

func runNow(n int, status string, created int64) wpPipeline {
	return wpPipeline{Number: n, Status: status, Event: "manual", Branch: "master",
		Variables: map[string]string{"PIPELINE": "ci-run"}, Created: created}
}

func TestNewerRunNowPicksTheNewestLiveRunNowCreatedLater(t *testing.T) {
	other := runNow(14, "running", 140)
	other.Variables = map[string]string{"PIPELINE": "registry-config-sync"}
	cron := wpPipeline{Number: 15, Status: "running", Event: "cron", Branch: "master", Created: 150}
	bare := runNow(13, "pending", 130)
	bare.Variables = nil
	ps := []wpPipeline{cron, other, bare, runNow(12, "running", 120), runNow(11, "success", 110), runNow(10, "running", 100), runNow(9, "running", 90)}
	if got := newerRunNow(ps, 100); got != 13 {
		t.Errorf("newerRunNow(after 100) = %d, want 13 (a bare manual run is a Run now; cron and other PIPELINEs are not)", got)
	}
	if got := newerRunNow(ps, 130); got != 0 {
		t.Errorf("newerRunNow(after 130) = %d, want 0", got)
	}
	if got := liveRunNows(ps, 13); !reflect.DeepEqual(got, []int{12, 10, 9}) {
		t.Errorf("liveRunNows except 13 = %v, want [12 10 9]", got)
	}
}

// fakeRunNows serves /api/repos/1/pipelines/<n> from states (each pipeline's
// status sequence; the last one repeats) and the list from the same data.
func fakeRunNows(t *testing.T, created map[int]int64, states map[int][]string) *wpClient {
	t.Helper()
	calls := map[int]int{}
	status := func(n int) string {
		s := states[n]
		i := calls[n]
		if i >= len(s) {
			i = len(s) - 1
		}
		return s[i]
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var n int
		if _, err := fmt.Sscanf(r.URL.Path, "/api/repos/1/pipelines/%d", &n); err == nil {
			fmt.Fprintf(w, `{"number":%d,"status":%q,"created":%d}`, n, status(n), created[n])
			calls[n]++
			return
		}
		if r.URL.Path != "/api/repos/1/pipelines" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var items []string
		for n := range states {
			items = append(items, fmt.Sprintf(`{"number":%d,"status":%q,"event":"manual","branch":"master","variables":{"PIPELINE":"ci-run"},"created":%d}`, n, status(n), created[n]))
		}
		fmt.Fprintf(w, "[%s]", strings.Join(items, ","))
	}))
	t.Cleanup(srv.Close)
	return &wpClient{base: srv.URL, token: "wp", http: srv.Client(), retry: time.Millisecond}
}

func TestFollowRunNowFollowsTheRunThatTookOver(t *testing.T) {
	c := fakeRunNows(t, map[int]int64{10: 100, 11: 110},
		map[int][]string{10: {"success"}, 11: {"running", "success"}})
	var out strings.Builder
	n, p, err := followRunNow(c, 10, time.Minute, &out, nil)
	if err != nil || n != 11 || p.Status != "success" {
		t.Fatalf("followRunNow = #%d %q %v, want #11 success", n, p.Status, err)
	}
	if !strings.Contains(out.String(), "Run now #11 started after #10") {
		t.Errorf("output does not say it follows #11:\n%s", out.String())
	}
}

func TestFollowRunNowStopsWhenSettled(t *testing.T) {
	c := fakeRunNows(t, map[int]int64{10: 100, 11: 110},
		map[int][]string{10: {"success"}, 11: {"running"}})
	n, _, err := followRunNow(c, 10, time.Minute, io.Discard, func() (bool, error) { return true, nil })
	if err != nil || n != 10 {
		t.Fatalf("followRunNow = #%d %v, want #10: the commit was already applied", n, err)
	}
}

func TestFollowRunNowStopsWithNoNewerRun(t *testing.T) {
	c := fakeRunNows(t, map[int]int64{9: 90, 10: 100},
		map[int][]string{9: {"running"}, 10: {"failure"}})
	n, p, err := followRunNow(c, 10, time.Minute, io.Discard, nil)
	if err != nil || n != 10 || p.Status != "failure" {
		t.Fatalf("followRunNow = #%d %q %v, want #10 failure: #9 is older", n, p.Status, err)
	}
}
