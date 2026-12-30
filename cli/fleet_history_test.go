package main

import (
	"encoding/json"
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// ---- fleet status: Box history and blocked devices ------------------------------

const (
	cursorOld = "s=0b3f9a;i=1a2;b=77c1;m=2b3c;t=5f00a1;x=9e1d"
	cursorNew = "s=0b3f9a;i=1a9;b=77c1;m=2c00;t=5f00b7;x=4a2b"
)

// historyLine is what `fleet-ops history` prints: two events after cursorOld.
const historyLine = `{"cursor":"` + cursorNew + `","events":[` +
	`{"at":"2026-12-12T08:31:52Z","kind":"cable_out","message":"The Ethernet cable was unplugged.","clock_set":true,"fields":{}},` +
	`{"at":"2026-12-12T08:37:03Z","kind":"link_back","message":"The internet is back after 312 s.","clock_set":true,"fields":{"hop":"internet","seconds":"312"}}]}`

// blockedStatus is fleet-ops status on a Box whose guard holds two sources.
const blockedStatus = `{"result":"ok","rc":0,"finished_at":"2026-12-12T08:00:00Z","release":null,"ha_version":"2026.12.1",` +
	`"blocked":[{"ip":"192.168.1.77","mac":"aa:bb:cc:dd:ee:01","tier":"strict","port":22222,"until":"2026-12-12T09:40:00Z"},` +
	`{"ip":"fd00:1::/64","mac":"","tier":"scan","until":"2026-12-12T08:50:00Z"}]}`

func statusRows(t *testing.T, w *fleetWorld, cursors map[string]string) []map[string]any {
	t.Helper()
	w.stdout.Reset()
	if err := fleetStatus(w.env, fleetStatusOpts{JSON: true, Cursors: cursors}); err != nil {
		t.Fatalf("status: %v", err)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, w.stdout)
	}
	return rows
}

func TestFleetStatusPullsTheHistoryAfterTheCursor(t *testing.T) {
	w := newFleetWorld(t)
	a1 := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	b2 := runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	a1.status = blockedStatus
	var asked []string
	a1.history = func(cursor string) (string, error) {
		asked = append(asked, cursor)
		return historyLine, nil
	}
	b2.history = func(cursor string) (string, error) {
		asked = append(asked, cursor)
		return `{"cursor":"` + cursorOld + `","events":[]}`, nil
	}

	rows := statusRows(t, w, map[string]string{"a1": cursorOld})

	// status and the history after the caller's cursor, which goes on
	// stdin; with no cursor, an empty line asks for the newest events. The
	// two run at once, so in either order.
	for _, b := range []*fakeBox{a1, b2} {
		if got := slices.Sorted(slices.Values(b.verbs)); !reflect.DeepEqual(got, []string{"history", "status"}) {
			t.Errorf("verbs = %q", b.verbs)
		}
	}
	if !slices.Equal(asked, []string{cursorOld, ""}) && !slices.Equal(asked, []string{"", cursorOld}) {
		t.Errorf("cursors asked = %q", asked)
	}
	raw, _ := json.MarshalIndent(rows[0], "", "  ")
	t.Logf("a1 row:\n%s", raw)
	a := rows[0]
	if a["error"] != nil || a["history_cursor"] != cursorNew || a["history_gap"] != false {
		t.Errorf("a1 = %v", a)
	}
	events := a["events"].([]any)
	if len(events) != 2 {
		t.Fatalf("a1 events = %v", events)
	}
	want := map[string]any{"at": "2026-12-12T08:37:03Z", "kind": "link_back", "message": "The internet is back after 312 s.",
		"clock_set": true, "fields": map[string]any{"hop": "internet", "seconds": "312"}}
	if !reflect.DeepEqual(events[1], want) {
		t.Errorf("a1 event 2 = %v, want %v", events[1], want)
	}
	blocked := a["blocked"].([]any)
	if len(blocked) != 2 {
		t.Fatalf("a1 blocked = %v", blocked)
	}
	if b := blocked[0].(map[string]any); b["ip"] != "192.168.1.77" || b["tier"] != "strict" || b["port"] != float64(22222) {
		t.Errorf("a1 blocked[0] = %v", b)
	}
	if b := blocked[1].(map[string]any); b["port"] != nil || b["tier"] != "scan" {
		t.Errorf("a1 blocked[1] = %v", b)
	}
	// blocked stays out of run: the row carries it once.
	if _, ok := a["run"].(map[string]any)["blocked"]; ok {
		t.Errorf("run carries blocked: %v", a["run"])
	}
	b := rows[1]
	if len(b["events"].([]any)) != 0 || b["history_cursor"] != cursorOld || len(b["blocked"].([]any)) != 0 {
		t.Errorf("b2 = %v", b)
	}
	// Both calls of a Box share the status time limit.
	for _, d := range w.ssh.deadline {
		if d <= 0 || d > fleetStatusTimeout {
			t.Errorf("a call ran with %s left, want at most %s", d, fleetStatusTimeout)
		}
	}
}

