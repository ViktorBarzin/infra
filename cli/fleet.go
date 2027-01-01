package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"
	// The fleet verbs check time zones with time.LoadLocation; the worker
	// image has no /usr/share/zoneinfo, so the binary carries the database.
	_ "time/tzdata"
)

// The ha-fleet verbs: allow-list, list and retire the Home Assistant boxes at
// client sites (docs/architecture/ha-fleet.md). A site is one entry in the
// Vault map secret/ha-fleet/_sites; stacks/ha-fleet turns each entry into
// tunnels, DNS names, a site repo and the site's logins, and the boot server
// (fleet-boot.viktorbarzin.me) hands the box its sealed bundle once. The
// other verbs live in fleet_ops.go (run, status), fleet_tunnel.go (rotate,
// and moving a box to a new hostname), fleet_domain.go (the fleet default
// domain and each box's own), fleet_exempt.go, fleet_reset.go (reset),
// fleet_golden.go (golden save) and fleet_mirror.go (the repos' GitHub
// copies, which add, rename and remove keep too).
//
// Every step converges, so a run that failed half way is finished by running
// the same command again: the site-list edit is a no-op when the entry is
// already right, the apply is idempotent, and the boot server PUT replaces
// the entry. The only thing a rerun makes anew is the Headscale key, because
// a single-use key that went into a replaced bundle is useless anyway.

const (
	fleetVaultPrefix     = "secret/ha-fleet/"
	fleetSitesPath       = fleetVaultPrefix + "_sites"
	fleetStack           = "ha-fleet"
	fleetTag             = "tag:fleet"
	fleetDefaultTimezone = "Europe/Sofia"
	fleetDefaultExpiry   = 30
	// The web app reads a site's two logins under this prefix only.
	fleetLoginPrefix = "secret/ha-fleet-login/"
	// The boot server keeps a location of at most 500 characters.
	fleetMaxLocation = 500
	// The backup store's address, master secret and admin password
	// (stacks/ha-fleet-backups).
	fleetBackupsPath = "secret/ha-fleet-backups"
)

var (
	// The same patterns the boot server enforces (fleet-boot fleet.server.ts).
	fleetSlugRe   = lazyRegexp(`^[a-z0-9][a-z0-9-]{1,30}$`)
	fleetSerialRe = lazyRegexp(`^[A-Z0-9]{5,20}$`)
	// A profile is a file name in the fleet repo; keep it a plain name.
	fleetProfileRe = lazyRegexp(`^[a-z0-9][a-z0-9._-]{0,63}$`)

	errFleetNotFound = errors.New("no secret at that path")
)

// fleetSite is one value of the _sites map. The field names are what
// stacks/ha-fleet and the boot server read.
type fleetSite struct {
	Serial   string `json:"serial"`
	Profile  string `json:"profile"`
	Location string `json:"location"`
	Timezone string `json:"timezone"`
	// Own is the box's own domain and prefix; nil follows the fleet default.
	Own     *fleetPlace   `json:"own_domain,omitempty"`
	Tunnels []fleetTunnel `json:"tunnels"`
	// Exempt are the Site network sources the Box's guard never blocks,
	// sorted and canonical (fleet_exempt.go); absent when none.
	Exempt []string `json:"exempt,omitempty"`
	// RenamingTo is the new slug of an unfinished rename (fleet_rename.go).
	// While any site has it, every apply is refused, by this CLI and by the
	// stack's precondition alike.
	RenamingTo string `json:"renaming_to,omitempty"`
	// RenamedFrom is the old slug of a rename whose last step has not run;
	// a rerun of that rename pairs with it.
	RenamedFrom string `json:"renamed_from,omitempty"`
	// StoreLoginVersion is N in the Site's store login site-<id>-v<N>;
	// absent means 1. stacks/ha-fleet reads it.
	StoreLoginVersion int `json:"store_login_version,omitempty"`
	// StoreID names the Site's folder and login in the backup store: the
	// slug the Site was added with. It never changes, so a rename leaves
	// Home Assistant's backup location as it is. Absent means the slug.
	StoreID string `json:"store_id,omitempty"`
}

// storeID is the Site's backup store id: StoreID, else its slug.
func (s fleetSite) storeID(slug string) string {
	if s.StoreID != "" {
		return s.StoreID
	}
	return slug
}

// fleetTunnel is one Cloudflare tunnel of a site, "<slug>/<gen>" in the
// stack, in the place it was made. A move adds a tunnel with the next gen; a
// rotation bumps the rotation, which gives the same tunnel a new secret.
type fleetTunnel struct {
	Gen      int `json:"gen"`
	Rotation int `json:"rotation"`
	fleetPlace
}

// live is the last tunnel: the site's hostname points at it. A parsed site
// always has one.
func (s fleetSite) live() fleetTunnel {
	return s.Tunnels[len(s.Tunnels)-1]
}

// want is where the box belongs: its own place, else the fleet default. ok
// is false for a box that follows a default that is not set.
func (s fleetSite) want(def *fleetPlace) (fleetPlace, bool) {
	switch {
	case s.Own != nil:
		return *s.Own, true
	case def != nil:
		return *def, true
	}
	return fleetPlace{}, false
}

// settled is true when the box has one tunnel, in want.
func (s fleetSite) settled(want fleetPlace) bool {
	return len(s.Tunnels) == 1 && s.live().fleetPlace == want
}

