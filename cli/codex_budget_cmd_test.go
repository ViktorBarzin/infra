package main

import (
	"bytes"
	"encoding/json"
	"errors"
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
		Cfg:         defaultCodexBudgetConfig(),
		Stdin:       strings.NewReader(`{"session_id":"sess-1","turn_id":"turn-1","cwd":"/tmp","prompt":"hi","hook_event_name":"UserPromptSubmit","model":"gpt","permission_mode":"default","transcript_path":null}`),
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

type cbHookOut struct {
	Continue   *bool  `json:"continue"`
	StopReason string `json:"stopReason"`
}

// gate runs the gate and parses its stdout, which must be exactly one JSON object.
func (r *cbRig) gate(t *testing.T) cbHookOut {
	t.Helper()
	r.out.Reset()
	runCodexGate(r.env)
	dec := json.NewDecoder(bytes.NewReader(r.out.Bytes()))
	dec.DisallowUnknownFields()
	var o cbHookOut
	if err := dec.Decode(&o); err != nil {
		t.Fatalf("gate stdout %q is not one hook JSON object: %v", r.out.String(), err)
	}
	if dec.More() {
		t.Fatalf("gate stdout %q holds more than one object", r.out.String())
	}
	return o
}

func cbGateOpen(t *testing.T, o cbHookOut) {
	t.Helper()
	if o.Continue != nil || o.StopReason != "" {
		t.Fatalf("gate refused: %q", o.StopReason)
	}
}

func cbGateClosed(t *testing.T, o cbHookOut, wantIn string) {
	t.Helper()
	if o.Continue == nil || *o.Continue || !strings.HasPrefix(o.StopReason, "Codex budget: ") {
		t.Fatalf("gate did not refuse in the stopped form: %+v", o)
	}
	if !strings.Contains(o.StopReason, wantIn) {
		t.Fatalf("stop reason %q lacks %q", o.StopReason, wantIn)
	}
}

func cbFresh(used int) codexReading {
	return cbReadingAt(cbT0.Add(-time.Minute), cbFiveHour(5, cbT0.Add(3*time.Hour)), cbWeekly(used, cbT0.Add(6*24*time.Hour)))
}

func TestCodexBudget_gate_ownerExempt(t *testing.T) {
	t.Run("gate.owner-exempt/story2-1 the Owner passes above the Allowance with no Reading and no store", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, codexOwner, fake)
		r.env.Store.Dir = filepath.Join(t.TempDir(), "absent")
		cbGateOpen(t, r.gate(t))
		if fake.hits.Load() != 0 {
			t.Fatalf("the Owner's gate made %d requests", fake.hits.Load())
		}
	})
	t.Run("gate.owner-exempt/the Owner's turn-end writes nothing", func(t *testing.T) {
		r := newCBRig(t, codexOwner, nil)
		runCodexTurnEnd(r.env)
		if _, err := os.Stat(filepath.Join(r.env.Store.Dir, codexTurnsFile)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("turns file exists after the Owner's turn-end: %v", err)
		}
	})
}

func TestCodexBudget_gate_everyPrompt(t *testing.T) {
	t.Run("gate.every-prompt/a fresh Reading under the Allowance runs and records the turn start", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		r.seed(t, codexReadingsFile, cbFresh(20))
		cbGateOpen(t, r.gate(t))
		if fake.hits.Load() != 0 {
			t.Fatalf("a Reading 1 min old was refreshed (%d requests)", fake.hits.Load())
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Turns) != 1 || h.Turns[0].Event != "start" || h.Turns[0].User != "wizard" || h.Turns[0].SessionID != "sess-1" || h.Turns[0].TurnID != "turn-1" {
			t.Fatalf("turns %+v", h.Turns)
		}
	})
	t.Run("gate.every-prompt/fails closed for a Borrower when the store is missing", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.env.Store.Dir = filepath.Join(t.TempDir(), "absent")
		cbGateClosed(t, r.gate(t), "gate error")
	})
	t.Run("gate.every-prompt/fails closed on hook input that is not JSON", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.seed(t, codexReadingsFile, cbFresh(20))
		r.env.Stdin = strings.NewReader("not json")
		cbGateClosed(t, r.gate(t), "gate error")
	})
	t.Run("gate.every-prompt/a user who is neither Owner nor listed Borrower is gated", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "newcomer", fake)
		cbGateClosed(t, r.gate(t), "weekly window 58% used")
	})
	t.Run("turn.recorded/a refused prompt records no turn start", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		cbGateClosed(t, r.gate(t), "Allowance 56%")
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Turns) != 0 {
			t.Fatalf("turns %+v after a refusal", h.Turns)
		}
	})
}

