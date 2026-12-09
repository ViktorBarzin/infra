package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"
)

// ---- fakes ------------------------------------------------------------------

// fleetFakeKV is an in-memory KV-v2 store with versions and check-and-set, the two
// behaviours `fleet add` and `fleet remove` rely on.
type fleetFakeKV struct {
	data    map[string]map[string]string
	version map[string]int
	puts    []string // paths written, in order
	// beforePut runs inside PutCAS before the version check, so a test can
	// simulate another writer landing between our read and our write.
	beforePut func(path string)
}

func newFleetFakeKV() *fleetFakeKV {
	return &fleetFakeKV{data: map[string]map[string]string{}, version: map[string]int{}}
}

func (k *fleetFakeKV) set(path string, d map[string]string) {
	k.data[path] = d
	k.version[path]++
}

func (k *fleetFakeKV) Get(path string) (map[string]string, int, error) {
	d, ok := k.data[path]
	if !ok {
		return nil, k.version[path], errFleetNotFound
	}
	out := map[string]string{}
	for kk, v := range d {
		out[kk] = v
	}
	return out, k.version[path], nil
}

func (k *fleetFakeKV) PutCAS(path, key, value string, cas int) error {
	if k.beforePut != nil {
		k.beforePut(path)
	}
	if k.version[path] != cas {
		return errors.New("check-and-set parameter did not match the current version")
	}
	k.puts = append(k.puts, path)
	k.set(path, map[string]string{key: value})
	return nil
}

func (k *fleetFakeKV) sites(t *testing.T) map[string]fleetSite {
	t.Helper()
	s, err := parseFleetSites(k.data[fleetSitesPath]["sites"])
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// fakeApply is what `homelab tf apply ha-fleet` does to Vault: one
// secret/ha-fleet/<slug> per listed site, and none for the others.
func (k *fleetFakeKV) fakeApply(t *testing.T) {
	t.Helper()
	sites := k.sites(t)
	for p := range k.data {
		slug, ok := strings.CutPrefix(p, fleetVaultPrefix)
		if !ok || strings.HasPrefix(slug, "_") {
			continue
		}
		if _, keep := sites[slug]; !keep {
			delete(k.data, p)
		}
	}
	for slug := range sites {
		if _, ok := k.data[fleetVaultPrefix+slug]; ok {
			continue
		}
		host := "fleet-" + slug + ".example.test"
		k.set(fleetVaultPrefix+slug, map[string]string{
			"hostname":           host,
			"url":                "https://" + host,
			"ha_admin_username":  "fleet-admin",
			"ha_admin_password":  "SECRET-hapw-" + slug,
			"ha_admin_totp":      "SECRET-hatotp-" + slug,
			"tunnel_id":          "tid-" + slug,
			"tunnel_token":       "SECRET-tunnel-" + slug,
			"site_repo_ssh":      "ssh://git@git.example.test/ha-fleet/site-" + slug + ".git",
			"deploy_key_private": "SECRET-deploykey-" + slug,
		})
	}
}

// fakeNode is one Headscale node as GET /api/v1/node returns it.
type fakeNode struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	GivenName string   `json:"givenName"`
	Online    bool     `json:"online"`
	Tags      []string `json:"tags"`
}

// fakeFleetAPIs serves the boot server, Headscale and the profile files.
type fakeFleetAPIs struct {
	mu       sync.Mutex
	entries  map[string]map[string]any // serial -> listed entry
	puts     []map[string]any          // PUT bodies, in order
	deletes  []string                  // serials DELETEd
	keyReqs  []map[string]any          // POST /preauthkey bodies
	nodes    []fakeNode
	nodeDels []string
	profiles map[string]bool
	srv      *httptest.Server
}

const (
	fakeBootToken = "SECRET-boot-token"
	fakeHSKey     = "SECRET-hs-key"
)