func (s fleetSite) equal(o fleetSite) bool {
	sameOwn := (s.Own == nil) == (o.Own == nil) && (s.Own == nil || *s.Own == *o.Own)
	return s.Serial == o.Serial && s.Profile == o.Profile && s.Location == o.Location &&
		s.Timezone == o.Timezone && sameOwn && slices.Equal(s.Tunnels, o.Tunnels) && slices.Equal(s.Exempt, o.Exempt) &&
		s.RenamingTo == o.RenamingTo && s.RenamedFrom == o.RenamedFrom &&
		s.StoreLoginVersion == o.StoreLoginVersion && s.StoreID == o.StoreID
}

// check refuses a site entry the stack could not apply.
func (s fleetSite) check(slug string) error {
	if len(s.Tunnels) == 0 {
		return fmt.Errorf("site %s has no tunnel", slug)
	}
	gens := map[int]bool{}
	for _, t := range s.Tunnels {
		if t.Gen < 1 || t.Rotation < 0 || gens[t.Gen] {
			return fmt.Errorf("site %s has a tunnel with gen %d and rotation %d; gens are distinct and from 1", slug, t.Gen, t.Rotation)
		}
		gens[t.Gen] = true
		if err := t.check(); err != nil {
			return fmt.Errorf("site %s tunnel %d: %w", slug, t.Gen, err)
		}
	}
	if s.Own != nil {
		if err := s.Own.check(); err != nil {
			return fmt.Errorf("site %s own domain: %w", slug, err)
		}
	}
	if err := checkFleetExempt(s.Exempt); err != nil {
		return fmt.Errorf("site %s: %w", slug, err)
	}
	for _, f := range [][2]string{{"renaming_to", s.RenamingTo}, {"renamed_from", s.RenamedFrom}} {
		if f[1] != "" && (!fleetSlugRe().MatchString(f[1]) || f[1] == slug) {
			return fmt.Errorf("site %s has %s %q, which is not another slug", slug, f[0], f[1])
		}
	}
	return nil
}

// fleetKV is the slice of Vault KV-v2 the fleet verbs use. Get returns
// errFleetNotFound for an absent path, with the version a check-and-set
// write must name (0 when the path never existed).
type fleetKV interface {
	Get(path string) (data map[string]string, version int, err error)
	// PutCAS replaces the whole secret at path with data.
	PutCAS(path string, data map[string]string, cas int) error
	// Destroy deletes every version of the secret at path and its metadata.
	Destroy(path string) error
}

// fleetSSH runs `sudo -n /usr/local/sbin/fleet-ops <verb>` on the box at
// host (a tailnet address) with stdin, and returns its stdout.
type fleetSSH func(ctx context.Context, host, verb, stdin string) (string, error)

// fleetEnv is everything the verbs touch, injected so the tests run against
// fakes. homelab runs a sub-verb of this same binary; capture returns its
// stdout, otherwise its stdout goes to stderr with its progress. The verbs
// that work on several boxes at once write to stdout and stderr only from
// the calling goroutine.
type fleetEnv struct {
	kv         fleetKV
	client     *http.Client
	bootURL    string
	profileURL string
	cfURL      string
	forgejoURL string
	// headscaleAPI, when set, replaces the API base URL built from Vault's
	// headscale_url (see creds).
	headscaleAPI string
	githubURL    string
	homelab      func(capture bool, args ...string) (string, error)
	ssh          fleetSSH
	// public answers the status code of https://<host>/manifest.json through
	// Cloudflare's edge, as a client sees it.
	public func(host string) (int, error)
	now    func() time.Time
	sleep  func(time.Duration)
	stdout io.Writer
	stderr io.Writer
}

func (e fleetEnv) logf(format string, a ...any) {
	fmt.Fprintf(e.stderr, "homelab fleet: "+format+"\n", a...)
}

// ---- arguments ----------------------------------------------------------------

type fleetAddOpts struct {
	Slug          string
	Serial        string
	Profile       string
	Location      string
	HasLocation   bool
	Timezone      string
	HasTimezone   bool
	ExpiresDays   int
	NoVaultwarden bool
	// Domain and HostPrefix are the box's own; no Domain follows the default.
	Domain     string
	HostPrefix string
}

func validateFleetSlug(slug string) error {
	if !fleetSlugRe().MatchString(slug) {
		return fmt.Errorf("slug %q must match %s: 2 to 31 lower-case letters, digits and dashes, starting with a letter or digit", slug, fleetSlugRe())
	}
	return nil
}

// normalizeFleetSerial upper-cases a Dell service tag and checks it.
func normalizeFleetSerial(raw string) (string, error) {
	s := strings.ToUpper(strings.TrimSpace(raw))
	if !fleetSerialRe().MatchString(s) {
		return "", fmt.Errorf("service tag %q must be 5 to 20 letters and digits", raw)
	}
	return s, nil
}

// fleetWantsHelp reports a -h, --help or -help anywhere in args, so a help
// request never reaches a write.
func fleetWantsHelp(args []string) bool {
	for _, a := range args {
		if a == "-h" || a == "--help" || a == "-help" {
			return true
		}
	}
	return false
}

