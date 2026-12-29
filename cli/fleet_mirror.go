package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"text/tabwriter"
	"time"
)

// homelab fleet mirror <slug>|--all [--check] [--json]: every fleet repo has
// a private copy of the same name on the fleet's GitHub account, which a
// Forgejo push mirror keeps up to date (docs/architecture/ha-fleet.md,
// "GitHub copies"). fleet add, rename and remove run the same steps for the
// Site's repo, and a failure there is only a warning.
//
// The token is the fleet's own (secret/ha-fleet/_github#token), read from
// Vault and sent only in request headers and in the push mirror's login,
// never in argv or output. --check reads Forgejo only and needs no GitHub
// token; the fleet manager's worker runs it with each status poll.

const (
	fleetGitHubPath  = fleetVaultPrefix + "_github"
	fleetGitHubOwner = "ViktorBarzin"
	// How often Forgejo pushes besides on every commit.
	fleetMirrorInterval = "8h0m0s"
	// The file the nightly export stamps; its newest commit is the export time.
	fleetExportFile = "last-export"
)

// fleetRepo is one fleet repo on Forgejo; slug is set for Site repos.
type fleetRepo struct {
	owner, name, slug string
}

func (r fleetRepo) String() string { return r.owner + "/" + r.name }

func fleetSiteRepo(slug string) fleetRepo {
	return fleetRepo{owner: fleetRenameRepoOwner, name: "site-" + slug, slug: slug}
}

// The repos besides the Site repos: the playbook and the boot server.
var fleetFixedRepos = []fleetRepo{{owner: "ha-fleet", name: "fleet"}, {owner: "viktor", name: "fleet-boot"}}

// fleetGitHubRemote is the push address of the GitHub copy called name.
func fleetGitHubRemote(name string) string {
	return "https://github.com/" + fleetGitHubOwner + "/" + name + ".git"
}

// fleetGitHubName is the repo a push address names on the fleet's GitHub
// account; ok is false for any other address.
func fleetGitHubName(addr string) (name string, ok bool) {
	rest, ok := strings.CutPrefix(addr, "https://github.com/"+fleetGitHubOwner+"/")
	if !ok {
		return "", false
	}
	name, ok = strings.CutSuffix(rest, ".git")
	return name, ok && name != "" && !strings.Contains(name, "/")
}

func readFleetSecretKey(kv fleetKV, path, key string) (string, error) {
	d, _, err := kv.Get(path)
	if err != nil {
		return "", fmt.Errorf("reading %s: %w", path, err)
	}
	if d[key] == "" {
		return "", fmt.Errorf("%s#%s is empty", path, key)
	}
	return d[key], nil
}

// noRedirect is the env's client without following redirects: GitHub and
// Forgejo answer a renamed repo's old name with one, and that name is free.
func (e fleetEnv) noRedirect() *http.Client {
	c := *e.client
	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return &c
}

// ---- GitHub ------------------------------------------------------------------------

type fleetGitHub struct {
	e      fleetEnv
	token  string
	client *http.Client
}

func (e fleetEnv) fleetGitHub() (fleetGitHub, error) {
	token, err := readFleetSecretKey(e.kv, fleetGitHubPath, "token")
	if err != nil {
		return fleetGitHub{}, err
	}
	return fleetGitHub{e: e, token: token, client: e.noRedirect()}, nil
}

type fleetGitHubRepo struct {
	Name     string `json:"name"`
	Private  bool   `json:"private"`
	Archived bool   `json:"archived"`
}

func (g fleetGitHub) repoURL(name string) string {
	return g.e.githubURL + "/repos/" + fleetGitHubOwner + "/" + url.PathEscape(name)
}

