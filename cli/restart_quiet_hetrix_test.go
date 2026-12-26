package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// A fake HetrixTools v3 server built from the documented shapes and a
// saved Uptime Monitors answer (testdata/hetrix, IDs replaced). No test
// calls the real API.

type fakeHetrixServer struct {
	t         *testing.T
	mu        sync.Mutex
	requests  []string // "METHOD path"
	bodies    []map[string]any
	status    map[string]int // "METHOD path" -> forced status
	remaining int            // ratelimit-remaining-user to send, -1 for none
	reset     int64
	nextID    int
}

func newFakeHetrixServer(t *testing.T) (*fakeHetrixServer, *httptest.Server) {
	f := &fakeHetrixServer{t: t, status: map[string]int{}, remaining: -1}
	srv := httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(srv.Close)
	return f, srv
}

func (f *fakeHetrixServer) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	key := r.Method + " " + r.URL.RequestURI()
	f.requests = append(f.requests, key)
	if r.Header.Get("Authorization") != "Bearer test-token" {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	if f.remaining >= 0 {
		w.Header().Set("ratelimit-remaining-user", strconv.Itoa(f.remaining))
		w.Header().Set("ratelimit-reset-user", strconv.FormatInt(f.reset, 10))
	}
	if code, ok := f.status[key]; ok {
		w.WriteHeader(code)
		_, _ = io.WriteString(w, `{"status":"error","message":"forced"}`)
		return
	}
	switch {
	case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/uptime-monitors"):
		raw, err := os.ReadFile("testdata/hetrix/uptime-monitors.json")
		if err != nil {
			f.t.Fatal(err)
		}
		_, _ = w.Write(raw)
	case r.Method == http.MethodPost && r.URL.Path == "/schedule-maintenance":
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.bodies = append(f.bodies, body)
		f.nextID++
		body["id"] = "win" + strconv.Itoa(f.nextID)
		body["recurring"] = false
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(body)
	case r.Method == http.MethodPut && strings.HasSuffix(r.URL.Path, "/maintenance"):
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.bodies = append(f.bodies, body)
		_, _ = io.WriteString(w, `{"monitor_id":"x","enabled":false,"with_notifications":false,"monitor_status":"active"}`)
	case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/schedule-maintenance/"):
		_, _ = io.WriteString(w, `{"status":"success","message":"scheduled maintenance removed"}`)
	case r.Method == http.MethodGet && r.URL.Path == "/schedule-maintenance":
		_, _ = io.WriteString(w, `{"scheduled_maintenances":[{"id":"win1","monitor_id":"m","start":"2026-12-26 16:30","end":"2026-12-26 16:41","timezone":"UTC","with_notifications":false,"recurring":false,"recurring_time":0,"recurring_time_type":""}],"meta":{"total":1}}`)
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func testHetrixClient(srv *httptest.Server, now time.Time, slept *[]time.Duration) *rsHetrixClient {
	c := newRsHetrixClient()
	c.Base = srv.URL
	c.Token = func() (string, error) { return "test-token", nil }
	c.Now = func() time.Time { return now }
	c.Sleep = func(_ context.Context, d time.Duration) error {
		*slept = append(*slept, d)
		return nil
	}
	return c
}

// quiet.hetrix: the monitors come from the saved answer, and each window is
// without notifications, in UTC, from the current minute to the end
// rounded up to the minute.
func TestRestartQuietHetrix_schedulesWindowsInUTCWithoutNotifications(t *testing.T) {
	f, srv := newFakeHetrixServer(t)
	now := time.Date(2026, 12, 26, 16, 30, 42, 0, time.UTC)
	var slept []time.Duration
	c := testHetrixClient(srv, now, &slept)
	mons, err := c.Monitors(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(mons) != 10 || mons[0].Name != "viktorbarzin.me" {
		t.Fatalf("monitors: %d, first %+v", len(mons), mons[0])
	}
	w, err := c.Schedule(context.Background(), mons[0].ID, now, now.Add(10*time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if w.ID != "win1" {
		t.Fatalf("window id %q", w.ID)
	}
	b := f.bodies[0]
	if b["monitor_id"] != mons[0].ID || b["start"] != "2026-12-26 16:31" || b["end"] != "2026-12-26 16:41" ||
		b["timezone"] != "UTC" || b["with_notifications"] != false {
		t.Fatalf("POST body %v", b)
	}
	if err := c.Delete(context.Background(), "win1"); err != nil {
		t.Fatal(err)
	}
	if err := c.EndMaintenance(context.Background(), mons[0].ID); err != nil {
		t.Fatal(err)
	}
	if b := f.bodies[1]; len(b) != 1 || b["enabled"] != false {
		t.Fatalf("PUT body %v", b)
	}
	want := []string{"GET /uptime-monitors?per_page=200", "POST /schedule-maintenance", "DELETE /schedule-maintenance/win1",
		"PUT /uptime-monitors/" + mons[0].ID + "/maintenance"}
	if strings.Join(f.requests, "|") != strings.Join(want, "|") {
		t.Fatalf("requests %v, want %v", f.requests, want)
	}
}

// quiet.hetrix-budget: after a 429 the client sends nothing more this run.
func TestRestartQuietHetrix_stopsAfter429(t *testing.T) {
	for _, code := range []int{401, 403, 429} {
		f, srv := newFakeHetrixServer(t)
		f.status["POST /schedule-maintenance"] = code
		var slept []time.Duration
		c := testHetrixClient(srv, time.Now(), &slept)
		_, err := c.Schedule(context.Background(), "a", time.Now(), time.Now().Add(time.Hour))
		var se *rsHetrixStatusError
		if !errors.As(err, &se) || se.Status != code {
			t.Fatalf("%d: first error %v", code, err)
		}
		_, err = c.Monitors(context.Background())
		if !errors.Is(err, errRsHetrixStopped) {
			t.Fatalf("%d: second call error %v, want errRsHetrixStopped", code, err)
		}
		if len(f.requests) != 1 {
			t.Fatalf("%d: %d requests reached the server, want 1", code, len(f.requests))
		}
	}
}

// quiet.hetrix-budget: when the last answer left no call, the client waits
// for the reset instead of sending one that would get 429; a reset too far
// off is an error with no call.
func TestRestartQuietHetrix_waitsForRateLimitReset(t *testing.T) {
	f, srv := newFakeHetrixServer(t)
	now := time.Date(2026, 12, 26, 16, 30, 30, 0, time.UTC)
	f.remaining, f.reset = 0, now.Add(30*time.Second).Unix()
	var slept []time.Duration
	c := testHetrixClient(srv, now, &slept)
	if _, err := c.Monitors(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Monitors(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(slept) != 1 || slept[0] != 31*time.Second {
		t.Fatalf("slept %v, want one wait of 31s", slept)
	}
	f.reset = now.Add(10 * time.Minute).Unix()
	_, _ = c.Monitors(context.Background()) // learns the far reset
	n := len(f.requests)
	if _, err := c.Monitors(context.Background()); err == nil || len(f.requests) != n {
		t.Fatalf("far reset: err %v, requests %d -> %d", err, n, len(f.requests))
	}
}

// quiet.off: a window that is gone already answers 404, which counts as lifted.
func TestRestartQuietHetrix_deleteNotFound(t *testing.T) {
	f, srv := newFakeHetrixServer(t)
	f.status["DELETE /schedule-maintenance/gone"] = 404
	var slept []time.Duration
	c := testHetrixClient(srv, time.Now(), &slept)
	if err := c.Delete(context.Background(), "gone"); !rsHetrixNotFound(err) {
		t.Fatalf("got %v, want a 404", err)
	}
	if _, err := c.Windows(context.Background()); err != nil {
		t.Fatalf("a 404 must not stop the client: %v", err)
	}
}

func TestRestartQuietHetrix_ceilMinute(t *testing.T) {
	at := time.Date(2026, 12, 26, 16, 40, 0, 0, time.UTC)
	if got := rsCeilMinute(at); !got.Equal(at) {
		t.Errorf("a whole minute moved: %s", got)
	}
	if got := rsCeilMinute(at.Add(time.Second)); !got.Equal(at.Add(time.Minute)) {
		t.Errorf("16:40:01 rounded to %s", got)
	}
	// HetrixTools refuses a start in the past, so the window starts at the
	// next minute, at least 15 s ahead.
	if got := rsHetrixStart(at.Add(-20 * time.Second)); !got.Equal(at) {
		t.Errorf("start from 16:39:40 is %s", got)
	}
	if got := rsHetrixStart(at.Add(-10 * time.Second)); !got.Equal(at.Add(time.Minute)) {
		t.Errorf("start from 16:39:50 is %s", got)
	}
}
