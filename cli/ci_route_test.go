package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

func serveCIRoute(t *testing.T, body string) {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/routes" || r.URL.Query().Get("repo") != "viktor/jobs" {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, body)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("HOMELAB_CI_ROUTE_URL", srv.URL)
}

// fakeCIRouteAPI answers POST /route with one status and body, and records
// each ask and its Authorization header.
type fakeCIRouteAPI struct {
	mu   sync.Mutex
	asks []map[string]string
	auth []string
}

func serveCIRouteAPI(t *testing.T, status int, reply string) *fakeCIRouteAPI {
	t.Helper()
	f := &fakeCIRouteAPI{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/route" {
			http.NotFound(w, r)
			return
		}
		var ask map[string]string
		_ = json.NewDecoder(r.Body).Decode(&ask)
		f.mu.Lock()
		f.asks = append(f.asks, ask)
		f.auth = append(f.auth, r.Header.Get("Authorization"))
		f.mu.Unlock()
		w.WriteHeader(status)
		fmt.Fprint(w, reply)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("HOMELAB_CI_ROUTE_URL", srv.URL)
	t.Setenv("HOMELAB_CI_ROUTE_TOKEN", "route-token")
	return f
}

// only returns the one ask the fake got, with its Authorization header.
func (f *fakeCIRouteAPI) only(t *testing.T) (map[string]string, string) {
	t.Helper()
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.asks) != 1 {
		t.Fatalf("ci-route got %d asks, want 1: %v", len(f.asks), f.asks)
	}
	return f.asks[0], f.auth[0]
}

func TestCIRouteWatchLeavesADryRunToWoodpecker(t *testing.T) {
	serveCIRoute(t, `{"dry_run": true, "listed": true, "pushes": [{"decisions": [{"workflow": "build.yml", "start": true}]}],
		"routes": [{"workflow": "build.yml", "state": "done", "result": "would-hosted"}]}`)
	handled, err := ciRouteWatch("viktor/jobs", "abcdef1234", defaultCIWaitPolicy())
	if handled || err != nil {
		t.Fatalf("a dry run must fall back to Woodpecker, got handled=%v err=%v", handled, err)
	}
}

func TestCIRouteWatchLeavesAnUnlistedRepoToWoodpecker(t *testing.T) {
	serveCIRoute(t, `{"dry_run": false, "listed": false, "pushes": [], "routes": []}`)
	if handled, _ := ciRouteWatch("viktor/jobs", "abcdef1234", defaultCIWaitPolicy()); handled {
		t.Fatal("an unlisted repo must fall back to Woodpecker")
	}
}

func TestCIRouteWatchReportsTheGitHubRun(t *testing.T) {
	serveCIRoute(t, `{"dry_run": false, "listed": true, "pushes": [{"decisions": [{"workflow": "build.yml", "start": true}]}],
		"routes": [{"workflow": "build.yml", "state": "done", "result": "hosted",
		            "run": {"id": 9, "url": "https://github.com/x/runs/9", "status": "completed", "conclusion": "success"}}]}`)
	handled, err := ciRouteWatch("viktor/jobs", "abcdef1234", defaultCIWaitPolicy())
	if !handled || err != nil {
		t.Fatalf("handled=%v err=%v", handled, err)
	}
}