func TestFleetStatusKeepsTheCursorOfABoxWithoutTheHistoryVerb(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21") // an old Release: no history
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")

	rows := statusRows(t, w, map[string]string{"a1": cursorOld})
	a, b := rows[0], rows[1]
	if a["error"] != nil || a["run"] == nil {
		t.Errorf("a Box without the history verb failed its row: %v", a)
	}
	if len(a["events"].([]any)) != 0 || a["history_cursor"] != cursorOld || a["history_gap"] != false {
		t.Errorf("a1 = %v, want no events and the caller's cursor", a)
	}
	// No cursor known and none read: null, so the caller keeps asking for the newest.
	if b["history_cursor"] != nil || len(b["events"].([]any)) != 0 {
		t.Errorf("b2 = %v", b)
	}
	// An old status line has no blocked list: the Box has no guard, so none.
	if blocked, ok := a["blocked"].([]any); !ok || len(blocked) != 0 {
		t.Errorf("a1 blocked = %v, want []", a["blocked"])
	}
	if !strings.Contains(w.stderr.String(), "a1: no history") {
		t.Errorf("stderr does not say a1 gave no history:\n%s", w.stderr)
	}
}

func TestFleetStatusKeepsTheCursorOfAnOfflineBox(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.history = func(string) (string, error) { return historyLine, nil }
	w.apis.nodes[0].Online = false

	rows := statusRows(t, w, map[string]string{"a1": cursorOld})
	a := rows[0]
	if a["history_cursor"] != cursorOld || len(a["events"].([]any)) != 0 || a["blocked"] != nil {
		t.Errorf("offline a1 = %v, want the caller's cursor, no events and blocked null", a)
	}
	if len(box.verbs) != 0 {
		t.Errorf("an offline Box was asked: %q", box.verbs)
	}
}

func TestFleetStatusReportsAGapInTheHistory(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.history = func(string) (string, error) {
		return strings.TrimSuffix(historyLine, "}") + `,"gap":true}`, nil
	}
	rows := statusRows(t, w, map[string]string{"a1": cursorOld})
	if rows[0]["history_gap"] != true || rows[0]["history_cursor"] != cursorNew || len(rows[0]["events"].([]any)) != 2 {
		t.Errorf("a1 = %v, want a gap with the new events", rows[0])
	}
}

