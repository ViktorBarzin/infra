package main

import (
	"fmt"
	"net/netip"
	"slices"
	"strings"
)

// `fleet exempt`: the devices on a Site network the Box's guard never
// blocks. The list is the site entry's "exempt" in _sites; stacks/ha-fleet
// writes it to the site repo's site.yml as fleet_guard_exempt, and the Box
// reads it at its next Run.

// fleetMaxExempt bounds a site's exempt list.
const fleetMaxExempt = 64

type fleetExemptOpts struct {
	Slug string
	// Addr is canonical: an IPv4 address, or an IPv6 /64 in its short form.
	Addr   string
	Remove bool
}

// parseFleetExemptAddr reads one exempt source: an IPv4 address, or an IPv6
// /64, as the guard counts sources. An address inside the /64 names that
// /64. It returns the canonical form, which is what _sites stores. Loopback,
// link-local, multicast and unspecified addresses are no device on the Site
// network, so they are refused.
func parseFleetExemptAddr(raw string) (string, error) {
	bad := fmt.Errorf("%q is not an IPv4 address or an IPv6 /64 of a device (192.168.1.50, fd00:1::/64)", raw)
	if strings.Contains(raw, "/") {
		p, err := netip.ParsePrefix(raw)
		if err != nil || !p.Addr().Is6() || p.Bits() != 64 {
			return "", bad
		}
		p = p.Masked()
		if !p.Addr().IsGlobalUnicast() {
			return "", bad
		}
		return p.String(), nil
	}
	a, err := netip.ParseAddr(raw)
	if err != nil || !a.Is4() || !a.IsGlobalUnicast() {
		return "", bad
	}
	return a.String(), nil
}

// checkFleetExempt refuses a stored exempt list the stack and the guard could
// not use: every entry canonical, none twice.
func checkFleetExempt(list []string) error {
	if len(list) > fleetMaxExempt {
		return fmt.Errorf("exempt lists %d sources, more than %d", len(list), fleetMaxExempt)
	}
	seen := map[string]bool{}
	for _, x := range list {
		canon, err := parseFleetExemptAddr(x)
		if err != nil || canon != x {
			return fmt.Errorf("exempt entry %q is not an IPv4 address or an IPv6 /64 in its short form", x)
		}
		if seen[x] {
			return fmt.Errorf("exempt lists %s twice", x)
		}
		seen[x] = true
	}
	return nil
}

func parseFleetExemptArgs(args []string) (fleetExemptOpts, error) {
	var o fleetExemptOpts
	var pos []string
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		name, _, hasValue := flagToken(a)
		if name != "remove" || hasValue {
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
		o.Remove = true
	}
	if len(pos) != 2 {
		return o, fmt.Errorf("usage: homelab fleet exempt <slug> <IPv4 address | IPv6 /64> [--remove]")
	}
	o.Slug = pos[0]
	if err := validateFleetSlug(o.Slug); err != nil {
		return o, err
	}
	addr, err := parseFleetExemptAddr(pos[1])
	if err != nil {
		return o, err
	}
	o.Addr = addr
	return o, nil
}

// fleetExempt adds or removes one source in the site's exempt list with a
// check-and-set write, then applies the stack, which writes the site repo's
// site.yml. The apply runs on every call, so a rerun finishes a run whose
// apply failed.
func fleetExempt(e fleetEnv, o fleetExemptOpts) error {
	sites, ver, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	site, ok := sites[o.Slug]
	if !ok {
		return fmt.Errorf("site %s is not in the site list", o.Slug)
	}
	listed := slices.Contains(site.Exempt, o.Addr)
	next := slices.Clone(site.Exempt)
	switch {
	case o.Remove && listed:
		next = slices.DeleteFunc(next, func(a string) bool { return a == o.Addr })
	case !o.Remove && !listed:
		next = append(next, o.Addr)
		slices.Sort(next)
	}
	if len(next) > fleetMaxExempt {
		return fmt.Errorf("site %s already exempts %d sources, the most it may", o.Slug, fleetMaxExempt)
	}
	if o.Remove == listed {
		if len(next) == 0 {
			next = nil
		}
		site.Exempt = next
		sites[o.Slug] = site
		if err := writeFleetSites(e.kv, sites, ver); err != nil {
			return err
		}
		e.logf("site list: %s %s", o.Slug, map[bool]string{true: "no longer exempts " + o.Addr, false: "exempts " + o.Addr}[o.Remove])
	} else {
		e.logf("site list: %s already %s", o.Slug, map[bool]string{true: "does not exempt " + o.Addr, false: "exempts " + o.Addr}[o.Remove])
	}
	if err := e.applyFleet("fix it and run the same fleet exempt again"); err != nil {
		return err
	}
	if len(site.Exempt) == 0 {
		fmt.Fprintf(e.stdout, "%s: no exempt devices\n", o.Slug)
	} else {
		fmt.Fprintf(e.stdout, "%s: exempt %s\n", o.Slug, strings.Join(site.Exempt, ", "))
	}
	fmt.Fprintf(e.stdout, "The Box applies it at its next Run, within 30 minutes; homelab fleet run %s applies it now.\n", o.Slug)
	return nil
}
