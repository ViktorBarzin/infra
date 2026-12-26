# ADR-0049: OPNsense leaves the home LAN

- Status: accepted
- Date: 2026-12-15
- Amends: ADR-0048
- Amended by: ADR-0050 (homelab traffic toward the WireGuard sites is no longer source-NATed); the amendment of 2026-12-18 below (the home router's forwards live in GL's UI)
- Related: `docs/plans/2026-12-15-sofia-network-simplification.md`, `GLOSSARY.md` (Transit link, Home router, Server firewall)

## Context

After ADR-0048 the server firewall's outside leg still sat on the home LAN at `192.168.1.2`. A household device sent homelab traffic through the home router, but the reply came straight back from OPNsense. About 19 workarounds held that up: reply-to-off rules, source NAT of London and tailnet traffic to `192.168.1.2`, and `192.168.1.2` written into NFS exports, SSH keys and Technitium. Inbound traffic was forwarded twice, from 28 forwards on the home router and 34 on OPNsense. Three of the router's forwards had drifted to dead or partial targets. OPNsense's IPv4 WAN rule passed everything, because it could not filter one-sided traffic by source.

## Decision

- **Transit link.** OPNsense's outside leg moves to `172.31.255.0/30` (home router `.1`, OPNsense `.2`), a second subnet on the untagged home LAN segment. The IPv6 link `2001:470:5a7f:1::/64` stays where it is (since 2026-12-17 it is link-local next hops with two `/128` addresses).
- **One forward list.** `provision.sh` renders the home router's forwards from OPNsense's Ansible forward list, so the repo holds the list once.
- **One NAT.** OPNsense stops source NAT. The home router is the only NAT for the homelab's internet traffic.
- **Home-to-server filter.** OPNsense filters traffic from the home side by source network, in place of the pass-all WAN rule.
- **Matter adverts.** OPNsense keeps sending the Yale lock's ULA prefix adverts; it stays on the same segment.
- **Configuration.** Everything on the home router lives in `scripts/sofia-flint/provision.sh`, as in ADR-0048.

## Considered options

- **Keep `192.168.1.2`.** We rejected it. The workarounds and the second forward list stay, and the household VLAN split cannot filter by source.
- **A tagged transit VLAN over the bond.** We rejected it. The home router does no VLAN filtering, so the tag reaches every home port and Wi-Fi anyway. Turning filtering on puts the camera VLAN at risk, and GL's VLAN page rewrites the bridge settings.
- **A DMZ to OPNsense.** We rejected it. GL's DMZ also forwards the HE tunnel and the home router's own WireGuard, and it exposes OPNsense's WAN-side forwards.
- **A separate cable on `eno3`.** We rejected it. It has no failover; the bond has two links.
- **The home router routes the server VLANs.** We rejected it. The VLANs live inside the R730, NFS would cross the 1 Gb/s uplink twice, and the IDS and DHCP stay on OPNsense.

## Consequences

- `192.168.1.2` leaves OPNsense at the flip (2026-12-16). Its dependents move to their real sources then. Step 7 of the plan, a week later, closes the public SSH `:52222` and drops `192.168.1.2` from the PVE keys' `from=`, Technitium's update list and the UPS card.
- The UPS's SNMP card answered only `192.168.1.2`, and its manager list is set in its web UI. Until step 7 the home router held `192.168.1.2/32` and source-NATed the cluster's SNMP to it. Step 7 (2026-12-23) put the node addresses `10.0.20.100`-`109` on the list (it takes no subnets) and removed both.
- Servers see the real source address of London and household clients. Tailnet traffic stays NATed, because tailscaled on OPNsense routes in user space.
- Traffic the homelab VLANs start toward the WireGuard sites stays source-NATed to OPNsense's tunnel address. Hybrid mode did that by itself, and the London router and mx2 admit only the tunnel subnet. One rule in `nat_outbound.yml` keeps it.
- The PVE host routes the networks behind OPNsense over its VLAN 20 leg, and OPNsense routes the host back over the same leg, so the host's traffic stays off the transit link.
- The transit link gives no L2 isolation: a home device on the same segment can reach `172.31.255.2`. OPNsense filters by source address, as before.
- The home router's own traffic to the homelab must keep the source `192.168.1.1`, which the ban mirror and Technitium's split horizon expect.
- A home router outage now also cuts the home LAN off from the servers. It already cut both off from the internet.

## Amendment, 2026-12-18: the forwards live in GL's UI

Viktor wants every home router setting that a web UI can hold to live in that UI (`docs/plans/2026-12-18-sofia-flint-settings-in-ui.md`). The 23 forwards moved from `provision.sh`'s fw3 redirects to GL's page Security > Port Forwarding. OPNsense's forward list stays the reference: `provision.sh` renders it with `forwards.py` and prints a WARNING for each forward the page lacks or adds. A new public forward is entered in both. GL's kernel module does the DNAT; it does not source-NAT a home LAN host's hairpin, so `sofia-perimeter` does that too. The other settings with a UI page also moved: the DNS upstreams to GL's DNS page, and the static routes, UPnP and DDNS to LuCI.

## Amendment, 2026-12-26: DHCP reservations follow the device registry

ADR-0059 makes the device registry the place where Sofia's DHCP reservations are set, once it is built. The GL UI stays usable for them: an agent on the home router imports a reservation edited there, and the registry wins only when both sides change the same reservation in one sync cycle. Every other setting with a UI page stays in that UI.