// get reads the copy called name; found is false when no repo has that name
// now, including the old name of a renamed one.
func (g fleetGitHub) get(name string) (repo fleetGitHubRepo, found bool, err error) {
	status, err := fleetHTTP(g.client, http.MethodGet, g.repoURL(name), g.token, nil, &repo,
		http.StatusNotFound, http.StatusMovedPermanently, http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect)
	if err != nil {
		return fleetGitHubRepo{}, false, fmt.Errorf("GitHub: %w", err)
	}
	return repo, status == http.StatusOK && repo.Name == name, nil
}

func (g fleetGitHub) patch(name string, body map[string]any) (fleetGitHubRepo, error) {
	var repo fleetGitHubRepo
	if _, err := fleetHTTP(g.client, http.MethodPatch, g.repoURL(name), g.token, body, &repo); err != nil {
		return fleetGitHubRepo{}, fmt.Errorf("GitHub: %w", err)
	}
	return repo, nil
}

func (g fleetGitHub) create(name string) error {
	body := map[string]any{"name": name, "private": true}
	if _, err := fleetHTTP(g.client, http.MethodPost, g.e.githubURL+"/user/repos", g.token, body, nil); err != nil {
		return fmt.Errorf("GitHub: %w", err)
	}
	return nil
}

// ---- Forgejo push mirrors ------------------------------------------------------------

// fleetPushMirror is one push mirror as Forgejo lists it. last_update is the
// time of the last push attempt, failed ones too; null or a zero time when
// none ran.
type fleetPushMirror struct {
	RemoteName    string `json:"remote_name"`
	RemoteAddress string `json:"remote_address"`
	LastUpdate    string `json:"last_update"`
	LastError     string `json:"last_error"`
}

type fleetForgejo struct {
	e     fleetEnv
	token string
}

func (e fleetEnv) fleetForgejo() (fleetForgejo, error) {
	token, err := readFleetSecretKey(e.kv, fleetForgejoPath, "forgejo_token")
	if err != nil {
		return fleetForgejo{}, err
	}
	return fleetForgejo{e: e, token: token}, nil
}

func (f fleetForgejo) repoURL(r fleetRepo) string {
	return f.e.forgejoURL + "/api/v1/repos/" + url.PathEscape(r.owner) + "/" + url.PathEscape(r.name)
}

func (f fleetForgejo) pushMirrors(r fleetRepo) ([]fleetPushMirror, error) {
	var out []fleetPushMirror
	if _, err := fleetHTTP(f.e.client, http.MethodGet, f.repoURL(r)+"/push_mirrors", f.token, nil, &out); err != nil {
		return nil, fmt.Errorf("reading the push mirrors on Forgejo: %w", err)
	}
	return out, nil
}

// exportAt is the committer time of the newest commit that touched
// last-export; "" when none did, which Forgejo answers with a 404.
func (f fleetForgejo) exportAt(r fleetRepo) (string, error) {
	var out []struct {
		Commit struct {
			Committer struct {
				Date string `json:"date"`
			} `json:"committer"`
		} `json:"commit"`
	}
	u := f.repoURL(r) + "/commits?path=" + url.QueryEscape(fleetExportFile) + "&limit=1"
	status, err := fleetHTTP(f.e.client, http.MethodGet, u, f.token, nil, &out, http.StatusNotFound)
	if err != nil {
		return "", fmt.Errorf("reading the newest %s commit: %w", fleetExportFile, err)
	}
	if status == http.StatusNotFound || len(out) == 0 {
		return "", nil
	}
	return fleetUTC(out[0].Commit.Committer.Date), nil
}

// fleetUTC writes a Forgejo time in UTC as RFC 3339; "" for no time, a zero
// time or one it cannot read.
func fleetUTC(s string) string {
	t, err := time.Parse(time.RFC3339, s)
	if err != nil || t.Year() < 2000 {
		return ""
	}
	return t.UTC().Format(time.RFC3339)
}

// ---- making and fixing a copy ----------------------------------------------------------

type fleetMirrorer struct {
	gh      fleetGitHub
	forgejo fleetForgejo
	// live are the repo names the fleet uses now. A push mirror that names
	// one of them is never followed to rename it: that copy is another
	// repo's.
	live map[string]bool
}

