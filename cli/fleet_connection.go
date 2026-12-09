package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"text/tabwriter"
)

// The Cloudflare connections of the fleet. A connection is one Cloudflare
// account and zone; stacks/ha-fleet has two slots for them, a and b, kept in
// secret/ha-fleet/_cloudflare/<slot>. One slot is current; the other is the
// next connection, or empty. An empty slot holds a copy of the current
// slot's account, zone and token so the stack's second provider stays valid.

const (
	fleetCFPrefix         = fleetVaultPrefix + "_cloudflare/"
	fleetSlotCurrent      = "current"
	fleetSlotNext         = "next"
	fleetSlotEmpty        = "empty"
	fleetRateLimitRuleset = "ha-fleet login rate limit" // stacks/ha-fleet cloudflare_ruleset name
)

var (
	fleetSlotNames  = []string{"a", "b"}
	fleetDomainRe   = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	fleetPrefixRe   = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,29})?$`)
	fleetCFIDRe     = regexp.MustCompile(`^[0-9a-f]{32}$`)
	fleetCFTokenRe  = regexp.MustCompile(`^[A-Za-z0-9_-]{20,200}$`)
	fleetSlotFields = []string{"state", "domain", "host_prefix", "account_id", "zone_id", "api_token"}
)

// fleetSlot is one slot record. exists is false for a path never written.
type fleetSlot struct {
	Slot       string
	State      string
	Domain     string
	HostPrefix string
	AccountID  string
	ZoneID     string
	APIToken   string
	exists     bool
	version    int
}

func (s fleetSlot) data() map[string]string {
	return map[string]string{
		"state": s.State, "domain": s.Domain, "host_prefix": s.HostPrefix,
		"account_id": s.AccountID, "zone_id": s.ZoneID, "api_token": s.APIToken,
	}
}

// hostname is the public name of slug's tunnel in this slot.
func (s fleetSlot) hostname(slug string) string {
	return s.HostPrefix + slug + "." + s.Domain
}

// fleetSlots holds both slots, present or not.
type fleetSlots map[string]fleetSlot

func (ss fleetSlots) byState(state string) (fleetSlot, bool) {
	for _, n := range fleetSlotNames {
		if s := ss[n]; s.exists && s.State == state {
			return s, true
		}
	}
	return fleetSlot{}, false
}

func (ss fleetSlots) current() (fleetSlot, bool) { return ss.byState(fleetSlotCurrent) }

func (ss fleetSlots) other(slot string) string {
	if slot == "a" {
		return "b"
	}
	return "a"
}

func parseFleetSlot(name string, d map[string]string, ver int) (fleetSlot, error) {
	path := fleetCFPrefix + name
	for k := range d {
		if !contains(fleetSlotFields, k) {
			return fleetSlot{}, fmt.Errorf("%s holds a key %q this CLI does not know; a write would drop it, so stopping", path, k)
		}
	}
	s := fleetSlot{Slot: name, State: d["state"], Domain: d["domain"], HostPrefix: d["host_prefix"],
		AccountID: d["account_id"], ZoneID: d["zone_id"], APIToken: d["api_token"], exists: true, version: ver}
	switch s.State {
	case fleetSlotCurrent, fleetSlotNext, fleetSlotEmpty:
	default:
		return fleetSlot{}, fmt.Errorf("%s#state is %q, want current, next or empty", path, s.State)
	}
	if !fleetCFIDRe.MatchString(s.AccountID) || !fleetCFIDRe.MatchString(s.ZoneID) || s.APIToken == "" {
		return fleetSlot{}, fmt.Errorf("%s needs a 32-hex account_id and zone_id and an api_token", path)
	}
	if s.State != fleetSlotEmpty && !fleetDomainRe.MatchString(s.Domain) {
		return fleetSlot{}, fmt.Errorf("%s#domain %q is not a domain name", path, s.Domain)
	}
	return s, nil
}

// readFleetSlots reads both slot records. Absent records are fine: until the
// first connection save, every site is in slot a.
func readFleetSlots(kv fleetKV) (fleetSlots, error) {
	ss := fleetSlots{}
	for _, n := range fleetSlotNames {
		d, ver, err := kv.Get(fleetCFPrefix + n)
		switch {
		case errors.Is(err, errFleetNotFound):
			ss[n] = fleetSlot{Slot: n, version: ver}
		case err != nil:
			return nil, fmt.Errorf("reading %s%s: %w", fleetCFPrefix, n, err)
		default:
			s, err := parseFleetSlot(n, d, ver)
			if err != nil {
				return nil, err
			}
			ss[n] = s
		}
	}
	return ss, nil
}

func writeFleetSlot(kv fleetKV, s fleetSlot) error {
	if err := kv.PutCAS(fleetCFPrefix+s.Slot, s.data(), s.version); err != nil {
		if strings.Contains(err.Error(), "check-and-set") {
			return fmt.Errorf("%s%s changed while this ran; run the same command again: %w", fleetCFPrefix, s.Slot, err)
		}
		return fmt.Errorf("writing %s%s: %w", fleetCFPrefix, s.Slot, err)
	}
	return nil
}

// sitesUsing lists the slugs with a tunnel in slot, sorted.
func sitesUsing(sites map[string]fleetSite, slot string) []string {
	var out []string
	for slug, s := range sites {
		if s.usesSlot(slot) {
			out = append(out, slug)
		}
	}
	sort.Strings(out)
	return out
}

// ---- connection list -------------------------------------------------------------

// fleetConnRow is one slot as `connection list` prints it: never the token.
type fleetConnRow struct {
	Slot       string `json:"slot"`
	State      string `json:"state"`
	Domain     string `json:"domain"`
	HostPrefix string `json:"host_prefix"`
	AccountID  string `json:"account_id"`
	ZoneID     string `json:"zone_id"`
}

func fleetConnectionList(e fleetEnv, asJSON bool) error {
	ss, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	rows := []fleetConnRow{}
	for _, n := range fleetSlotNames {
		if s := ss[n]; s.exists {
			rows = append(rows, fleetConnRow{Slot: n, State: s.State, Domain: s.Domain, HostPrefix: s.HostPrefix,
				AccountID: s.AccountID, ZoneID: s.ZoneID})
		}
	}
	if asJSON {
		raw, err := json.MarshalIndent(rows, "", "  ")
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
	}
	if len(rows) == 0 {
		fmt.Fprintln(e.stdout, "no connections; save the first with homelab fleet connection save")
		return nil
	}
	tw := tabwriter.NewWriter(e.stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "SLOT\tSTATE\tDOMAIN\tHOST PREFIX\tACCOUNT\tZONE")
	for _, r := range rows {
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\n", r.Slot, r.State, r.Domain, r.HostPrefix, r.AccountID, r.ZoneID)
	}
	return tw.Flush()
}

// ---- connection save -------------------------------------------------------------

type fleetConnOpts struct {
	Domain     string
	HostPrefix string
	AccountID  string
	ZoneID     string
	Token      string // from stdin, never from argv
}

func parseFleetConnSaveArgs(args []string) (fleetConnOpts, error) {
	var o fleetConnOpts
	seen := map[string]bool{}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			return o, fmt.Errorf("unexpected argument %q; the API token goes on stdin", a)
		}
		name, value, hasValue := flagToken(a)
		if !hasValue {
			if i+1 >= len(args) {
				return o, fmt.Errorf("--%s needs a value", name)
			}
			i++
			value = args[i]
		}
		switch name {
		case "domain":
			o.Domain = strings.ToLower(strings.TrimSpace(value))
		case "host-prefix":
			o.HostPrefix = strings.ToLower(strings.TrimSpace(value))
		case "account-id":
			o.AccountID = strings.ToLower(strings.TrimSpace(value))
		case "zone-id":
			o.ZoneID = strings.ToLower(strings.TrimSpace(value))
		default:
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		seen[name] = true
	}
	for _, f := range []string{"domain", "host-prefix", "account-id", "zone-id"} {
		if !seen[f] {
			return o, fmt.Errorf("--%s is required (an empty host prefix is --host-prefix '')", f)
		}
	}
	if !fleetDomainRe.MatchString(o.Domain) {
		return o, fmt.Errorf("--domain %q is not a domain name", o.Domain)
	}
	if !fleetPrefixRe.MatchString(o.HostPrefix) {
		return o, fmt.Errorf("--host-prefix %q must be letters, digits and dashes, with no dot", o.HostPrefix)
	}
	if !fleetCFIDRe.MatchString(o.AccountID) || !fleetCFIDRe.MatchString(o.ZoneID) {
		return o, fmt.Errorf("--account-id and --zone-id are 32 hex characters, as the Cloudflare dashboard shows them")
	}
	return o, nil
}

// checkFleetToken reads the token from stdin's text.
func checkFleetToken(raw string) (string, error) {
	t := strings.TrimSpace(raw)
	if !fleetCFTokenRe.MatchString(t) {
		return "", fmt.Errorf("stdin holds no Cloudflare API token (one line of letters, digits, - and _)")
	}
	return t, nil
}

// checkFleetZone asks Cloudflare, with the new token, whether the zone is in
// the account and carries the domain, and whether its rate-limit phase is
// free for the stack's ruleset.
func (e fleetEnv) checkFleetZone(o fleetConnOpts) error {
	name, account, err := e.cfZone(o.Token, o.ZoneID)
	if err != nil {
		return err
	}
	if account != o.AccountID {
		return fmt.Errorf("zone %s is in account %s, not %s", o.ZoneID, account, o.AccountID)
	}
	if o.Domain != name && !strings.HasSuffix(o.Domain, "."+name) {
		return fmt.Errorf("domain %s is not in zone %s (%s)", o.Domain, o.ZoneID, name)
	}
	rs, found, err := e.cfRateLimitRuleset(o.Token, o.ZoneID)
	if err != nil {
		return err
	}
	if found && rs != fleetRateLimitRuleset {
		return fmt.Errorf("zone %s already has rate-limit rules (ruleset %q); the stack would replace them, so stopping", name, rs)
	}
	return nil
}

func fleetConnectionSave(e fleetEnv, o fleetConnOpts) error {
	ss, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	cur, hasCur := ss.current()
	anyExists := ss["a"].exists || ss["b"].exists
	if anyExists && !hasCur {
		return fmt.Errorf("no slot is current (a promote that stopped half way?); run homelab fleet connection promote")
	}
	target := "a"
	if hasCur {
		target = ss.other(cur.Slot)
		if used := sitesUsing(sites, target); len(used) > 0 {
			return fmt.Errorf("slot %s (%s) still carries the tunnels of %s; move them off it first", target, ss[target].Domain, strings.Join(used, ", "))
		}
		if cur.Domain == o.Domain && cur.HostPrefix == o.HostPrefix {
			return fmt.Errorf("%s with host prefix %q is the current connection; a next connection needs another domain or host prefix", o.Domain, o.HostPrefix)
		}
	}
	if err := e.checkFleetZone(o); err != nil {
		return err
	}

	saved := ss[target]
	saved.State, saved.Domain, saved.HostPrefix = fleetSlotNext, o.Domain, o.HostPrefix
	saved.AccountID, saved.ZoneID, saved.APIToken = o.AccountID, o.ZoneID, o.Token
	if !hasCur {
		// The first connection: slot a is current, and b an empty copy.
		saved.State = fleetSlotCurrent
	}
	if err := writeFleetSlot(e.kv, saved); err != nil {
		return err
	}
	if !hasCur {
		empty := ss["b"]
		empty.State, empty.Domain, empty.HostPrefix = fleetSlotEmpty, "", ""
		empty.AccountID, empty.ZoneID, empty.APIToken = o.AccountID, o.ZoneID, o.Token
		if err := writeFleetSlot(e.kv, empty); err != nil {
			return err
		}
	}
	fmt.Fprintf(e.stdout, "connection %s saved in slot %s as %s (hosts %s<slug>.%s)\n", o.Domain, target, saved.State, o.HostPrefix, o.Domain)
	if saved.State == fleetSlotNext {
		fmt.Fprintf(e.stdout, "move sites to it with homelab fleet tunnel move <slug>|--all %s, then homelab fleet connection promote\n", o.Domain)
	}
	return nil
}

// ---- connection promote ----------------------------------------------------------

// fleetConnectionPromote makes the next connection current once no site
// uses the current one. The old current slot is emptied first, so a promote
// that stops half way leaves no current slot and a next one, which a rerun
// finishes; it never leaves two current slots.
func fleetConnectionPromote(e fleetEnv) error {
	ss, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	next, ok := ss.byState(fleetSlotNext)
	if !ok {
		return fmt.Errorf("there is no next connection; save one with homelab fleet connection save")
	}
	if cur, ok := ss.current(); ok {
		if used := sitesUsing(sites, cur.Slot); len(used) > 0 {
			return fmt.Errorf("%s still carries %d site(s): %s; run homelab fleet tunnel move --all %s first",
				cur.Domain, len(used), strings.Join(used, ", "), next.Domain)
		}
		cur.State, cur.Domain, cur.HostPrefix = fleetSlotEmpty, "", ""
		cur.AccountID, cur.ZoneID, cur.APIToken = next.AccountID, next.ZoneID, next.APIToken
		if err := writeFleetSlot(e.kv, cur); err != nil {
			return err
		}
	}
	next.State = fleetSlotCurrent
	if err := writeFleetSlot(e.kv, next); err != nil {
		return err
	}
	if err := e.applyFleet("the slots are already switched; run homelab tf apply ha-fleet again"); err != nil {
		return err
	}
	fmt.Fprintf(e.stdout, "connection %s (slot %s) is current; slot %s is empty\n", next.Domain, next.Slot, ss.other(next.Slot))
	return nil
}
