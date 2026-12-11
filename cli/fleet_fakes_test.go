package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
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
	mu      sync.Mutex
	data    map[string]map[string]string
	version map[string]int
	puts    []string // paths written, in order
	deletes []string // paths deleted with every version, in order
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
	k.mu.Lock()
	defer k.mu.Unlock()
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

func (k *fleetFakeKV) PutCAS(path string, data map[string]string, cas int) error {
	if k.beforePut != nil {
		k.beforePut(path)
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.version[path] != cas {
		return errors.New("check-and-set parameter did not match the current version")
	}
	k.puts = append(k.puts, path)
	d := map[string]string{}
	for kk, v := range data {
		d[kk] = v
	}
	k.set(path, d)
	return nil
}

// Delete drops every version of path, as `vault kv metadata delete` does.
func (k *fleetFakeKV) Delete(path string) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.deletes = append(k.deletes, path)
	delete(k.data, path)
	delete(k.version, path)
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

// fakeTunnelID is the Cloudflare id of a site's tunnel in a slot.
func fakeTunnelID(slug, slot string) string {
	return fmt.Sprintf("%08x-0000-4000-8000-%012x", crc32.ChecksumIEEE([]byte(slug)), slot[0])
}

func fakeTunnelToken(slug string, t fleetTunnel) string {
	return fmt.Sprintf("SECRET-tunnel-%s-%s-g%d", slug, t.Slot, t.Gen)
}

// fakeApply is what `homelab tf apply ha-fleet` does to Vault: one
// secret/ha-fleet/<slug> per listed site with a tunnel id and token per
// tunnel element, the live one also under the plain keys, and none for the
// sites that left the list.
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
	for slug, site := range sites {
		live := site.live()
		host := "fleet-" + slug + ".example.test"
		if rec, ok := k.data[fleetCFPrefix+live.Slot]; ok && rec["domain"] != "" {
			host = rec["host_prefix"] + slug + "." + rec["domain"]
		}
		d := map[string]string{
			"hostname":           host,
			"url":                "https://" + host,
			"ha_admin_username":  "fleet-admin",
			"ha_admin_password":  "SECRET-hapw-" + slug,
			"ha_admin_totp":      "SECRET-hatotp-" + slug,
			"installer_username": "installer",
			"installer_password": "SECRET-instpw-" + slug,
			"installer_totp":     "SECRET-insttotp-" + slug,
			"tunnel_id":          fakeTunnelID(slug, live.Slot),
			"tunnel_token":       fakeTunnelToken(slug, live),
			"site_repo_ssh":      "ssh://git@git.example.test/ha-fleet/site-" + slug + ".git",
			"deploy_key_private": "SECRET-deploykey-" + slug,
		}
		for _, tn := range site.tunnels() {
			d["tunnel_id_"+tn.Slot] = fakeTunnelID(slug, tn.Slot)
			d["tunnel_token_"+tn.Slot] = fakeTunnelToken(slug, tn)
		}
		if !reflect.DeepEqual(k.data[fleetVaultPrefix+slug], d) {
			k.set(fleetVaultPrefix+slug, d)
		}
	}
}

// fakeNode is one Headscale node as GET /api/v1/node returns it.
type fakeNode struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	GivenName   string   `json:"givenName"`
	Online      bool     `json:"online"`
	Tags        []string `json:"tags"`
	IPAddresses []string `json:"ipAddresses,omitempty"`
	LastSeen    string   `json:"lastSeen,omitempty"`
}

// boxNode is the node of a site's box at a tailnet address.
func boxNode(id, slug, ip string, online bool) fakeNode {
	return fakeNode{ID: id, Name: "fleet-" + slug, GivenName: "fleet-" + slug, Online: online,
		Tags: []string{"tag:fleet"}, IPAddresses: []string{ip, "fd7a:115c:a1e0::" + id},
		LastSeen: "2026-12-09T11:59:30.123456789Z"}
}

// fakeCFZone is a Cloudflare zone and the name of its http_ratelimit
// entrypoint ruleset ("" for none).
type fakeCFZone struct {
	name, account, ruleset string
}

