package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Each subtest name starts with the requirement or outcome ID from
// specs/001-codex-budget/spec.md.

var cbT0 = time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC)

func cbWeekly(used int, resetAt time.Time) codexWindow {
	return codexWindow{Seconds: 7 * 24 * 60 * 60, UsedPercent: used, ResetAt: resetAt}
}

func cbFiveHour(used int, resetAt time.Time) codexWindow {
	return codexWindow{Seconds: 5 * 60 * 60, UsedPercent: used, ResetAt: resetAt}
}

func cbReadingAt(at time.Time, ws ...codexWindow) codexReading {
	return codexReading{At: at, By: "wizard", Windows: ws}
}

// cbFake is a fake usage endpoint that counts its requests.
type cbFake struct {
	srv  *httptest.Server
	hits atomic.Int32
}

func newCBFake(t *testing.T, status int, fixture string) *cbFake {
	t.Helper()
	body := cbFixture(t, fixture)
	f := &cbFake{}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.hits.Add(1)
		w.WriteHeader(status)
		_, _ = w.Write(body)
	}))
	t.Cleanup(f.srv.Close)
	return f
}

type cbRig struct {
	env    codexBudgetEnv
	out    *bytes.Buffer
	errOut *bytes.Buffer
}

// newCBRig builds an env for user at now 2026-12-12 10:00 UTC (the fixtures'
// time), with a state dir, a copy of the fake sign-in and the given endpoint.
func newCBRig(t *testing.T, user string, fake *cbFake) *cbRig {
	t.Helper()
	dir := t.TempDir()
	auth := filepath.Join(t.TempDir(), "auth.json")
	if err := os.WriteFile(auth, cbFixture(t, "auth.json"), 0o600); err != nil {
		t.Fatal(err)
	}
	url := "http://127.0.0.1:1/unused"
	if fake != nil {
		url = fake.srv.URL
	}
	out, errOut := &bytes.Buffer{}, &bytes.Buffer{}
	return &cbRig{out: out, errOut: errOut, env: codexBudgetEnv{
		Store:       codexStore{Dir: dir},
		AuthPath:    auth,
		UsageURL:    url,
		HTTPTimeout: 2 * time.Second,
		LockWait:    5 * time.Second,
		User:        user,
		IsAdmin:     func() (bool, error) { return user == "wizard", nil },
		Now:         func() time.Time { return cbT0 },
		Loc:         time.UTC,
		Stdout:      out,
		Stderr:      errOut,
	}}
}

func (r *cbRig) seed(t *testing.T, file string, recs ...codexReading) {
	t.Helper()
	for _, rec := range recs {
		cbAppend(t, r.env.Store, file, rec)
	}
}

// view runs `codex budget` and returns what it printed.
func (r *cbRig) view(t *testing.T, args ...string) string {
	t.Helper()
	r.out.Reset()
	if err := runCodexView(r.env, args); err != nil {
		t.Fatal(err)
	}
	return r.out.String()
}

func cbWantIn(t *testing.T, got string, wants ...string) {
	t.Helper()
	for _, want := range wants {
		if !strings.Contains(got, want) {
			t.Fatalf("output lacks %q:\n%s", want, got)
		}
	}
}

func cbFresh(used int) codexReading {
	return cbReadingAt(cbT0.Add(-time.Minute), cbFiveHour(5, cbT0.Add(3*time.Hour)), cbWeekly(used, cbT0.Add(6*24*time.Hour)))
}

func TestCodexBudget_reading_schedule(t *testing.T) {
	t.Run("reading.schedule/a Reading over 2 min old is refreshed and stored", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		r.seed(t, codexReadingsFile, cbFresh(20))
		r.env.Now = func() time.Time { return cbT0.Add(2 * time.Minute) }
		cbWantIn(t, r.view(t), "58%")
		h, _ := cbLoad(t, r.env.Store)
		if fake.hits.Load() != 1 || len(h.Readings) != 2 || h.Readings[1].By != "emo" {
			t.Fatalf("hits %d readings %+v", fake.hits.Load(), h.Readings)
		}
	})
	t.Run("reading.schedule/a Reading under 2 min old is shown without a request", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		r.seed(t, codexReadingsFile, cbFresh(20))
		cbWantIn(t, r.view(t), "20%", "1 min old")
		if fake.hits.Load() != 0 {
			t.Fatalf("%d requests, want 0", fake.hits.Load())
		}
	})
	t.Run("outcome.reading-budget/views run at once make one request", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_weekly_only.json")
		base := newCBRig(t, "emo", fake)
		var wg sync.WaitGroup
		for i := 0; i < 6; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				env := base.env
				env.Stdout = &bytes.Buffer{}
				_ = runCodexView(env, nil)
			}()
		}
		wg.Wait()
		if fake.hits.Load() != 1 {
			t.Fatalf("%d requests, want 1", fake.hits.Load())
		}
	})
}

