package main

import (
	"encoding/json"
	"strings"
	"testing"
)

const fleetTestRecoveryPath = fleetRecoveryPrefix + "a1"

// recoveryKeyOf is the key the boot PUT n carried, checked for its format.
func recoveryKeyOf(t *testing.T, w *fleetWorld, n int) string {
	t.Helper()
	put := w.apis.puts[n]
	key, _ := put["recovery_key"].(string)
	if !fleetRecoveryKeyRe().MatchString(key) {
		t.Fatalf("boot PUT %d carries no recovery key in the systemd format (%d characters)", n, len(key))
	}
	if _, inBundle := put["bundle"].(map[string]any)["recovery_key"]; inBundle {
		t.Fatalf("boot PUT %d has the recovery key inside the bundle", n)
	}
	return key
}

// assertKeyHidden fails when the key reached any output or error text.
func assertKeyHidden(t *testing.T, key string, texts ...string) {
	t.Helper()
	for _, s := range texts {
		if strings.Contains(s, key) {
			t.Fatal("the recovery key reached the output or an error")
		}
	}
}

func TestNewFleetRecoveryKeyFormat(t *testing.T) {
	seen := map[string]bool{}
	for range 50 {
		k, err := newFleetRecoveryKey()
		if err != nil {
			t.Fatal(err)
		}
		if len(k) != 71 || !fleetRecoveryKeyRe().MatchString(k) {
			t.Fatalf("key of %d characters is not 8 dash-joined groups of 8 modhex letters", len(k))
		}
		if seen[k] {
			t.Fatal("two keys were the same")
		}
		seen[k] = true
	}
	for _, bad := range []string{"", "cbdefghi", strings.Repeat("cbdefghi-", 7) + "cbdefgha", strings.Repeat("cbdefghi-", 8) + "cbdefghi"} {
		if fleetRecoveryKeyRe().MatchString(bad) {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestFleetAddMakesTheRecoveryKeyOnceAndKeepsItOnReArm(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("add: %v\nstderr:\n%s", err, w.stderr)
	}
	key := recoveryKeyOf(t, w, 0)
	stored := w.kv.data[fleetTestRecoveryPath]
	if len(stored) != 1 || stored["ABC1234"] != key {
		t.Fatalf("Vault holds %d keys, want only the one the boot server got, under ABC1234", len(stored))
	}
	ver := w.kv.version[fleetTestRecoveryPath]

	// A rerun of add re-arms with the same key and does not rewrite it.
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if recoveryKeyOf(t, w, 1) != key {
		t.Error("the re-arm sent a different recovery key")
	}
	// So does a tunnel rotation, which rebuilds an unclaimed bundle.
	if err := fleetTunnelRotate(w.env, "a1"); err != nil {
		t.Fatalf("rotate: %v", err)
	}
	if recoveryKeyOf(t, w, 2) != key {
		t.Error("the rotation sent a different recovery key")
	}
	if w.kv.version[fleetTestRecoveryPath] != ver || w.kv.data[fleetTestRecoveryPath]["ABC1234"] != key {
		t.Error("a re-arm rewrote the stored recovery key")
	}
	assertKeyHidden(t, key, w.stdout.String(), w.stderr.String())
}

func TestFleetRecoveryKeyOfASecondServiceTag(t *testing.T) {
	w := newFleetWorld(t)
	old := strings.Repeat("vvvvvvvv-", 7) + "vvvvvvvv"
	w.kv.set(fleetTestRecoveryPath, map[string]string{"OLD1111": old})
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("add: %v", err)
	}
	key := recoveryKeyOf(t, w, 0)
	stored := w.kv.data[fleetTestRecoveryPath]
	if key == old || stored["ABC1234"] != key || stored["OLD1111"] != old || len(stored) != 2 {
		t.Error("the new service tag did not get its own key next to the old one")
	}
}

func TestFleetRecoveryKeyStopsWhenAnotherWriterLandsFirst(t *testing.T) {
	w := newFleetWorld(t)
	w.kv.beforePut = func(path string) {
		if path == fleetTestRecoveryPath {
			w.kv.beforePut = nil
			w.kv.set(path, map[string]string{"ABC1234": strings.Repeat("cccccccc-", 7) + "cccccccc"})
		}
	}
	err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070"))
	if err == nil || !strings.Contains(err.Error(), "again") {
		t.Fatalf("want a check-and-set error telling the caller to rerun, got %v", err)
	}
	if len(w.apis.puts) != 0 {
		t.Error("armed the box with a key Vault does not hold")
	}
	// The rerun sends the key the other writer stored.
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if recoveryKeyOf(t, w, 0) != strings.Repeat("cccccccc-", 7)+"cccccccc" {
		t.Error("the rerun did not send the stored key")
	}
}

func TestFleetRecoveryKeyRefusesAMalformedStoredKeyWithoutPrintingIt(t *testing.T) {
	w := newFleetWorld(t)
	w.kv.set(fleetTestRecoveryPath, map[string]string{"ABC1234": "SECRET-not-a-key"})
	err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070"))
	if err == nil || !strings.Contains(err.Error(), "ABC1234") {
		t.Fatalf("want an error naming the service tag, got %v", err)
	}
	assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
	if len(w.apis.puts) != 0 || w.kv.data[fleetTestRecoveryPath]["ABC1234"] != "SECRET-not-a-key" {
		t.Error("a malformed stored key was replaced or sent")
	}
}

func TestFleetRemoveDestroysTheRecoveryKeys(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	key := recoveryKeyOf(t, w, 0)
	w.stdout.Reset()
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("remove: %v", err)
	}
	if _, ok := w.kv.data[fleetTestRecoveryPath]; ok || w.kv.version[fleetTestRecoveryPath] != 0 {
		t.Error("the recovery keys survived the remove")
	}
	if !strings.Contains(w.stdout.String(), fleetTestRecoveryPath) {
		t.Errorf("output does not name the destroyed path:\n%s", w.stdout)
	}
	assertKeyHidden(t, key, w.stdout.String(), w.stderr.String())

	// A second remove has nothing to destroy and says nothing about it.
	w.stdout.Reset()
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("second remove: %v", err)
	}
	if strings.Contains(w.stdout.String(), fleetTestRecoveryPath) {
		t.Errorf("second remove output:\n%s", w.stdout)
	}
}