func newFakeFleetAPIs(t *testing.T) *fakeFleetAPIs {
	f := &fakeFleetAPIs{
		entries:  map[string]map[string]any{},
		profiles: map[string]bool{"wyse-5070": true, "sim-qemu": true},
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/profiles/", func(w http.ResponseWriter, r *http.Request) {
		name := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/profiles/"), ".yml")
		if !f.profiles[name] {
			http.NotFound(w, r)
			return
		}
		fmt.Fprintln(w, "name: "+name)
	})
	mux.HandleFunc("/boot/api/admin/entries", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeBootToken {
			w.WriteHeader(401)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		var list []map[string]any
		for _, e := range f.entries {
			list = append(list, e)
		}
		sort.Slice(list, func(i, j int) bool { return list[i]["serial"].(string) < list[j]["serial"].(string) })
		_ = json.NewEncoder(w).Encode(map[string]any{"entries": list})
	})
	mux.HandleFunc("/boot/api/admin/entries/", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeBootToken {
			w.WriteHeader(401)
			return
		}
		serial := strings.TrimPrefix(r.URL.Path, "/boot/api/admin/entries/")
		f.mu.Lock()
		defer f.mu.Unlock()
		switch r.Method {
		case http.MethodPut:
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				w.WriteHeader(400)
				return
			}
			f.puts = append(f.puts, body)
			f.entries[serial] = map[string]any{
				"serial": serial, "slug": body["slug"], "location": body["location"],
				"profile": body["profile"], "state": "allowed", "has_bundle": true,
				"expires_at": "2027-01-08T00:00:00.000Z",
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"serial": serial, "slug": body["slug"], "state": "allowed",
				"expires_at": "2027-01-08T00:00:00.000Z",
			})
		case http.MethodDelete:
			f.deletes = append(f.deletes, serial)
			if _, ok := f.entries[serial]; !ok {
				w.WriteHeader(404)
				fmt.Fprint(w, `{"error":"not found"}`)
				return
			}
			delete(f.entries, serial)
			fmt.Fprintf(w, `{"serial":%q,"removed":true}`, serial)
		default:
			w.WriteHeader(405)
		}
	})
	mux.HandleFunc("/hs/api/v1/preauthkey", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeHSKey || r.Method != http.MethodPost {
			w.WriteHeader(401)
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		f.keyReqs = append(f.keyReqs, body)
		n := len(f.keyReqs)
		f.mu.Unlock()
		fmt.Fprintf(w, `{"preAuthKey":{"key":"SECRET-authkey-%d","aclTags":["tag:fleet"]}}`, n)
	})
	mux.HandleFunc("/hs/api/v1/node", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeHSKey {
			w.WriteHeader(401)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"nodes": f.nodes})
	})
	mux.HandleFunc("/hs/api/v1/node/", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeHSKey || r.Method != http.MethodDelete {
			w.WriteHeader(401)
			return
		}
		id := strings.TrimPrefix(r.URL.Path, "/hs/api/v1/node/")
		f.mu.Lock()
		defer f.mu.Unlock()
		f.nodeDels = append(f.nodeDels, id)
		var keep []fakeNode
		for _, n := range f.nodes {
			if n.ID != id {
				keep = append(keep, n)
			}
		}
		f.nodes = keep
		fmt.Fprint(w, `{}`)
	})
	f.srv = httptest.NewServer(mux)
	t.Cleanup(f.srv.Close)
	return f
}

// fakeHomelab stands in for the sub-verbs `fleet` runs: tf apply, and the
// Vaultwarden list, put and get.
type fakeHomelab struct {
	t        *testing.T
	kv       *fleetFakeKV
	calls    [][]string
	vwItems  map[string]string // item name -> username
	applyErr error
	// partial makes a failing apply destroy the site's secrets first, as a
	// real apply does when Cloudflare refuses to delete a connected tunnel.
	partial bool
}

func (h *fakeHomelab) run(capture bool, args ...string) (string, error) {
	h.calls = append(h.calls, args)
	switch {
	case len(args) >= 3 && args[0] == "tf" && args[1] == "apply":
		if h.applyErr != nil {
			if h.partial {
				h.kv.fakeApply(h.t)
			}
			return "", h.applyErr
		}
		h.kv.fakeApply(h.t)
		return "", nil
	case len(args) >= 2 && args[0] == "vault" && args[1] == "list":
		var names []string
		for n := range h.vwItems {
			if strings.Contains(n, args[len(args)-1]) {
				// The real verb prints "<name> (<item id>)".
				names = append(names, n+" (2e2d4eda-607a-4eaa-b88a-f982f538e673)")
			}
		}
		sort.Strings(names)
		return strings.Join(names, "\n"), nil
	case len(args) >= 3 && args[0] == "vault" && args[1] == "put":
		name := args[2]
		_, exists := h.vwItems[name]
		if exists && !containsArg(args, "--update") {
			return "", errors.New("an item named " + name + " already exists")
		}
		for i, a := range args {
			if a == "--username" {
				h.vwItems[name] = args[i+1]
			}
		}
		return "", nil
	case len(args) >= 3 && args[0] == "vault" && args[1] == "get":
		u, ok := h.vwItems[args[2]]
		if !ok {
			return "", errors.New("no item")
		}
		return u, nil
	}
	return "", fmt.Errorf("unexpected homelab call %v", args)
}

