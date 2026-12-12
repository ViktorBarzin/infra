package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// `homelab fleet reset <slug>` starts a Reset on one Box: fleet-ops reset
// backs Home Assistant up to the store, wipes it and provisions it again
// (ha-fleet/fleet tools/fleet-reset). The Box needs the Site's reset token
// and store settings, which go on stdin as one JSON line, so a Box armed
// before the store existed can still reset. The verb returns once the Box
// has started; the steps reach the Box history.

// fleetMaxResetReason is how much of a Box's refusal reason the error keeps.
const fleetMaxResetReason = 200

func fleetReset(e fleetEnv, slug string) error {
	if err := validateFleetSlug(slug); err != nil {
		return err
	}
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, ok := sites[slug]
	if !ok {
		return fmt.Errorf("site %s is not in the site list", slug)
	}
	if site.RenamingTo != "" {
		return fmt.Errorf("site %s is being renamed to %s; finish it with homelab fleet rename %s %s, then reset", slug, site.RenamingTo, slug, site.RenamingTo)
	}
	sitePath := fleetVaultPrefix + slug
	siteData, _, err := e.kv.Get(sitePath)
	if err != nil && !errors.Is(err, errFleetNotFound) {
		return fmt.Errorf("reading %s: %w", sitePath, err)
	}
	store, err := readFleetStore(e.kv)
	if err != nil {
		return err
	}
	var missing []string
	fields, err := buildFleetBoxReset(slug, siteData, store, fleetNeed(&missing))
	if err != nil {
		return err
	}
	if len(missing) > 0 {
		return fmt.Errorf("missing or empty in Vault: %s", strings.Join(missing, ", "))
	}
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	n, ok := siteNode(nodes, slug, "")
	if !ok || !n.Online || n.ipv4() == "" {
		return fmt.Errorf("site %s is offline on the VPN; no reset started", slug)
	}
	stdin, err := json.Marshal(fields)
	if err != nil {
		return err
	}
	var out struct {
		Started bool   `json:"started"`
		Reason  string `json:"reason"`
	}
	if err := e.fleetOps(n.ipv4(), "reset", string(stdin)+"\n", fleetRunTimeout, &out); err != nil {
		return fmt.Errorf("site %s: %w", slug, err)
	}
	if !out.Started {
		reason := fleetLastLine(strings.ToValidUTF8(out.Reason, ""), fleetMaxResetReason)
		if reason == "" {
			reason = "fleet-ops reset did not start a reset"
		}
		return fmt.Errorf("site %s: %s", slug, reason)
	}
	return json.NewEncoder(e.stdout).Encode(struct {
		Slug    string `json:"slug"`
		Started bool   `json:"started"`
	}{slug, true})
}