// fakeMint is one account token Cloudflare made.
type fakeMint struct {
	account, value string
	body           map[string]any
}

// fakeOAuth is Cloudflare's OAuth server for one registered app and one
// pending sign-in: the code it handed out and what it expects back.
type fakeOAuth struct {
	clientID, secret, code, verifier, redirect string
	access                                     string   // the access token a good swap returns
	swaps                                      int      // POST /token calls
	revoked                                    []string // tokens POSTed to /revoke
}

// fakeFleetAPIs serves the boot server, Headscale, Cloudflare and the
// profile files.
type fakeFleetAPIs struct {
	mu sync.Mutex
	// Cloudflare: tokens it accepts, zones, and the connectors per tunnel id.
	cfTokens   map[string]bool
	cfZones    map[string]fakeCFZone
	connectors map[string][]string // tunnel id -> connector ids, each with one connection
	cfDeletes  []string            // "<tunnel id>" or "<tunnel id>?client_id=<id>"
	cfCalls    int
	// zonesOf limits GET /zones for a token to these zone ids; absent means every zone.
	zonesOf  map[string][]string
	minted   []fakeMint // POST /accounts/<id>/tokens, in order
	oauth    fakeOAuth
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
		entries:    map[string]map[string]any{},
		profiles:   map[string]bool{"wyse-5070": true, "sim-qemu": true},
		cfTokens:   map[string]bool{},
		cfZones:    map[string]fakeCFZone{},
		connectors: map[string][]string{},
		zonesOf:    map[string][]string{},
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/oauth/token", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.oauth.swaps++
		id, secret, _ := r.BasicAuth()
		_ = r.ParseForm()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method != http.MethodPost || id != f.oauth.clientID || secret != f.oauth.secret:
			w.WriteHeader(401)
			fmt.Fprint(w, `{"error":"invalid_client","error_description":"Client authentication failed"}`)
		case r.PostForm.Get("grant_type") != "authorization_code" || r.PostForm.Get("code") != f.oauth.code ||
			r.PostForm.Get("code_verifier") != f.oauth.verifier || r.PostForm.Get("redirect_uri") != f.oauth.redirect:
			w.WriteHeader(400)
			fmt.Fprint(w, `{"error":"invalid_grant","error_description":"The authorization code is invalid or expired"}`)
		default:
			f.oauth.code = "" // single use
			f.cfTokens[f.oauth.access] = true
			_ = json.NewEncoder(w).Encode(map[string]any{"access_token": f.oauth.access, "token_type": "bearer", "expires_in": 3600,
				"scope": r.PostForm.Get("scope")})
		}
	})
	mux.HandleFunc("/oauth/revoke", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		_ = r.ParseForm()
		f.oauth.revoked = append(f.oauth.revoked, r.PostForm.Get("token"))
		delete(f.cfTokens, r.PostForm.Get("token"))
	})
	mux.HandleFunc("/cf/", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.cfCalls++
		if !f.cfTokens[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")] {
			w.WriteHeader(403)
			fmt.Fprint(w, `{"success":false,"errors":[{"code":9109,"message":"Unauthorized"}]}`)
			return
		}
		token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/cf/"), "/")
		switch {
		case len(parts) == 1 && parts[0] == "zones" && r.Method == http.MethodGet:
			ids, limited := f.zonesOf[token]
			if !limited {
				for id := range f.cfZones {
					ids = append(ids, id)
				}
				sort.Strings(ids)
			}
			list := []map[string]any{}
			for _, id := range ids {
				z := f.cfZones[id]
				list = append(list, map[string]any{"id": id, "name": z.name, "account": map[string]any{"id": z.account, "name": "x"}})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": list})
		case len(parts) == 3 && parts[0] == "accounts" && parts[2] == "tokens" && r.Method == http.MethodPost:
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			value := fmt.Sprintf("SECRET-minted-%d-0123456789abcdef", len(f.minted)+1)
			f.minted = append(f.minted, fakeMint{account: parts[1], value: value, body: body})
			f.cfTokens[value] = true
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true,
				"result": map[string]any{"id": fmt.Sprintf("tok%d", len(f.minted)), "name": body["name"], "value": value}})
		case len(parts) == 4 && parts[0] == "accounts" && parts[2] == "tokens" && parts[3] == "verify" && r.Method == http.MethodGet:
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": map[string]any{"id": "tok", "status": "active"}})
		case len(parts) == 2 && parts[0] == "zones" && r.Method == http.MethodGet:
			z, ok := f.cfZones[parts[1]]
			if !ok {
				w.WriteHeader(404)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true,
				"result": map[string]any{"id": parts[1], "name": z.name, "account": map[string]any{"id": z.account, "name": "x"}}})
		case len(parts) == 6 && parts[0] == "zones" && parts[2] == "rulesets" && parts[4] == "http_ratelimit" && parts[5] == "entrypoint":
			z, ok := f.cfZones[parts[1]]
			if !ok || z.ruleset == "" {
				w.WriteHeader(404)
				fmt.Fprint(w, `{"success":false,"errors":[{"code":10003,"message":"not found"}],"result":null}`)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": map[string]any{"id": "rs1", "name": z.ruleset, "rules": []any{}}})
		case len(parts) == 5 && parts[0] == "accounts" && parts[2] == "cfd_tunnel" && parts[4] == "connections":
			tid := parts[3]
			switch r.Method {
			case http.MethodGet:
				var list []map[string]any
				for _, c := range f.connectors[tid] {
					list = append(list, map[string]any{"id": c, "conns": []any{map[string]any{"id": "conn-of-" + c, "colo_name": "sof01"}}})
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": list})
			case http.MethodDelete:
				client := r.URL.Query().Get("client_id")
				if client == "" {
					f.cfDeletes = append(f.cfDeletes, tid)
					delete(f.connectors, tid)
				} else {
					f.cfDeletes = append(f.cfDeletes, tid+"?client_id="+client)
					var keep []string
					for _, c := range f.connectors[tid] {
						if c != client {
							keep = append(keep, c)
						}
					}
					f.connectors[tid] = keep
				}
				fmt.Fprint(w, `{"success":true,"result":null}`)
			}
		default:
			w.WriteHeader(404)
		}
	})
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
	// afterApply runs after each successful apply.
	afterApply func()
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
		if h.afterApply != nil {
			h.afterApply()
		}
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

