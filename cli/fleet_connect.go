package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"text/tabwriter"
)

// A client's domain: the client invites Viktor's Cloudflare login to their
// account as an Administrator. The fleet's one Cloudflare token is a user
// token of that login over all its accounts (stacks/cloudflared,
// ha-fleet-token.tf, kept in secret/ha-fleet/_cf_seed), so it then sees the
// client's zone. `connection domains` lists the zones it sees; `connection
// use <domain>` saves one as a connection with that token, moves every site
// to it and promotes it. Who may change the domain is the fleet manager's
// HA Fleet Admins group.

const (
	fleetCFSeedPath = fleetVaultPrefix + "_cf_seed"
	fleetZonesPage  = 50  // Cloudflare's largest page of GET /zones
	fleetZonePages  = 100 // pages read at most: 5000 zones
)

// fleetDomain is one zone the fleet's token sees, as `connection domains`
// prints it.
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

// ---- connection domains -------------------------------------------------------

func fleetConnectionDomains(e fleetEnv, asJSON bool) error {
	token, err := e.fleetSeedToken()
	if err != nil {
		return err
	}
	ds, err := e.cfDomains(token)
	if err != nil {
		return err
	}
	if asJSON {
		raw, err := json.Marshal(ds)
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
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

// ---- connection use -----------------------------------------------------------

type fleetUseOpts struct {
	Domain     string
	HostPrefix string
}

func parseFleetUseArgs(args []string) (fleetUseOpts, error) {
	var o fleetUseOpts
	seenDomain := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			if seenDomain {
				return o, fmt.Errorf("unexpected argument %q; usage: homelab fleet connection use <domain> [--host-prefix P]", a)
			}
			o.Domain, seenDomain = strings.ToLower(strings.TrimSpace(a)), true
			continue
		}
		name, value, hasValue := flagToken(a)
		if name != "host-prefix" {
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		if !hasValue {
			if i+1 >= len(args) {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		o.HostPrefix = strings.ToLower(strings.TrimSpace(value))
	}
	if !seenDomain {
		return o, fmt.Errorf("usage: homelab fleet connection use <domain> [--host-prefix P]")
	}
	if !fleetDomainRe.MatchString(o.Domain) {
		return o, fmt.Errorf("%q is not a domain name", o.Domain)
	}
	if !fleetPrefixRe.MatchString(o.HostPrefix) {
		return o, fmt.Errorf("--host-prefix %q must be letters, digits and dashes, with no dot", o.HostPrefix)
	}
	return o, nil
}

// fleetConnectionUse points the fleet at one of the domains its token sees:
// saves it as the next connection with the fleet's token, moves every site
// to it and promotes it. With no connection yet it becomes the current one.
// The current zone and prefix again changes nothing.
func fleetConnectionUse(e fleetEnv, o fleetUseOpts) error {
	token, err := e.fleetSeedToken()
	if err != nil {
		return err
	}
	ds, err := e.cfDomains(token)
	if err != nil {
		return err
	}
	d, ok := fleetDomain{}, false
	names := make([]string, 0, len(ds))
	for _, x := range ds {
		names = append(names, x.Domain)
		if x.Domain == o.Domain {
			d, ok = x, true
		}
	}
	if !ok {
		sees := "none"
		if len(names) > 0 {
			sees = strings.Join(names, ", ")
		}
		return fmt.Errorf("%s is not a domain the fleet's Cloudflare token sees (it sees: %s); "+
			"a client must invite Viktor's Cloudflare login to their account as an Administrator first", o.Domain, sees)
	}
	if d.Status != "active" {
		return fmt.Errorf("%s is not active in Cloudflare yet (status %s): its nameservers must point at Cloudflare first", d.Domain, d.Status)
	}
	ss, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	if cur, ok := ss.current(); ok && cur.ZoneID == d.ZoneID && cur.Domain == d.Domain && cur.HostPrefix == o.HostPrefix {
		fmt.Fprintf(e.stdout, "the fleet already uses %s<site>.%s\n", o.HostPrefix, d.Domain)
		return nil
	}
	// save checks the zone with the token before it writes anything.
	if err := fleetConnectionSave(e, fleetConnOpts{Domain: d.Domain, HostPrefix: o.HostPrefix,
		AccountID: d.AccountID, ZoneID: d.ZoneID, Token: token}); err != nil {
		return err
	}
	ss, err = readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	next, ok := ss.byState(fleetSlotNext)
	if !ok {
		return nil // the first connection is current already
	}
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	if cur, ok := ss.current(); ok && len(sitesUsing(sites, cur.Slot)) > 0 {
		if err := fleetTunnelMove(e, "", true, next.Domain); err != nil {
			return fmt.Errorf("moving the sites to %s: %w; %s is saved as the next connection, so run the move again, then promote", next.Domain, err, next.Domain)
		}
	}
	return fleetConnectionPromote(e)
}