func (e fleetEnv) fleetMirrorer(sites map[string]fleetSite) (*fleetMirrorer, error) {
	forgejo, err := e.fleetForgejo()
	if err != nil {
		return nil, err
	}
	gh, err := e.fleetGitHub()
	if err != nil {
		return nil, err
	}
	live := map[string]bool{}
	for _, r := range fleetFixedRepos {
		live[r.name] = true
	}
	for slug := range sites {
		live[fleetSiteRepo(slug).name] = true
	}
	return &fleetMirrorer{gh: gh, forgejo: forgejo, live: live}, nil
}

// ensure makes or fixes the GitHub copy of r and its push mirror, saying
// each step, and reports whether it changed anything. An error is why the
// copy is missing. oldName, when set, is the name r had before a rename.
func (m *fleetMirrorer) ensure(r fleetRepo, oldName string, say func(string)) (bool, error) {
	// Forgejo first: a repo whose push mirrors cannot be read gets no
	// GitHub copy that nothing would fill.
	mirrors, err := m.forgejo.pushMirrors(r)
	if err != nil {
		return false, err
	}
	gh := fleetGitHubOwner + "/" + r.name
	cur, found, err := m.gh.get(r.name)
	if err != nil {
		return false, err
	}
	changed := false
	if !found {
		from, err := m.renamedCopy(r, mirrors, oldName)
		if err != nil {
			return false, err
		}
		if from != "" {
			if cur, err = m.gh.patch(from, map[string]any{"name": r.name}); err != nil {
				return false, err
			}
			found, changed = true, true
			say(fmt.Sprintf("GitHub %s/%s renamed to %s, with its history", fleetGitHubOwner, from, r.name))
		}
	}
	switch {
	case !found:
		if err := m.gh.create(r.name); err != nil {
			return false, err
		}
		changed = true
		say("GitHub " + gh + ": created, private")
	case cur.Archived:
		return changed, fmt.Errorf("the GitHub copy %s is archived, which keeps a removed Site's config, and a push would overwrite it; rename or delete it on GitHub first", gh)
	case !cur.Private:
		if _, err := m.gh.patch(r.name, map[string]any{"private": true}); err != nil {
			return changed, err
		}
		changed = true
		say("GitHub " + gh + ": made private")
	default:
		say("GitHub " + gh + ": in place, private")
	}

	want := fleetGitHubRemote(r.name)
	inPlace := false
	for _, pm := range mirrors {
		name, ours := fleetGitHubName(pm.RemoteAddress)
		if !ours {
			continue
		}
		var why string
		switch {
		case name != r.name:
			why = "it names " + fleetGitHubOwner + "/" + name
		case pm.LastError != "":
			why = "its last push failed: " + pm.LastError
		case inPlace:
			why = "a second one"
		default:
			inPlace = true
			continue
		}
		u := m.forgejo.repoURL(r) + "/push_mirrors/" + url.PathEscape(pm.RemoteName)
		if _, err := fleetHTTP(m.forgejo.e.client, http.MethodDelete, u, m.forgejo.token, nil, nil, http.StatusNotFound); err != nil {
			return changed, fmt.Errorf("removing the push mirror to %s on Forgejo: %w", pm.RemoteAddress, err)
		}
		changed = true
		say(fmt.Sprintf("push mirror to %s: removed (%s)", pm.RemoteAddress, why))
	}
	if inPlace {
		say("push mirror to " + want + ": in place")
		return changed, nil
	}
	body := map[string]any{
		"remote_address":  want,
		"remote_username": fleetGitHubOwner,
		"remote_password": m.gh.token,
		"interval":        fleetMirrorInterval,
		"sync_on_commit":  true,
	}
	if _, err := fleetHTTP(m.forgejo.e.client, http.MethodPost, m.forgejo.repoURL(r)+"/push_mirrors", m.forgejo.token, body, nil); err != nil {
		return true, fmt.Errorf("adding the push mirror on Forgejo: %w", err)
	}
	say("push mirror to " + want + ": added, pushes on every commit and every " + fleetMirrorInterval)
	// The sync runs in the background; --check shows how it went.
	if _, err := fleetHTTP(m.forgejo.e.client, http.MethodPost, m.forgejo.repoURL(r)+"/push_mirrors-sync", m.forgejo.token, nil, nil); err != nil {
		return true, fmt.Errorf("starting the first push on Forgejo: %w", err)
	}
	say("push mirror: first push started")
	return true, nil
}