// fakeBox is one box as fleet-ops answers over SSH.
type fakeBox struct {
	status    string // the line fleet-ops status prints
	err       error  // every call fails with it
	tunnelErr error  // fleet-ops tunnel fails with it
	// connects: a pushed token brings a connector up on its tunnel.
	connects bool
	tokens   []string // tokens pushed, in order
	verbs    []string
}

// fakeSSH stands in for ssh to the boxes, keyed by tailnet address.
type fakeSSH struct {
	mu       sync.Mutex
	boxes    map[string]*fakeBox
	apis     *fakeFleetAPIs
	tunnelOf map[string]string // token -> tunnel id, filled by the test world
	n        int
	deadline []time.Duration // time left on each call's context
}

func (f *fakeSSH) run(ctx context.Context, host, verb, stdin string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if d, ok := ctx.Deadline(); ok {
		f.deadline = append(f.deadline, time.Until(d))
	}
	b, ok := f.boxes[host]
	if !ok {
		return "", fmt.Errorf("ssh: connect to host %s port 22: Connection timed out", host)
	}
	b.verbs = append(b.verbs, verb)
	if b.err != nil {
		return "", b.err
	}
	switch verb {
	case "run":
		return "{\"started\":true}\n", nil
	case "status":
		return b.status + "\n", nil
	case "tunnel":
		token := strings.TrimSpace(stdin)
		b.tokens = append(b.tokens, token)
		if b.tunnelErr != nil {
			return "", b.tunnelErr
		}
		if b.connects {
			f.n++
			tid := f.tunnelOf[token]
			f.apis.mu.Lock()
			f.apis.connectors[tid] = append(f.apis.connectors[tid], fmt.Sprintf("client-new-%d", f.n))
			f.apis.mu.Unlock()
		}
		return "{\"ok\":true}\n", nil
	}
	return "", fmt.Errorf("fleet-ops-ssh: refused %q", verb)
}