func TestCodexBudget_reading_stopOnRefusal(t *testing.T) {
	for _, code := range []int{401, 403, 429} {
		t.Run("reading.stop-on-refusal/"+http.StatusText(code)+" writes a Stop and stops all requests", func(t *testing.T) {
			fake := newCBFake(t, code, "error_429.json")
			r := newCBRig(t, "emo", fake)
			r.view(t)
			h, _ := cbLoad(t, r.env.Store)
			if len(h.Stops) != 1 || h.Stops[0].Status != code || h.Stops[0].By != "emo" || h.Stops[0].Issue != nil || h.Stops[0].ClearedAt != nil {
				t.Fatalf("stops %+v", h.Stops)
			}
			r.env.Now = func() time.Time { return cbT0.Add(time.Hour) }
			cbWantIn(t, r.view(t), "Readings stopped after HTTP", "--clear-stop")
			if fake.hits.Load() != 1 {
				t.Fatalf("%d requests, want 1 before the Stop is cleared", fake.hits.Load())
			}
		})
	}
}

func TestCodexBudget_view(t *testing.T) {
	t.Run("view.usage/both windows with percent used and reset time", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		got := r.view(t)
		cbWantIn(t, got, "5h", "weekly", "12%", "58%", "Sat 12 Dec 12:30", "Fri 18 Dec 10:00", "Reading:")
		for _, gone := range []string{"Allowance", "Reserve", "Verdict"} {
			if strings.Contains(got, gone) {
				t.Fatalf("view still shows %q:\n%s", gone, got)
			}
		}
	})
	t.Run("view.usage/--json carries the same numbers", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		var v codexViewJSON
		if err := json.Unmarshal([]byte(r.view(t, "--json")), &v); err != nil {
			t.Fatalf("%v: %s", err, r.out.String())
		}
		if len(v.Windows) != 2 || v.Windows[1].UsedPercent != 58 || v.Windows[1].Kind != "weekly" || v.ReadingAgeSeconds == nil || v.Stop != nil {
			t.Fatalf("json %+v", v)
		}
	})
	t.Run("view.usage/a stale Reading and a failed refresh name the failure", func(t *testing.T) {
		fake := newCBFake(t, 500, "error_429.json")
		r := newCBRig(t, "wizard", fake)
		old := cbFresh(20)
		old.At = cbT0.Add(-45 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		cbWantIn(t, r.view(t), "45 min old", "HTTP 500")
	})
	t.Run("view.usage/the removed gate flags are refused", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		for _, flag := range []string{"--override", "--owner-away", "--owner-back"} {
			if err := runCodexView(r.env, []string{flag}); err == nil {
				t.Fatalf("%s accepted", flag)
			}
		}
	})
}

func TestCodexBudget_clearStop(t *testing.T) {
	t.Run("reading.stop-on-refusal/only an admin clears a Stop, and requests resume", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_weekly_only.json")
		r := newCBRig(t, "emo", fake)
		cbAppend(t, r.env.Store, codexStopsFile, codexStop{At: cbT0.Add(-time.Hour), By: "emo", Status: 429})
		if err := runCodexView(r.env, []string{"--clear-stop"}); err == nil {
			t.Fatal("emo cleared a Stop")
		}
		r.env.User = "wizard"
		r.env.IsAdmin = func() (bool, error) { return true, nil }
		r.view(t, "--clear-stop")
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Stops) != 1 || h.Stops[0].ClearedAt == nil || !h.Stops[0].ClearedAt.Equal(cbT0) {
			t.Fatalf("stops %+v", h.Stops)
		}
		r.view(t)
		if fake.hits.Load() != 1 {
			t.Fatalf("%d requests after the clear, want 1", fake.hits.Load())
		}
	})
}