// fleetWorld is one test's fakes wired into a fleetEnv.
type fleetWorld struct {
	kv     *fleetFakeKV
	apis   *fakeFleetAPIs
	hl     *fakeHomelab
	env    fleetEnv
	stdout *bytes.Buffer
	stderr *bytes.Buffer
}

var fleetTestNow = time.Date(2026, 12, 9, 12, 0, 0, 0, time.UTC)

func newFleetWorld(t *testing.T) *fleetWorld {
	kv := newFleetFakeKV()
	apis := newFakeFleetAPIs(t)
	kv.set(fleetVaultPrefix+"_boot", map[string]string{"FLEET_ADMIN_TOKEN": fakeBootToken, "BUNDLE_KEY": "SECRET-bundle-key"})
	kv.set(fleetVaultPrefix+"_provisioner", map[string]string{"headscale_api_key": fakeHSKey, "headscale_url": apis.srv.URL + "/hs"})
	kv.set(fleetVaultPrefix+"_installer", map[string]string{"username": "installer", "password": "SECRET-instpw", "totp_secret": "SECRET-insttotp"})
	kv.set(fleetVaultPrefix+"_admins", map[string]string{"ssh_keys": "ssh-ed25519 AAAA1 one\n\n  ssh-ed25519 AAAA2 two  \n"})
	hl := &fakeHomelab{t: t, kv: kv, vwItems: map[string]string{}}
	w := &fleetWorld{kv: kv, apis: apis, hl: hl, stdout: &bytes.Buffer{}, stderr: &bytes.Buffer{}}
	w.env = fleetEnv{
		kv:         kv,
		client:     apis.srv.Client(),
		bootURL:    apis.srv.URL + "/boot",
		profileURL: apis.srv.URL + "/profiles/",
		homelab:    hl.run,
		now:        func() time.Time { return fleetTestNow },
		stdout:     w.stdout,
		stderr:     w.stderr,
	}
	return w
}

func addOpts(slug, serial, profile string) fleetAddOpts {
	return fleetAddOpts{Slug: slug, Serial: serial, Profile: profile, Timezone: fleetDefaultTimezone, ExpiresDays: 30}
}

// assertNoSecrets fails when any fake secret value reached the output.
func assertNoSecrets(t *testing.T, outputs ...string) {
	t.Helper()
	for _, o := range outputs {
		if strings.Contains(o, "SECRET-") {
			t.Errorf("a secret value reached the output:\n%s", o)
		}
	}
}

// ---- argument parsing and validation ----------------------------------------

func TestParseFleetAddArgs(t *testing.T) {
	o, err := parseFleetAddArgs([]string{"sim1", "sim5070", "--profile", "sim-qemu", "--location=Room 4", "--expires-days", "7"})
	if err != nil {
		t.Fatal(err)
	}
	want := fleetAddOpts{Slug: "sim1", Serial: "SIM5070", Profile: "sim-qemu", Location: "Room 4", HasLocation: true,
		Timezone: fleetDefaultTimezone, ExpiresDays: 7}
	if o != want {
		t.Fatalf("got %+v\nwant %+v", o, want)
	}

	bad := map[string][]string{
		"missing profile":     {"sim1", "SIM5070"},
		"missing serial":      {"sim1", "--profile", "x"},
		"unknown flag":        {"sim1", "SIM5070", "--profile", "x", "--force"},
		"third positional":    {"sim1", "SIM5070", "extra", "--profile", "x"},
		"bad slug uppercase":  {"Sim1", "SIM5070", "--profile", "x"},
		"bad slug one char":   {"s", "SIM5070", "--profile", "x"},
		"bad slug leading -":  {"-sim", "SIM5070", "--profile", "x"},
		"bad serial short":    {"sim1", "ab1", "--profile", "x"},
		"bad serial symbol":   {"sim1", "SIM-5070", "--profile", "x"},
		"bad profile path":    {"sim1", "SIM5070", "--profile", "../x"},
		"bad expiry":          {"sim1", "SIM5070", "--profile", "x", "--expires-days", "0"},
		"expiry over a year":  {"sim1", "SIM5070", "--profile", "x", "--expires-days", "400"},
		"bad timezone":        {"sim1", "SIM5070", "--profile", "x", "--timezone", "Mars/Base"},
		"valueless --profile": {"sim1", "SIM5070", "--profile"},
	}
	for name, args := range bad {
		if _, err := parseFleetAddArgs(args); err == nil {
			t.Errorf("%s: %v parsed without error", name, args)
		}
	}
}

