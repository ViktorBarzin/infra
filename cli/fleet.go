package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"
)

// The ha-fleet verbs: allow-list, list and retire the Home Assistant boxes at
// client sites (docs/architecture/ha-fleet.md). A site is one entry in the
// Vault map secret/ha-fleet/_sites; stacks/ha-fleet turns each entry into a
// tunnel, a DNS name, a site repo and the site's logins, and the boot server
// (fleet-boot.viktorbarzin.me) hands the box its sealed bundle once.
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
	// The boot server keeps a location of at most 500 characters.
	fleetMaxLocation = 500
)

var (
	// The same patterns the boot server enforces (fleet-boot fleet.server.ts).
	fleetSlugRe   = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,30}$`)
	fleetSerialRe = regexp.MustCompile(`^[A-Z0-9]{5,20}$`)
	// A profile is a file name in the fleet repo; keep it a plain name.
	fleetProfileRe = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)

	errFleetNotFound = errors.New("no secret at that path")
)

// fleetSite is one value of the _sites map. The field names are what
// stacks/ha-fleet and the boot server read.
type fleetSite struct {
	Serial   string `json:"serial"`
	Profile  string `json:"profile"`
	Location string `json:"location"`
	Timezone string `json:"timezone"`
}

// fleetKV is the slice of Vault KV-v2 the fleet verbs use. Get returns
// errFleetNotFound for an absent path, with the version a check-and-set
// write must name (0 when the path never existed).
type fleetKV interface {
	Get(path string) (data map[string]string, version int, err error)
	PutCAS(path, key, value string, cas int) error
}

// fleetEnv is everything the verbs touch, injected so the tests run against
// fakes. homelab runs a sub-verb of this same binary; capture returns its
// stdout, otherwise its stdout goes to stderr with its progress.
type fleetEnv struct {
	kv         fleetKV
	client     *http.Client
	bootURL    string
	profileURL string
	homelab    func(capture bool, args ...string) (string, error)
	now        func() time.Time
	stdout     io.Writer
	stderr     io.Writer
}

func (e fleetEnv) logf(format string, a ...any) {
	fmt.Fprintf(e.stderr, "homelab fleet: "+format+"\n", a...)
}

// ---- arguments ----------------------------------------------------------------

type fleetAddOpts struct {
	Slug        string
	Serial      string
	Profile     string
	Location    string
	HasLocation bool
	Timezone    string
	HasTimezone bool
	ExpiresDays int
}

func validateFleetSlug(slug string) error {
	if !fleetSlugRe.MatchString(slug) {
		return fmt.Errorf("slug %q must match %s (a neutral code, never the client's name)", slug, fleetSlugRe)
	}
	return nil
}

// normalizeFleetSerial upper-cases a Dell service tag and checks it.
func normalizeFleetSerial(raw string) (string, error) {
	s := strings.ToUpper(strings.TrimSpace(raw))
	if !fleetSerialRe.MatchString(s) {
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
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		name, value, hasValue := flagToken(a)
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
		return o, fmt.Errorf("usage: homelab fleet add <slug> <service-tag> --profile <profile> [--location TEXT] [--timezone TZ] [--expires-days N]")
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
	if !fleetProfileRe.MatchString(o.Profile) {
		return o, fmt.Errorf("profile %q is not a plain file name", o.Profile)
	}
	if len(o.Location) > fleetMaxLocation {
		return o, fmt.Errorf("--location is longer than %d characters", fleetMaxLocation)
	}
	if _, err := time.LoadLocation(o.Timezone); err != nil || o.Timezone == "" {
		return o, fmt.Errorf("--timezone %q is not an IANA time zone such as Europe/Sofia", o.Timezone)
	}
	return o, nil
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

// ---- the site list ----------------------------------------------------------------

func parseFleetSites(raw string) (map[string]fleetSite, error) {
	sites := map[string]fleetSite{}
	if strings.TrimSpace(raw) == "" {
		return sites, nil
	}
	if err := json.Unmarshal([]byte(raw), &sites); err != nil {
		return nil, fmt.Errorf("%s key sites is not a JSON map of slug to site: %w", fleetSitesPath, err)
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

func writeFleetSites(kv fleetKV, sites map[string]fleetSite, ver int) error {
	raw, err := json.Marshal(sites)
	if err != nil {
		return err
	}
	if err := kv.PutCAS(fleetSitesPath, "sites", string(raw), ver); err != nil {
		if strings.Contains(err.Error(), "check-and-set") {
			return fmt.Errorf("the site list changed while this ran (another fleet add or remove?); nothing was applied, run the same command again: %w", err)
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
	next := fleetSite{Serial: o.Serial, Profile: o.Profile, Location: cur.Location, Timezone: cur.Timezone}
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
	return next, !exists || next != cur, nil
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
}

// buildFleetBundle maps the Vault secrets onto the bundle. A missing key is
// an error that names the key, never a value.
func buildFleetBundle(slug, profile, timezone string, site, installer map[string]string, adminKeys, authkey string) (fleetBundle, error) {
	var missing []string
	need := func(m map[string]string, where, key string) string {
		v := m[key]
		if v == "" {
			missing = append(missing, where+"#"+key)
		}
		return v
	}
	sitePath := fleetVaultPrefix + slug
	instPath := fleetVaultPrefix + "_installer"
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
			Username: need(installer, instPath, "username"),
			Password: need(installer, instPath, "password"),
			TOTP:     need(installer, instPath, "totp_secret"),
		},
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

// ---- HTTP --------------------------------------------------------------------------

// fleetHTTP sends one request with a bearer token and decodes a JSON answer
// into out. It returns the status; a status outside 2xx is an error unless
// the caller lists it in ok.
func fleetHTTP(c *http.Client, method, url, token string, body, out any, ok ...int) (int, error) {
	var rd io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		rd = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, url, rd)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("User-Agent", homelabUserAgent())
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.Do(req)
	if err != nil {
		return 0, fmt.Errorf("%s %s: %w", method, url, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	for _, s := range ok {
		if resp.StatusCode == s {
			return resp.StatusCode, nil
		}
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		msg := strings.TrimSpace(string(raw))
		if len(msg) > 200 {
			msg = msg[:200] + "..."
		}
		return resp.StatusCode, fmt.Errorf("%s %s: HTTP %d %s", method, url, resp.StatusCode, msg)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			return resp.StatusCode, fmt.Errorf("%s %s: unreadable answer: %w", method, url, err)
		}
	}
	return resp.StatusCode, nil
}

func (e fleetEnv) checkProfile(profile string) error {
	url := e.profileURL + profile + ".yml"
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", homelabUserAgent())
	resp, err := e.client.Do(req)
	if err != nil {
		return fmt.Errorf("checking profile %q: %w", profile, err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("profile %q: %s answered HTTP %d (profiles live in ha-fleet/fleet under profiles/)", profile, url, resp.StatusCode)
	}
	return nil
}

// fleetCreds are the two API tokens, read from Vault before anything is written.
type fleetCreds struct {
	bootToken    string
	headscaleAPI string // base URL ending in /api/v1
	headscaleKey string
}

func readFleetCreds(kv fleetKV) (fleetCreds, error) {
	boot, _, err := kv.Get(fleetVaultPrefix + "_boot")
	if err != nil {
		return fleetCreds{}, fmt.Errorf("reading %s_boot: %w", fleetVaultPrefix, err)
	}
	prov, _, err := kv.Get(fleetVaultPrefix + "_provisioner")
	if err != nil {
		return fleetCreds{}, fmt.Errorf("reading %s_provisioner: %w", fleetVaultPrefix, err)
	}
	c := fleetCreds{
		bootToken:    boot["FLEET_ADMIN_TOKEN"],
		headscaleAPI: strings.TrimRight(prov["headscale_url"], "/") + "/api/v1",
		headscaleKey: prov["headscale_api_key"],
	}
	if c.bootToken == "" || c.headscaleKey == "" || prov["headscale_url"] == "" {
		return fleetCreds{}, fmt.Errorf("%s_boot#FLEET_ADMIN_TOKEN, _provisioner#headscale_url or _provisioner#headscale_api_key is empty", fleetVaultPrefix)
	}
	return c, nil
}

// fleetEntry is one boot server entry as the admin list returns it. The
// location is in the answer too and is deliberately not decoded.
type fleetEntry struct {
	Serial    string `json:"serial"`
	Slug      string `json:"slug"`
	Profile   string `json:"profile"`
	State     string `json:"state"`
	ExpiresAt string `json:"expires_at"`
}

func (e fleetEnv) bootEntries(c fleetCreds) ([]fleetEntry, error) {
	var out struct {
		Entries []fleetEntry `json:"entries"`
	}
	_, err := fleetHTTP(e.client, http.MethodGet, e.bootURL+"/api/admin/entries", c.bootToken, nil, &out)
	return out.Entries, err
}

// headscaleID reads a node id written as a string or a number.
type headscaleID string

func (h *headscaleID) UnmarshalJSON(b []byte) error {
	*h = headscaleID(strings.Trim(string(b), `"`))
	return nil
}