func TestCodexBudget_reading_schedule(t *testing.T) {
	t.Run("reading.schedule/a Reading over 2 min old is refreshed and stored", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		// The same numbers as the fixture, so the refresh shows no rise.
		r.seed(t, codexReadingsFile, cbReadingAt(cbT0.Add(-3*time.Minute),
			cbFiveHour(12, time.Unix(1797078600, 0)), cbWeekly(58, time.Unix(1797588000, 0))))
		cbGateClosed(t, r.gate(t), "weekly window 58% used")
		h, _ := cbLoad(t, r.env.Store)
		if fake.hits.Load() != 1 || len(h.Readings) != 2 || h.Readings[1].By != "emo" {
			t.Fatalf("hits %d readings %+v", fake.hits.Load(), h.Readings)
		}
	})
	t.Run("outcome.reading-budget/Borrowers prompting at once make one request", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_weekly_only.json")
		base := newCBRig(t, "emo", fake)
		var wg sync.WaitGroup
		for i := 0; i < 6; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				env := base.env
				env.Stdin = strings.NewReader(`{"session_id":"s","turn_id":"t"}`)
				env.Stdout = &bytes.Buffer{}
				runCodexGate(env)
			}()
		}
		wg.Wait()
		if fake.hits.Load() != 1 {
			t.Fatalf("%d requests, want 1", fake.hits.Load())
		}
	})
}

func TestCodexBudget_gate_staleReadingFallback(t *testing.T) {
	t.Run("gate.stale-reading/a failed Reading falls back to one 20 min old", func(t *testing.T) {
		fake := newCBFake(t, 500, "error_429.json")
		r := newCBRig(t, "wizard", fake)
		old := cbFresh(20)
		old.At = cbT0.Add(-20 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		cbGateOpen(t, r.gate(t))
	})
	t.Run("gate.stale-reading/a failed Reading with the last one 40 min old closes", func(t *testing.T) {
		fake := newCBFake(t, 500, "error_429.json")
		r := newCBRig(t, "wizard", fake)
		old := cbFresh(20)
		old.At = cbT0.Add(-40 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		cbGateClosed(t, r.gate(t), "no fresh reading")
	})
	t.Run("gate.stale-reading/an unreadable sign-in takes the fallback path", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		r.env.AuthPath = filepath.Join(t.TempDir(), "unreadable.json")
		old := cbFresh(20)
		old.At = cbT0.Add(-10 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		cbGateOpen(t, r.gate(t))
		if fake.hits.Load() != 0 {
			t.Fatal("made a request without a sign-in")
		}
	})
	t.Run("reading.no-sign-in-renewal/an expired sign-in skips the Reading with no request", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		r.env.Now = func() time.Time { return time.Date(2031, 1, 1, 0, 0, 0, 0, time.UTC) }
		cbGateClosed(t, r.gate(t), "sign-in expired")
		if fake.hits.Load() != 0 {
			t.Fatalf("%d requests with an expired sign-in", fake.hits.Load())
		}
	})
	t.Run("reading.no-sign-in-renewal/the sign-in file is never written", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		before, _ := os.Stat(r.env.AuthPath)
		r.gate(t)
		after, _ := os.Stat(r.env.AuthPath)
		raw, _ := os.ReadFile(r.env.AuthPath)
		if !after.ModTime().Equal(before.ModTime()) || !bytes.Equal(raw, cbFixture(t, "auth.json")) {
			t.Fatal("auth.json changed")
		}
	})
}