func TestFleetAddRejectsUnknownProfileBeforeAnyWrite(t *testing.T) {
	w := newFleetWorld(t)
	err := fleetAdd(w.env, addOpts("sim1", "SIM5070", "no-such-box"))
	if err == nil || !strings.Contains(err.Error(), "no-such-box") {
		t.Fatalf("want a profile error, got %v", err)
	}
	if len(w.kv.puts) != 0 || len(w.hl.calls) != 0 || len(w.apis.puts) != 0 {
		t.Fatalf("wrote before validating: kv=%v homelab=%v boot=%d", w.kv.puts, w.hl.calls, len(w.apis.puts))
	}
}

// ---- the site list ------------------------------------------------------------

func TestUpsertFleetSite(t *testing.T) {
	sites := map[string]fleetSite{
		"sim1": {Serial: "SIM5070", Profile: "sim-qemu", Location: "lab", Timezone: "Europe/Sofia"},
	}

	// Another slug with the same serial is refused.
	if _, _, err := upsertFleetSite(sites, addOpts("other", "SIM5070", "wyse-5070")); err == nil ||
		!strings.Contains(err.Error(), "sim1") {
		t.Errorf("duplicate serial: want an error naming sim1, got %v", err)
	}
	// The same slug with a new serial is refused: that is a box swap.
	if _, _, err := upsertFleetSite(sites, addOpts("sim1", "NEW1234", "sim-qemu")); err == nil {
		t.Error("changed serial: want an error")
	}
	// The same slug and serial with no new flags is a re-arm: unchanged, and
	// the stored location and timezone survive the omitted flags.
	o := addOpts("sim1", "SIM5070", "sim-qemu")
	o.Timezone = ""
	got, changed, err := upsertFleetSite(sites, o)
	if err != nil || changed {
		t.Fatalf("re-arm: changed=%v err=%v", changed, err)
	}
	if got.Location != "lab" || got.Timezone != "Europe/Sofia" {
		t.Errorf("re-arm lost stored fields: %+v", got)
	}
	// A new profile on re-arm is a change.
	if _, changed, _ := upsertFleetSite(sites, addOpts("sim1", "SIM5070", "wyse-5070")); !changed {
		t.Error("profile change not reported as a change")
	}
	// A new site.
	n := addOpts("new1", "ABCDE12", "wyse-5070")
	n.Location, n.HasLocation = "somewhere", true
	got, changed, err = upsertFleetSite(sites, n)
	if err != nil || !changed {
		t.Fatalf("new site: changed=%v err=%v", changed, err)
	}
	want := fleetSite{Serial: "ABCDE12", Profile: "wyse-5070", Location: "somewhere", Timezone: "Europe/Sofia"}
	if got != want || sites["new1"] != want {
		t.Errorf("new site = %+v, map has %+v, want %+v", got, sites["new1"], want)
	}
}

// ---- the bundle ----------------------------------------------------------------

func TestBuildFleetBundleFieldNames(t *testing.T) {
	site := map[string]string{
		"hostname": "fleet-a1.example.test", "url": "https://fleet-a1.example.test",
		"ha_admin_username": "fleet-admin", "ha_admin_password": "hapw", "ha_admin_totp": "hatotp",
		"tunnel_id": "tid", "tunnel_token": "ttok", "site_repo_ssh": "ssh://repo", "deploy_key_private": "dkey",
	}
	inst := map[string]string{"username": "installer", "password": "ipw", "totp_secret": "itotp"}
	b, err := buildFleetBundle("a1", "wyse-5070", "Europe/Sofia", site, inst, "k1\n\n k2 \n", "authkey")
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(b)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"slug": "a1", "profile": "wyse-5070", "timezone": "Europe/Sofia",
		"hostname": "fleet-a1.example.test", "headscale_authkey": "authkey",
		"tunnel_token": "ttok", "site_repo_ssh": "ssh://repo", "deploy_key": "dkey",
		"ha_admin":       map[string]any{"username": "fleet-admin", "password": "hapw", "totp": "hatotp"},
		"installer":      map[string]any{"username": "installer", "password": "ipw", "totp": "itotp"},
		"admin_ssh_keys": []any{"k1", "k2"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("bundle\n got %v\nwant %v", got, want)
	}
}