type headscaleNode struct {
	ID        headscaleID `json:"id"`
	Name      string      `json:"name"`
	GivenName string      `json:"givenName"`
	Online    bool        `json:"online"`
	Tags      []string    `json:"tags"`
}

func (e fleetEnv) headscaleNodes(c fleetCreds) ([]headscaleNode, error) {
	var out struct {
		Nodes []headscaleNode `json:"nodes"`
	}
	_, err := fleetHTTP(e.client, http.MethodGet, c.headscaleAPI+"/node", c.headscaleKey, nil, &out)
	return out.Nodes, err
}

// siteNodes are the nodes of one site: the box joins as fleet-<slug> with
// tag:fleet (fleet repo, roles/tailscale). A reinstall can get a suffixed
// given name, so the raw host name counts too.
func siteNodes(nodes []headscaleNode, slug string) []headscaleNode {
	host := "fleet-" + slug
	var out []headscaleNode
	for _, n := range nodes {
		if (n.Name == host || n.GivenName == host) && contains(n.Tags, fleetTag) {
			out = append(out, n)
		}
	}
	return out
}

func (e fleetEnv) mintAuthkey(c fleetCreds, expires time.Time) (string, error) {
	var out struct {
		PreAuthKey struct {
			Key string `json:"key"`
		} `json:"preAuthKey"`
	}
	body := map[string]any{
		"reusable":   false,
		"ephemeral":  false,
		"expiration": expires.UTC().Format(time.RFC3339),
		"aclTags":    []string{fleetTag},
	}
	if _, err := fleetHTTP(e.client, http.MethodPost, c.headscaleAPI+"/preauthkey", c.headscaleKey, body, &out); err != nil {
		return "", fmt.Errorf("minting the Headscale key: %w", err)
	}
	if out.PreAuthKey.Key == "" {
		return "", fmt.Errorf("Headscale answered without a key")
	}
	return out.PreAuthKey.Key, nil
}