// A history the CLI cannot trust is dropped whole: no events, the caller's
// cursor, and the row's status stands.
func TestFleetStatusDropsAHistoryItCannotTrust(t *testing.T) {
	event := func(e string) string { return `{"cursor":"` + cursorNew + `","events":[` + e + `]}` }
	good := `{"at":"2026-12-12T08:31:52Z","kind":"cable_out","message":"m","clock_set":true,"fields":{}}`
	many := strings.Repeat(good+",", fleetMaxEvents) + good
	for name, out := range map[string]string{
		"not JSON":       "journalctl: no such cursor",
		"bad cursor":     `{"cursor":"s=1; rm -rf /","events":[]}`,
		"empty cursor":   `{"cursor":"","events":[]}`,
		"bad time":       event(`{"at":"yesterday","kind":"cable_out","message":"m","clock_set":true,"fields":{}}`),
		"bad kind":       event(`{"at":"2026-12-12T08:31:52Z","kind":"Cable Out","message":"m","clock_set":true,"fields":{}}`),
		"bad field name": event(`{"at":"2026-12-12T08:31:52Z","kind":"cable_out","message":"m","clock_set":true,"fields":{"FLEET_HOP":"x"}}`),
		"long message":   event(`{"at":"2026-12-12T08:31:52Z","kind":"cable_out","message":"` + strings.Repeat("x", fleetMaxEventText+1) + `","clock_set":true,"fields":{}}`),
		"too many":       event(many),
	} {
		t.Run(name, func(t *testing.T) {
			w := newFleetWorld(t)
			box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
			box.history = func(string) (string, error) { return out, nil }
			rows := statusRows(t, w, map[string]string{"a1": cursorOld})
			a := rows[0]
			if a["error"] != nil || a["run"] == nil || a["history_cursor"] != cursorOld || len(a["events"].([]any)) != 0 {
				t.Errorf("a1 = %v", a)
			}
		})
	}
	t.Run("ssh fails", func(t *testing.T) {
		w := newFleetWorld(t)
		box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
		box.history = func(string) (string, error) { return "", errors.New("exit status 255") }
		rows := statusRows(t, w, nil)
		if rows[0]["error"] != nil || rows[0]["history_cursor"] != nil {
			t.Errorf("a1 = %v", rows[0])
		}
	})
}

func TestFleetStatusRefusesABlockedListItCannotTrust(t *testing.T) {
	for name, entry := range map[string]string{
		"bad ip":            `{"ip":"example.test","mac":"","tier":"general","until":"2026-12-12T09:00:00Z"}`,
		"bad mac":           `{"ip":"192.168.1.7","mac":"zz","tier":"general","until":"2026-12-12T09:00:00Z"}`,
		"bad tier":          `{"ip":"192.168.1.7","mac":"","tier":"forever","until":"2026-12-12T09:00:00Z"}`,
		"strict, no port":   `{"ip":"192.168.1.7","mac":"","tier":"strict","until":"2026-12-12T09:00:00Z"}`,
		"general with port": `{"ip":"192.168.1.7","mac":"","tier":"general","port":80,"until":"2026-12-12T09:00:00Z"}`,
		"bad until":         `{"ip":"192.168.1.7","mac":"","tier":"general","until":"soon"}`,
	} {
		t.Run(name, func(t *testing.T) {
			w := newFleetWorld(t)
			box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
			box.status = `{"result":"ok","rc":0,"blocked":[` + entry + `]}`
			rows := statusRows(t, w, nil)
			if rows[0]["run"] != nil || rows[0]["error"] == nil || !strings.Contains(rows[0]["error"].(string), "blocked") {
				t.Errorf("a1 = %v, want an error about blocked", rows[0])
			}
		})
	}
}

func TestParseFleetStatusArgs(t *testing.T) {
	got, err := parseFleetStatusArgs([]string{"--json", "--history-cursor", "a1=" + cursorOld, "--history-cursor=b2=" + cursorNew})
	if err != nil {
		t.Fatal(err)
	}
	want := fleetStatusOpts{JSON: true, Cursors: map[string]string{"a1": cursorOld, "b2": cursorNew}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %+v, want %+v", got, want)
	}
	if got, err := parseFleetStatusArgs(nil); err != nil || got.JSON || len(got.Cursors) != 0 {
		t.Errorf("no args: %+v %v", got, err)
	}
	for _, args := range [][]string{
		{"--history-cursor"},
		{"--history-cursor", "--json"},
		{"--history-cursor", "a1"},
		{"--history-cursor", "a1="},
		{"--history-cursor", "A1=" + cursorOld},
		{"--history-cursor", "a1=s=1 i=2"},
		{"--history-cursor", "a1=s=1;$(reboot)"},
		{"--history-cursor", "a1=" + cursorOld, "--history-cursor", "a1=" + cursorNew},
		{"--all"},
		{"a1"},
	} {
		if _, err := parseFleetStatusArgs(args); err == nil {
			t.Errorf("%q parsed", args)
		}
	}
}