func TestBuildFleetBundleNamesAMissingKeyNotItsValue(t *testing.T) {
	site := map[string]string{"hostname": "h", "ha_admin_password": "SECRET-x"}
	_, err := buildFleetBundle("a1", "p", "Europe/Sofia", site, map[string]string{}, "k", "ak")
	if err == nil || !strings.Contains(err.Error(), "tunnel_token") {
		t.Fatalf("want an error naming a missing key, got %v", err)
	}
	assertNoSecrets(t, err.Error())
}

func TestBuildFleetBundleRefusesNoAdminKeys(t *testing.T) {
	site := map[string]string{
		"hostname": "h", "ha_admin_username": "u", "ha_admin_password": "p", "ha_admin_totp": "t",
		"tunnel_token": "tt", "site_repo_ssh": "r", "deploy_key_private": "d",
	}
	inst := map[string]string{"username": "i", "password": "p", "totp_secret": "t"}
	if _, err := buildFleetBundle("a1", "p", "Europe/Sofia", site, inst, " \n", "ak"); err == nil {
		t.Fatal("a bundle with no admin SSH key was built")
	}
}

// ---- fleet add -------------------------------------------------------------------

func TestFleetAddProvisionsANewSite(t *testing.T) {
	w := newFleetWorld(t)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.Location, o.HasLocation = "Client room", true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatalf("add: %v\nstderr:\n%s", err, w.stderr)
	}

	// The site list holds the site.
	if got := w.kv.sites(t)["a1"]; got != (fleetSite{Serial: "ABC1234", Profile: "wyse-5070", Location: "Client room", Timezone: "Europe/Sofia"}) {
		t.Errorf("site list entry = %+v", got)
	}

	// One single-use tag:fleet key that expires with the entry.
	if len(w.apis.keyReqs) != 1 {
		t.Fatalf("want 1 preauthkey request, got %d", len(w.apis.keyReqs))
	}
	kr := w.apis.keyReqs[0]
	if kr["reusable"] != false || kr["ephemeral"] != false ||
		!reflect.DeepEqual(kr["aclTags"], []any{"tag:fleet"}) ||
		kr["expiration"] != "2027-01-08T12:00:00Z" {
		t.Errorf("preauthkey request = %v", kr)
	}

	// The boot server got the entry with the bundle the box reads.
	if len(w.apis.puts) != 1 {
		t.Fatalf("want 1 boot PUT, got %d", len(w.apis.puts))
	}
	put := w.apis.puts[0]
	if put["slug"] != "a1" || put["location"] != "Client room" || put["profile"] != "wyse-5070" || put["expires_in_days"] != float64(30) {
		t.Errorf("boot PUT fields = %v", put)
	}
	bundle := put["bundle"].(map[string]any)
	if bundle["headscale_authkey"] != "SECRET-authkey-1" || bundle["deploy_key"] != "SECRET-deploykey-a1" ||
		bundle["tunnel_token"] != "SECRET-tunnel-a1" || bundle["hostname"] != "fleet-a1.example.test" {
		t.Errorf("bundle = %v", bundle)
	}
	if _, ok := w.apis.entries["ABC1234"]; !ok {
		t.Error("no boot entry under the serial")
	}

	// The sub-verbs, in order.
	host := "fleet-a1.example.test"
	want := [][]string{
		{"tf", "apply", "ha-fleet", "--non-interactive"},
		{"vault", "list", "--search", host},
		{"vault", "put", host, "--from-kv", "secret/ha-fleet/a1#ha_admin_password", "--username", "fleet-admin",
			"--uri", "https://" + host, "--totp-from-kv", "secret/ha-fleet/a1#ha_admin_totp"},
		{"vault", "get", host, "--field", "username"},
	}
	if !reflect.DeepEqual(w.hl.calls, want) {
		t.Errorf("homelab calls\n got %q\nwant %q", w.hl.calls, want)
	}

	out := w.stdout.String()
	for _, s := range []string{"https://" + host, "ABC1234", "2027-01-08", "F12"} {
		if !strings.Contains(out, s) {
			t.Errorf("output lacks %q:\n%s", s, out)
		}
	}
	if strings.Contains(out, "Client room") || strings.Contains(w.stderr.String(), "Client room") {
		t.Error("the location reached the output")
	}
	assertNoSecrets(t, out, w.stderr.String())
}

