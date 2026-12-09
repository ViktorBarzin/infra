package main

import (
	"fmt"
	"net/http"
	"strings"
	"time"
)

// tunnel rotate and tunnel move: change the Cloudflare tunnel of a site
// without taking the box offline. Rotate gives the live tunnel a new secret;
// move makes a tunnel in the next connection, switches the box to it, then
// removes the old one. The box takes a new token with `fleet-ops tunnel`,
// which runs it beside the old one and keeps the old one on any failure. A
// box that is armed and has not claimed its bundle gets a new bundle
// instead.

const (
	fleetMoveWait = 3 * time.Minute
	fleetMovePoll = 10 * time.Second
	// Cloudflare's edge routes a new hostname a minute or two after its DNS
	// record exists; until then the zone's wildcard answers.
	fleetServeWait = 5 * time.Minute
	// The edge learns a new route one node at a time, so one good answer can
	// be followed by the wildcard again. Trust only this many in a row.
	fleetPublicStreak = 3
)

// fleetReach is how a tunnel change reaches one box: over SSH when it is
// online, through a new bundle when it is armed and has not claimed one.
// Both can hold, for a running box that was re-armed.
type fleetReach struct {
	host  string // tailnet IPv4 when online
	armed bool
	entry fleetEntry
}

func reachFleetBox(entries []fleetEntry, nodes []headscaleNode, slug string, site fleetSite) (fleetReach, error) {
	var r fleetReach
	if en, ok := entryFor(entries, site.Serial); ok && en.State == fleetEntryArmed {
		r.armed, r.entry = true, en
	}
	if n, ok := siteNode(nodes, slug); ok && n.Online && n.ipv4() != "" {
		r.host = n.ipv4()
	}
	if r.host == "" && !r.armed {
		return r, fmt.Errorf("site %s is neither online on the VPN nor armed with an unclaimed bundle; a tunnel change needs one of the two", slug)
	}
	return r, nil
}

// fleetTunnelKey reads the per-slot key of a tunnel from the site secret;
// the live tunnel may fall back to the plain key.
func fleetTunnelKey(siteData map[string]string, key, slot string, live bool) (string, error) {
	if v := siteData[key+"_"+slot]; v != "" {
		return v, nil
	}
	if v := siteData[key]; live && v != "" {
		return v, nil
	}
	return "", fmt.Errorf("the site secret has no %s_%s", key, slot)
}

// pushFleetToken hands the box a new tunnel token over SSH.
func (e fleetEnv) pushFleetToken(host, token string) error {
	var out struct {
		OK bool `json:"ok"`
	}
	if err := e.fleetOps(host, "tunnel", token+"\n", fleetTunnelTimeout, &out); err != nil {
		return fmt.Errorf("%w; the box keeps its old token", err)
	}
	if !out.OK {
		return fmt.Errorf("fleet-ops tunnel did not report ok; the box keeps its old token")
	}
	return nil
}

// ---- tunnel rotate ----------------------------------------------------------------

func fleetTunnelRotate(e fleetEnv, slug string) error {
	if err := validateFleetSlug(slug); err != nil {
		return err
	}
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}
	slots, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, ok := sites[slug]
	if !ok {
		return fmt.Errorf("site %s is not in the site list", slug)
	}
	live := site.live()
	slot := slots[live.Slot]
	if !slot.exists {
		return fmt.Errorf("no connection record %s%s; save it with homelab fleet connection save", fleetCFPrefix, live.Slot)
	}
	entries, err := e.bootEntries(creds)
	if err != nil {
		return fmt.Errorf("listing boot server entries: %w", err)
	}
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	reach, err := reachFleetBox(entries, nodes, slug, site)
	if err != nil {
		return err
	}
	siteData, _, err := e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return fmt.Errorf("reading %s%s: %w", fleetVaultPrefix, slug, err)
	}
	tunnelID, err := fleetTunnelKey(siteData, "tunnel_id", live.Slot, true)
	if err != nil {
		return err
	}
	// The connectors running now; after the switch they are stale.
	var stale []string
	if reach.host != "" {
		conns, err := e.cfConnectors(slot, tunnelID)
		if err != nil {
			return err
		}
		for _, c := range conns {
			stale = append(stale, c.ID)
		}
	}

	// A new generation of the live tunnel's secret.
	tunnels := site.tunnels()
	tunnels[len(tunnels)-1].Gen++
	site.Tunnels = tunnels
	sites[slug] = site
	if err := writeFleetSites(e.kv, sites, ver); err != nil {
		return err
	}
	gen := tunnels[len(tunnels)-1].Gen
	e.logf("site list: %s tunnel %s at generation %d", slug, live.Slot, gen)
	if err := e.applyFleet("run the same tunnel rotate again"); err != nil {
		return err
	}
	siteData, _, err = e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return fmt.Errorf("reading %s%s after the apply: %w", fleetVaultPrefix, slug, err)
	}
	token, err := fleetTunnelKey(siteData, "tunnel_token", live.Slot, true)
	if err != nil {
		return err
	}

	if reach.armed {
		if err := e.rearmFleetSite(creds, slug, site, reach.entry); err != nil {
			return fmt.Errorf("the tunnel has a new secret, but %w; run the same tunnel rotate again", err)
		}
		fmt.Fprintf(e.stdout, "%s: new bundle on the boot server with the new tunnel token\n", slug)
	}
	if reach.host != "" {
		if err := e.pushFleetToken(reach.host, token); err != nil {
			return fmt.Errorf("the tunnel has a new secret, but %w; the old secret stops working when the box reconnects, so run the same tunnel rotate again", err)
		}
		for _, id := range stale {
			if err := e.cfDeleteConnections(slot, tunnelID, id); err != nil {
				return fmt.Errorf("the box runs the new token, but %w", err)
			}
		}
		fmt.Fprintf(e.stdout, "%s: the box runs the new tunnel token; %d stale connector(s) dropped\n", slug, len(stale))
	}
	fmt.Fprintf(e.stdout, "%s: tunnel %s rotated to generation %d\n", slug, live.Slot, gen)
	return nil
}