// ---- fleet add -----------------------------------------------------------------------

func fleetAdd(e fleetEnv, o fleetAddOpts) error {
	// 1. Everything that can fail without side effects goes first.
	if err := e.checkProfile(o.Profile); err != nil {
		return err
	}
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}

	// 2. The site list, with a check-and-set write.
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, changed, err := upsertFleetSite(sites, o)
	if err != nil {
		return err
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
	e.logf("applying stack %s", fleetStack)
	if _, err := e.homelab(false, "tf", "apply", fleetStack, "--non-interactive"); err != nil {
		return fmt.Errorf("homelab tf apply %s failed; fix it and run the same fleet add again: %w", fleetStack, err)
	}

	// 4. The site's secrets and a single-use Headscale key.
	sitePath := fleetVaultPrefix + o.Slug
	siteData, _, err := e.kv.Get(sitePath)
	if err != nil {
		return fmt.Errorf("reading %s after the apply: %w", sitePath, err)
	}
	installer, _, err := e.kv.Get(fleetVaultPrefix + "_installer")
	if err != nil {
		return fmt.Errorf("reading %s_installer: %w", fleetVaultPrefix, err)
	}
	admins, _, err := e.kv.Get(fleetVaultPrefix + "_admins")
	if err != nil {
		return fmt.Errorf("reading %s_admins: %w", fleetVaultPrefix, err)
	}
	expires := e.now().Add(time.Duration(o.ExpiresDays) * 24 * time.Hour)
	authkey, err := e.mintAuthkey(creds, expires)
	if err != nil {
		return err
	}

	// 5. The bundle.
	bundle, err := buildFleetBundle(o.Slug, o.Profile, site.Timezone, siteData, installer, admins["ssh_keys"], authkey)
	if err != nil {
		return err
	}

	// 6. Arm the box.
	var armed struct {
		State     string `json:"state"`
		ExpiresAt string `json:"expires_at"`
	}
	body := map[string]any{
		"slug":            o.Slug,
		"location":        site.Location,
		"profile":         o.Profile,
		"bundle":          bundle,
		"expires_in_days": o.ExpiresDays,
	}
	if _, err := fleetHTTP(e.client, http.MethodPut, e.bootURL+"/api/admin/entries/"+o.Serial, creds.bootToken, body, &armed); err != nil {
		return fmt.Errorf("arming the box on the boot server: %w", err)
	}
	e.logf("boot server: %s %s until %s", o.Serial, armed.State, armed.ExpiresAt)

	// 7. The site's admin login goes to Vaultwarden.
	host, user := siteData["hostname"], siteData["ha_admin_username"]
	if err := fleetVaultwarden(e, o.Slug, host, user); err != nil {
		return fmt.Errorf("the box is armed, but the admin login did not reach Vaultwarden: %w; run the same fleet add again to finish (it re-arms the box)", err)
	}

	// 8. What the Admin and the Installer need.
	fmt.Fprintf(e.stdout, "site %s is armed\n", o.Slug)
	fmt.Fprintf(e.stdout, "  url          %s\n", "https://"+host)
	fmt.Fprintf(e.stdout, "  service tag  %s\n", o.Serial)
	fmt.Fprintf(e.stdout, "  expires      %s (the box must boot the USB stick before then)\n", armed.ExpiresAt)
	fmt.Fprintf(e.stdout, "  admin login  Vaultwarden item %s, user %s\n", host, user)
	fmt.Fprintln(e.stdout, "Installer: plug in power, Ethernet and the USB stick; press F12 once and pick the USB stick.")
	return nil
}