func TestFleetAddRerunReArms(t *testing.T) {
	w := newFleetWorld(t)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.Location, o.HasLocation = "Client room", true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	sitesVersion := w.kv.version[fleetSitesPath]
	w.hl.calls = nil

	// The second run passes the service tag in lower case and no location.
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("rerun: %v\nstderr:\n%s", err, w.stderr)
	}
	if w.kv.version[fleetSitesPath] != sitesVersion {
		t.Error("an unchanged re-arm rewrote the site list")
	}
	if w.kv.sites(t)["a1"].Location != "Client room" {
		t.Error("the re-arm dropped the stored location")
	}
	if len(w.apis.puts) != 2 || w.apis.puts[1]["location"] != "Client room" {
		t.Errorf("re-arm boot PUTs = %v", w.apis.puts)
	}
	if b := w.apis.puts[1]["bundle"].(map[string]any); b["headscale_authkey"] != "SECRET-authkey-2" {
		t.Errorf("re-arm reused the old Headscale key: %v", b["headscale_authkey"])
	}
	// The Vaultwarden item exists now, so the put updates it.
	var put []string
	for _, c := range w.hl.calls {
		if c[1] == "put" {
			put = c
		}
	}
	if !containsArg(put, "--update") {
		t.Errorf("re-arm vault put lacks --update: %v", put)
	}
}

func TestFleetAddResumesAfterAFailedApply(t *testing.T) {
	w := newFleetWorld(t)
	w.hl.applyErr = errors.New("exit status 1")
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err == nil {
		t.Fatal("a failed apply did not fail the add")
	}
	if len(w.apis.puts) != 0 {
		t.Fatal("armed the box after a failed apply")
	}
	w.hl.applyErr = nil
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("rerun after a failed apply: %v", err)
	}
	if len(w.apis.puts) != 1 {
		t.Fatalf("want 1 boot PUT after the rerun, got %d", len(w.apis.puts))
	}
}