func TestCIRouteVerdicts(t *testing.T) {
	run := func(conclusion string) *ciRouteRun {
		return &ciRouteRun{ID: 1, URL: "u", Status: "completed", Conclusion: conclusion}
	}
	cases := []struct {
		name          string
		rec           ciRouteRecord
		seen, done    bool
		wantErr       string
		summaryPrefix string
	}{
		{"nothing yet", ciRouteRecord{}, false, false, "", ""},
		{"rules skip every workflow",
			ciRouteRecord{Pushes: []ciRoutePush{{Decisions: []ciRouteDecision{{Workflow: "android.yml", Reason: "paths"}}}}},
			true, true, "", "ci-route: no workflow starts"},
		{"skip ci", ciRouteRecord{Pushes: []ciRoutePush{{Ignored: "skip-ci"}}}, true, true, "", "ci-route: the commit is marked"},
		{"mirror never caught up",
			ciRouteRecord{Routes: []ciRouteRoute{{Workflow: "build.yml", State: "failed", Result: "mirror-timeout", Detail: "behind"}}},
			true, true, "mirror-timeout", ""},
		{"hosted-only not routed",
			ciRouteRecord{Routes: []ciRouteRoute{{Workflow: "android.yml", State: "done", Result: "not-routed"}}},
			true, true, "not-routed", ""},
		{"dispatched, run not listed yet",
			ciRouteRecord{Routes: []ciRouteRoute{{Workflow: "build.yml", State: "done", Result: "hosted"}}},
			true, false, "", ""},
		{"run failed",
			ciRouteRecord{Routes: []ciRouteRoute{{Workflow: "build.yml", State: "done", Result: "hosted", Run: run("failure")}}},
			true, true, "ended failure", ""},
		{"a broken rules file",
			ciRouteRecord{Pushes: []ciRoutePush{{Ignored: "rules-error", Error: "not YAML"}}},
			true, true, "rules-error", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			seen, done, summary, err := ciRouteVerdict(c.rec)
			if seen != c.seen || done != c.done {
				t.Fatalf("seen=%v done=%v, want %v %v", seen, done, c.seen, c.done)
			}
			if c.wantErr == "" && err != nil || c.wantErr != "" && (err == nil || !strings.Contains(err.Error(), c.wantErr)) {
				t.Fatalf("err=%v, want %q", err, c.wantErr)
			}
			if !strings.HasPrefix(summary, c.summaryPrefix) {
				t.Fatalf("summary %q, want prefix %q", summary, c.summaryPrefix)
			}
		})
	}
}

func TestCIRouteWatchGivesUpWhenThePushNeverArrives(t *testing.T) {
	serveCIRoute(t, `{"dry_run": false, "listed": true, "pushes": [], "routes": []}`)
	handled, err := ciRouteWatch("viktor/jobs", "abcdef1234", ciWaitPolicy{appearGrace: 0})
	if !handled || !errors.Is(err, errNoCIPipeline) {
		t.Fatalf("handled=%v err=%v", handled, err)
	}
}

func TestCIRouteRequestReportsARefusedToken(t *testing.T) {
	serveCIRouteAPI(t, http.StatusUnauthorized, `{"error": "bad token"}`)
	_, err := ciRouteRequest(ciRouteAsk{Repo: "ViktorBarzin/tv", Workflow: "server-image.yml", Ref: "master"})
	if err == nil || !strings.Contains(err.Error(), "401") || !strings.Contains(err.Error(), "bad token") {
		t.Fatalf("a refused token names the HTTP status and ci-route's answer: %v", err)
	}
}

// A build ci-route was following, then ci-route stops answering: the watch
// ends after ciMaxFailedPolls failed reads instead of polling forever.
func TestCIRouteWatchGivesUpWhenCIRouteStopsAnswering(t *testing.T) {
	old := ciRoutePoll
	ciRoutePoll = 0
	t.Cleanup(func() { ciRoutePoll = old })
	var mu sync.Mutex
	reads := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		reads++
		n := reads
		mu.Unlock()
		if n > 1 {
			http.Error(w, "down", http.StatusBadGateway)
			return
		}
		fmt.Fprint(w, `{"dry_run": false, "listed": true, "pushes": [{"decisions": [{"workflow": "build.yml", "start": true}]}],
			"routes": [{"workflow": "build.yml", "state": "dispatched", "result": "hosted",
			            "run": {"id": 9, "url": "u", "status": "in_progress"}}]}`)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("HOMELAB_CI_ROUTE_URL", srv.URL)

	handled, err := ciRouteWatch("viktor/jobs", "abcdef1234", defaultCIWaitPolicy())
	if !handled || !errors.Is(err, errCIUnreachable) {
		t.Fatalf("handled=%v err=%v, want handled and errCIUnreachable", handled, err)
	}
	if reads != 1+ciMaxFailedPolls {
		t.Errorf("ci-route read %d times, want %d", reads, 1+ciMaxFailedPolls)
	}
}
