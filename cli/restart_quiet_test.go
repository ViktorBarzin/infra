package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Fakes for the three quiet-mode pieces. Each records its calls.

type fakeSilencer struct {
	calls     []string
	n         int
	addErr    error
	expireErr map[string]error
}

func (s *fakeSilencer) Add(_ context.Context, until time.Time, _ string) (string, error) {
	s.calls = append(s.calls, "add "+until.UTC().Format(time.RFC3339))
	if s.addErr != nil {
		return "", s.addErr
	}
	s.n++
	return fmt.Sprintf("sil%d", s.n), nil
}

func (s *fakeSilencer) Expire(_ context.Context, id string) error {
	s.calls = append(s.calls, "expire "+id)
	return s.expireErr[id]
}

func (s *fakeSilencer) Show(_ context.Context, id string) (string, error) {
	return "active", nil
}

type fakeHetrix struct {
	calls       []string
	monitors    []rsHetrixMonitor
	monitorsErr error
	scheduleErr map[string]error // by monitor ID
	deleteErr   map[string]error // by window ID
	endErr      map[string]error // by monitor ID
	n           int
}

func (h *fakeHetrix) Monitors(context.Context) ([]rsHetrixMonitor, error) {
	h.calls = append(h.calls, "monitors")
	return h.monitors, h.monitorsErr
}

func (h *fakeHetrix) Schedule(_ context.Context, id string, start, end time.Time) (rsHetrixWindow, error) {
	h.calls = append(h.calls, fmt.Sprintf("schedule %s %s %s", id, rsHetrixStart(start).Format(rsHetrixTime), rsCeilMinute(end).Format(rsHetrixTime)))
	if err := h.scheduleErr[id]; err != nil {
		return rsHetrixWindow{}, err
	}
	h.n++
	return rsHetrixWindow{ID: fmt.Sprintf("w%d", h.n), MonitorID: id}, nil
}

func (h *fakeHetrix) Delete(_ context.Context, id string) error {
	h.calls = append(h.calls, "delete "+id)
	return h.deleteErr[id]
}

func (h *fakeHetrix) EndMaintenance(_ context.Context, id string) error {
	h.calls = append(h.calls, "end "+id)
	return h.endErr[id]
}

func (h *fakeHetrix) Windows(context.Context) ([]rsHetrixWindow, error) {
	h.calls = append(h.calls, "windows")
	return nil, nil
}

type fakeUplink struct {
	calls     []string
	pauseErr  error
	resumeErr error
}

func (u *fakeUplink) Pause(_ context.Context, until time.Time) error {
	u.calls = append(u.calls, "pause "+until.UTC().Format(time.RFC3339))
	return u.pauseErr
}

func (u *fakeUplink) Resume(context.Context) error {
	u.calls = append(u.calls, "resume")
	return u.resumeErr
}

func (u *fakeUplink) Show(context.Context) (string, error) { return "watcher: inactive\n", nil }

type quietFixture struct {
	sil  *fakeSilencer
	het  *fakeHetrix
	up   *fakeUplink
	now  time.Time
	out  bytes.Buffer
	path string
}

var rsQuietT0 = time.Date(2026, 12, 26, 16, 30, 42, 0, time.UTC)

func newQuietFixture(t *testing.T) *quietFixture {
	return &quietFixture{
		sil: &fakeSilencer{expireErr: map[string]error{}},
		het: &fakeHetrix{
			monitors:    []rsHetrixMonitor{{ID: "m1", Name: "viktorbarzin.me"}, {ID: "m2", Name: "mail.viktorbarzin.me"}},
			scheduleErr: map[string]error{}, deleteErr: map[string]error{}, endErr: map[string]error{},
		},
		up:   &fakeUplink{},
		now:  rsQuietT0,
		path: filepath.Join(t.TempDir(), "restart-quiet.json"),
	}
}

func (q *quietFixture) env() rsQuietEnv {
	return rsQuietEnv{Silence: q.sil, Hetrix: q.het, Uplink: q.up, Now: func() time.Time { return q.now }, Out: &q.out, Path: q.path}
}