func TestCodexBudget_reading_stopOnRefusalGate(t *testing.T) {
	for _, code := range []int{401, 403, 429} {
		t.Run("reading.stop-on-refusal/"+http.StatusText(code)+" writes a Stop and stops all requests", func(t *testing.T) {
			fake := newCBFake(t, code, "error_429.json")
			r := newCBRig(t, "emo", fake)
			cbGateClosed(t, r.gate(t), "stopped")
			h, _ := cbLoad(t, r.env.Store)
			if len(h.Stops) != 1 || h.Stops[0].Status != code || h.Stops[0].By != "emo" || h.Stops[0].Issue != nil || h.Stops[0].ClearedAt != nil {
				t.Fatalf("stops %+v", h.Stops)
			}
			r.env.Now = func() time.Time { return cbT0.Add(time.Hour) }
			cbGateClosed(t, r.gate(t), "clear-stop")
			r.out.Reset()
			_ = runCodexView(r.env, nil)
			if fake.hits.Load() != 1 {
				t.Fatalf("%d requests, want 1 before the Stop is cleared", fake.hits.Load())
			}
		})
	}
}

func TestCodexBudget_turnRecorded(t *testing.T) {
	t.Run("turn.recorded/story1-5 turn-end records the end and prints nothing", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.seed(t, codexReadingsFile, cbFresh(80))
		r.env.Stdin = strings.NewReader(`{"session_id":"sess-1","turn_id":"turn-1","stop_hook_active":false,"last_assistant_message":"done"}`)
		runCodexTurnEnd(r.env)
		if r.out.Len() != 0 {
			t.Fatalf("turn-end printed %q", r.out.String())
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Turns) != 1 || h.Turns[0].Event != "end" || h.Turns[0].TurnID != "turn-1" || h.Turns[0].User != "emo" {
			t.Fatalf("turns %+v", h.Turns)
		}
	})
	t.Run("turn.recorded/turn-end never fails and never prints", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.env.Store.Dir = filepath.Join(t.TempDir(), "absent")
		runCodexTurnEnd(r.env)
		if r.out.Len() != 0 {
			t.Fatalf("turn-end printed %q", r.out.String())
		}
	})
}

func TestCodexBudget_view(t *testing.T) {
	t.Run("view.budget/story3-1 both windows with used, Reserve, Allowance, reset and the verdict", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		if err := runCodexView(r.env, nil); err != nil {
			t.Fatal(err)
		}
		got := r.out.String()
		for _, want := range []string{"5h", "weekly", "12%", "58%", "30%", "70%", "44%", "56%", "Sat 12 Dec 12:30", "Fri 18 Dec 10:00", "Reading:", "closed: weekly over Allowance until ~"} {
			if !strings.Contains(got, want) {
				t.Fatalf("view lacks %q:\n%s", want, got)
			}
		}
	})
	t.Run("view.budget/--json carries the same numbers", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "wizard", fake)
		if err := runCodexView(r.env, []string{"--json"}); err != nil {
			t.Fatal(err)
		}
		var v codexViewJSON
		if err := json.Unmarshal(r.out.Bytes(), &v); err != nil {
			t.Fatalf("%v: %s", err, r.out.String())
		}
		if v.Open || v.Rule != "allowance" || len(v.Windows) != 2 || v.Windows[1].UsedPercent != 58 || v.ReadingAgeSeconds == nil {
			t.Fatalf("json %+v", v)
		}
	})
	t.Run("view.budget/story3-2 a stale Reading and a failed refresh name the failure", func(t *testing.T) {
		fake := newCBFake(t, 500, "error_429.json")
		r := newCBRig(t, "wizard", fake)
		old := cbFresh(20)
		old.At = cbT0.Add(-45 * time.Minute)
		r.seed(t, codexReadingsFile, old)
		if err := runCodexView(r.env, nil); err != nil {
			t.Fatal(err)
		}
		got := r.out.String()
		if !strings.Contains(got, "closed: no fresh reading") || !strings.Contains(got, "HTTP 500") {
			t.Fatalf("view:\n%s", got)
		}
	})
	t.Run("view.budget/shows a Yield and an Override with their end", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		reset := cbT0.Add(3 * time.Hour)
		r.seed(t, codexReadingsFile,
			cbReadingAt(cbT0.Add(-31*time.Minute), cbFiveHour(4, reset)),
			cbReadingAt(cbT0.Add(-time.Minute), cbFiveHour(9, reset)))
		cbAppend(t, r.env.Store, codexOverridesFile, codexOverride{At: cbT0, User: "wizard", Until: cbT0.Add(2 * time.Hour)})
		if err := runCodexView(r.env, nil); err != nil {
			t.Fatal(err)
		}
		got := r.out.String()
		for _, want := range []string{"Yield to Anca until 13:00 UTC", "Override by wizard until 12:00"} {
			if !strings.Contains(got, want) {
				t.Fatalf("view lacks %q:\n%s", want, got)
			}
		}
	})
}