func TestFleetRunStateEncryptionFields(t *testing.T) {
	cases := map[string][3]*bool{
		`{"result":"ok","secure_boot":true,"encrypted":false,"sealed":null}`: {fleetBoolPtr(true), fleetBoolPtr(false), nil},
		`{"result":"ok","secure_boot":false,"encrypted":true,"sealed":true}`: {fleetBoolPtr(false), fleetBoolPtr(true), fleetBoolPtr(true)},
		// A box from before the fields.
		`{"result":"ok","rc":0,"finished_at":null,"release":null,"ha_version":null}`: {nil, nil, nil},
	}
	for in, want := range cases {
		var r fleetRunState
		if err := json.Unmarshal([]byte(in), &r); err != nil || r.check() != nil {
			t.Fatalf("%s refused: %v %v", in, err, r.check())
		}
		got := [3]*bool{r.SecureBoot, r.Encrypted, r.Sealed}
		for i := range got {
			if (got[i] == nil) != (want[i] == nil) || (got[i] != nil && *got[i] != *want[i]) {
				t.Errorf("%s: field %d = %v, want %v", in, i, fleetShowBool(got[i]), fleetShowBool(want[i]))
			}
		}
	}
	if err := json.Unmarshal([]byte(`{"result":"ok","encrypted":"yes"}`), &fleetRunState{}); err == nil {
		t.Error("accepted a string for encrypted")
	}
}

func TestFleetStatusPassesTheEncryptionFieldsThrough(t *testing.T) {
	w := newFleetWorld(t)
	a1 := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	a1.status = `{"result":"ok","rc":0,"secure_boot":true,"encrypted":true,"sealed":false}`
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22") // an old box
	if err := fleetStatus(w.env, fleetStatusOpts{JSON: true}); err != nil {
		t.Fatal(err)
	}
	var rows []struct {
		Run map[string]any `json:"run"`
	}
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatal(err)
	}
	if r := rows[0].Run; r["secure_boot"] != true || r["encrypted"] != true || r["sealed"] != false {
		t.Errorf("a1 run = %v", r)
	}
	for _, k := range []string{"secure_boot", "encrypted", "sealed"} {
		if v, ok := rows[1].Run[k]; !ok || v != nil {
			t.Errorf("b2 run %s = %v (present %v), want null", k, v, ok)
		}
	}
}

func fleetBoolPtr(b bool) *bool { return &b }

func fleetShowBool(b *bool) string {
	if b == nil {
		return "null"
	}
	if *b {
		return "true"
	}
	return "false"
}