func (q *quietFixture) record(t *testing.T) (rsQuietRecord, bool) {
	t.Helper()
	rec, exists, _, err := rsReadQuiet(q.path, q.now)
	if err != nil {
		t.Fatal(err)
	}
	return rec, exists
}

// US7-1, quiet.on, quiet.silence, quiet.hetrix, quiet.uplink, quiet.expiry,
// quiet.record: each piece is set to end at the end time on its own system,
// and the record names exactly what was set up.
func TestRestartQuiet_onSetsEachPieceToEndAtTheEndTime(t *testing.T) {
	q := newQuietFixture(t)
	until := q.now.Add(10 * time.Minute)
	if p := rsQuietOn(context.Background(), q.env(), until); len(p) != 0 {
		t.Fatalf("problems %v\n%s", p, q.out.String())
	}
	if got := strings.Join(q.sil.calls, "|"); got != "add 2026-12-26T16:40:42Z" {
		t.Errorf("silence calls %q", got)
	}
	want := "monitors|schedule m1 2026-12-26 16:31 2026-12-26 16:41|schedule m2 2026-12-26 16:31 2026-12-26 16:41"
	if got := strings.Join(q.het.calls, "|"); got != want {
		t.Errorf("HetrixTools calls %q, want %q", got, want)
	}
	if got := strings.Join(q.up.calls, "|"); got != "pause 2026-12-26T16:40:42Z" {
		t.Errorf("uplink calls %q", got)
	}
	rec, ok := q.record(t)
	if !ok || !rec.Until.Equal(until) || strings.Join(rec.Silences, ",") != "sil1" || len(rec.Windows) != 2 ||
		rec.Windows[1].Monitor != "mail.viktorbarzin.me" || rec.Uplink != rsPiResume {
		t.Fatalf("record %+v", rec)
	}
	if fi, err := os.Stat(q.path); err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("record mode: %v %v", fi.Mode(), err)
	}
}

// US7-3, quiet.best-effort: a piece that fails is named, and the others go ahead.
func TestRestartQuiet_onFailedPieceIsNamedAndOthersGoAhead(t *testing.T) {
	q := newQuietFixture(t)
	q.sil.addErr = errors.New("pod not found")
	q.het.scheduleErr["m1"] = errors.New("HetrixTools answered 429")
	p := rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	if len(p) != 2 || !strings.Contains(p[0], "Alertmanager is not silenced") ||
		!strings.Contains(p[1], "2 of 2 monitors are not in maintenance (viktorbarzin.me, mail.viktorbarzin.me)") {
		t.Fatalf("problems %q", p)
	}
	rec, _ := q.record(t)
	if len(rec.Silences) != 0 || len(rec.Windows) != 0 || rec.Uplink == "" {
		t.Fatalf("record %+v", rec)
	}
	// quiet.hetrix-budget: no call after the first failed window.
	if got := strings.Join(q.het.calls, "|"); strings.Count(got, "schedule") != 1 {
		t.Fatalf("HetrixTools calls %q, want one schedule", got)
	}
}

// quiet.uplink: when the Pi cannot set its resume timer, nothing is
// recorded for it, so off does not claim to lift it.
func TestRestartQuiet_onUplinkFailureRecordsNoUnit(t *testing.T) {
	q := newQuietFixture(t)
	q.up.pauseErr = errors.New("ssh: connect timed out")
	p := rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	if len(p) != 1 || !strings.Contains(p[0], "uplink watcher is not stopped") {
		t.Fatalf("problems %q", p)
	}
	if rec, _ := q.record(t); rec.Uplink != "" {
		t.Fatalf("record %+v", rec)
	}
}