func TestCodexBudget_override_timeBoxed(t *testing.T) {
	t.Run("override.time-boxed/story4-4 default 2h records who, when and until", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		if err := runCodexView(r.env, []string{"--override"}); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Overrides) != 1 || h.Overrides[0].User != "wizard" || !h.Overrides[0].At.Equal(cbT0) || !h.Overrides[0].Until.Equal(cbT0.Add(2*time.Hour)) {
			t.Fatalf("overrides %+v", h.Overrides)
		}
		if !strings.Contains(r.out.String(), "12:00") {
			t.Fatalf("confirmation %q lacks the end", r.out.String())
		}
	})
	t.Run("override.time-boxed/an explicit duration, also before --json", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		if err := runCodexView(r.env, []string{"--override", "90m"}); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Overrides) != 1 || !h.Overrides[0].Until.Equal(cbT0.Add(90*time.Minute)) {
			t.Fatalf("overrides %+v", h.Overrides)
		}
		r2 := newCBRig(t, "emo", nil)
		if err := runCodexView(r2.env, []string{"--override", "--json"}); err != nil {
			t.Fatal(err)
		}
		h2, _ := cbLoad(t, r2.env.Store)
		if len(h2.Overrides) != 1 || !h2.Overrides[0].Until.Equal(cbT0.Add(2*time.Hour)) {
			t.Fatalf("overrides %+v", h2.Overrides)
		}
	})
	t.Run("override.time-boxed/over 4h is refused with the exit-2 error", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		err := runCodexView(r.env, []string{"--override=5h"})
		var tooLong *codexOverrideTooLongError
		if !errors.As(err, &tooLong) {
			t.Fatalf("err %v, want codexOverrideTooLongError", err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Overrides) != 0 {
			t.Fatal("an Override over 4h was recorded")
		}
	})
	t.Run("override.time-boxed/a bad flag is an error", func(t *testing.T) {
		r := newCBRig(t, "wizard", nil)
		if err := runCodexView(r.env, []string{"--overide"}); err == nil {
			t.Fatal("unknown flag accepted")
		}
		if err := runCodexView(r.env, []string{"--override", "soon"}); err == nil {
			t.Fatal("bad duration accepted")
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
		if err := runCodexView(r.env, []string{"--clear-stop"}); err != nil {
			t.Fatal(err)
		}
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Stops) != 1 || h.Stops[0].ClearedAt == nil || !h.Stops[0].ClearedAt.Equal(cbT0) {
			t.Fatalf("stops %+v", h.Stops)
		}
		cbGateOpen(t, r.gate(t))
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

func TestCodexBudget_gate_subagent(t *testing.T) {
	sub := `{"session_id":"sess-9","turn_id":"turn-9","agent_id":"agent-7","agent_type":"worker","prompt":"sub task"}`
	parent := func(end time.Time) []codexTurnEvent {
		evs := []codexTurnEvent{{At: cbT0.Add(-10 * time.Minute), User: "emo", SessionID: "sess-1", TurnID: "turn-1", Event: "start"}}
		if !end.IsZero() {
			evs = append(evs, codexTurnEvent{At: end, User: "emo", SessionID: "sess-1", TurnID: "turn-1", Event: "end"})
		}
		return evs
	}
	subStarts := func(h codexHistory) int {
		n := 0
		for _, e := range h.Turns {
			if e.Event == "start" && e.AgentID == "agent-7" && e.User == "emo" {
				n++
			}
		}
		return n
	}
	t.Run("gate.every-prompt/a subagent prompt while the parent turn runs passes and records its start", func(t *testing.T) {
		fake := newCBFake(t, 200, "usage_both_windows.json")
		r := newCBRig(t, "emo", fake)
		r.seed(t, codexReadingsFile, cbFresh(80)) // over the Allowance
		for _, e := range parent(time.Time{}) {
			cbAppend(t, r.env.Store, codexTurnsFile, e)
		}
		r.env.Stdin = strings.NewReader(sub)
		cbGateOpen(t, r.gate(t))
		h, _ := cbLoad(t, r.env.Store)
		if subStarts(h) != 1 || fake.hits.Load() != 0 {
			t.Fatalf("turns %+v, %d requests", h.Turns, fake.hits.Load())
		}
	})
	t.Run("gate.every-prompt/a subagent prompt after the parent turn ended is checked", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.seed(t, codexReadingsFile, cbFresh(80))
		for _, e := range parent(cbT0.Add(-2 * time.Minute)) {
			cbAppend(t, r.env.Store, codexTurnsFile, e)
		}
		r.env.Stdin = strings.NewReader(sub)
		cbGateClosed(t, r.gate(t), "weekly window 80% used")
		h, _ := cbLoad(t, r.env.Store)
		if subStarts(h) != 0 {
			t.Fatalf("a refused subagent prompt recorded a start: %+v", h.Turns)
		}
	})
	t.Run("gate.every-prompt/a subagent prompt with no parent turn is checked", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.seed(t, codexReadingsFile, cbFresh(80))
		r.env.Stdin = strings.NewReader(sub)
		cbGateClosed(t, r.gate(t), "weekly window 80% used")
	})
	t.Run("turn.recorded/a subagent prompt that runs records its start", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.seed(t, codexReadingsFile, cbFresh(20))
		r.env.Stdin = strings.NewReader(sub)
		cbGateOpen(t, r.gate(t))
		h, _ := cbLoad(t, r.env.Store)
		if subStarts(h) != 1 {
			t.Fatalf("turns %+v", h.Turns)
		}
	})
	t.Run("turn.recorded/a subagent's end is recorded with its agent", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.env.Stdin = strings.NewReader(`{"session_id":"sess-9","turn_id":"turn-9","agent_id":"agent-7","hook_event_name":"SubagentStop"}`)
		runCodexTurnEnd(r.env)
		h, _ := cbLoad(t, r.env.Store)
		if len(h.Turns) != 1 || h.Turns[0].Event != "end" || h.Turns[0].AgentID != "agent-7" {
			t.Fatalf("turns %+v", h.Turns)
		}
	})
}