func TestFleetAddRefusesASerialOnAnotherSlug(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	puts, calls := len(w.kv.puts), len(w.hl.calls)
	err := fleetAdd(w.env, addOpts("b2", "ABC1234", "wyse-5070"))
	if err == nil || !strings.Contains(err.Error(), "a1") {
		t.Fatalf("want an error naming a1, got %v", err)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != calls {
		t.Error("a refused add still wrote or applied")
	}
}

func TestFleetAddStopsWhenTheSiteListChangesUnderIt(t *testing.T) {
	w := newFleetWorld(t)
	w.kv.beforePut = func(path string) {
		w.kv.beforePut = nil
		w.kv.set(fleetSitesPath, map[string]string{"sites": `{"z9":{"serial":"ZZZ9999","profile":"sim-qemu","location":"","timezone":"Europe/Sofia"}}`})
	}
	err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070"))
	if err == nil || !strings.Contains(err.Error(), "again") {
		t.Fatalf("want a check-and-set error telling the caller to rerun, got %v", err)
	}
	if _, ok := w.kv.sites(t)["z9"]; !ok {
		t.Error("the other writer's site was overwritten")
	}
	if len(w.hl.calls) != 0 {
		t.Error("applied after a failed site-list write")
	}
}

// ---- fleet remove -----------------------------------------------------------------

func TestFleetRemoveTearsDownTheSite(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	if err := fleetAdd(w.env, addOpts("b2", "BBB2222", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	w.apis.nodes = []fakeNode{
		{ID: "11", Name: "fleet-a1", GivenName: "fleet-a1", Online: true, Tags: []string{"tag:fleet"}},
		{ID: "12", Name: "fleet-a1", GivenName: "fleet-a1-x7", Tags: []string{"tag:fleet"}},  // a reinstall
		{ID: "13", Name: "fleet-a1", GivenName: "fleet-a1", Tags: nil},                       // untagged: not ours
		{ID: "14", Name: "fleet-a1-b", GivenName: "fleet-a1-b", Tags: []string{"tag:fleet"}}, // another slug
		{ID: "15", Name: "fleet-b2", GivenName: "fleet-b2", Tags: []string{"tag:fleet"}},
	}
	w.hl.calls = nil
	w.stdout.Reset()

	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("remove: %v\nstderr:\n%s", err, w.stderr)
	}
	if !reflect.DeepEqual(w.apis.deletes, []string{"ABC1234"}) {
		t.Errorf("boot DELETEs = %v", w.apis.deletes)
	}
	sort.Strings(w.apis.nodeDels)
	if !reflect.DeepEqual(w.apis.nodeDels, []string{"11", "12"}) {
		t.Errorf("node DELETEs = %v", w.apis.nodeDels)
	}
	sites := w.kv.sites(t)
	if _, ok := sites["a1"]; ok {
		t.Error("a1 still in the site list")
	}
	if _, ok := sites["b2"]; !ok {
		t.Error("b2 was removed too")
	}
	if !reflect.DeepEqual(w.hl.calls, [][]string{{"tf", "apply", "ha-fleet", "--non-interactive"}}) {
		t.Errorf("homelab calls = %q", w.hl.calls)
	}
	if _, ok := w.kv.data[fleetVaultPrefix+"a1"]; ok {
		t.Error("the apply did not run: the site secret is still there")
	}
	out := w.stdout.String()
	for _, s := range []string{"ABC1234", "fleet-a1", "11", "12", "fleet-a1.example.test", "Vaultwarden"} {
		if !strings.Contains(out, s) {
			t.Errorf("output lacks %q:\n%s", s, out)
		}
	}
	assertNoSecrets(t, out, w.stderr.String())

	// A second remove deletes nothing more; its apply is a no-op.
	w.hl.calls = nil
	w.stdout.Reset()
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("second remove: %v", err)
	}
	if len(w.hl.calls) != 1 || w.hl.calls[0][0] != "tf" {
		t.Errorf("second remove ran %q", w.hl.calls)
	}
	if strings.Contains(w.stdout.String(), "deleted") {
		t.Errorf("second remove output:\n%s", w.stdout)
	}
}

func TestFleetRemoveFinishesAfterAFailedApply(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	w.hl.applyErr = errors.New("exit status 1")
	if err := fleetRemove(w.env, "a1"); err == nil {
		t.Fatal("a failed apply did not fail the remove")
	}
	// The site left the list, but its secret is still there, so the rerun
	// applies again.
	w.hl.applyErr = nil
	w.hl.calls = nil
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if len(w.hl.calls) != 1 {
		t.Errorf("rerun did not apply: %q", w.hl.calls)
	}
	if _, ok := w.kv.data[fleetVaultPrefix+"a1"]; ok {
		t.Error("the site secret survived the rerun")
	}
}

func TestFleetRemoveFinishesAfterAnApplyThatDestroyedTheSecret(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	// The box is still online: the apply destroys the secrets, then
	// Cloudflare refuses to delete the connected tunnel.
	w.hl.applyErr, w.hl.partial = errors.New("exit status 1"), true
	if err := fleetRemove(w.env, "a1"); err == nil {
		t.Fatal("a failed apply did not fail the remove")
	}
	w.hl.applyErr, w.hl.partial = nil, false
	w.hl.calls = nil
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	applied := false
	for _, c := range w.hl.calls {
		if len(c) >= 2 && c[0] == "tf" && c[1] == "apply" {
			applied = true
		}
	}
	if !applied {
		t.Errorf("rerun did not apply: %q", w.hl.calls)
	}
}

func TestParseFleetRemoveArgs(t *testing.T) {
	slug, yes, err := parseFleetRemoveArgs([]string{"a1", "--yes"})
	if err != nil || slug != "a1" || !yes {
		t.Fatalf("got %q %v %v", slug, yes, err)
	}
	for _, args := range [][]string{{}, {"A1"}, {"a1", "b2"}, {"a1", "--force"}} {
		if _, _, err := parseFleetRemoveArgs(args); err == nil {
			t.Errorf("%v parsed without error", args)
		}
	}
}

// ---- fleet list ---------------------------------------------------------------------

func TestFleetListShowsStateWithoutSecretsOrLocation(t *testing.T) {
	w := newFleetWorld(t)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.Location, o.HasLocation = "Client room", true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	// b2 is listed but its box was never armed.
	w.kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"wyse-5070","location":"Client room","timezone":"Europe/Sofia"},` +
		`"b2":{"serial":"BBB2222","profile":"sim-qemu","location":"Other place","timezone":"Europe/Sofia"}}`})
	w.apis.entries["ABC1234"]["state"] = "ready"
	w.apis.nodes = []fakeNode{{ID: "11", Name: "fleet-a1", GivenName: "fleet-a1", Online: true, Tags: []string{"tag:fleet"}}}
	w.stdout.Reset()
	w.stderr.Reset()

	rows, err := fleetListRows(w.env)
	if err != nil {
		t.Fatal(err)
	}
	want := []fleetRow{
		{Slug: "a1", Serial: "ABC1234", Profile: "wyse-5070", URL: "https://fleet-a1.example.test", Boot: "ready", Node: "online"},
		{Slug: "b2", Serial: "BBB2222", Profile: "sim-qemu", URL: "-", Boot: "no entry", Node: "no node"},
	}
	if !reflect.DeepEqual(rows, want) {
		t.Fatalf("rows\n got %+v\nwant %+v", rows, want)
	}

	if err := fleetList(w.env, false); err != nil {
		t.Fatal(err)
	}
	if err := fleetList(w.env, true); err != nil {
		t.Fatal(err)
	}
	out := w.stdout.String()
	if strings.Contains(out, "Client room") || strings.Contains(out, "Other place") {
		t.Errorf("the location reached the list:\n%s", out)
	}
	assertNoSecrets(t, out, w.stderr.String())
}

func TestFleetListShowsABootEntryNoSiteOwns(t *testing.T) {
	w := newFleetWorld(t)
	w.apis.entries["ORPHAN1"] = map[string]any{"serial": "ORPHAN1", "slug": "gone", "profile": "wyse-5070", "state": "allowed",
		"location": "Somewhere", "expires_at": "2027-01-08T00:00:00.000Z"}
	rows, err := fleetListRows(w.env)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 1 || rows[0].Slug != "gone" || !strings.Contains(rows[0].Boot, "not in the site list") {
		t.Fatalf("rows = %+v", rows)
	}
}

func TestFleetListMarksAnExpiredEntry(t *testing.T) {
	w := newFleetWorld(t)
	w.kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"wyse-5070","location":"","timezone":"Europe/Sofia"}}`})
	w.apis.entries["ABC1234"] = map[string]any{"serial": "ABC1234", "slug": "a1", "state": "allowed", "expires_at": "2026-12-01T00:00:00.000Z"}
	rows, err := fleetListRows(w.env)
	if err != nil {
		t.Fatal(err)
	}
	if rows[0].Boot != "allowed (expired)" {
		t.Fatalf("boot = %q", rows[0].Boot)
	}
}