// US7-7, quiet.again: run again, quiet mode moves to the new end time and
// lifts the old pieces it replaced; one it could not lift stays recorded.
func TestRestartQuiet_againReplacesThenLiftsTheOldPieces(t *testing.T) {
	q := newQuietFixture(t)
	rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	q.sil.calls, q.het.calls, q.up.calls = nil, nil, nil
	q.now = q.now.Add(30 * time.Minute)
	q.het.deleteErr["w2"] = errors.New("HetrixTools answered 503")
	q.het.scheduleErr["m2"] = nil
	p := rsQuietOn(context.Background(), q.env(), q.now.Add(2*time.Hour))
	if len(p) != 0 {
		t.Fatalf("problems %q", p)
	}
	if got := strings.Join(q.sil.calls, "|"); got != "add 2026-12-26T19:00:42Z|expire sil1" {
		t.Errorf("silence calls %q", got)
	}
	if got := strings.Join(q.het.calls, "|"); !strings.HasSuffix(got, "|delete w1|delete w2") {
		t.Errorf("HetrixTools calls %q", got)
	}
	rec, _ := q.record(t)
	var ids []string
	for _, w := range rec.Windows {
		ids = append(ids, w.ID)
	}
	if strings.Join(rec.Silences, ",") != "sil2" || strings.Join(ids, ",") != "w3,w4,w2" {
		t.Fatalf("record silences %v windows %v", rec.Silences, ids)
	}
}

// US7-4, quiet.off: off lifts every recorded piece and removes the record.
func TestRestartQuiet_offLiftsEveryPiece(t *testing.T) {
	q := newQuietFixture(t)
	rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	q.sil.calls, q.het.calls, q.up.calls = nil, nil, nil
	if p := rsQuietOff(context.Background(), q.env()); len(p) != 0 {
		t.Fatalf("problems %q", p)
	}
	if strings.Join(q.sil.calls, "|") != "expire sil1" || strings.Join(q.het.calls, "|") != "delete w1|end m1|delete w2|end m2" ||
		strings.Join(q.up.calls, "|") != "resume" {
		t.Fatalf("calls %v %v %v", q.sil.calls, q.het.calls, q.up.calls)
	}
	if _, ok := q.record(t); ok {
		t.Fatal("record left after off")
	}
}

// US7-5, quiet.off: off tries all three when one fails, keeps the failed
// piece and names it; a HetrixTools 404 counts as lifted.
func TestRestartQuiet_offKeepsWhatItCouldNotLift(t *testing.T) {
	q := newQuietFixture(t)
	rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	q.sil.expireErr["sil1"] = errors.New("connection refused")
	q.het.deleteErr["w1"] = fmt.Errorf("DELETE: %w", &rsHetrixStatusError{Status: 404})
	q.het.endErr["m2"] = errors.New("HetrixTools answered 503")
	p := rsQuietOff(context.Background(), q.env())
	if len(p) != 2 || !strings.Contains(p[0], "silence sil1 is not expired") || !strings.Contains(p[1], "mail.viktorbarzin.me may still be in maintenance") {
		t.Fatalf("problems %q", p)
	}
	rec, ok := q.record(t)
	if !ok || strings.Join(rec.Silences, ",") != "sil1" || len(rec.Windows) != 1 || rec.Windows[0].ID != "w2" || rec.Uplink != "" {
		t.Fatalf("record %+v", rec)
	}
}

// quiet.record, quiet.off: a record past its end time is removed with no call.
func TestRestartQuiet_offStaleRecordMakesNoCall(t *testing.T) {
	q := newQuietFixture(t)
	rsQuietOn(context.Background(), q.env(), q.now.Add(10*time.Minute))
	q.sil.calls, q.het.calls, q.up.calls = nil, nil, nil
	q.now = q.now.Add(11 * time.Minute)
	if p := rsQuietOff(context.Background(), q.env()); len(p) != 0 {
		t.Fatalf("problems %q", p)
	}
	if len(q.sil.calls)+len(q.het.calls)+len(q.up.calls) != 0 {
		t.Fatalf("calls %v %v %v", q.sil.calls, q.het.calls, q.up.calls)
	}
	if _, ok := q.record(t); ok {
		t.Fatal("stale record left")
	}
}