func parseFleetAddArgs(args []string) (fleetAddOpts, error) {
	o := fleetAddOpts{Timezone: fleetDefaultTimezone, ExpiresDays: fleetDefaultExpiry}
	var pos []string
	hasPrefix := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		name, value, hasValue := flagToken(a)
		if name == "no-vaultwarden" {
			if hasValue {
				return o, fmt.Errorf("--no-vaultwarden takes no value")
			}
			o.NoVaultwarden = true
			continue
		}
		if !hasValue {
			if i+1 >= len(args) || strings.HasPrefix(args[i+1], "-") {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		switch name {
		case "profile":
			o.Profile = value
		case "location":
			o.Location, o.HasLocation = value, true
		case "timezone":
			o.Timezone, o.HasTimezone = value, true
		case "domain":
			o.Domain = strings.ToLower(strings.TrimSpace(value))
		case "host-prefix":
			o.HostPrefix, hasPrefix = strings.ToLower(strings.TrimSpace(value)), true
		case "expires-days":
			n, err := strconv.Atoi(value)
			if err != nil || n < 1 || n > 365 {
				return o, fmt.Errorf("--expires-days must be a whole number from 1 to 365, got %q", value)
			}
			o.ExpiresDays = n
		default:
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	if len(pos) != 2 {
		return o, fmt.Errorf("usage: homelab fleet add <slug> <service-tag> --profile <profile> [--location TEXT] [--timezone TZ] [--expires-days N] [--domain D [--host-prefix P]] [--no-vaultwarden]")
	}
	o.Slug = pos[0]
	if err := validateFleetSlug(o.Slug); err != nil {
		return o, err
	}
	serial, err := normalizeFleetSerial(pos[1])
	if err != nil {
		return o, err
	}
	o.Serial = serial
	if o.Profile == "" {
		return o, fmt.Errorf("--profile is required (a file under profiles/ in ha-fleet/fleet, e.g. wyse-5070)")
	}
	if !fleetProfileRe().MatchString(o.Profile) {
		return o, fmt.Errorf("profile %q is not a plain file name", o.Profile)
	}
	if len(o.Location) > fleetMaxLocation {
		return o, fmt.Errorf("--location is longer than %d characters", fleetMaxLocation)
	}
	if _, err := time.LoadLocation(o.Timezone); err != nil || o.Timezone == "" {
		return o, fmt.Errorf("--timezone %q is not an IANA time zone such as Europe/Sofia", o.Timezone)
	}
	if o.Domain == "" {
		if hasPrefix {
			return o, fmt.Errorf("--host-prefix goes with --domain: a box that follows the fleet default takes the default's prefix")
		}
		return o, nil
	}
	return o, fleetPick{Domain: o.Domain, HostPrefix: o.HostPrefix}.check()
}

func parseFleetRemoveArgs(args []string) (slug string, yes bool, err error) {
	var pos []string
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		switch name, _, _ := flagToken(a); name {
		case "yes", "y":
			yes = true
		default:
			return "", false, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	if len(pos) != 1 {
		return "", false, fmt.Errorf("usage: homelab fleet remove <slug> [--yes]")
	}
	return pos[0], yes, validateFleetSlug(pos[0])
}

// parseFleetResetArgs reads `fleet reset <slug>`: one slug and no flags. The
// fleet manager's Request kind reset runs exactly this.
func parseFleetResetArgs(args []string) (string, error) {
	if len(args) != 1 || strings.HasPrefix(args[0], "-") {
		return "", fmt.Errorf("usage: homelab fleet reset <slug>")
	}
	return args[0], validateFleetSlug(args[0])
}

// ---- the site list ----------------------------------------------------------------

func parseFleetSites(raw string) (map[string]fleetSite, error) {
	sites := map[string]fleetSite{}
	if strings.TrimSpace(raw) == "" {
		return sites, nil
	}
	if err := json.Unmarshal([]byte(raw), &sites); err != nil {
		return nil, fmt.Errorf("%s key sites is not a JSON map of slug to site: %w", fleetSitesPath, err)
	}
	for slug, s := range sites {
		if err := s.check(slug); err != nil {
			return nil, fmt.Errorf("%s: %w", fleetSitesPath, err)
		}
	}
	return sites, nil
}

// readFleetSites reads the site list and the version a write must name. An
// absent path is an empty list. Any key besides "sites" is refused, because
// the check-and-set write replaces the whole secret.
func readFleetSites(kv fleetKV) (map[string]fleetSite, int, error) {
	data, ver, err := kv.Get(fleetSitesPath)
	if errors.Is(err, errFleetNotFound) {
		return map[string]fleetSite{}, ver, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("reading %s: %w", fleetSitesPath, err)
	}
	for k := range data {
		if k != "sites" {
			return nil, 0, fmt.Errorf("%s holds a key %q besides sites; a write would drop it, so stopping", fleetSitesPath, k)
		}
	}
	sites, err := parseFleetSites(data["sites"])
	return sites, ver, err
}

// writeFleetSites is the write of every verb but rename: it refuses while a
// rename is unfinished, because the apply after it would be refused too and
// the change would wait in the site list for the rename's own apply.
func writeFleetSites(kv fleetKV, sites map[string]fleetSite, ver int) error {
	if err := fleetRenameBlock(sites); err != nil {
		return err
	}
	return putFleetSites(kv, sites, ver)
}

// putFleetSites writes the site list with a check-and-set write.
func putFleetSites(kv fleetKV, sites map[string]fleetSite, ver int) error {
	raw, err := json.Marshal(sites)
	if err != nil {
		return err
	}
	if err := kv.PutCAS(fleetSitesPath, map[string]string{"sites": string(raw)}, ver); err != nil {
		if strings.Contains(err.Error(), "check-and-set") {
			return fmt.Errorf("the site list changed while this ran (another fleet command, or the fleet manager?); run the same command again: %w", err)
		}
		return fmt.Errorf("writing %s: %w", fleetSitesPath, err)
	}
	return nil
}

// upsertFleetSite puts the site into sites and reports whether that changed
// anything. A service tag belongs to one slug, and a slug to one box: moving
// a slug to a new box is a remove and an add. Flags left out keep what the
// list already holds, so a re-arm does not need the location retyped.
func upsertFleetSite(sites map[string]fleetSite, o fleetAddOpts) (fleetSite, bool, error) {
	for slug, s := range sites {
		if slug != o.Slug && strings.EqualFold(s.Serial, o.Serial) {
			return fleetSite{}, false, fmt.Errorf("service tag %s already belongs to site %q; remove that site first", o.Serial, slug)
		}
	}
	cur, exists := sites[o.Slug]
	if exists && !strings.EqualFold(cur.Serial, o.Serial) {
		return fleetSite{}, false, fmt.Errorf("site %q is the box with service tag %s; to move it to %s run `homelab fleet remove %s` first",
			o.Slug, cur.Serial, o.Serial, o.Slug)
	}
	next := fleetSite{Serial: o.Serial, Profile: o.Profile, Location: cur.Location, Timezone: cur.Timezone, Own: cur.Own, Tunnels: cur.Tunnels, Exempt: cur.Exempt,
		RenamingTo: cur.RenamingTo, RenamedFrom: cur.RenamedFrom, StoreLoginVersion: cur.StoreLoginVersion, StoreID: cur.StoreID}
	// A new Site gets its store id now; an older one without it keeps using
	// its slug, which `fleet rename` writes into store_id before it moves.
	if !exists {
		next.StoreID = o.Slug
	}
	if o.HasLocation || !exists {
		next.Location = o.Location
	}
	if o.HasTimezone || !exists || next.Timezone == "" {
		next.Timezone = o.Timezone
	}
	if next.Timezone == "" {
		next.Timezone = fleetDefaultTimezone
	}
	sites[o.Slug] = next
	return next, !exists || !next.equal(cur), nil
}

// ---- the bundle ----------------------------------------------------------------------

type fleetLogin struct {
	Username string `json:"username"`
	Password string `json:"password"`
	TOTP     string `json:"totp"`
}

// fleetBundle is what the box claims once and writes to
// /etc/ha-fleet/bundle.json. The field names are the box's contract (the
// fleet repo's roles and tools/ha-bootstrap read them).
type fleetBundle struct {
	Slug             string     `json:"slug"`
	Profile          string     `json:"profile"`
	Timezone         string     `json:"timezone"`
	Hostname         string     `json:"hostname"`
	HeadscaleAuthkey string     `json:"headscale_authkey"`
	TunnelToken      string     `json:"tunnel_token"`
	SiteRepoSSH      string     `json:"site_repo_ssh"`
	DeployKey        string     `json:"deploy_key"`
	HAAdmin          fleetLogin `json:"ha_admin"`
	Installer        fleetLogin `json:"installer"`
	AdminSSHKeys     []string   `json:"admin_ssh_keys"`
	// The fleet user's console password as a crypt hash; the box never
	// holds the password itself.
	ConsolePasswordHash string `json:"console_password_hash"`
	// reset_token and backup, flattened into the bundle.
	fleetBoxReset
}

// fleetBackup is the Site's place in the backup store: the store's base URL
// (no path), the Site's own login and the key its backups are encrypted with.
type fleetBackup struct {
	URL      string `json:"url"`
	Username string `json:"username"`
	Password string `json:"password"`
	Key      string `json:"key"`
}

// fleetBoxReset is what `fleet-ops reset` reads on stdin, and the bundle
// fields of the same names.
type fleetBoxReset struct {
	ResetToken string      `json:"reset_token"`
	Backup     fleetBackup `json:"backup"`
}

// fleetNeed returns a lookup that records each missing or empty key as
// "<where>#<key>" in missing.
func fleetNeed(missing *[]string) func(m map[string]string, where, key string) string {
	return func(m map[string]string, where, key string) string {
		v := m[key]
		if v == "" {
			*missing = append(*missing, where+"#"+key)
		}
		return v
	}
}

// fleetStoreURL is the store's base URL from secret/ha-fleet-backups#url:
// https, a host, and no path once a trailing slash is trimmed.
func fleetStoreURL(raw string) (string, error) {
	trimmed := strings.TrimRight(raw, "/")
	u, err := url.Parse(trimmed)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.Path != "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", fmt.Errorf("%s#url must be an https URL with no path", fleetBackupsPath)
	}
	return trimmed, nil
}

// buildFleetBoxReset maps the site secret and the store secret onto the
// Reset fields; need records a missing key.
func buildFleetBoxReset(slug string, site, store map[string]string, need func(m map[string]string, where, key string) string) (fleetBoxReset, error) {
	sitePath := fleetVaultPrefix + slug
	r := fleetBoxReset{
		ResetToken: need(site, sitePath, "reset_token"),
		Backup: fleetBackup{
			URL:      need(store, fleetBackupsPath, "url"),
			Username: need(site, sitePath, "store_username"),
			Password: need(site, sitePath, "store_password"),
			Key:      need(site, sitePath, "backup_key"),
		},
	}
	if r.Backup.URL == "" {
		return r, nil
	}
	u, err := fleetStoreURL(r.Backup.URL)
	r.Backup.URL = u
	return r, err
}

// buildFleetBundle maps the site's Vault secret and the store secret onto
// the bundle. A missing key is an error that names the key, never a value.
func buildFleetBundle(slug, profile, timezone string, site, store map[string]string, adminKeys, authkey string) (fleetBundle, error) {
	var missing []string
	need := fleetNeed(&missing)
	reset, err := buildFleetBoxReset(slug, site, store, need)
	if err != nil {
		return fleetBundle{}, err
	}
	sitePath := fleetVaultPrefix + slug
	b := fleetBundle{
		Slug:             slug,
		Profile:          profile,
		Timezone:         timezone,
		Hostname:         need(site, sitePath, "hostname"),
		HeadscaleAuthkey: authkey,
		TunnelToken:      need(site, sitePath, "tunnel_token"),
		SiteRepoSSH:      need(site, sitePath, "site_repo_ssh"),
		DeployKey:        need(site, sitePath, "deploy_key_private"),
		HAAdmin: fleetLogin{
			Username: need(site, sitePath, "ha_admin_username"),
			Password: need(site, sitePath, "ha_admin_password"),
			TOTP:     need(site, sitePath, "ha_admin_totp"),
		},
		Installer: fleetLogin{
			Username: need(site, sitePath, "installer_username"),
			Password: need(site, sitePath, "installer_password"),
			TOTP:     need(site, sitePath, "installer_totp"),
		},
		ConsolePasswordHash: need(site, sitePath, "console_password_hash"),
		fleetBoxReset:       reset,
	}
	for _, line := range strings.Split(adminKeys, "\n") {
		if k := strings.TrimSpace(line); k != "" && !strings.HasPrefix(k, "#") {
			b.AdminSSHKeys = append(b.AdminSSHKeys, k)
		}
	}
	if len(missing) > 0 {
		return fleetBundle{}, fmt.Errorf("missing or empty in Vault: %s", strings.Join(missing, ", "))
	}
	if authkey == "" {
		return fleetBundle{}, fmt.Errorf("no Headscale key")
	}
	if len(b.AdminSSHKeys) == 0 {
		return fleetBundle{}, fmt.Errorf("%s_admins#ssh_keys holds no key; the box would have no admin login", fleetVaultPrefix)
	}
	return b, nil
}

// readFleetStore reads secret/ha-fleet-backups. An absent path reads as
// empty, so the caller's need names the missing keys.
func readFleetStore(kv fleetKV) (map[string]string, error) {
	store, _, err := kv.Get(fleetBackupsPath)
	if errors.Is(err, errFleetNotFound) {
		return map[string]string{}, nil
	}
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", fleetBackupsPath, err)
	}
	return store, nil
}

// ---- fleet add -----------------------------------------------------------------------

func fleetAdd(e fleetEnv, o fleetAddOpts) error {
	// 1. Everything that can fail without side effects goes first.
	if err := e.checkProfile(o.Profile); err != nil {
		return err
	}
	creds, err := e.creds()
	if err != nil {
		return err
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	cur, existed := sites[o.Slug]
	var own *fleetPlace
	if o.Domain != "" {
		token, err := e.fleetSeedToken()
		if err != nil {
			return err
		}
		place, err := e.pickFleetPlace(token, fleetPick{Domain: o.Domain, HostPrefix: o.HostPrefix})
		if err != nil {
			return err
		}
		if existed && (cur.Own == nil || *cur.Own != place) {
			return fmt.Errorf("site %s already exists at %s; to move it run homelab fleet domain set %s %s --host-prefix=%s",
				o.Slug, cur.live().hostname(o.Slug), o.Slug, place.Domain, place.HostPrefix)
		}
		own = &place
	}
	var start fleetPlace
	if !existed {
		def, _, err := readFleetDefault(e.kv)
		if err != nil {
			return err
		}
		want, ok := fleetSite{Own: own}.want(def)
		if !ok {
			return fmt.Errorf("no fleet default domain is set: run homelab fleet domain default <domain> first, or pass --domain")
		}
		start = want
	}

	// 2. The site list, with a check-and-set write. A new site gets its
	// first tunnel where it belongs.
	site, changed, err := upsertFleetSite(sites, o)
	if err != nil {
		return err
	}
	if !existed {
		site.Own = own
		site.Tunnels = []fleetTunnel{{Gen: 1, fleetPlace: start}}
		sites[o.Slug] = site
	}
	if changed {
		if err := writeFleetSites(e.kv, sites, ver); err != nil {
			return err
		}
		e.logf("site list: %s set to service tag %s, profile %s", o.Slug, o.Serial, o.Profile)
	} else {
		e.logf("site list: %s already set; re-arming", o.Slug)
	}

	// 3. The stack makes the tunnel, DNS name, site repo and logins.
	if err := e.applyFleet("fix it and run the same fleet add again"); err != nil {
		return err
	}
	// The Site repo's private GitHub copy; a failure is only a warning.
	e.mirrorFleetSite(o.Slug, "")

	// 4. A single-use Headscale key, the bundle, and the boot server entry.
	armed, siteData, err := e.armFleetSite(creds, o.Slug, site, o.ExpiresDays)
	if err != nil {
		return err
	}
	e.logf("boot server: %s %s until %s", o.Serial, armed.State, armed.ExpiresAt)

	// 5. The site's admin login goes to Vaultwarden, unless the caller keeps
	// it in the fleet manager only.
	host, user := siteData["hostname"], siteData["ha_admin_username"]
	login := "Vault " + fleetLoginPrefix + o.Slug + " (the fleet manager shows it)"
	if !o.NoVaultwarden {
		if err := fleetVaultwarden(e, o.Slug, host, user); err != nil {
			return fmt.Errorf("the box is armed, but the admin login did not reach Vaultwarden: %w; run the same fleet add again to finish (it re-arms the box)", err)
		}
		login = "Vaultwarden item " + host
	}

	// 6. What the Admin and the Installer need.
	fmt.Fprintf(e.stdout, "site %s is armed\n", o.Slug)
	fmt.Fprintf(e.stdout, "  url          %s\n", "https://"+host)
	fmt.Fprintf(e.stdout, "  service tag  %s\n", o.Serial)
	fmt.Fprintf(e.stdout, "  expires      %s (the box must boot the USB stick before then)\n", armed.ExpiresAt)
	fmt.Fprintf(e.stdout, "  admin login  %s, user %s\n", login, user)
	fmt.Fprintln(e.stdout, "Installer: plug in power, Ethernet and the USB stick; press F12 once and pick the USB stick.")
	return nil
}

// applyFleet runs `homelab tf apply ha-fleet`; hint says what to do when it
// fails. It refuses while a rename is unfinished: the stack's precondition
// would fail the plan anyway. The rename's own apply runs after its site
// list write cleared the mark.
func (e fleetEnv) applyFleet(hint string) error {
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	if err := fleetRenameBlock(sites); err != nil {
		return err
	}
	e.logf("applying stack %s", fleetStack)
	if _, err := e.homelab(false, "tf", "apply", fleetStack, "--non-interactive"); err != nil {
		return fmt.Errorf("homelab tf apply %s failed; %s: %w", fleetStack, hint, err)
	}
	return nil
}

type fleetArmed struct {
	State     string `json:"state"`
	ExpiresAt string `json:"expires_at"`
}

// armFleetSite builds the bundle from the site's secrets and a new
// single-use Headscale key, and puts it on the boot server. It returns the
// site secret it read. It writes nothing to stdout or stderr, so the verbs
// that work on several boxes can run it in parallel.
func (e fleetEnv) armFleetSite(creds fleetCreds, slug string, site fleetSite, days int) (fleetArmed, map[string]string, error) {
	sitePath := fleetVaultPrefix + slug
	siteData, _, err := e.kv.Get(sitePath)
	if err != nil {
		return fleetArmed{}, nil, fmt.Errorf("reading %s after the apply: %w", sitePath, err)
	}
	admins, _, err := e.kv.Get(fleetVaultPrefix + "_admins")
	if err != nil {
		return fleetArmed{}, nil, fmt.Errorf("reading %s_admins: %w", fleetVaultPrefix, err)
	}
	store, err := readFleetStore(e.kv)
	if err != nil {
		return fleetArmed{}, nil, err
	}
	authkey, err := e.mintAuthkey(creds, e.now().Add(time.Duration(days)*24*time.Hour))
	if err != nil {
		return fleetArmed{}, nil, err
	}
	bundle, err := buildFleetBundle(slug, site.Profile, site.Timezone, siteData, store, admins["ssh_keys"], authkey)
	if err != nil {
		return fleetArmed{}, nil, err
	}
	// The Recovery key goes next to the bundle, never into it: the box
	// fetches it once during the install and never stores it.
	recovery, err := e.fleetRecoveryKey(slug, site.Serial)
	if err != nil {
		return fleetArmed{}, nil, err
	}
	var armed fleetArmed
	body := map[string]any{
		"slug":            slug,
		"location":        site.Location,
		"profile":         site.Profile,
		"bundle":          bundle,
		"recovery_key":    recovery,
		"expires_in_days": days,
	}
	if _, err := fleetHTTP(e.client, http.MethodPut, e.bootURL+"/api/admin/entries/"+site.Serial, creds.bootToken, body, &armed); err != nil {
		return fleetArmed{}, nil, fmt.Errorf("arming the box on the boot server: %w", err)
	}
	return armed, siteData, nil
}

// rearmFleetSite puts a new bundle on the boot server for a box that is
// armed and has not claimed the old one, keeping the rest of its window.
func (e fleetEnv) rearmFleetSite(creds fleetCreds, slug string, site fleetSite, entry fleetEntry) error {
	exp, err := time.Parse(time.RFC3339, entry.ExpiresAt)
	if err != nil {
		return fmt.Errorf("boot server entry %s has an unreadable expiry %q", entry.Serial, entry.ExpiresAt)
	}
	left := exp.Sub(e.now())
	if left <= 0 {
		return fmt.Errorf("the boot server entry of %s expired on %s; re-arm it with homelab fleet add", slug, entry.ExpiresAt)
	}
	days := min(int((left+24*time.Hour-1)/(24*time.Hour)), 365)
	_, _, err = e.armFleetSite(creds, slug, site, days)
	return err
}

// fleetVaultwarden creates or updates the site's admin login in the
// caller's Vaultwarden, with the box's console password as a field and no
// TOTP, and checks that it reads back.
func fleetVaultwarden(e fleetEnv, slug, host, user string) error {
	names, err := e.homelab(true, "vault", "list", "--search", host)
	if err != nil {
		return fmt.Errorf("homelab vault list: %w", err)
	}
	// Each line is "<name> (<item id>)".
	exists := false
	for _, line := range strings.Split(names, "\n") {
		if name, _, _ := strings.Cut(line, " ("); strings.TrimSpace(name) == host {
			exists = true
		}
	}
	sitePath := fleetVaultPrefix + slug
	args := []string{"vault", "put", host,
		"--from-kv", sitePath + "#ha_admin_password",
		"--username", user,
		"--uri", "https://" + host,
		// No 2FA on the fleet's Home Assistant logins for now (ha-fleet/fleet
		// tools/ha-bootstrap); --no-totp also clears an item made before.
		"--no-totp",
		"--field-from-kv", "Console login fleet=" + sitePath + "#console_password"}
	if exists {
		args = append(args, "--update")
	}
	if _, err := e.homelab(false, args...); err != nil {
		return fmt.Errorf("homelab vault put: %w", err)
	}
	got, err := e.homelab(true, "vault", "get", host, "--field", "username")
	if err != nil {
		return fmt.Errorf("homelab vault get: %w", err)
	}
	if strings.TrimSpace(got) != user {
		return fmt.Errorf("Vaultwarden item %s reads back user %q, want %q", host, strings.TrimSpace(got), user)
	}
	e.logf("vaultwarden: %s %s", host, map[bool]string{true: "updated", false: "created"}[exists])
	return nil
}

// ---- fleet remove ---------------------------------------------------------------------

func fleetRemove(e fleetEnv, slug string) error {
	if err := validateFleetSlug(slug); err != nil {
		return err
	}
	creds, err := e.creds()
	if err != nil {
		return err
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, listed := sites[slug]
	if err := fleetRenameBlock(sites); err != nil {
		return err
	}

	// A box that is still on the VPN keeps its tunnel connected, and
	// Cloudflare refuses to delete a connected tunnel: stop before any write.
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	for _, n := range siteNodes(nodes, slug, site.RenamingTo) {
		if n.Online {
			return fmt.Errorf("site %s is online on the VPN (node %s); power the box off, wait until homelab fleet status shows it offline, and run the same fleet remove again", slug, n.GivenName)
		}
	}

	var done []string

	// The boot entry first, so the box cannot claim a bundle while the rest goes.
	entries, err := e.bootEntries(creds)
	if err != nil {
		return fmt.Errorf("listing boot server entries: %w", err)
	}
	serials := map[string]bool{}
	if listed {
		serials[site.Serial] = true
	}
	for _, en := range entries {
		if en.Slug == slug {
			serials[en.Serial] = true
		}
	}
	for _, s := range sortedKeys(serials) {
		status, err := fleetHTTP(e.client, http.MethodDelete, e.bootURL+"/api/admin/entries/"+s, creds.bootToken, nil, nil, http.StatusNotFound)
		if err != nil {
			return fmt.Errorf("deleting boot server entry %s: %w", s, err)
		}
		if status != http.StatusNotFound {
			done = append(done, "boot server entry "+s+" deleted")
		}
	}

	// Its Headscale nodes.
	for _, n := range siteNodes(nodes, slug, site.RenamingTo) {
		if _, err := fleetHTTP(e.client, http.MethodDelete, creds.headscaleAPI+"/node/"+string(n.ID), creds.headscaleKey, nil, nil, http.StatusNotFound); err != nil {
			return fmt.Errorf("deleting Headscale node %s: %w", n.ID, err)
		}
		done = append(done, fmt.Sprintf("Headscale node %s (id %s) deleted", n.GivenName, n.ID))
	}

	// Read the site's secret before the apply destroys it: it names the
	// Vaultwarden item.
	siteData, _, err := e.kv.Get(fleetVaultPrefix + slug)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s%s: %w", fleetVaultPrefix, slug, err)
	}

	if listed {
		delete(sites, slug)
		if err := writeFleetSites(e.kv, sites, ver); err != nil {
			return err
		}
		done = append(done, "site list entry "+slug+" removed")
	}

	// Always apply: a failed apply can destroy the secrets and leave the
	// tunnel, so nothing outside the stack's state says whether one is due.
	// The apply is a no-op when the site is already gone.
	e.logf("applying stack %s, which destroys the tunnels, DNS names, site repo and secrets of %s", fleetStack, slug)
	if _, err := e.homelab(false, "tf", "apply", fleetStack, "--non-interactive"); err != nil {
		return fmt.Errorf("homelab tf apply %s failed; Cloudflare refuses to delete the tunnel of a box that is still online, so power the box off, wait a few minutes and run the same fleet remove again: %w", fleetStack, err)
	}
	done = append(done, "stack "+fleetStack+" applied: no tunnel, DNS name, site repo ha-fleet/site-"+slug+" or "+fleetVaultPrefix+slug+" left")

	// The repo's GitHub copy is archived and kept, once the apply has
	// stopped the Site: a Site whose remove failed keeps pushing to it. A
	// failure is only a warning.
	var warnings []string
	if what, err := e.archiveFleetCopy(slug); err != nil {
		warnings = append(warnings, fmt.Sprintf("warning: GitHub copy %s/site-%s not archived (%v); archive it on GitHub", fleetGitHubOwner, slug, err))
	} else if what != "" {
		done = append(done, what)
	}

	// The stack does not own the Recovery keys, so they go last, once the
	// rest is gone.
	destroyed, err := e.destroyFleetRecoveryKeys(slug)
	if err != nil {
		return fmt.Errorf("the site is gone, but its recovery keys are not: %w; run the same fleet remove again", err)
	}
	if destroyed {
		done = append(done, "recovery keys "+fleetRecoveryPrefix+slug+" destroyed, every version")
	}
	fmt.Fprintf(e.stdout, "removed site %s:\n", slug)
	for _, d := range done {
		fmt.Fprintf(e.stdout, "  %s\n", d)
	}
	host := siteData["hostname"]
	if host == "" && listed {
		host = site.live().hostname(slug)
	}
	if host != "" {
		fmt.Fprintf(e.stdout, "  a Vaultwarden item %s, if fleet add made one, is kept: homelab vault has no delete verb, so delete it in the Vaultwarden app\n", host)
	}
	for _, w := range warnings {
		fmt.Fprintln(e.stdout, w)
	}
	return nil
}

// ---- fleet list -----------------------------------------------------------------------

// fleetRow is one line of `fleet list`. It carries no secret and no location.
type fleetRow struct {
	Slug    string `json:"slug"`
	Serial  string `json:"serial"`
	Profile string `json:"profile"`
	URL     string `json:"url"`
	Boot    string `json:"boot"`
	Node    string `json:"node"`
}

func fleetListRows(e fleetEnv) ([]fleetRow, error) {
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return nil, err
	}
	creds, err := e.creds()
	if err != nil {
		return nil, err
	}
	entries, bootErr := e.bootEntries(creds)
	if bootErr != nil {
		e.logf("boot server unreachable, state unknown: %v", bootErr)
	}
	nodes, hsErr := e.headscaleNodes(creds)
	if hsErr != nil {
		e.logf("Headscale unreachable, node status unknown: %v", hsErr)
	}
	bySerial := map[string]fleetEntry{}
	for _, en := range entries {
		bySerial[en.Serial] = en
	}
	bootState := func(en fleetEntry, ok bool) string {
		switch {
		case bootErr != nil:
			return "unknown"
		case !ok:
			return "no entry"
		}
		if t, err := time.Parse(time.RFC3339, en.ExpiresAt); err == nil && en.State == "allowed" && t.Before(e.now()) {
			return "allowed (expired)"
		}
		return en.State
	}
	nodeState := func(slug, renamingTo string) string {
		if hsErr != nil {
			return "unknown"
		}
		ns := siteNodes(nodes, slug, renamingTo)
		if len(ns) == 0 {
			return "no node"
		}
		state := "offline"
		for _, n := range ns {
			if n.Online {
				state = "online"
			}
		}
		if len(ns) > 1 {
			state += fmt.Sprintf(" (%d nodes)", len(ns))
		}
		return state
	}

	slugs := make([]string, 0, len(sites))
	for s := range sites {
		slugs = append(slugs, s)
	}
	sort.Strings(slugs)
	var rows []fleetRow
	seen := map[string]bool{}
	for _, slug := range slugs {
		s := sites[slug]
		url := "-"
		if d, _, err := e.kv.Get(fleetVaultPrefix + slug); err == nil && d["url"] != "" {
			url = d["url"]
		}
		en, ok := bySerial[s.Serial]
		seen[s.Serial] = true
		rows = append(rows, fleetRow{Slug: slug, Serial: s.Serial, Profile: s.Profile, URL: url,
			Boot: bootState(en, ok), Node: nodeState(slug, s.RenamingTo)})
	}
	// A boot entry no site owns is drift worth seeing.
	for _, en := range entries {
		if seen[en.Serial] {
			continue
		}
		rows = append(rows, fleetRow{Slug: en.Slug, Serial: en.Serial, Profile: en.Profile, URL: "-",
			Boot: bootState(en, true) + " (not in the site list)", Node: nodeState(en.Slug, "")})
	}
	return rows, nil
}

func fleetList(e fleetEnv, asJSON bool) error {
	rows, err := fleetListRows(e)
	if err != nil {
		return err
	}
	if asJSON {
		if rows == nil {
			rows = []fleetRow{}
		}
		raw, err := json.MarshalIndent(rows, "", "  ")
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
	}
	if len(rows) == 0 {
		fmt.Fprintln(e.stdout, "no sites")
		return nil
	}
	tw := tabwriter.NewWriter(e.stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "SLUG\tSERVICE TAG\tPROFILE\tURL\tBOOT\tNODE")
	for _, r := range rows {
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\n", r.Slug, r.Serial, r.Profile, r.URL, r.Boot, r.Node)
	}
	return tw.Flush()
}