// renamedCopy is the name of the copy r had before a rename, to rename on
// GitHub: oldName, or a name a push mirror of r still pushes to, that no
// fleet repo uses now and whose copy exists and is not archived. "" when
// there is none.
func (m *fleetMirrorer) renamedCopy(r fleetRepo, mirrors []fleetPushMirror, oldName string) (string, error) {
	var names []string
	if oldName != "" {
		names = append(names, oldName)
	}
	for _, pm := range mirrors {
		if name, ours := fleetGitHubName(pm.RemoteAddress); ours {
			names = append(names, name)
		}
	}
	for _, name := range names {
		if name == r.name || m.live[name] {
			continue
		}
		cur, found, err := m.gh.get(name)
		if err != nil {
			return "", err
		}
		if found && !cur.Archived {
			return name, nil
		}
	}
	return "", nil
}

// mirrorFleetSite runs the mirror steps for a Site's repo inside fleet add
// or rename, with its progress on stderr. A failure is a warning on stdout,
// and the verb goes on.
func (e fleetEnv) mirrorFleetSite(slug, oldSlug string) {
	err := func() error {
		sites, _, err := readFleetSites(e.kv)
		if err != nil {
			return err
		}
		m, err := e.fleetMirrorer(sites)
		if err != nil {
			return err
		}
		r := fleetSiteRepo(slug)
		old := ""
		if oldSlug != "" {
			old = fleetSiteRepo(oldSlug).name
		}
		_, err = m.ensure(r, old, func(s string) { e.logf("mirror %s: %s", r, s) })
		return err
	}()
	if err != nil {
		fmt.Fprintf(e.stdout, "warning: mirror missing (%v); run homelab fleet mirror %s\n", err, slug)
	}
}

// archiveFleetCopy archives the GitHub copy of a removed Site's repo, which
// keeps the Site's last config (mirror.kept-on-remove). It returns what it
// did, "" when there was nothing to do.
func (e fleetEnv) archiveFleetCopy(slug string) (string, error) {
	gh, err := e.fleetGitHub()
	if err != nil {
		return "", err
	}
	name := fleetSiteRepo(slug).name
	cur, found, err := gh.get(name)
	switch {
	case err != nil:
		return "", err
	case !found:
		e.logf("no GitHub copy %s/%s to archive", fleetGitHubOwner, name)
		return "", nil
	case cur.Archived:
		e.logf("GitHub copy %s/%s is already archived", fleetGitHubOwner, name)
		return "", nil
	}
	if _, err := gh.patch(name, map[string]any{"archived": true}); err != nil {
		return "", err
	}
	return "GitHub copy " + fleetGitHubOwner + "/" + name + " archived and kept, with the Site's config history", nil
}

// ---- the verb ----------------------------------------------------------------------------

type fleetMirrorOpts struct {
	Slug             string
	All, Check, JSON bool
}

