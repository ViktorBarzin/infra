package main

import (
	"fmt"
	"net/http"
	"slices"
	"time"
)

// Changing a site's Cloudflare tunnel without taking the box offline.
// tunnel rotate gives the live tunnel a new secret. A move (domain default
// and domain set) makes a tunnel at the box's new hostname, switches the box
// to it, then removes the old one. The box takes a new token with
// `fleet-ops tunnel`, which runs it beside the old one and keeps the old one
// on any failure. A box that is armed and has not claimed its bundle gets a
// new bundle instead. Every Cloudflare call uses the fleet's one token.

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
	if n, ok := siteNode(nodes, slug, site.RenamingTo); ok && n.Online && n.ipv4() != "" {
		r.host = n.ipv4()
	}
	if r.host == "" && !r.armed {
		return r, fmt.Errorf("site %s is neither online on the VPN nor armed with an unclaimed bundle; a tunnel change needs one of the two", slug)
	}
	return r, nil
}

// fleetTunnelKey reads tunnel_id_<gen> or tunnel_token_<gen> from the site
// secret.
func fleetTunnelKey(siteData map[string]string, key string, gen int) (string, error) {
	k := fmt.Sprintf("%s_%d", key, gen)
	if v := siteData[k]; v != "" {
		return v, nil
	}
	return "", fmt.Errorf("the site secret has no %s", k)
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
	token, err := e.fleetSeedToken()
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
	tunnelID, err := fleetTunnelKey(siteData, "tunnel_id", live.Gen)
	if err != nil {
		return err
	}
	// The connectors running now; after the switch they are stale.
	var stale []string
	if reach.host != "" {
		conns, err := e.cfConnectors(token, live.AccountID, tunnelID)
		if err != nil {
			return err
		}
		for _, c := range conns {
			stale = append(stale, c.ID)
		}
	}

	// A new secret for the live tunnel.
	site.Tunnels = slices.Clone(site.Tunnels)
	site.Tunnels[len(site.Tunnels)-1].Rotation++
	sites[slug] = site
	if err := writeFleetSites(e.kv, sites, ver); err != nil {
		return err
	}
	rotation := site.live().Rotation
	e.logf("site list: %s tunnel %d at rotation %d", slug, live.Gen, rotation)
	if err := e.applyFleet("run the same tunnel rotate again"); err != nil {
		return err
	}
	siteData, _, err = e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return fmt.Errorf("reading %s%s after the apply: %w", fleetVaultPrefix, slug, err)
	}
	tunnelToken, err := fleetTunnelKey(siteData, "tunnel_token", live.Gen)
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
		if err := e.pushFleetToken(reach.host, tunnelToken); err != nil {
			return fmt.Errorf("the tunnel has a new secret, but %w; the old secret stops working when the box reconnects, so run the same tunnel rotate again", err)
		}
		for _, id := range stale {
			if err := e.cfDeleteConnections(token, live.AccountID, tunnelID, id); err != nil {
				return fmt.Errorf("the box runs the new token, but %w", err)
			}
		}
		fmt.Fprintf(e.stdout, "%s: the box runs the new tunnel token; %d stale connector(s) dropped\n", slug, len(stale))
	}
	fmt.Fprintf(e.stdout, "%s: tunnel %d rotated to secret %d\n", slug, live.Gen, rotation)
	return nil
}

// ---- moving boxes ---------------------------------------------------------------

// withLive is the site's tunnel list with a tunnel in want as the live one.
// A move that stopped half way already has it; a move back to a place an
// older tunnel is still in makes that tunnel live again instead of a second
// tunnel with the same hostname; otherwise a new tunnel gets the next gen.
func (s fleetSite) withLive(want fleetPlace) []fleetTunnel {
	tl := slices.Clone(s.Tunnels)
	if tl[len(tl)-1].fleetPlace == want {
		return tl
	}
	maxGen := 0
	for i, t := range tl {
		if t.fleetPlace == want {
			return append(slices.Delete(tl, i, i+1), t)
		}
		maxGen = max(maxGen, t.Gen)
	}
	return append(tl, fleetTunnel{Gen: maxGen + 1, fleetPlace: want})
}