// ---- tunnel move ------------------------------------------------------------------

// fleetTunnelMove moves sites to the next connection, named by its domain:
//  1. add a tunnel in the next slot to each site and apply;
//  2. switch each box to it, and wait until Cloudflare lists a connection;
//  3. drop the old tunnels of the boxes that switched, clean their stale
//     connections, and apply.
//
// A box that fails keeps its old tunnel; running the same move again
// finishes it.
func fleetTunnelMove(e fleetEnv, slug string, all bool, domain string) error {
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}
	slots, err := readFleetSlots(e.kv)
	if err != nil {
		return err
	}
	target, ok := slots.byState(fleetSlotNext)
	if !ok || target.Domain != domain {
		if cur, ok := slots.current(); ok && cur.Domain == domain {
			return fmt.Errorf("%s is the current connection; tunnel move goes to the next one", domain)
		}
		return fmt.Errorf("%s is not the next connection (homelab fleet connection list)", domain)
	}
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	targets, err := fleetTargets(sites, slug, all)
	if err != nil {
		return err
	}
	entries, err := e.bootEntries(creds)
	if err != nil {
		return fmt.Errorf("listing boot server entries: %w", err)
	}
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}

	report := map[string]string{}
	failed := 0
	fail := func(s string, err error) {
		report[s] = "failed: " + err.Error()
		failed++
	}
	reaches := map[string]fleetReach{}
	var movers []string
	for _, s := range targets {
		site := sites[s]
		tl := site.tunnels()
		if len(tl) == 1 && tl[0].Slot == target.Slot {
			report[s] = "already on " + domain
			continue
		}
		r, err := reachFleetBox(entries, nodes, s, site)
		for _, t := range tl {
			if t.Slot != target.Slot && !slots[t.Slot].exists {
				err = fmt.Errorf("no connection record %s%s for its old tunnel", fleetCFPrefix, t.Slot)
			}
		}
		if err != nil {
			if !all {
				return err
			}
			fail(s, err)
			continue
		}
		reaches[s] = r
		movers = append(movers, s)
	}
	if len(movers) == 0 {
		return printFleetMove(e, targets, report, failed)
	}

	// 1. A tunnel in the target slot is the live one of every mover.
	changed := false
	for _, s := range movers {
		site := sites[s]
		if site.live().Slot == target.Slot {
			continue // a move that stopped half way
		}
		var tl []fleetTunnel
		for _, t := range site.tunnels() {
			if t.Slot != target.Slot {
				tl = append(tl, t)
			}
		}
		site.Tunnels = append(tl, fleetTunnel{Slot: target.Slot, Gen: 1})
		sites[s] = site
		changed = true
	}
	if changed {
		if err := writeFleetSites(e.kv, sites, ver); err != nil {
			return err
		}
	}
	if err := e.applyFleet("nothing changed on the boxes; run the same tunnel move again"); err != nil {
		return err
	}

	// 2. Switch the boxes. The old tunnel ids are read now: the next apply
	// removes them from the site secret.
	type switched struct {
		old []fleetOldTunnel
		err error
	}
	results := fleetEach(movers, func(s string) switched {
		old, err := e.switchFleetBox(creds, s, sites[s], reaches[s], target)
		return switched{old, err}
	})
	var moved []string
	var stale []fleetOldTunnel
	for i, s := range movers {
		if results[i].err != nil {
			fail(s, results[i].err)
			continue
		}
		moved = append(moved, s)
		stale = append(stale, results[i].old...)
	}
	if len(moved) == 0 {
		return printFleetMove(e, targets, report, failed)
	}

	// 3. Drop the old tunnels of the boxes that switched.
	sites, ver, err = readFleetSites(e.kv)
	if err != nil {
		return err
	}
	for _, s := range moved {
		site, ok := sites[s]
		if !ok {
			continue
		}
		site.Tunnels = []fleetTunnel{site.live()}
		sites[s] = site
	}
	if err := writeFleetSites(e.kv, sites, ver); err != nil {
		return fmt.Errorf("the boxes switched, but the site list write failed; run the same tunnel move again: %w", err)
	}
	for _, o := range stale {
		if err := e.cfDeleteConnections(slots[o.slot], o.id, ""); err != nil {
			return fmt.Errorf("the boxes switched, but %w; run the same tunnel move again", err)
		}
	}
	if err := e.applyFleet("the boxes already use the new tunnels; run the same tunnel move again to remove the old ones"); err != nil {
		return err
	}
	for _, s := range moved {
		report[s] = "moved to " + target.hostname(s)
	}
	return printFleetMove(e, targets, report, failed)
}