func TestCodexBudget_readVerb(t *testing.T) {
	t.Run("reading.schedule/read takes a Reading and prints one line", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		if err := runCodexRead(r.env); err != nil {
			t.Fatal(err)
		}
		if lines := strings.Count(strings.TrimSpace(r.out.String()), "\n"); lines != 0 || !strings.Contains(r.out.String(), "58%") {
			t.Fatalf("read printed %q", r.out.String())
		}
	})
	t.Run("reading.history/read trims records older than 12 weeks", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		r.seed(t, codexReadingsFile, cbReadingAt(cbT0.Add(-13*7*24*time.Hour), cbWeekly(1, cbT0)))
		if err := runCodexRead(r.env); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Readings) != 1 || !h.Readings[0].At.Equal(cbT0) {
			t.Fatalf("readings %+v", h.Readings)
		}
	})
	t.Run("reading.stop-on-refusal/read files one issue per Stop and exits 1", func(t *testing.T) {
		fake := newCBFake(t, 429, "error_429.json")
		forge := newCBForgejo(t)
		r := newCBRig(t, "wizard", fake)
		r.env.ForgejoAPI = forge.srv.URL
		r.env.CredentialsPath = forge.creds
		if err := runCodexRead(r.env); err == nil {
			t.Fatal("read on a Stop returned nil, want exit 1")
		}
		if err := runCodexRead(r.env); err == nil {
			t.Fatal("second read on a Stop returned nil")
		}
		if forge.posts.Load() != 1 {
			t.Fatalf("%d issues filed, want 1", forge.posts.Load())
		}
		if fake.hits.Load() != 1 {
			t.Fatalf("%d usage requests, want 1", fake.hits.Load())
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Stops) != 1 || h.Stops[0].Issue == nil || *h.Stops[0].Issue != 312 {
			t.Fatalf("stops %+v", h.Stops)
		}
	})
}

func TestCodexBudget_reading_scheduleAfterViewFailure(t *testing.T) {
	t.Run("reading.schedule/the timer takes its Reading even right after a view request failed", func(t *testing.T) {
		var status atomic.Int32
		status.Store(502)
		body := cbFixture(t, "usage_both_windows.json")
		var hits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			hits.Add(1)
			w.WriteHeader(int(status.Load()))
			_, _ = w.Write(body)
		}))
		t.Cleanup(srv.Close)
		r := newCBRig(t, "emo", nil)
		r.env.UsageURL = srv.URL
		old := cbFresh(20)
		old.At = cbT0.Add(-29 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		r.view(t) // the view's request fails; the 29 min Reading still shows
		status.Store(200)
		r.env.User = "wizard"
		r.env.Now = func() time.Time { return cbT0.Add(30 * time.Second) }
		if err := runCodexRead(r.env); err != nil {
			t.Fatalf("read: %v (%s)", err, r.out.String())
		}
		h, _ := cbLoad(t, r.env.Store)
		if hits.Load() != 2 || len(h.Readings) != 2 {
			t.Fatalf("%d requests, readings %+v", hits.Load(), h.Readings)
		}
	})
}

func TestCodexBudget_outcome_readingBudgetOnFailure(t *testing.T) {
	t.Run("outcome.reading-budget/a failed request is not retried within 2 min", func(t *testing.T) {
		fake := newCBFake(t, 502, "error_429.json")
		r := newCBRig(t, "emo", fake)
		old := cbFresh(20)
		old.At = cbT0.Add(-10 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		clock := cbT0
		r.env.Now = func() time.Time { return clock }
		var last string
		for i := 0; i < 5; i++ {
			last = r.view(t)
			clock = clock.Add(20 * time.Second)
		}
		if fake.hits.Load() != 1 {
			t.Fatalf("%d requests within 2 min of a failure, want 1", fake.hits.Load())
		}
		cbWantIn(t, last, "HTTP 502")
		clock = cbT0.Add(2*time.Minute + time.Second)
		r.view(t)
		if fake.hits.Load() != 2 {
			t.Fatalf("%d requests after 2 min, want 2", fake.hits.Load())
		}
	})
	t.Run("reading.no-sign-in-renewal/an expired sign-in names how to renew it", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.env.Now = func() time.Time { return time.Date(2031, 1, 1, 0, 0, 0, 0, time.UTC) }
		cbWantIn(t, r.view(t), "expired", "codex exec 'reply ok'")
	})
}
