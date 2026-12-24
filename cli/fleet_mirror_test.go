package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"reflect"
	"strings"
	"testing"
)

// ---- fakes: GitHub and Forgejo's push mirrors ----------------------------------

type fakeGHRepo struct {
	Private  bool
	Archived bool
}

// fakeGitHub is the fleet's GitHub account: its repos by name, the old
// names of renamed repos (GitHub answers them with a redirect), and every
// write, as "METHOD path body".
type fakeGitHub struct {
	down   bool
	repos  map[string]*fakeGHRepo
	moved  map[string]string
	writes []string
	calls  int
}

func newFakeGitHub() *fakeGitHub {
	return &fakeGitHub{repos: map[string]*fakeGHRepo{}, moved: map[string]string{}}
}

func (f *fakeFleetAPIs) serveGitHub(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	g := f.gh
	g.calls++
	if g.down {
		w.WriteHeader(503)
		fmt.Fprint(w, `{"message":"Service Unavailable"}`)
		return
	}
	if r.Header.Get("Authorization") != "Bearer "+fakeGitHubToken {
		w.WriteHeader(401)
		fmt.Fprint(w, `{"message":"Bad credentials"}`)
		return
	}
	path := strings.TrimPrefix(r.URL.Path, "/github")
	var body map[string]any
	if r.Method != http.MethodGet {
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			w.WriteHeader(400)
			return
		}
		raw, _ := json.Marshal(body)
		g.writes = append(g.writes, r.Method+" "+path+" "+string(raw))
	}
	answer := func(name string) {
		repo := g.repos[name]
		_ = json.NewEncoder(w).Encode(map[string]any{"name": name, "full_name": fleetGitHubOwner + "/" + name,
			"private": repo.Private, "archived": repo.Archived})
	}
	if path == "/user/repos" && r.Method == http.MethodPost {
		name, _ := body["name"].(string)
		if _, taken := g.repos[name]; taken {
			w.WriteHeader(422)
			fmt.Fprint(w, `{"message":"Repository creation failed.","errors":[{"message":"name already exists on this account"}]}`)
			return
		}
		g.repos[name] = &fakeGHRepo{Private: body["private"] == true}
		delete(g.moved, name)
		w.WriteHeader(201)
		answer(name)
		return
	}
	name, ok := strings.CutPrefix(path, "/repos/"+fleetGitHubOwner+"/")
	if !ok || strings.Contains(name, "/") {
		w.WriteHeader(404)
		fmt.Fprint(w, `{"message":"Not Found"}`)
		return
	}
	repo, ok := g.repos[name]
	if !ok {
		if to, moved := g.moved[name]; moved {
			w.Header().Set("Location", f.srv.URL+"/github/repos/"+fleetGitHubOwner+"/"+to)
			w.WriteHeader(301)
			fmt.Fprint(w, `{"message":"Moved Permanently"}`)
			return
		}
		w.WriteHeader(404)
		fmt.Fprint(w, `{"message":"Not Found"}`)
		return
	}
	switch r.Method {
	case http.MethodGet:
		answer(name)
	case http.MethodPatch:
		if repo.Archived && body["archived"] != false {
			w.WriteHeader(403)
			fmt.Fprint(w, `{"message":"Repository was archived so is read-only."}`)
			return
		}
		if v, ok := body["private"].(bool); ok {
			repo.Private = v
		}
		if v, ok := body["archived"].(bool); ok {
			repo.Archived = v
		}
		if to, ok := body["name"].(string); ok && to != name {
			if _, taken := g.repos[to]; taken {
				w.WriteHeader(422)
				fmt.Fprint(w, `{"message":"name already exists on this account"}`)
				return
			}
			g.repos[to] = repo
			delete(g.repos, name)
			g.moved[name] = to
			name = to
		}
		answer(name)
	default:
		w.WriteHeader(405)
	}
}

// fakePushMirror is one Forgejo push mirror; the remote login is not
// answered back, as in Forgejo.
type fakePushMirror struct {
	RemoteName     string  `json:"remote_name"`
	RemoteAddress  string  `json:"remote_address"`
	Interval       string  `json:"interval"`
	SyncOnCommit   bool    `json:"sync_on_commit"`
	LastUpdate     *string `json:"last_update"`
	LastError      string  `json:"last_error"`
	RemoteUsername string  `json:"-"`
	RemotePassword string  `json:"-"`
}

