package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func TestParseFleetResetArgs(t *testing.T) {
	slug, err := parseFleetResetArgs([]string{"sim1"})
	if err != nil || slug != "sim1" {
		t.Fatalf("got %q %v", slug, err)
	}
	for name, args := range map[string][]string{
		"none":     {},
		"two":      {"sim1", "sim2"},
		"flag":     {"sim1", "--all"},
		"bad slug": {"Sim1"},
	} {
		if _, err := parseFleetResetArgs(args); err == nil {
			t.Errorf("%s: %v parsed without error", name, args)
		}
	}
}

// reset.fleet-manager: the Box gets the Site's reset token and store
// settings on stdin, and the CLI prints one JSON line.
func TestFleetResetSendsTheSiteFieldsOnStdin(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	if err := fleetReset(w.env, "sim1"); err != nil {
		t.Fatalf("reset: %v\nstderr:\n%s", err, w.stderr)
	}
	if !reflect.DeepEqual(box.verbs, []string{"reset"}) || len(box.resetStdin) != 1 {
		t.Fatalf("verbs %v, stdin %d", box.verbs, len(box.resetStdin))
	}
	in := box.resetStdin[0]
	if !strings.HasSuffix(in, "\n") || strings.Count(in, "\n") != 1 {
		t.Errorf("stdin is not one JSON line: %q", in)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(in), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"reset_token": "SECRET-resettoken-sim1",
		"backup": map[string]any{
			"url": "https://backups.example.test", "username": "site-sim1-v1",
			"password": "SECRET-storepw-sim1", "key": "SECRET-backupkey-sim1",
		},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("stdin\n got %v\nwant %v", got, want)
	}
	if w.stdout.String() != "{\"slug\":\"sim1\",\"started\":true}\n" {
		t.Errorf("stdout = %q", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// reset.one-at-a-time: a Box that refuses a second Reset fails the verb
// with its reason.
func TestFleetResetOneAtATime(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	box.resetOut = `{"started":false,"reason":"reset already running"}`
	err := fleetReset(w.env, "sim1")
	if err == nil || !strings.Contains(err.Error(), "reset already running") {
		t.Fatalf("want the Box's reason, got %v", err)
	}
	if w.stdout.Len() != 0 {
		t.Errorf("stdout = %q", w.stdout)
	}
	assertNoSecrets(t, err.Error(), w.stderr.String())
}

func TestFleetResetCutsALongReason(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	box.resetOut = `{"started":false,"reason":"` + strings.Repeat("x", 900) + `"}`
	err := fleetReset(w.env, "sim1")
	if err == nil || len(err.Error()) > 300 {
		t.Fatalf("want a short error, got %d bytes: %v", len(err.Error()), err)
	}
}

func TestFleetResetOfflineTouchesNoBox(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	w.apis.nodes[0].Online = false
	err := fleetReset(w.env, "sim1")
	if err == nil || !strings.Contains(err.Error(), "offline") {
		t.Fatalf("want an offline error, got %v", err)
	}
	if len(box.verbs) != 0 {
		t.Errorf("an offline Box got %v", box.verbs)
	}
}

func TestFleetResetUnknownSite(t *testing.T) {
	w := newFleetWorld(t)
	err := fleetReset(w.env, "sim9")
	if err == nil || !strings.Contains(err.Error(), "not in the site list") {
		t.Fatalf("got %v", err)
	}
}

func TestFleetResetNamesAMissingVaultKey(t *testing.T) {
	for name, tc := range map[string]struct {
		path, key string
	}{
		"reset token": {fleetVaultPrefix + "sim1", "reset_token"},
		"store url":   {fleetBackupsPath, "url"},
	} {
		t.Run(name, func(t *testing.T) {
			w := newFleetWorld(t)
			box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
			delete(w.kv.data[tc.path], tc.key)
			err := fleetReset(w.env, "sim1")
			if err == nil || !strings.Contains(err.Error(), tc.path+"#"+tc.key) {
				t.Fatalf("want an error naming %s#%s, got %v", tc.path, tc.key, err)
			}
			if len(box.verbs) != 0 {
				t.Errorf("the Box got %v", box.verbs)
			}
			assertNoSecrets(t, err.Error())
		})
	}
}

func TestFleetResetRefusesAStoreURLWithAPath(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	w.kv.data[fleetBackupsPath]["url"] = "https://backups.example.test/sites/"
	if err := fleetReset(w.env, "sim1"); err == nil || !strings.Contains(err.Error(), fleetBackupsPath+"#url") {
		t.Fatalf("got %v", err)
	}
	if len(box.verbs) != 0 {
		t.Errorf("the Box got %v", box.verbs)
	}
}

func TestFleetResetOnAnOldRelease(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "sim1", "SIM5070", "100.64.0.11", "11")
	box.resetOut = "refused"
	err := fleetReset(w.env, "sim1")
	if err == nil || !strings.Contains(err.Error(), "this key runs only") {
		t.Fatalf("want the Box's refusal, got %v", err)
	}
	assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
}