type fleetOldTunnel struct {
	slot string
	id   string
}

// switchFleetBox gives one box the token of its tunnel in target and, for a
// running box, waits until Cloudflare lists it connected. It returns the
// site's other tunnels. It writes nothing to stdout or stderr.
func (e fleetEnv) switchFleetBox(creds fleetCreds, slug string, site fleetSite, r fleetReach, target fleetSlot) ([]fleetOldTunnel, error) {
	siteData, _, err := e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return nil, fmt.Errorf("reading %s%s after the apply: %w", fleetVaultPrefix, slug, err)
	}
	token, err := fleetTunnelKey(siteData, "tunnel_token", target.Slot, true)
	if err != nil {
		return nil, err
	}
	newID, err := fleetTunnelKey(siteData, "tunnel_id", target.Slot, true)
	if err != nil {
		return nil, err
	}
	var old []fleetOldTunnel
	for _, t := range site.tunnels() {
		if t.Slot == target.Slot {
			continue
		}
		id, err := fleetTunnelKey(siteData, "tunnel_id", t.Slot, false)
		if err != nil {
			return nil, err
		}
		old = append(old, fleetOldTunnel{slot: t.Slot, id: id})
	}
	if r.armed {
		if err := e.rearmFleetSite(creds, slug, site, r.entry); err != nil {
			return nil, err
		}
	}
	if r.host != "" {
		// The box runs one connector, so switching it takes the old hostname
		// down. Switch only once Cloudflare's edge routes the new hostname to
		// its tunnel, and remove the old tunnel only once the new one serves.
		host := siteData["hostname"]
		if err := e.waitFleetPublic(host, "is not routed", func(code int) bool { return code != http.StatusNotFound }); err != nil {
			return nil, err
		}
		if err := e.pushFleetToken(r.host, token); err != nil {
			return nil, err
		}
		if err := e.waitFleetConnected(target, newID); err != nil {
			return nil, err
		}
		if err := e.waitFleetPublic(host, "does not serve", func(code int) bool { return code == http.StatusOK }); err != nil {
			return nil, err
		}
	}
	return old, nil
}

// waitFleetPublic polls the public hostname until fleetPublicStreak answers
// in a row pass ok. Before then, a hostname whose DNS record is new gets the
// zone's wildcard (404); a routed tunnel with no connector gets Cloudflare's 530.
func (e fleetEnv) waitFleetPublic(host, failure string, ok func(code int) bool) error {
	deadline := e.now().Add(fleetServeWait)
	streak := 0
	for {
		code, err := e.public(host)
		if err == nil && ok(code) {
			streak++
			if streak == fleetPublicStreak {
				return nil
			}
		} else {
			streak = 0
		}
		if !e.now().Before(deadline) {
			if err != nil {
				return fmt.Errorf("%s %s after %s: %w", host, failure, fleetServeWait, err)
			}
			return fmt.Errorf("%s %s after %s: it answers %d", host, failure, fleetServeWait, code)
		}
		e.sleep(fleetMovePoll)
	}
}

// waitFleetConnected polls Cloudflare until the tunnel has a connection.
func (e fleetEnv) waitFleetConnected(slot fleetSlot, tunnelID string) error {
	deadline := e.now().Add(fleetMoveWait)
	for {
		conns, err := e.cfConnectors(slot, tunnelID)
		if err == nil {
			for _, c := range conns {
				if len(c.Conns) > 0 {
					return nil
				}
			}
		}
		if !e.now().Before(deadline) {
			if err != nil {
				return err
			}
			return fmt.Errorf("Cloudflare lists no connection on the new tunnel after %s", fleetMoveWait)
		}
		e.sleep(fleetMovePoll)
	}
}

func printFleetMove(e fleetEnv, targets []string, report map[string]string, failed int) error {
	for _, s := range targets {
		fmt.Fprintf(e.stdout, "%s: %s\n", s, report[s])
	}
	if failed > 0 {
		return fmt.Errorf("%d of %d site(s) did not move; run the same tunnel move again", failed, len(targets))
	}
	return nil
}

// parseFleetMoveArgs reads `<slug>|--all <domain>`.
func parseFleetMoveArgs(args []string) (slug string, all bool, domain string, err error) {
	slug, all, rest, err := parseFleetTargetArgs("tunnel move <slug>|--all <domain>", args, 1)
	if err != nil {
		return "", false, "", err
	}
	domain = strings.ToLower(rest[0])
	if !fleetDomainRe.MatchString(domain) {
		return "", false, "", fmt.Errorf("%q is not a domain name", rest[0])
	}
	return slug, all, domain, nil
}