func TestCodexBudget_reading_scheduleAfterGateFailure(t *testing.T) {
	t.Run("reading.schedule/the timer takes its Reading even right after a gate request failed", func(t *testing.T) {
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
		cbGateOpen(t, r.gate(t)) // the gate's request fails; the 29 min Reading still serves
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
		for i := 0; i < 5; i++ {
			r.env.Stdin = strings.NewReader(`{"session_id":"s","turn_id":"t"}`)
			cbGateOpen(t, r.gate(t))
			clock = clock.Add(20 * time.Second)
		}
		r.out.Reset()
		_ = runCodexView(r.env, nil)
		if fake.hits.Load() != 1 {
			t.Fatalf("%d requests within 2 min of a failure, want 1", fake.hits.Load())
		}
		if !strings.Contains(r.out.String(), "HTTP 502") {
			t.Fatalf("view does not name the last failure: %q", r.out.String())
		}
		clock = cbT0.Add(2*time.Minute + time.Second)
		r.env.Stdin = strings.NewReader(`{"session_id":"s","turn_id":"t"}`)
		cbGateOpen(t, r.gate(t))
		if fake.hits.Load() != 2 {
			t.Fatalf("%d requests after 2 min, want 2", fake.hits.Load())
		}
	})
	t.Run("reading.no-sign-in-renewal/an expired sign-in names how to renew it", func(t *testing.T) {
		r := newCBRig(t, "emo", nil)
		r.env.Now = func() time.Time { return time.Date(2031, 1, 1, 0, 0, 0, 0, time.UTC) }
		cbGateClosed(t, r.gate(t), "sudo -iu ancamilea")
	})
}