// fakeForgejoMirrors are the push mirrors of each Forgejo repo, the newest
// last-export commit of each Site repo, the repos whose push mirrors
// ha-fleet-bot may not read (404, as viktor/fleet-boot before forgejo-acl
// gives it admin), and every write, as "METHOD repo/path".
type fakeForgejoMirrors struct {
	byRepo  map[string][]*fakePushMirror
	exports map[string]string
	hidden  map[string]bool
	writes  []string
	syncs   []string
	n       int
}

func newFakeForgejoMirrors() *fakeForgejoMirrors {
	return &fakeForgejoMirrors{byRepo: map[string][]*fakePushMirror{}, exports: map[string]string{}, hidden: map[string]bool{}}
}

const fakeSyncTime = "2026-12-09T12:00:00Z"

// forgejoRepo reports whether the Forgejo repo exists: the playbook and
// boot server repos always, a Site repo while its secret does.
func (f *fakeFleetAPIs) forgejoRepo(owner, name string) bool {
	return (owner == "ha-fleet" && name == "fleet") || (owner == "viktor" && name == "fleet-boot") ||
		(f.repoExists != nil && f.repoExists(owner, name))
}

// pushTo is one push of a mirror: it works when its address names a GitHub
// copy that takes pushes and its login is the fleet's token.
func (f *fakeFleetAPIs) pushTo(m *fakePushMirror) {
	at := fakeSyncTime
	m.LastUpdate = &at
	name := strings.TrimSuffix(strings.TrimPrefix(m.RemoteAddress, "https://github.com/"+fleetGitHubOwner+"/"), ".git")
	if to, moved := f.gh.moved[name]; moved {
		name = to
	}
	repo, ok := f.gh.repos[name]
	switch {
	case f.gh.down || m.RemotePassword != fakeGitHubToken:
		m.LastError = "push to github failed: authentication required"
	case !ok:
		m.LastError = "push to github failed: repository not found"
	case repo.Archived:
		m.LastError = "push to github failed: the repository is archived"
	default:
		m.LastError = ""
	}
}

