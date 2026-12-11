package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"sort"
	"strings"
	"text/tabwriter"
)

// The domains of the fleet. The fleet has one Cloudflare token: a user token
// of Viktor's Cloudflare login over every account that login belongs to
// (stacks/cloudflared, ha-fleet-token.tf, kept in secret/ha-fleet/_cf_seed).
// A client's domain becomes usable once the client invites that login to
// their account as an Administrator. Who may pick a domain is the fleet
// manager's HA Fleet Admins group.
//
// The fleet default (secret/ha-fleet/_domain) is the domain and host prefix
// of every box without a domain of its own; a box's own choice is the "own"
// field of its site entry. A box's hostname is <host prefix><slug>.<domain>.
// Each tunnel element in the site list records the place it was made in, so
// a box keeps working at its old name until a move switches it.

const (
	fleetCFSeedPath       = fleetVaultPrefix + "_cf_seed"
	fleetDefaultPath      = fleetVaultPrefix + "_domain"
	fleetZonesPage        = 50                          // Cloudflare's largest page of GET /zones
	fleetZonePages        = 100                         // pages read at most: 5000 zones
	fleetRateLimitRuleset = "ha-fleet login rate limit" // stacks/ha-fleet cloudflare_ruleset name
)

var (
	fleetDomainRe    = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	fleetPrefixRe    = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,29})?$`)
	fleetCFIDRe      = regexp.MustCompile(`^[0-9a-f]{32}$`)
	fleetPlaceFields = []string{"domain", "host_prefix", "account_id", "zone_id"}
)

// fleetPlace is a Cloudflare zone and the host prefix of the boxes in it:
// where a tunnel lives, and the fleet default or a box's own choice.
type fleetPlace struct {
	Domain     string `json:"domain"`
	HostPrefix string `json:"host_prefix"`
	AccountID  string `json:"account_id"`
	ZoneID     string `json:"zone_id"`
}

// hostname is the public name of slug's box in this place.
func (p fleetPlace) hostname(slug string) string {
	return p.HostPrefix + slug + "." + p.Domain
}

// pattern is the hostname of any box in this place, for messages.
func (p fleetPlace) pattern() string { return p.hostname("<box>") }

func (p fleetPlace) data() map[string]string {
	return map[string]string{"domain": p.Domain, "host_prefix": p.HostPrefix, "account_id": p.AccountID, "zone_id": p.ZoneID}
}

func (p fleetPlace) check() error {
	if !fleetDomainRe.MatchString(p.Domain) {
		return fmt.Errorf("domain %q is not a domain name", p.Domain)
	}
	if !fleetPrefixRe.MatchString(p.HostPrefix) {
		return fmt.Errorf("host prefix %q must be letters, digits and dashes, with no dot", p.HostPrefix)
	}
	if !fleetCFIDRe.MatchString(p.AccountID) || !fleetCFIDRe.MatchString(p.ZoneID) {
		return fmt.Errorf("domain %s needs a 32-hex account_id and zone_id", p.Domain)
	}
	return nil
}

// readFleetDefault reads the fleet default and the version a write must
// name. No record is no default (nil).
func readFleetDefault(kv fleetKV) (*fleetPlace, int, error) {
	d, ver, err := kv.Get(fleetDefaultPath)
	if errors.Is(err, errFleetNotFound) {
		return nil, ver, nil
	}
	if err != nil {
		return nil, 0, fmt.Errorf("reading %s: %w", fleetDefaultPath, err)
	}
	for k := range d {
		if !contains(fleetPlaceFields, k) {
			return nil, 0, fmt.Errorf("%s holds a key %q this CLI does not know; a write would drop it, so stopping", fleetDefaultPath, k)
		}
	}
	p := fleetPlace{Domain: d["domain"], HostPrefix: d["host_prefix"], AccountID: d["account_id"], ZoneID: d["zone_id"]}
	if err := p.check(); err != nil {
		return nil, 0, fmt.Errorf("%s: %w", fleetDefaultPath, err)
	}
	return &p, ver, nil
}

// ---- the zones the token sees ----------------------------------------------------

// fleetDomain is one zone the fleet's token sees.
type fleetDomain struct {
	Domain    string `json:"domain"`
	Status    string `json:"status"` // Cloudflare's zone status: active, pending, ...
	AccountID string `json:"account_id"`
	ZoneID    string `json:"zone_id"`
}

// fleetSeedToken reads the fleet's Cloudflare token.
func (e fleetEnv) fleetSeedToken() (string, error) {
	d, _, err := e.kv.Get(fleetCFSeedPath)
	if errors.Is(err, errFleetNotFound) || (err == nil && d["api_token"] == "") {
		return "", fmt.Errorf("no fleet Cloudflare token in %s; apply stacks/cloudflared", fleetCFSeedPath)
	}
	if err != nil {
		return "", fmt.Errorf("reading %s: %w", fleetCFSeedPath, err)
	}
	return d["api_token"], nil
}

// cfDomains lists every zone the token sees, sorted by domain. A zone whose
// id or name the fleet cannot use is left out.
func (e fleetEnv) cfDomains(token string) ([]fleetDomain, error) {
	ds := []fleetDomain{}
	for page := 1; ; page++ {
		var out struct {
			Result []struct {
				ID      string `json:"id"`
				Name    string `json:"name"`
				Status  string `json:"status"`
				Account struct {
					ID string `json:"id"`
				} `json:"account"`
			} `json:"result"`
			ResultInfo struct {
				TotalPages int `json:"total_pages"`
			} `json:"result_info"`
		}
		u := fmt.Sprintf("%s/zones?per_page=%d&page=%d", e.cfURL, fleetZonesPage, page)
		if _, err := fleetHTTP(e.client, http.MethodGet, u, token, nil, &out); err != nil {
			return nil, fmt.Errorf("listing the fleet's Cloudflare domains: %w", err)
		}
		for _, z := range out.Result {
			name := strings.ToLower(z.Name)
			if fleetCFIDRe.MatchString(z.ID) && fleetCFIDRe.MatchString(z.Account.ID) && fleetDomainRe.MatchString(name) {
				ds = append(ds, fleetDomain{Domain: name, Status: strings.ToLower(z.Status), AccountID: z.Account.ID, ZoneID: z.ID})
			}
		}
		if page >= out.ResultInfo.TotalPages || len(out.Result) == 0 {
			break
		}
		if page == fleetZonePages {
			return nil, fmt.Errorf("the fleet's Cloudflare token sees more than %d domains; stopping", fleetZonePages*fleetZonesPage)
		}
	}
	sort.Slice(ds, func(i, j int) bool { return ds[i].Domain < ds[j].Domain })
	return ds, nil
}

// fleetPick is a domain and host prefix an admin picks.
type fleetPick struct {
	Domain     string
	HostPrefix string
}

func (p fleetPick) check() error {
	if !fleetDomainRe.MatchString(p.Domain) {
		return fmt.Errorf("%q is not a domain name", p.Domain)
	}
	if !fleetPrefixRe.MatchString(p.HostPrefix) {
		return fmt.Errorf("--host-prefix %q must be letters, digits and dashes, with no dot", p.HostPrefix)
	}
	return nil
}

// pickFleetPlace turns a pick into a place. The domain must be a zone the
// token sees, active, and with its rate-limit phase free or the stack's
// own: the stack's ruleset owns the whole phase.
func (e fleetEnv) pickFleetPlace(token string, p fleetPick) (fleetPlace, error) {
	ds, err := e.cfDomains(token)
	if err != nil {
		return fleetPlace{}, err
	}
	names := make([]string, 0, len(ds))
	var d *fleetDomain
	for i := range ds {
		names = append(names, ds[i].Domain)
		if ds[i].Domain == p.Domain {
			d = &ds[i]
		}
	}
	if d == nil {
		sees := "none"
		if len(names) > 0 {
			sees = strings.Join(names, ", ")
		}
		return fleetPlace{}, fmt.Errorf("%s is not a domain the fleet's Cloudflare token sees (it sees: %s); "+
			"a client must invite Viktor's Cloudflare login to their account as an Administrator first", p.Domain, sees)
	}
	if d.Status != "active" {
		return fleetPlace{}, fmt.Errorf("%s is not active in Cloudflare yet (status %s): its nameservers must point at Cloudflare first", d.Domain, d.Status)
	}
	rs, found, err := e.cfRateLimitRuleset(token, d.ZoneID)
	if err != nil {
		return fleetPlace{}, err
	}
	if found && rs != fleetRateLimitRuleset {
		return fleetPlace{}, fmt.Errorf("zone %s already has rate-limit rules (ruleset %q); the stack would replace them, so stopping", d.Domain, rs)
	}
	return fleetPlace{Domain: d.Domain, HostPrefix: p.HostPrefix, AccountID: d.AccountID, ZoneID: d.ZoneID}, nil
}

// ---- domain list ----------------------------------------------------------------

type fleetDomainListing struct {
	Default   *fleetPlace   `json:"default"`
	Available []fleetDomain `json:"available"`
}

func fleetDomainList(e fleetEnv, asJSON bool) error {
	token, err := e.fleetSeedToken()
	if err != nil {
		return err
	}
	def, _, err := readFleetDefault(e.kv)
	if err != nil {
		return err
	}
	ds, err := e.cfDomains(token)
	if err != nil {
		return err
	}
	if asJSON {
		raw, err := json.Marshal(fleetDomainListing{Default: def, Available: ds})
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
	}
	if def == nil {
		fmt.Fprintln(e.stdout, "fleet default: none; set one with homelab fleet domain default <domain>")
	} else {
		fmt.Fprintf(e.stdout, "fleet default: %s\n", def.pattern())
	}
	if len(ds) == 0 {
		fmt.Fprintln(e.stdout, "the fleet's Cloudflare token sees no domain")
		return nil
	}
	tw := tabwriter.NewWriter(e.stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "DOMAIN\tSTATUS\tACCOUNT\tZONE")
	for _, d := range ds {
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\n", d.Domain, d.Status, d.AccountID, d.ZoneID)
	}
	return tw.Flush()
}

// ---- domain default ---------------------------------------------------------------

// fleetDomainDefault sets the fleet default and moves every box that follows
// it to its new hostname. The same domain and prefix again writes nothing,
// and still moves a follower that an earlier run left behind.
func fleetDomainDefault(e fleetEnv, p fleetPick) error {
	token, err := e.fleetSeedToken()
	if err != nil {
		return err
	}
	place, err := e.pickFleetPlace(token, p)
	if err != nil {
		return err
	}
	def, ver, err := readFleetDefault(e.kv)
	if err != nil {
		return err
	}
	if def != nil && *def == place {
		fmt.Fprintf(e.stdout, "the fleet default is already %s\n", place.pattern())
	} else {
		if err := e.kv.PutCAS(fleetDefaultPath, place.data(), ver); err != nil {
			if strings.Contains(err.Error(), "check-and-set") {
				return fmt.Errorf("%s changed while this ran; run the same command again: %w", fleetDefaultPath, err)
			}
			return fmt.Errorf("writing %s: %w", fleetDefaultPath, err)
		}
		fmt.Fprintf(e.stdout, "the fleet default is now %s\n", place.pattern())
	}
	sites, sver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	var followers []string
	for _, slug := range sortedKeys(sites) {
		if sites[slug].Own == nil {
			followers = append(followers, slug)
		}
	}
	return e.moveFleetSites(token, sites, sver, false, &place, followers, false)
}

// ---- domain set -------------------------------------------------------------------

type fleetSetOpts struct {
	Slug    string
	Pick    fleetPick
	Default bool // follow the fleet default again
}

// fleetDomainSet gives one box its own domain and prefix, or with Default
// makes it follow the fleet default, and moves it when its hostname
// changes. A box that a move cannot reach is refused before any write.
func fleetDomainSet(e fleetEnv, o fleetSetOpts) error {
	if err := validateFleetSlug(o.Slug); err != nil {
		return err
	}
	token, err := e.fleetSeedToken()
	if err != nil {
		return err
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, ok := sites[o.Slug]
	if !ok {
		return fmt.Errorf("site %s is not in the site list", o.Slug)
	}
	def, _, err := readFleetDefault(e.kv)
	if err != nil {
		return err
	}
	var own *fleetPlace
	if o.Default {
		if def == nil {
			return fmt.Errorf("no fleet default domain is set; set one with homelab fleet domain default <domain>")
		}
	} else {
		place, err := e.pickFleetPlace(token, o.Pick)
		if err != nil {
			return err
		}
		own = &place
	}
	dirty := (site.Own == nil) != (own == nil) || (own != nil && *site.Own != *own)
	site.Own = own
	sites[o.Slug] = site
	if want, _ := site.want(def); site.settled(want) {
		if dirty {
			if err := writeFleetSites(e.kv, sites, ver); err != nil {
				return err
			}
		}
		fmt.Fprintf(e.stdout, "%s: already at %s\n", o.Slug, want.hostname(o.Slug))
		return nil
	}
	return e.moveFleetSites(token, sites, ver, dirty, def, []string{o.Slug}, true)
}

// ---- arguments ----------------------------------------------------------------------

// parseFleetPickArgs reads `<positional...> [--host-prefix P]` and the
// --default flag where allowed. Both --name=value and --name value work.
func parseFleetPickArgs(args []string, allowDefault bool) (pos []string, prefix string, hasPrefix, dflt bool, err error) {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		name, value, hasValue := flagToken(a)
		switch {
		case name == "default" && allowDefault && !hasValue:
			dflt = true
		case name == "host-prefix":
			if !hasValue {
				if i+1 >= len(args) {
					return nil, "", false, false, fmt.Errorf("--host-prefix needs a value (--host-prefix= for none)")
				}
				i++
				value = args[i]
			}
			prefix, hasPrefix = strings.ToLower(strings.TrimSpace(value)), true
		default:
			return nil, "", false, false, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	return pos, prefix, hasPrefix, dflt, nil
}

func parseFleetDomainDefaultArgs(args []string) (fleetPick, error) {
	pos, prefix, _, _, err := parseFleetPickArgs(args, false)
	if err != nil {
		return fleetPick{}, err
	}
	if len(pos) != 1 {
		return fleetPick{}, fmt.Errorf("usage: homelab fleet domain default <domain> [--host-prefix=P]")
	}
	p := fleetPick{Domain: strings.ToLower(strings.TrimSpace(pos[0])), HostPrefix: prefix}
	return p, p.check()
}

func parseFleetDomainSetArgs(args []string) (fleetSetOpts, error) {
	usage := fmt.Errorf("usage: homelab fleet domain set <slug> <domain> [--host-prefix=P] | homelab fleet domain set <slug> --default")
	pos, prefix, hasPrefix, dflt, err := parseFleetPickArgs(args, true)
	if err != nil {
		return fleetSetOpts{}, err
	}
	if len(pos) == 0 {
		return fleetSetOpts{}, usage
	}
	o := fleetSetOpts{Slug: pos[0], Default: dflt}
	if err := validateFleetSlug(o.Slug); err != nil {
		return o, err
	}
	if dflt {
		if len(pos) != 1 || hasPrefix {
			return o, fmt.Errorf("--default takes no domain and no --host-prefix: the box takes the fleet default's")
		}
		return o, nil
	}
	if len(pos) != 2 {
		return o, usage
	}
	o.Pick = fleetPick{Domain: strings.ToLower(strings.TrimSpace(pos[1])), HostPrefix: prefix}
	return o, o.Pick.check()
}