// fleetVaultwarden creates or updates the site's admin login in the
// caller's Vaultwarden and checks that it reads back.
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
		"--totp-from-kv", sitePath + "#ha_admin_totp"}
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
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, listed := sites[slug]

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
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	for _, n := range siteNodes(nodes, slug) {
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
	e.logf("applying stack %s, which destroys the tunnel, DNS name, site repo and secrets of %s", fleetStack, slug)
	if _, err := e.homelab(false, "tf", "apply", fleetStack, "--non-interactive"); err != nil {
		return fmt.Errorf("homelab tf apply %s failed; Cloudflare refuses to delete the tunnel of a box that is still online, so power the box off, wait a few minutes and run the same fleet remove again: %w", fleetStack, err)
	}
	done = append(done, "stack "+fleetStack+" applied: no tunnel, DNS name, site repo ha-fleet/site-"+slug+" or "+fleetVaultPrefix+slug+" left")
	fmt.Fprintf(e.stdout, "removed site %s:\n", slug)
	for _, d := range done {
		fmt.Fprintf(e.stdout, "  %s\n", d)
	}
	host := siteData["hostname"]
	if host == "" {
		host = "fleet-" + slug + ".viktorbarzin.me"
	}
	fmt.Fprintf(e.stdout, "  Vaultwarden item %s kept: homelab vault has no delete verb, so delete it in the Vaultwarden app\n", host)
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
	creds, err := readFleetCreds(e.kv)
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
	nodeState := func(slug string) string {
		if hsErr != nil {
			return "unknown"
		}
		ns := siteNodes(nodes, slug)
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
			Boot: bootState(en, ok), Node: nodeState(slug)})
	}
	// A boot entry no site owns is drift worth seeing.
	for _, en := range entries {
		if seen[en.Serial] {
			continue
		}
		rows = append(rows, fleetRow{Slug: en.Slug, Serial: en.Serial, Profile: en.Profile, URL: "-",
			Boot: bootState(en, true) + " (not in the site list)", Node: nodeState(en.Slug)})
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

// ---- the real Vault adapter -------------------------------------------------------------

// parseFleetKV reads a `vault kv get -format=json` envelope into string
// values (a non-string value keeps its JSON text) and the version. A deleted
// latest version reads as absent.
func parseFleetKV(out string) (map[string]string, int, error) {
	var env struct {
		Data struct {
			Data     map[string]json.RawMessage `json:"data"`
			Metadata struct {
				Version int `json:"version"`
			} `json:"metadata"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(out), &env); err != nil {
		return nil, 0, fmt.Errorf("parse vault kv json: %w", err)
	}
	ver := env.Data.Metadata.Version
	if env.Data.Data == nil {
		return nil, ver, errFleetNotFound
	}
	data := map[string]string{}
	for k, raw := range env.Data.Data {
		var s string
		if err := json.Unmarshal(raw, &s); err == nil {
			data[k] = s
		} else {
			data[k] = string(raw)
		}
	}
	return data, ver, nil
}

// vaultCLIKV is fleetKV over the `vault` CLI on the caller's own token.
// Values travel on stdin, never in argv.
type vaultCLIKV struct {
	run      cmdRunner
	runStdin cmdRunnerStdin
}

func (v vaultCLIKV) Get(path string) (map[string]string, int, error) {
	out, err := v.run("vault", []string{"kv", "get", "-format=json", path}, nil)
	if err != nil {
		if strings.Contains(err.Error(), "No value found") {
			return nil, 0, errFleetNotFound
		}
		return nil, 0, err
	}
	return parseFleetKV(out)
}

func (v vaultCLIKV) PutCAS(path, key, value string, cas int) error {
	_, err := v.runStdin("vault", []string{"kv", "put", "-cas=" + strconv.Itoa(cas), path, key + "=-"}, nil, value)
	return err
}