func parseFleetMirrorArgs(args []string) (fleetMirrorOpts, error) {
	var o fleetMirrorOpts
	var pos []string
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		name, _, hasValue := flagToken(a)
		if hasValue {
			return o, fmt.Errorf("flag %q takes no value (see homelab fleet --help)", a)
		}
		switch name {
		case "all":
			o.All = true
		case "check":
			o.Check = true
		case "json":
			o.JSON = true
		default:
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	const usage = "usage: homelab fleet mirror <slug>|--all [--check [--json]]"
	if (o.All && len(pos) != 0) || (!o.All && len(pos) != 1) {
		return o, errors.New(usage)
	}
	if o.JSON && !o.Check {
		return o, fmt.Errorf("--json needs --check; %s", usage)
	}
	if !o.All {
		o.Slug = pos[0]
		if err := validateFleetSlug(o.Slug); err != nil {
			return o, err
		}
	}
	return o, nil
}

func fleetMirror(e fleetEnv, o fleetMirrorOpts) error {
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	slugs, err := fleetTargets(sites, o.Slug, o.All)
	if err != nil {
		return err
	}
	var repos []fleetRepo
	if o.All {
		repos = append(repos, fleetFixedRepos...)
	}
	for _, slug := range slugs {
		repos = append(repos, fleetSiteRepo(slug))
	}
	if o.Check {
		return fleetMirrorCheck(e, repos, o.JSON)
	}
	m, err := e.fleetMirrorer(sites)
	if err != nil {
		return err
	}
	missing := 0
	for _, r := range repos {
		say := func(s string) { fmt.Fprintf(e.stdout, "%s: %s\n", r, s) }
		changed, err := m.ensure(r, "", say)
		switch {
		case err != nil:
			say("mirror: missing (" + err.Error() + ")")
			missing++
		case changed:
			say("mirror: ok")
		default:
			say("mirror: ok, nothing changed")
		}
	}
	if missing > 0 {
		return fmt.Errorf("%d of %d GitHub copies are missing", missing, len(repos))
	}
	return nil
}

// fleetMirrorRow is one repo as --check reports it; every field is in the
// JSON, null when unknown.
type fleetMirrorRow struct {
	Repo       string  `json:"repo"`
	Slug       *string `json:"slug"`
	GitHub     *string `json:"github"`
	LastUpdate *string `json:"last_update"`
	LastError  *string `json:"last_error"`
	ExportAt   *string `json:"export_at"`
}

func fleetNullable(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// fleetMirrorCheck reads, for each repo, the push mirror to its GitHub copy
// and, for Site repos, the newest export. A repo it cannot read gets a row
// with the reason in last_error.
func fleetMirrorCheck(e fleetEnv, repos []fleetRepo, asJSON bool) error {
	forgejo, tokenErr := e.fleetForgejo()
	rows := []fleetMirrorRow{}
	for _, r := range repos {
		row := fleetMirrorRow{Repo: r.String(), Slug: fleetNullable(r.slug)}
		if tokenErr != nil {
			row.LastError = fleetNullable(tokenErr.Error())
			rows = append(rows, row)
			continue
		}
		mirrors, err := forgejo.pushMirrors(r)
		if err != nil {
			row.LastError = fleetNullable(err.Error())
			rows = append(rows, row)
			continue
		}
		want := fleetGitHubRemote(r.name)
		for _, pm := range mirrors {
			if pm.RemoteAddress == want {
				row.GitHub = fleetNullable(fleetGitHubOwner + "/" + r.name)
				row.LastUpdate = fleetNullable(fleetUTC(pm.LastUpdate))
				row.LastError = fleetNullable(pm.LastError)
				break
			}
		}
		if r.slug != "" {
			at, err := forgejo.exportAt(r)
			if err != nil {
				e.logf("%s: %v", r, err)
			}
			row.ExportAt = fleetNullable(at)
		}
		rows = append(rows, row)
	}
	if asJSON {
		raw, err := json.MarshalIndent(rows, "", "  ")
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
	}
	val := func(p *string) string {
		if p == nil {
			return "-"
		}
		return *p
	}
	tw := tabwriter.NewWriter(e.stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "REPO\tGITHUB\tLAST PUSH\tEXPORT\tERROR")
	for _, r := range rows {
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\n", r.Repo, val(r.GitHub), val(r.LastUpdate), val(r.ExportAt), val(r.LastError))
	}
	return tw.Flush()
}