// ---- the real Vault adapter's parser ----------------------------------------------

func TestParseFleetKVEnvelope(t *testing.T) {
	d, v, err := parseFleetKV(`{"data":{"data":{"sites":"{}","n":3},"metadata":{"version":4}}}`)
	if err != nil || v != 4 || d["sites"] != "{}" || d["n"] != "3" {
		t.Fatalf("got %v %d %v", d, v, err)
	}
	// A deleted latest version reads as absent, and keeps its version for CAS.
	_, v, err = parseFleetKV(`{"data":{"data":null,"metadata":{"version":5,"deletion_time":"2026-12-01T00:00:00Z"}}}`)
	if !errors.Is(err, errFleetNotFound) || v != 5 {
		t.Fatalf("deleted version: %d %v", v, err)
	}
}

func TestFleetHelpDoesNothing(t *testing.T) {
	for _, args := range [][]string{{"--help"}, {"a1", "-h"}, {"a1", "SIM5070", "--profile", "x", "--help"}} {
		if !fleetWantsHelp(args) {
			t.Errorf("%v not read as a help request", args)
		}
	}
	if fleetWantsHelp([]string{"a1", "SIM5070"}) {
		t.Error("plain args read as help")
	}
	var b bytes.Buffer
	_, _ = io.WriteString(&b, fleetHelp())
	for _, s := range []string{"fleet add", "fleet list", "fleet remove", "--profile", "--expires-days", "--yes"} {
		if !strings.Contains(b.String(), s) {
			t.Errorf("help lacks %q", s)
		}
	}
}