// fleetWorld is one test's fakes wired into a fleetEnv.
type fleetWorld struct {
	kv     *fleetFakeKV
	apis   *fakeFleetAPIs
	hl     *fakeHomelab
	ssh    *fakeSSH
	env    fleetEnv
	stdout *bytes.Buffer
	stderr *bytes.Buffer
	mu     sync.Mutex
	clock  time.Time
	sleeps int
	// public lists the status codes successive public checks of a hostname
	// answer; the last one repeats. A hostname not listed answers 200.
	public map[string][]int
	served []string
}

// tunnelTokens maps every tunnel token in Vault to its tunnel id, as
// Cloudflare would.
func (w *fleetWorld) learnTokens() {
	w.ssh.mu.Lock()
	defer w.ssh.mu.Unlock()
	for p, d := range w.kv.data {
		if !strings.HasPrefix(p, fleetVaultPrefix) || strings.HasPrefix(strings.TrimPrefix(p, fleetVaultPrefix), "_") {
			continue
		}
		for k, v := range d {
			if slot, ok := strings.CutPrefix(k, "tunnel_token_"); ok {
				w.ssh.tunnelOf[v] = d["tunnel_id_"+slot]
			}
		}
	}
}

var fleetTestNow = time.Date(2026, 12, 9, 12, 0, 0, 0, time.UTC)

func newFleetWorld(t *testing.T) *fleetWorld {
	kv := newFleetFakeKV()
	apis := newFakeFleetAPIs(t)
	kv.set(fleetVaultPrefix+"_boot", map[string]string{"FLEET_ADMIN_TOKEN": fakeBootToken, "BUNDLE_KEY": "SECRET-bundle-key"})
	kv.set(fleetVaultPrefix+"_provisioner", map[string]string{"headscale_api_key": fakeHSKey, "headscale_url": apis.srv.URL + "/hs"})
	kv.set(fleetVaultPrefix+"_admins", map[string]string{"ssh_keys": "ssh-ed25519 AAAA1 one\n\n  ssh-ed25519 AAAA2 two  \n"})
	hl := &fakeHomelab{t: t, kv: kv, vwItems: map[string]string{}}
	ssh := &fakeSSH{boxes: map[string]*fakeBox{}, apis: apis, tunnelOf: map[string]string{}}
	w := &fleetWorld{kv: kv, apis: apis, hl: hl, ssh: ssh, stdout: &bytes.Buffer{}, stderr: &bytes.Buffer{}, clock: fleetTestNow, public: map[string][]int{}}
	hl.afterApply = w.learnTokens
	w.env = fleetEnv{
		kv:         kv,
		client:     apis.srv.Client(),
		bootURL:    apis.srv.URL + "/boot",
		profileURL: apis.srv.URL + "/profiles/",
		cfURL:      apis.srv.URL + "/cf",
		cfOAuthURL: apis.srv.URL + "/oauth",
		homelab:    hl.run,
		ssh:        ssh.run,
		public: func(host string) (int, error) {
			w.mu.Lock()
			defer w.mu.Unlock()
			w.served = append(w.served, host)
			codes := w.public[host]
			if len(codes) == 0 {
				return 200, nil
			}
			code := codes[0]
			if len(codes) > 1 {
				w.public[host] = codes[1:]
			}
			return code, nil
		},
		now: func() time.Time {
			w.mu.Lock()
			defer w.mu.Unlock()
			return w.clock
		},
		sleep: func(d time.Duration) {
			w.mu.Lock()
			defer w.mu.Unlock()
			w.clock = w.clock.Add(d)
			w.sleeps++
		},
		stdout: w.stdout,
		stderr: w.stderr,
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