// moveFleetSites moves each of slugs that is not where it belongs (its own
// place, else def) to a tunnel there:
//  1. add the tunnel to each site and apply;
//  2. switch each box to it, and wait until Cloudflare lists a connection
//     and the new hostname serves;
//  3. drop the old tunnels of the boxes that switched, clean their stale
//     connections, and apply.
//
// sites and ver are the site list as the caller read it; dirty says the
// caller changed it, and the first write carries that change. A box that
// fails keeps its old tunnel, and running the same command again finishes
// it. strict refuses an unreachable box before any write, for a verb on one
// box. Prints a line for each box it moved or failed to move.
func (e fleetEnv) moveFleetSites(token string, sites map[string]fleetSite, ver int, dirty bool, def *fleetPlace, slugs []string, strict bool) error {
	report := map[string]string{}
	failed, total := 0, 0
	fail := func(s string, err error) {
		report[s] = "failed: " + err.Error()
		failed++
	}
	var pending []string
	for _, s := range slugs {
		want, ok := sites[s].want(def)
		switch {
		case !ok:
			total++
			fail(s, fmt.Errorf("no fleet default domain is set"))
		case !sites[s].settled(want):
			total++
			pending = append(pending, s)
		}
	}
	reaches := map[string]fleetReach{}
	var movers []string
	var creds fleetCreds
	if len(pending) > 0 {
		var err error
		if creds, err = readFleetCreds(e.kv); err != nil {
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
		for _, s := range pending {
			r, err := reachFleetBox(entries, nodes, s, sites[s])
			if err != nil {
				if strict {
					return err
				}
				fail(s, err)
				continue
			}
			reaches[s] = r
			movers = append(movers, s)
		}
	}

	// 1. A tunnel where it belongs is the live one of every mover.
	for _, s := range movers {
		site := sites[s]
		want, _ := site.want(def)
		if tl := site.withLive(want); !slices.Equal(tl, site.Tunnels) {
			site.Tunnels = tl
			sites[s] = site
			dirty = true
		}
	}
	if dirty {
		if err := writeFleetSites(e.kv, sites, ver); err != nil {
			return err
		}
	}
	if len(movers) == 0 {
		return printFleetMove(e, slugs, report, failed, total)
	}
	if err := e.applyFleet("nothing changed on the boxes; run the same command again"); err != nil {
		return err
	}

	// 2. Switch the boxes. The old tunnel ids are read now: the next apply
	// removes them from the site secret.
	type switched struct {
		old []fleetOldTunnel
		err error
	}
	results := fleetEach(movers, func(s string) switched {
		old, err := e.switchFleetBox(creds, token, s, sites[s], reaches[s])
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
		return printFleetMove(e, slugs, report, failed, total)
	}

	// 3. Drop the old tunnels of the boxes that switched.
	sites, ver, err := readFleetSites(e.kv)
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
		return fmt.Errorf("the boxes switched, but the site list write failed; run the same command again: %w", err)
	}
	for _, o := range stale {
		if err := e.cfDeleteConnections(token, o.accountID, o.id, ""); err != nil {
			return fmt.Errorf("the boxes switched, but %w; run the same command again", err)
		}
	}
	if err := e.applyFleet("the boxes already use the new tunnels; run the same command again to remove the old ones"); err != nil {
		return err
	}
	for _, s := range moved {
		report[s] = "moved to " + sites[s].live().hostname(s)
	}
	return printFleetMove(e, slugs, report, failed, total)
}

type fleetOldTunnel struct {
	accountID string
	id        string
}

// switchFleetBox gives one box the token of its live tunnel and, for a
// running box, waits until Cloudflare lists it connected and its hostname
// serves. It returns the site's other tunnels. It writes nothing to stdout
// or stderr.
func (e fleetEnv) switchFleetBox(creds fleetCreds, token, slug string, site fleetSite, r fleetReach) ([]fleetOldTunnel, error) {
	siteData, _, err := e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return nil, fmt.Errorf("reading %s%s after the apply: %w", fleetVaultPrefix, slug, err)
	}
	live := site.live()
	tunnelToken, err := fleetTunnelKey(siteData, "tunnel_token", live.Gen)
	if err != nil {
		return nil, err
	}
	newID, err := fleetTunnelKey(siteData, "tunnel_id", live.Gen)
	if err != nil {
		return nil, err
	}
	var old []fleetOldTunnel
	for _, t := range site.Tunnels[:len(site.Tunnels)-1] {
		id, err := fleetTunnelKey(siteData, "tunnel_id", t.Gen)
		if err != nil {
			return nil, err
		}
		old = append(old, fleetOldTunnel{accountID: t.AccountID, id: id})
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
		host := live.hostname(slug)
		if err := e.waitFleetPublic(host, "is not routed", func(code int) bool { return code != http.StatusNotFound }); err != nil {
			return nil, err
		}
		if err := e.pushFleetToken(r.host, tunnelToken); err != nil {
			return nil, err
		}
		if err := e.waitFleetConnected(token, live.AccountID, newID); err != nil {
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
	return e.waitFleetPublicFor(host, failure, ok, fleetServeWait)
}

// waitFleetPublicFor is waitFleetPublic with its own time limit.
func (e fleetEnv) waitFleetPublicFor(host, failure string, ok func(code int) bool, limit time.Duration) error {
	deadline := e.now().Add(limit)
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
				return fmt.Errorf("%s %s after %s: %w", host, failure, limit, err)
			}
			return fmt.Errorf("%s %s after %s: it answers %d", host, failure, limit, code)
		}
		e.sleep(fleetMovePoll)
	}
}

// waitFleetConnected polls Cloudflare until the tunnel has a connection.
func (e fleetEnv) waitFleetConnected(token, accountID, tunnelID string) error {
	deadline := e.now().Add(fleetMoveWait)
	for {
		conns, err := e.cfConnectors(token, accountID, tunnelID)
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

// printFleetMove prints the line of each box in report, in slugs' order.
func printFleetMove(e fleetEnv, slugs []string, report map[string]string, failed, total int) error {
	for _, s := range slugs {
		if line, ok := report[s]; ok {
			fmt.Fprintf(e.stdout, "%s: %s\n", s, line)
		}
	}
	if failed > 0 {
		return fmt.Errorf("%d of %d box(es) did not move; each keeps its old tunnel and hostname, so run the same command again", failed, total)
	}
	return nil
}
