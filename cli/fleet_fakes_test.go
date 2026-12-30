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
	"slices"
	"sort"
	"strconv"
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
	// beforePut runs inside PutCAS before the version check, so a test can
	// simulate another writer landing between our read and our write.
	beforePut func(path string)
	// failPut and failDestroy make a write fail when they return an error.
	failPut     func(path string, data map[string]string) error
	failDestroy func(path string) error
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
	if k.failPut != nil {
		if err := k.failPut(path, data); err != nil {
			return err
		}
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

func (k *fleetFakeKV) Destroy(path string) error {
	if k.failDestroy != nil {
		if err := k.failDestroy(path); err != nil {
			return err
		}
	}
	k.mu.Lock()
	defer k.mu.Unlock()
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

// fakeTunnelID is the Cloudflare id of a site's tunnel of one generation.
func fakeTunnelID(slug string, gen int) string {
	return fmt.Sprintf("%08x-0000-4000-8000-%012x", crc32.ChecksumIEEE([]byte(slug)), gen)
}

func fakeTunnelToken(slug string, t fleetTunnel) string {
	return fmt.Sprintf("SECRET-tunnel-%s-g%d-r%d", slug, t.Gen, t.Rotation)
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
		host := live.hostname(slug)
		d := map[string]string{
			"hostname":              host,
			"url":                   "https://" + host,
			"ha_admin_username":     "fleet-admin",
			"ha_admin_password":     "SECRET-hapw-" + slug,
			"ha_admin_totp":         "SECRET-hatotp-" + slug,
			"installer_username":    "installer",
			"installer_password":    "SECRET-instpw-" + slug,
			"installer_totp":        "SECRET-insttotp-" + slug,
			"console_username":      "fleet",
			"console_password":      "SECRET-conpw-" + slug,
			"console_password_hash": "SECRET-conhash-" + slug,
			"tunnel_id":             fakeTunnelID(slug, live.Gen),
			"tunnel_token":          fakeTunnelToken(slug, live),
			"site_repo_ssh":         "ssh://git@git.example.test/ha-fleet/site-" + slug + ".git",
			"deploy_key_private":    "SECRET-deploykey-" + slug,
			"backup_key":            "SECRET-backupkey-" + slug,
			"reset_token":           "SECRET-resettoken-" + slug,
			"store_username":        "site-" + slug + "-v1",
			"store_password":        "SECRET-storepw-" + slug,
		}
		for _, tn := range site.Tunnels {
			d[fmt.Sprintf("tunnel_id_%d", tn.Gen)] = fakeTunnelID(slug, tn.Gen)
			d[fmt.Sprintf("tunnel_token_%d", tn.Gen)] = fakeTunnelToken(slug, tn)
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
	CreatedAt   string   `json:"createdAt,omitempty"`
}

// boxNode is the node of a site's box at a tailnet address.
func boxNode(id, slug, ip string, online bool) fakeNode {
	return fakeNode{ID: id, Name: "fleet-" + slug, GivenName: "fleet-" + slug, Online: online,
		Tags: []string{"tag:fleet"}, IPAddresses: []string{ip, "fd7a:115c:a1e0::" + id},
		LastSeen: "2026-12-09T11:59:30.123456789Z", CreatedAt: "2026-12-09T11:00:00.123456789Z"}
}

// fakeCFZone is a Cloudflare zone, its status ("" reads as active) and the
// name of its http_ratelimit entrypoint ruleset ("" for none).
type fakeCFZone struct {
	name, account, status, ruleset string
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
	zonePages  int                       // GET /zones calls
	entries    map[string]map[string]any // serial -> listed entry
	puts       []map[string]any          // PUT bodies, in order
	deletes    []string                  // serials DELETEd
	keyReqs    []map[string]any          // POST /preauthkey bodies
	nodes      []fakeNode
	nodeDels   []string
	// failNodeDelete makes every node DELETE answer 500.
	failNodeDelete bool
	// Node renames as "<id> <name>"; failNodeRename makes each answer 500.
	nodeRenames    []string
	failNodeRename bool
	// Boot entry PATCH bodies; failPatch makes each answer 500.
	patches   []map[string]any
	failPatch bool
	// bootEvents are the "renamed" events of each serial, newest first,
	// as a PATCH that changes the slug records them.
	bootEvents map[string][]map[string]any
	// repoExists answers whether a Forgejo repo exists; forgejoDown makes
	// every Forgejo call answer 500.
	repoExists  func(owner, name string) bool
	forgejoDown bool
	forgejoGets []string
	// gh is GitHub and pm the push mirrors and last-export commits of the
	// Forgejo repos (fleet_mirror_test.go); both start healthy and empty.
	gh       *fakeGitHub
	pm       *fakeForgejoMirrors
	profiles map[string]bool
	srv      *httptest.Server
}

const (
	fakeBootToken    = "SECRET-boot-token"
	fakeHSKey        = "SECRET-hs-key"
	fakeForgejoToken = "SECRET-forgejo-token"
	fakeGitHubToken  = "SECRET-github-token"
)

func newFakeFleetAPIs(t *testing.T) *fakeFleetAPIs {
	f := &fakeFleetAPIs{
		entries:    map[string]map[string]any{},
		bootEvents: map[string][]map[string]any{},
		profiles:   map[string]bool{"wyse-5070": true, "sim-qemu": true},
		cfTokens:   map[string]bool{},
		cfZones:    map[string]fakeCFZone{},
		connectors: map[string][]string{},
		gh:         newFakeGitHub(),
		pm:         newFakeForgejoMirrors(),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/github/", f.serveGitHub)
	mux.HandleFunc("/cf/", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.cfCalls++
		if !f.cfTokens[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")] {
			w.WriteHeader(403)
			fmt.Fprint(w, `{"success":false,"errors":[{"code":9109,"message":"Unauthorized"}]}`)
			return
		}
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/cf/"), "/")
		switch {
		case len(parts) == 1 && parts[0] == "zones" && r.Method == http.MethodGet:
			// Every zone the token reaches, sorted by id, one page at a time.
			ids := make([]string, 0, len(f.cfZones))
			for id := range f.cfZones {
				ids = append(ids, id)
			}
			sort.Strings(ids)
			perPage, _ := strconv.Atoi(r.URL.Query().Get("per_page"))
			page, _ := strconv.Atoi(r.URL.Query().Get("page"))
			if perPage < 1 || perPage > 50 || page < 1 {
				w.WriteHeader(400)
				fmt.Fprint(w, `{"success":false,"errors":[{"code":1001,"message":"bad page"}]}`)
				return
			}
			f.zonePages++
			pages := (len(ids) + perPage - 1) / perPage
			list := []map[string]any{}
			for i := (page - 1) * perPage; i < len(ids) && i < page*perPage; i++ {
				z := f.cfZones[ids[i]]
				status := z.status
				if status == "" {
					status = "active"
				}
				list = append(list, map[string]any{"id": ids[i], "name": z.name, "status": status,
					"account": map[string]any{"id": z.account, "name": "x"}})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "result": list,
				"result_info": map[string]any{"page": page, "per_page": perPage, "total_pages": pages, "count": len(list), "total_count": len(ids)}})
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
		if s, ok := strings.CutSuffix(serial, "/events"); ok && r.Method == http.MethodGet {
			list := f.bootEvents[s]
			if list == nil {
				list = []map[string]any{}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"events": list})
			return
		}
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
		case http.MethodPatch:
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				w.WriteHeader(400)
				return
			}
			f.patches = append(f.patches, body)
			if f.failPatch {
				w.WriteHeader(500)
				return
			}
			e, ok := f.entries[serial]
			if !ok {
				w.WriteHeader(404)
				fmt.Fprint(w, `{"error":"not found"}`)
				return
			}
			if e["slug"] != body["slug"] {
				ev := map[string]any{"serial": serial, "slug": body["slug"], "kind": "renamed",
					"detail": fmt.Sprintf("%v -> %v", e["slug"], body["slug"])}
				f.bootEvents[serial] = append([]map[string]any{ev}, f.bootEvents[serial]...)
			}
			e["slug"] = body["slug"]
			// The real route answers the entry as GET shows it.
			_ = json.NewEncoder(w).Encode(map[string]any{"entry": e})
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
		if r.Header.Get("Authorization") != "Bearer "+fakeHSKey {
			w.WriteHeader(401)
			return
		}
		id := strings.TrimPrefix(r.URL.Path, "/hs/api/v1/node/")
		f.mu.Lock()
		defer f.mu.Unlock()
		if nid, name, ok := strings.Cut(id, "/rename/"); ok && r.Method == http.MethodPost {
			f.nodeRenames = append(f.nodeRenames, nid+" "+name)
			if f.failNodeRename {
				w.WriteHeader(500)
				return
			}
			for i, n := range f.nodes {
				if n.ID == nid {
					f.nodes[i].GivenName = name
					_ = json.NewEncoder(w).Encode(map[string]any{"node": f.nodes[i]})
					return
				}
			}
			w.WriteHeader(404)
			return
		}
		if r.Method != http.MethodDelete {
			w.WriteHeader(405)
			return
		}
		if f.failNodeDelete {
			w.WriteHeader(500)
			return
		}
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
	mux.HandleFunc("/forgejo/api/v1/repos/", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+fakeForgejoToken {
			w.WriteHeader(401)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		path := strings.TrimPrefix(r.URL.Path, "/forgejo/api/v1/repos/")
		parts := strings.SplitN(path, "/", 3)
		if len(parts) == 3 && (strings.HasPrefix(parts[2], "push_mirrors") || parts[2] == "commits") {
			f.servePushMirrors(w, r, parts[0], parts[1], parts[2])
			return
		}
		if r.Method != http.MethodGet {
			w.WriteHeader(401)
			return
		}
		f.forgejoGets = append(f.forgejoGets, path)
		owner, name, _ := strings.Cut(path, "/")
		switch {
		case f.forgejoDown:
			w.WriteHeader(500)
		case f.repoExists != nil && f.repoExists(owner, name):
			_ = json.NewEncoder(w).Encode(map[string]any{"name": name, "full_name": owner + "/" + name, "private": true})
		default:
			w.WriteHeader(404)
			fmt.Fprint(w, `{"message":"not found"}`)
		}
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
	// state is the stack's Terraform state addresses, as each apply leaves
	// them; destroyed lists the managed addresses an apply destroyed.
	state     []string
	destroyed []string
	// stateErr makes every state mv and rm fail.
	stateErr error
}

// fakeStateFor is the state addresses stacks/ha-fleet keeps for sites.
func fakeStateFor(sites map[string]fleetSite) []string {
	out := []string{"forgejo_organization.ha_fleet", "forgejo_repository.fleet", "module.sites.data.external.field"}
	zones := map[string]bool{}
	for slug, site := range sites {
		for _, r := range []string{"forgejo_repository.site", "gitea_repository_file.site_settings", "tls_private_key.deploy",
			"forgejo_deploy_key.site", "random_password.admin", "random_password.admin_totp", "random_password.installer",
			"random_password.installer_totp", "random_password.console", "vault_kv_secret_v2.site", "vault_kv_secret_v2.login"} {
			out = append(out, r+`["`+slug+`"]`)
		}
		for _, tn := range site.Tunnels {
			key := fmt.Sprintf("%s/%d", slug, tn.Gen)
			for _, r := range []string{"random_bytes.tunnel_secret", "cloudflare_zero_trust_tunnel_cloudflared.site",
				"cloudflare_zero_trust_tunnel_cloudflared_config.site", "cloudflare_dns_record.site",
				"data.cloudflare_zero_trust_tunnel_cloudflared_token.site"} {
				out = append(out, r+`["`+key+`"]`)
			}
			zones[tn.ZoneID] = true
		}
	}
	for z := range zones {
		out = append(out, `cloudflare_ruleset.login_ratelimit["`+z+`"]`)
	}
	sort.Strings(out)
	return out
}

// stateCall is `homelab tf state ha-fleet list|mv|rm ...` on the fake state.
func (h *fakeHomelab) stateCall(args []string) (string, error) {
	switch {
	case len(args) == 1 && args[0] == "list":
		return strings.Join(h.state, "\n"), nil
	case h.stateErr != nil:
		return "", h.stateErr
	case len(args) == 3 && args[0] == "mv":
		if !contains(h.state, args[1]) || contains(h.state, args[2]) {
			return "", fmt.Errorf("state mv %s %s: no source, or the target exists", args[1], args[2])
		}
		for i, a := range h.state {
			if a == args[1] {
				h.state[i] = args[2]
			}
		}
		return "", nil
	case len(args) == 2 && args[0] == "rm":
		if !contains(h.state, args[1]) {
			return "", fmt.Errorf("state rm %s: no such address", args[1])
		}
		h.state = slices.DeleteFunc(h.state, func(a string) bool { return a == args[1] })
		return "", nil
	}
	return "", fmt.Errorf("unexpected state call %v", args)
}

// applyState is what an apply does to the state: it makes what the sites
// need and destroys the rest, as the plan would. The stack's precondition
// fails the plan while a site is being renamed.
func (h *fakeHomelab) applyState() error {
	sites := h.kv.sites(h.t)
	if err := fleetRenameBlock(sites); err != nil {
		return fmt.Errorf("Error: Resource precondition failed: %w", err)
	}
	want := fakeStateFor(sites)
	for _, a := range h.state {
		if !contains(want, a) && !strings.HasPrefix(a, "data.") {
			h.destroyed = append(h.destroyed, a)
		}
	}
	h.state = want
	return nil
}

func (h *fakeHomelab) run(capture bool, args ...string) (string, error) {
	h.calls = append(h.calls, args)
	switch {
	case len(args) >= 4 && args[0] == "tf" && args[1] == "state" && args[2] == fleetStack:
		return h.stateCall(args[3:])
	case len(args) >= 2 && (args[0] == "claim" || args[0] == "release"):
		return "", nil
	case len(args) >= 3 && args[0] == "tf" && args[1] == "apply":
		if err := h.applyState(); err != nil {
			return "", err
		}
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
	// resetOut is the line fleet-ops reset prints ("" for {"started":true};
	// "refused" is a Box on a Release before the verb), and resetStdin what
	// each reset call read.
	resetOut   string
	resetStdin []string
	// history answers `fleet-ops history` with the cursor read from stdin
	// ("" for none). Nil is a Box on a Release before that verb: its
	// fleet-ops-ssh refuses it.
	history func(cursor string) (string, error)
	// renames are the inputs of `fleet-ops rename`; renameErr fails it.
	// noRename is a Box on a Release before that verb.
	renames   []fleetRenameInput
	renameErr error
	noRename  bool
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
	case "history":
		if b.history == nil {
			return "", fmt.Errorf("fleet-ops history on %s: exit status 2: fleet-ops-ssh: this key runs only 'sudo -n /usr/local/sbin/fleet-ops run|status|tunnel'", host)
		}
		out, err := b.history(strings.TrimSuffix(stdin, "\n"))
		return out + "\n", err
	case "rename":
		if b.noRename {
			return "", fmt.Errorf("fleet-ops rename on %s: exit status 2: fleet-ops-ssh: this key runs only 'sudo -n /usr/local/sbin/fleet-ops run|status|tunnel|history [cursor]'", host)
		}
		var in fleetRenameInput
		if err := json.Unmarshal([]byte(stdin), &in); err != nil {
			return "", fmt.Errorf("fleet-ops rename: stdin is not one JSON object")
		}
		if !fleetSlugRe().MatchString(in.Slug) {
			return "", fmt.Errorf("fleet-ops rename on %s: exit status 1: fleet-ops: rename: slug must be 2 to 31 of a-z, 0-9 and -, starting with a letter or digit; nothing changed", host)
		}
		b.renames = append(b.renames, in)
		if b.renameErr != nil {
			return "", b.renameErr
		}
		// tailscale set --hostname: Headscale learns the new host name.
		f.apis.mu.Lock()
		for i, n := range f.apis.nodes {
			if contains(n.IPAddresses, host) {
				f.apis.nodes[i].Name = "fleet-" + in.Slug
			}
		}
		f.apis.mu.Unlock()
		return fmt.Sprintf("{\"slug\": %q}\n", in.Slug), nil
	case "reset":
		if b.resetOut == "refused" {
			return "", fmt.Errorf("fleet-ops reset on %s: exit status 2: fleet-ops-ssh: this key runs only 'sudo -n /usr/local/sbin/fleet-ops run|status|tunnel|history'", host)
		}
		b.resetStdin = append(b.resetStdin, stdin)
		if b.resetOut == "" {
			return "{\"started\":true}\n", nil
		}
		return b.resetOut + "\n", nil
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
			if gen, ok := strings.CutPrefix(k, "tunnel_token_"); ok {
				w.ssh.tunnelOf[v] = d["tunnel_id_"+gen]
			}
		}
	}
}

var fleetTestNow = time.Date(2026, 12, 9, 12, 0, 0, 0, time.UTC)

// The fleet's Cloudflare token sees three zones: example.test, the default
// with host prefix fleet-, client.test in a client's account, and
// pending.test, still waiting for its nameservers.
const (
	cfSeedToken = "SECRET-cf-seed-0123456789abcdef"
	zoneP       = "ffffffffffffffffffffffffffffffff"
)

var (
	acctA, zoneA = strings.Repeat("a", 32), strings.Repeat("1", 32)
	acctC, zoneC = strings.Repeat("d", 32), strings.Repeat("c", 32)
	placeA       = fleetPlace{Domain: "example.test", HostPrefix: "fleet-", AccountID: acctA, ZoneID: zoneA}
	placeC       = fleetPlace{Domain: "client.test", HostPrefix: "", AccountID: acctC, ZoneID: zoneC}
)

func newFleetWorld(t *testing.T) *fleetWorld {
	kv := newFleetFakeKV()
	apis := newFakeFleetAPIs(t)
	kv.set(fleetVaultPrefix+"_boot", map[string]string{"FLEET_ADMIN_TOKEN": fakeBootToken, "BUNDLE_KEY": "SECRET-bundle-key"})
	kv.set(fleetVaultPrefix+"_provisioner", map[string]string{"headscale_api_key": fakeHSKey, "headscale_url": apis.srv.URL + "/hs"})
	kv.set(fleetVaultPrefix+"_admins", map[string]string{"ssh_keys": "ssh-ed25519 AAAA1 one\n\n  ssh-ed25519 AAAA2 two  \n"})
	hl := &fakeHomelab{t: t, kv: kv, vwItems: map[string]string{}}
	ssh := &fakeSSH{boxes: map[string]*fakeBox{}, apis: apis, tunnelOf: map[string]string{}}
	w := &fleetWorld{kv: kv, apis: apis, hl: hl, ssh: ssh, stdout: &bytes.Buffer{}, stderr: &bytes.Buffer{}, clock: fleetTestNow, public: map[string][]int{}}
	// The stack's apply renames a Site's Forgejo repo with its push
	// mirrors, and destroys a removed Site's repo with them.
	hl.afterApply = func() {
		w.learnTokens()
		apis.followApply(kv.sites(t))
	}
	kv.set(fleetBackupsPath, map[string]string{"url": "https://backups.example.test", "master": "SECRET-master", "admin_password": "SECRET-storeadmin"})
	kv.set(fleetCFSeedPath, map[string]string{"api_token": cfSeedToken})
	apis.cfTokens[cfSeedToken] = true
	apis.cfZones[zoneA] = fakeCFZone{name: "example.test", account: acctA}
	apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC}
	apis.cfZones[zoneP] = fakeCFZone{name: "pending.test", account: acctC, status: "pending"}
	kv.set(fleetDefaultPath, placeA.data())
	kv.set(fleetForgejoPath, map[string]string{"forgejo_token": fakeForgejoToken})
	kv.set(fleetGitHubPath, map[string]string{"token": fakeGitHubToken})
	// A site's repo exists while the last apply left its secret, as the
	// stack makes both.
	apis.repoExists = func(owner, name string) bool {
		slug, ok := strings.CutPrefix(name, "site-")
		if owner != "ha-fleet" || !ok {
			return false
		}
		kv.mu.Lock()
		defer kv.mu.Unlock()
		_, found := kv.data[fleetVaultPrefix+slug]
		return found
	}
	w.env = fleetEnv{
		kv:         kv,
		client:     apis.srv.Client(),
		bootURL:    apis.srv.URL + "/boot",
		profileURL: apis.srv.URL + "/profiles/",
		cfURL:      apis.srv.URL + "/cf",
		forgejoURL: apis.srv.URL + "/forgejo",
		githubURL:  apis.srv.URL + "/github",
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

// fakeTunnelsJSON is a site's tunnel list with one tunnel at the default.
var fakeTunnelsJSON = `[{"gen":1,"rotation":0,"domain":"example.test","host_prefix":"fleet-","account_id":"` + strings.Repeat("a", 32) + `","zone_id":"` + strings.Repeat("1", 32) + `"}]`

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