func (f *fakeFleetAPIs) servePushMirrors(w http.ResponseWriter, r *http.Request, owner, name, rest string) {
	repo := owner + "/" + name
	pm := f.pm
	if f.forgejoDown {
		w.WriteHeader(500)
		return
	}
	if pm.hidden[repo] || !f.forgejoRepo(owner, name) {
		w.WriteHeader(404)
		fmt.Fprint(w, `{"errors":null,"message":"The target couldn't be found.","url":"https://forgejo.example.test/api/swagger"}`)
		return
	}
	if r.Method != http.MethodGet {
		pm.writes = append(pm.writes, r.Method+" "+repo+"/"+rest)
	}
	switch {
	case rest == "commits" && r.Method == http.MethodGet:
		q := r.URL.Query()
		if q.Get("path") != "last-export" || q.Get("limit") != "1" {
			w.WriteHeader(400)
			return
		}
		date, ok := pm.exports[repo]
		if !ok {
			w.WriteHeader(404)
			fmt.Fprint(w, `{"errors":null,"message":"FileCommitsCount","url":"https://forgejo.example.test/api/swagger"}`)
			return
		}
		_ = json.NewEncoder(w).Encode([]any{map[string]any{"sha": "0123abc",
			"commit": map[string]any{"message": "Home Assistant config", "committer": map[string]any{"name": "fleet", "date": date}}}})
	case rest == "push_mirrors" && r.Method == http.MethodGet:
		list := pm.byRepo[repo]
		if list == nil {
			list = []*fakePushMirror{}
		}
		_ = json.NewEncoder(w).Encode(list)
	case rest == "push_mirrors" && r.Method == http.MethodPost:
		var body struct {
			RemoteAddress  string `json:"remote_address"`
			RemoteUsername string `json:"remote_username"`
			RemotePassword string `json:"remote_password"`
			Interval       string `json:"interval"`
			SyncOnCommit   bool   `json:"sync_on_commit"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			w.WriteHeader(400)
			return
		}
		pm.n++
		m := &fakePushMirror{RemoteName: fmt.Sprintf("remote_mirror_%d", pm.n), RemoteAddress: body.RemoteAddress,
			Interval: body.Interval, SyncOnCommit: body.SyncOnCommit, RemoteUsername: body.RemoteUsername, RemotePassword: body.RemotePassword}
		pm.byRepo[repo] = append(pm.byRepo[repo], m)
		_ = json.NewEncoder(w).Encode(m)
	case strings.HasPrefix(rest, "push_mirrors/") && r.Method == http.MethodDelete:
		remote := strings.TrimPrefix(rest, "push_mirrors/")
		var keep []*fakePushMirror
		for _, m := range pm.byRepo[repo] {
			if m.RemoteName != remote {
				keep = append(keep, m)
			}
		}
		if len(keep) == len(pm.byRepo[repo]) {
			w.WriteHeader(404)
			return
		}
		pm.byRepo[repo] = keep
		w.WriteHeader(204)
	case rest == "push_mirrors-sync" && r.Method == http.MethodPost:
		pm.syncs = append(pm.syncs, repo)
		for _, m := range pm.byRepo[repo] {
			f.pushTo(m)
		}
	default:
		w.WriteHeader(405)
	}
}

// followApply is what the stack's apply does to the push mirrors: a renamed
// Site's repo keeps its own, and a removed Site's repo goes with its own.
func (f *fakeFleetAPIs) followApply(sites map[string]fleetSite) {
	f.mu.Lock()
	defer f.mu.Unlock()
	pm := f.pm
	for slug, s := range sites {
		if s.RenamedFrom == "" {
			continue
		}
		from, to := "ha-fleet/site-"+s.RenamedFrom, "ha-fleet/site-"+slug
		if len(pm.byRepo[to]) == 0 && len(pm.byRepo[from]) > 0 {
			pm.byRepo[to] = pm.byRepo[from]
			delete(pm.byRepo, from)
		}
	}
	for repo := range pm.byRepo {
		if slug, ok := strings.CutPrefix(repo, "ha-fleet/site-"); ok {
			if _, listed := sites[slug]; !listed {
				delete(pm.byRepo, repo)
			}
		}
	}
}

// mirrorWorld is a fleet whose Sites were made without fleet add, so no
// repo has a GitHub copy yet.
func mirrorWorld(t *testing.T, slugs ...string) *fleetWorld {
	t.Helper()
	w := newFleetWorld(t)
	sites := map[string]fleetSite{}
	for i, s := range slugs {
		sites[s] = fleetSite{Serial: fmt.Sprintf("SIM%04d", i+1), Profile: "sim-qemu", Timezone: fleetDefaultTimezone,
			Tunnels: []fleetTunnel{tunnelAt(1, placeA)}}
	}
	raw, err := json.Marshal(sites)
	if err != nil {
		t.Fatal(err)
	}
	w.kv.set(fleetSitesPath, map[string]string{"sites": string(raw)})
	w.kv.fakeApply(t)
	return w
}

// fleetMirrorOf is the one push mirror of repo that names the GitHub copy
// of the same name.
func fleetMirrorOf(t *testing.T, w *fleetWorld, repo string) *fakePushMirror {
	t.Helper()
	_, name, _ := strings.Cut(repo, "/")
	var found []*fakePushMirror
	for _, m := range w.apis.pm.byRepo[repo] {
		if m.RemoteAddress == "https://github.com/ViktorBarzin/"+name+".git" {
			found = append(found, m)
		}
	}
	if len(found) != 1 {
		t.Fatalf("%s has %d push mirrors to its GitHub copy, want 1", repo, len(found))
	}
	return found[0]
}

func (w *fleetWorld) mirrorWrites() int {
	return len(w.apis.gh.writes) + len(w.apis.pm.writes)
}

// ---- fleet mirror ------------------------------------------------------------------

func TestParseFleetMirrorArgs(t *testing.T) {
	for _, c := range []struct {
		args []string
		want fleetMirrorOpts
	}{
		{[]string{"sim1"}, fleetMirrorOpts{Slug: "sim1"}},
		{[]string{"--all"}, fleetMirrorOpts{All: true}},
		{[]string{"--all", "--check", "--json"}, fleetMirrorOpts{All: true, Check: true, JSON: true}},
		{[]string{"-check", "sim1"}, fleetMirrorOpts{Slug: "sim1", Check: true}},
	} {
		got, err := parseFleetMirrorArgs(c.args)
		if err != nil || got != c.want {
			t.Errorf("%v: %+v, %v; want %+v", c.args, got, err, c.want)
		}
	}
	for _, args := range [][]string{{}, {"sim1", "--all"}, {"sim1", "sim2"}, {"--all", "--json"}, {"sim1", "--token=x"},
		{"--all=yes"}, {"Bad_Slug"}} {
		if got, err := parseFleetMirrorArgs(args); err == nil {
			t.Errorf("%v parsed as %+v", args, got)
		}
	}
}

func TestFleetMirrorAllMakesEveryCopyAndASecondRunChangesNothing(t *testing.T) {
	// mirror.fleet-repos, mirror.private, mirror.own-token, mirror.repair
	w := mirrorWorld(t, "sim2", "sim1")
	if err := fleetMirror(w.env, fleetMirrorOpts{All: true}); err != nil {
		t.Fatalf("mirror --all: %v\nstdout:\n%s", err, w.stdout)
	}
	repos := []string{"ha-fleet/fleet", "viktor/fleet-boot", "ha-fleet/site-sim1", "ha-fleet/site-sim2"}
	for _, repo := range repos {
		_, name, _ := strings.Cut(repo, "/")
		if gh := w.apis.gh.repos[name]; gh == nil || !gh.Private || gh.Archived {
			t.Errorf("GitHub copy of %s = %+v, want private", repo, gh)
		}
		m := fleetMirrorOf(t, w, repo)
		if m.RemoteUsername != "ViktorBarzin" || m.RemotePassword != fakeGitHubToken || m.Interval != "8h0m0s" || !m.SyncOnCommit {
			t.Errorf("push mirror of %s = %+v", repo, m)
		}
		if m.LastUpdate == nil || m.LastError != "" {
			t.Errorf("push mirror of %s was not synced: %+v", repo, m)
		}
		if !strings.Contains(w.stdout.String(), repo+": mirror: ok\n") {
			t.Errorf("stdout lacks %q:\n%s", repo+": mirror: ok", w.stdout)
		}
	}
	// One block per repo, in the order of --all.
	var order []string
	for _, line := range strings.Split(strings.TrimSpace(w.stdout.String()), "\n") {
		if repo, ok := strings.CutSuffix(line, ": mirror: ok"); ok {
			order = append(order, repo)
		}
	}
	if !reflect.DeepEqual(order, repos) {
		t.Errorf("repo order = %v, want %v", order, repos)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())

	writes := w.mirrorWrites()
	w.stdout.Reset()
	if err := fleetMirror(w.env, fleetMirrorOpts{All: true}); err != nil {
		t.Fatalf("second mirror --all: %v\nstdout:\n%s", err, w.stdout)
	}
	if w.mirrorWrites() != writes {
		t.Errorf("the second run wrote: GitHub %v, Forgejo %v", w.apis.gh.writes, w.apis.pm.writes)
	}
	if got := strings.Count(w.stdout.String(), ": mirror: ok, nothing changed\n"); got != len(repos) {
		t.Errorf("%d repos say nothing changed, want %d:\n%s", got, len(repos), w.stdout)
	}
}

func TestFleetMirrorLeavesACopyThatIsInPlace(t *testing.T) {
	// mirror.repair: the state the live Site's copy was made in by hand.
	for _, lastUpdate := range []*string{nil, strPtr("2026-12-24T12:55:34Z")} {
		w := mirrorWorld(t, "sim1")
		w.apis.gh.repos["site-sim1"] = &fakeGHRepo{Private: true}
		w.apis.pm.byRepo["ha-fleet/site-sim1"] = []*fakePushMirror{{RemoteName: "remote_mirror_hand",
			RemoteAddress: "https://github.com/ViktorBarzin/site-sim1.git", Interval: "8h0m0s", SyncOnCommit: true, LastUpdate: lastUpdate}}
		if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"}); err != nil {
			t.Fatalf("mirror sim1: %v\nstdout:\n%s", err, w.stdout)
		}
		if w.mirrorWrites() != 0 || len(w.apis.pm.syncs) != 0 {
			t.Errorf("a copy in place was changed: GitHub %v, Forgejo %v, syncs %v", w.apis.gh.writes, w.apis.pm.writes, w.apis.pm.syncs)
		}
		if !strings.HasSuffix(w.stdout.String(), "ha-fleet/site-sim1: mirror: ok, nothing changed\n") {
			t.Errorf("stdout:\n%s", w.stdout)
		}
	}
}

func TestFleetMirrorMakesAPublicCopyPrivate(t *testing.T) {
	// mirror.private
	w := mirrorWorld(t, "sim1")
	w.apis.gh.repos["site-sim1"] = &fakeGHRepo{Private: false}
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"}); err != nil {
		t.Fatalf("mirror sim1: %v", err)
	}
	if !w.apis.gh.repos["site-sim1"].Private {
		t.Error("the copy is still public")
	}
	if !contains(w.apis.gh.writes, `PATCH /repos/ViktorBarzin/site-sim1 {"private":true}`) {
		t.Errorf("GitHub writes = %v", w.apis.gh.writes)
	}
}

func TestFleetMirrorReplacesABrokenPushMirror(t *testing.T) {
	// mirror.repair: a push mirror whose last push failed, one that names
	// another copy of the fleet's account, and one elsewhere that is kept.
	w := mirrorWorld(t, "sim1")
	w.apis.gh.repos["site-sim1"] = &fakeGHRepo{Private: true}
	w.apis.gh.repos["site-zzz"] = &fakeGHRepo{Private: true}
	at := "2026-12-20T00:00:00Z"
	elsewhere := &fakePushMirror{RemoteName: "remote_mirror_other", RemoteAddress: "https://codeberg.example.test/x/site-sim1.git"}
	w.apis.pm.byRepo["ha-fleet/site-sim1"] = []*fakePushMirror{
		{RemoteName: "remote_mirror_old", RemoteAddress: "https://github.com/ViktorBarzin/site-sim1.git", LastUpdate: &at,
			LastError: "push to github failed: authentication required", RemotePassword: "SECRET-revoked"},
		{RemoteName: "remote_mirror_stale", RemoteAddress: "https://github.com/ViktorBarzin/site-zzz.git"},
		elsewhere,
	}
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"}); err != nil {
		t.Fatalf("mirror sim1: %v\nstdout:\n%s", err, w.stdout)
	}
	m := fleetMirrorOf(t, w, "ha-fleet/site-sim1")
	if m.RemoteName == "remote_mirror_old" || m.LastError != "" || m.RemotePassword != fakeGitHubToken {
		t.Errorf("the broken push mirror was not replaced: %+v", m)
	}
	got := w.apis.pm.byRepo["ha-fleet/site-sim1"]
	if len(got) != 2 || !slicesContainsPtr(got, elsewhere) {
		t.Errorf("push mirrors = %+v, want the new one and the one elsewhere", got)
	}
	want := []string{"DELETE ha-fleet/site-sim1/push_mirrors/remote_mirror_old", "DELETE ha-fleet/site-sim1/push_mirrors/remote_mirror_stale",
		"POST ha-fleet/site-sim1/push_mirrors", "POST ha-fleet/site-sim1/push_mirrors-sync"}
	if !reflect.DeepEqual(w.apis.pm.writes, want) {
		t.Errorf("Forgejo writes\n got %v\nwant %v", w.apis.pm.writes, want)
	}
	if len(w.apis.gh.writes) != 0 {
		t.Errorf("GitHub writes = %v; site-zzz is not the copy's old name while site-sim1 exists", w.apis.gh.writes)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func slicesContainsPtr(list []*fakePushMirror, want *fakePushMirror) bool {
	for _, m := range list {
		if m == want {
			return true
		}
	}
	return false
}

func TestFleetMirrorLeavesAnArchivedCopyArchived(t *testing.T) {
	// mirror.kept-on-remove: an archived copy keeps a removed Site's config,
	// and a push with --mirror would overwrite it.
	w := mirrorWorld(t, "sim1")
	w.apis.gh.repos["site-sim1"] = &fakeGHRepo{Private: true, Archived: true}
	err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"})
	if err == nil {
		t.Fatal("an archived copy counted as in place")
	}
	if !strings.Contains(w.stdout.String(), "ha-fleet/site-sim1: mirror: missing (") || !strings.Contains(w.stdout.String(), "archived") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	if w.mirrorWrites() != 0 || !w.apis.gh.repos["site-sim1"].Archived {
		t.Errorf("the archived copy was touched: GitHub %v, Forgejo %v", w.apis.gh.writes, w.apis.pm.writes)
	}
}

func TestFleetMirrorAllCarriesOnPastARepoItCannotRead(t *testing.T) {
	// mirror.fleet-repos: ha-fleet-bot cannot read fleet-boot's push mirrors
	// until forgejo-acl makes it an admin there.
	w := mirrorWorld(t, "sim1")
	w.apis.pm.hidden["viktor/fleet-boot"] = true
	err := fleetMirror(w.env, fleetMirrorOpts{All: true})
	if err == nil || !strings.Contains(err.Error(), "1 of 3") {
		t.Fatalf("err = %v, want 1 of 3 copies missing", err)
	}
	out := w.stdout.String()
	if !strings.Contains(out, "viktor/fleet-boot: mirror: missing (") || !strings.Contains(out, "couldn't be found") {
		t.Errorf("stdout:\n%s", out)
	}
	if w.apis.gh.repos["fleet-boot"] != nil {
		t.Error("made a GitHub copy no push mirror can fill")
	}
	for _, repo := range []string{"ha-fleet/fleet", "ha-fleet/site-sim1"} {
		if !strings.Contains(out, repo+": mirror: ok\n") {
			t.Errorf("stdout lacks %s: mirror: ok:\n%s", repo, out)
		}
	}
}

func TestFleetMirrorNeedsTheFleetsOwnToken(t *testing.T) {
	// mirror.own-token: no token in Vault, no GitHub call with another.
	w := mirrorWorld(t, "sim1")
	delete(w.kv.data, fleetGitHubPath)
	err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"})
	if err == nil || !strings.Contains(err.Error(), fleetGitHubPath) {
		t.Fatalf("err = %v, want it to name %s", err, fleetGitHubPath)
	}
	if w.apis.gh.calls != 0 || w.mirrorWrites() != 0 {
		t.Errorf("GitHub calls %d, writes %d", w.apis.gh.calls, w.mirrorWrites())
	}
}

func TestFleetMirrorCheckReadsWithoutGitHub(t *testing.T) {
	// mirror.alert-broken and config.alert-stale read these rows.
	w := mirrorWorld(t, "sim2", "sim1")
	delete(w.kv.data, fleetGitHubPath) // --check needs no GitHub token
	ok := "2026-12-24T12:55:34+00:00"
	zero := "0001-01-01T00:00:00Z"
	w.apis.pm.byRepo["ha-fleet/site-sim1"] = []*fakePushMirror{{RemoteName: "m1", RemoteAddress: "https://github.com/ViktorBarzin/site-sim1.git", LastUpdate: &ok}}
	w.apis.pm.byRepo["ha-fleet/site-sim2"] = []*fakePushMirror{{RemoteName: "m2", RemoteAddress: "https://github.com/ViktorBarzin/site-sim2.git", LastUpdate: &zero,
		LastError: "push to github failed: authentication required"}}
	w.apis.pm.exports["ha-fleet/site-sim1"] = "2026-12-24T01:00:05+01:00"
	w.apis.pm.hidden["viktor/fleet-boot"] = true

	if err := fleetMirror(w.env, fleetMirrorOpts{All: true, Check: true, JSON: true}); err != nil {
		t.Fatalf("mirror --all --check --json: %v", err)
	}
	if w.apis.gh.calls != 0 || w.mirrorWrites() != 0 {
		t.Errorf("--check called GitHub %d times and wrote %d times", w.apis.gh.calls, w.mirrorWrites())
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatalf("stdout is not a JSON list: %v\n%s", err, w.stdout)
	}
	want := []map[string]any{
		{"repo": "ha-fleet/fleet", "slug": nil, "github": nil, "last_update": nil, "last_error": nil, "export_at": nil},
		{"repo": "viktor/fleet-boot", "slug": nil, "github": nil, "last_update": nil, "export_at": nil},
		{"repo": "ha-fleet/site-sim1", "slug": "sim1", "github": "ViktorBarzin/site-sim1", "last_update": "2026-12-24T12:55:34Z",
			"last_error": nil, "export_at": "2026-12-24T00:00:05Z"},
		{"repo": "ha-fleet/site-sim2", "slug": "sim2", "github": "ViktorBarzin/site-sim2", "last_update": nil,
			"last_error": "push to github failed: authentication required", "export_at": nil},
	}
	if len(rows) != len(want) {
		t.Fatalf("rows = %v", rows)
	}
	for i, row := range rows {
		if len(row) != 6 {
			t.Errorf("row %d has keys %v, want all six", i, row)
		}
		for k, v := range want[i] {
			if row[k] != v {
				t.Errorf("row %d %s = %v, want %v", i, k, row[k], v)
			}
		}
	}
	if e, _ := rows[1]["last_error"].(string); !strings.Contains(e, "couldn't be found") {
		t.Errorf("fleet-boot last_error = %v, want the reason it could not be read", rows[1]["last_error"])
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetMirrorCheckPrintsRowsWhenForgejoCannotBeRead(t *testing.T) {
	// The worker keeps its rows: only an unreadable site list fails --check.
	w := mirrorWorld(t, "sim1")
	w.apis.forgejoDown = true
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1", Check: true, JSON: true}); err != nil {
		t.Fatalf("--check failed on a Forgejo outage: %v", err)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil || len(rows) != 1 {
		t.Fatalf("rows = %v, err %v\n%s", rows, err, w.stdout)
	}
	if rows[0]["github"] != nil || rows[0]["last_error"] == nil || rows[0]["slug"] != "sim1" {
		t.Errorf("row = %v", rows[0])
	}

	w.kv.set(fleetSitesPath, map[string]string{"sites": "{}", "other": "x"})
	if err := fleetMirror(w.env, fleetMirrorOpts{All: true, Check: true, JSON: true}); err == nil {
		t.Error("--check succeeded without the site list")
	}
}

func TestFleetMirrorCheckPrintsRowsWithoutTheForgejoToken(t *testing.T) {
	// mirror.alert-broken: a missing Forgejo token is a reason in each row, not a crash.
	w := mirrorWorld(t, "sim1")
	delete(w.kv.data, fleetForgejoPath)
	if err := fleetMirror(w.env, fleetMirrorOpts{All: true, Check: true, JSON: true}); err != nil {
		t.Fatalf("--check failed without the Forgejo token: %v", err)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil || len(rows) != 3 {
		t.Fatalf("rows = %v, err %v\n%s", rows, err, w.stdout)
	}
	for i, row := range rows {
		if row["github"] != nil || row["last_error"] == nil {
			t.Errorf("row %d = %v, want github null and the reason in last_error", i, row)
		}
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetMirrorCheckText(t *testing.T) {
	w := mirrorWorld(t, "sim1")
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"}); err != nil {
		t.Fatal(err)
	}
	w.stdout.Reset()
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1", Check: true}); err != nil {
		t.Fatal(err)
	}
	out := w.stdout.String()
	for _, s := range []string{"REPO", "ha-fleet/site-sim1", "ViktorBarzin/site-sim1", fakeSyncTime} {
		if !strings.Contains(out, s) {
			t.Errorf("--check lacks %q:\n%s", s, out)
		}
	}
}

// ---- add, rename and remove ------------------------------------------------------------

func TestFleetAddMakesTheGitHubCopy(t *testing.T) {
	// mirror.on-add
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("add: %v\nstderr:\n%s", err, w.stderr)
	}
	if gh := w.apis.gh.repos["site-a1"]; gh == nil || !gh.Private {
		t.Errorf("GitHub copy = %+v, want private", gh)
	}
	if m := fleetMirrorOf(t, w, "ha-fleet/site-a1"); m.LastError != "" || m.LastUpdate == nil {
		t.Errorf("push mirror = %+v", m)
	}
	if strings.Contains(w.stdout.String(), "warning") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetAddWarnsWhenGitHubFails(t *testing.T) {
	// mirror.on-add: the Site is added, the Request output names the
	// missing copy, and fleet mirror makes it later.
	w := newFleetWorld(t)
	w.apis.gh.down = true
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatalf("add failed on a GitHub outage: %v", err)
	}
	out := w.stdout.String()
	if !strings.Contains(out, "warning: mirror missing (") || !strings.Contains(out, "); run homelab fleet mirror a1\n") {
		t.Errorf("stdout lacks the mirror warning:\n%s", out)
	}
	if !strings.Contains(out, "site a1 is armed") || len(w.apis.puts) != 1 {
		t.Errorf("the add did not finish:\n%s", out)
	}
	if len(w.apis.pm.byRepo["ha-fleet/site-a1"]) != 0 {
		t.Error("a push mirror was made for a copy that does not exist")
	}

	w.apis.gh.down = false
	w.stdout.Reset()
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "a1"}); err != nil {
		t.Fatalf("mirror a1: %v\n%s", err, w.stdout)
	}
	if w.apis.gh.repos["site-a1"] == nil || fleetMirrorOf(t, w, "ha-fleet/site-a1").LastError != "" {
		t.Error("fleet mirror did not make the copy")
	}
	assertNoSecrets(t, out, w.stderr.String())
}

func TestFleetRenameRenamesTheGitHubCopy(t *testing.T) {
	// mirror.on-rename
	w, box := renameWorld(t)
	if w.apis.gh.repos["site-site-a"] == nil {
		t.Fatal("the Site has no GitHub copy to rename")
	}
	if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
		t.Fatalf("rename: %v\nstdout:\n%s\nstderr:\n%s", err, w.stdout, w.stderr)
	}
	assertRenamed(t, w, box)
	if gh := w.apis.gh.repos["site-site-b"]; gh == nil || !gh.Private || w.apis.gh.repos["site-site-a"] != nil {
		t.Errorf("GitHub repos = %v, want site-site-b only", w.apis.gh.repos)
	}
	if !contains(w.apis.gh.writes, `PATCH /repos/ViktorBarzin/site-site-a {"name":"site-site-b"}`) {
		t.Errorf("GitHub writes = %v, want the copy renamed, keeping its history", w.apis.gh.writes)
	}
	if got := w.apis.pm.byRepo["ha-fleet/site-site-b"]; len(got) != 1 {
		t.Errorf("push mirrors of site-b = %+v, want one", got)
	}
	if m := fleetMirrorOf(t, w, "ha-fleet/site-site-b"); m.LastError != "" {
		t.Errorf("push mirror = %+v", m)
	}
	if strings.Contains(w.stdout.String(), "warning") || strings.Contains(w.stdout.String(), "step 12") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetRenameFinishesWhenGitHubFails(t *testing.T) {
	// mirror.on-rename: the rename finishes; fleet mirror <new> renames the
	// copy later, from the push mirror that still names the old copy.
	w, _ := renameWorld(t)
	w.apis.gh.down = true
	if err := fleetRename(w.env, "site-a", "site-b"); err != nil {
		t.Fatalf("rename failed on a GitHub outage: %v\n%s", err, w.stdout)
	}
	out := w.stdout.String()
	if !strings.Contains(out, "site-a: renamed to site-b") || !strings.Contains(out, "warning: mirror missing (") ||
		!strings.Contains(out, "run homelab fleet mirror site-b") || strings.Contains(out, "failed at step") {
		t.Errorf("stdout:\n%s", out)
	}

	w.apis.gh.down = false
	w.stdout.Reset()
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "site-b"}); err != nil {
		t.Fatalf("mirror site-b: %v\n%s", err, w.stdout)
	}
	if w.apis.gh.repos["site-site-b"] == nil || w.apis.gh.repos["site-site-a"] != nil {
		t.Errorf("GitHub repos = %v, want site-site-a renamed to site-site-b", w.apis.gh.repos)
	}
	if got := w.apis.pm.byRepo["ha-fleet/site-site-b"]; len(got) != 1 || fleetMirrorOf(t, w, "ha-fleet/site-site-b").LastError != "" {
		t.Errorf("push mirrors of site-b = %+v", got)
	}
}

func TestFleetMirrorDoesNotRenameAnotherSitesCopy(t *testing.T) {
	// A push mirror that names a listed Site's copy is dropped, never
	// followed: renaming that copy would take it from its Site.
	w := mirrorWorld(t, "sim1", "sim2")
	w.apis.gh.repos["site-sim2"] = &fakeGHRepo{Private: true}
	w.apis.pm.byRepo["ha-fleet/site-sim1"] = []*fakePushMirror{{RemoteName: "wrong", RemoteAddress: "https://github.com/ViktorBarzin/site-sim2.git"}}
	if err := fleetMirror(w.env, fleetMirrorOpts{Slug: "sim1"}); err != nil {
		t.Fatalf("mirror sim1: %v\n%s", err, w.stdout)
	}
	if w.apis.gh.repos["site-sim2"] == nil || w.apis.gh.repos["site-sim1"] == nil {
		t.Errorf("GitHub repos = %v, want both", w.apis.gh.repos)
	}
	fleetMirrorOf(t, w, "ha-fleet/site-sim1")
}

func TestFleetRemoveArchivesTheGitHubCopy(t *testing.T) {
	// mirror.kept-on-remove
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	w.stdout.Reset()

	// A failed apply leaves a live Site, whose copy keeps taking pushes.
	w.hl.applyErr = errors.New("exit status 1")
	if err := fleetRemove(w.env, "a1"); err == nil {
		t.Fatal("a failed apply did not fail the remove")
	}
	if w.apis.gh.repos["site-a1"].Archived {
		t.Error("archived the copy of a Site whose remove failed")
	}
	w.hl.applyErr = nil
	w.stdout.Reset()
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("remove: %v", err)
	}
	if gh := w.apis.gh.repos["site-a1"]; gh == nil || !gh.Archived || !gh.Private {
		t.Errorf("GitHub copy = %+v, want kept, archived and private", gh)
	}
	if !strings.Contains(w.stdout.String(), "GitHub copy ViktorBarzin/site-a1 archived") {
		t.Errorf("stdout:\n%s", w.stdout)
	}

	// A second remove leaves the archived copy as it is.
	writes := len(w.apis.gh.writes)
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("second remove: %v", err)
	}
	if len(w.apis.gh.writes) != writes {
		t.Errorf("second remove wrote to GitHub: %v", w.apis.gh.writes[writes:])
	}
}

func TestFleetRemoveFinishesWhenGitHubFails(t *testing.T) {
	// mirror.kept-on-remove: a GitHub failure is a warning; the Site goes.
	w := newFleetWorld(t)
	if err := fleetAdd(w.env, addOpts("a1", "ABC1234", "wyse-5070")); err != nil {
		t.Fatal(err)
	}
	w.apis.gh.down = true
	w.stdout.Reset()
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("remove failed on a GitHub outage: %v", err)
	}
	if _, ok := w.kv.sites(t)["a1"]; ok {
		t.Error("a1 is still listed")
	}
	if out := w.stdout.String(); !strings.Contains(out, "warning: GitHub copy ViktorBarzin/site-a1 not archived (") {
		t.Errorf("stdout:\n%s", out)
	}
}