// US7-1, US7-2, quiet.on: hold runs BeforeAnnotate once with its own end
// time, before the first annotation; a refused hold and a dry run do not.
func TestRestartHold_beforeAnnotateRunsBeforeTheFirstAnnotation(t *testing.T) {
	f := rsWaveCluster(t)
	var got []time.Time
	writesThen := -1
	o := rsHoldOpts{For: 2 * time.Hour, BeforeAnnotate: func(_ context.Context, until time.Time) {
		got = append(got, until)
		writesThen = len(f.writes)
	}}
	if out, err := rsRunHold(t, f, o); err != nil {
		t.Fatalf("hold: %v\n%s", err, out)
	}
	if len(got) != 1 || !got[0].Equal(rsT0.Add(2*time.Hour)) || writesThen != 0 {
		t.Fatalf("BeforeAnnotate %v with %d writes before it", got, writesThen)
	}

	f = rsWaveCluster(t)
	f.ns("orphan", "")
	got = nil
	if _, err := rsRunHold(t, f, o); !errors.Is(err, errRsRefused) || len(got) != 0 {
		t.Fatalf("refused hold: err %v, BeforeAnnotate ran %d times", err, len(got))
	}
	f = rsWaveCluster(t)
	o.DryRun = true
	if _, err := rsRunHold(t, f, o); err != nil || len(got) != 0 {
		t.Fatalf("dry run: err %v, BeforeAnnotate ran %d times", err, len(got))
	}
}

// US7-4, quiet.off: after a release, quiet mode is lifted only when no
// namespace is held any more.
func TestRestartQuiet_afterReleaseLiftsOnlyWhenNothingIsHeld(t *testing.T) {
	f := rsWaveCluster(t)
	q := newQuietFixture(t)
	q.now = rsT0
	rsQuietOn(context.Background(), q.env(), q.now.Add(time.Hour))
	f.hold("echo", rsT0.Add(time.Hour))
	if err := rsQuietAfterRelease(context.Background(), f, q.env()); err != nil {
		t.Fatal(err)
	}
	if _, ok := q.record(t); !ok || len(q.up.calls) != 1 {
		t.Fatalf("lifted while echo is held: %v\n%s", q.up.calls, q.out.String())
	}
	if !strings.Contains(q.out.String(), "Quiet mode stays on") {
		t.Fatalf("output %s", q.out.String())
	}
	if err := f.ClearHold(context.Background(), "echo"); err != nil {
		t.Fatal(err)
	}
	if err := rsQuietAfterRelease(context.Background(), f, q.env()); err != nil {
		t.Fatal(err)
	}
	if _, ok := q.record(t); ok || strings.Join(q.up.calls, "|") != "pause 2026-12-23T23:00:00Z|resume" {
		t.Fatalf("not lifted after the last hold: %v", q.up.calls)
	}
	// No record: no cluster read, nothing to do.
	f.readErr = errors.New("down")
	if err := rsQuietAfterRelease(context.Background(), f, q.env()); err != nil {
		t.Fatalf("no record: %v", err)
	}
}

// quiet.silence: the silence covers every alert and ends at the end time.
func TestRestartQuiet_amtoolArgv(t *testing.T) {
	got := strings.Join(rsAMAddArgv(time.Date(2026, 12, 26, 16, 40, 42, 0, time.UTC), "c"), " ")
	want := `amtool silence add --alertmanager.url=http://localhost:9093 --end=2026-12-26T16:40:42Z --comment=c alertname=~".+"`
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
	line, err := rsSilenceLine([]byte(`{"id":"x","status":{"state":"active"},"endsAt":"2026-12-26T16:40:42.000Z","matchers":[{"name":"alertname","value":".+","isRegex":true}]}`))
	if err != nil || line != `active, ends at 2026-12-26T16:40:42Z, matchers alertname=~".+"` {
		t.Fatalf("line %q %v", line, err)
	}
}

// quiet.uplink: the resume timer is set before the watcher stops, and a
// failure to set it starts the watcher again.
func TestRestartQuiet_piPauseScriptOrder(t *testing.T) {
	s := rsPiPauseScript(time.Date(2026, 12, 26, 16, 40, 42, 0, time.UTC))
	run := strings.Index(s, "systemd-run --quiet --unit=homelab-quiet-resume --on-calendar='2026-12-26 16:40:42 UTC'")
	stop := strings.LastIndex(s, "sudo -n systemctl stop home-uplink-watch.timer")
	if run < 0 || stop < run {
		t.Fatalf("script order wrong:\n%s", s)
	}
	if !strings.Contains(s, "then sudo -n systemctl start home-uplink-watch.timer; echo") {
		t.Fatalf("no restart of the watcher on failure:\n%s", s)
	}
}
