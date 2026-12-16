# ADR-0050: Sites route to each other without NAT

- Status: accepted
- Date: 2026-12-16
- Amends: ADR-0049 (the consequence that homelab traffic toward the WireGuard sites stays source-NATed)
- Related: `docs/plans/2026-12-16-sites-route-without-nat.md`, `GLOSSARY.md` (Site), ADR-0019 (mx2 drain), ADR-0035 (Vermont alias), ADR-0045 (London without masquerade)

## Context

The five Sites (Sofia, London, Valchedrym, Mladost 3 and mx2) join over WireGuard, hub and spoke through OPNsense in Sofia. Three NATs hid a device's real address on the way between Sites. OPNsense source-NATed the homelab VLANs to its tunnel address `10.3.2.1` toward every spoke. The Mladost 3 and Valchedrym routers masqueraded their LANs into the tunnel, so Sofia saw them as `10.3.2.7` and `10.3.2.5`, and the Valchedrym router also masqueraded Sofia clients to `192.168.0.1` on its LAN. Logs, IP allowlists and per-device rules could not single out a device. The spoke masquerade was needed while the Sofia home router could not route the spoke LANs back; since ADR-0049 the Sofia Flint routes them through OPNsense. London dropped its masquerade on 2026-11-22, and again on 2026-12-16.

## Decision

- **Real addresses.** Every Site has its own address ranges, and traffic between Sites is routed over WireGuard with no NAT. OPNsense's `homelab VLANs -> WG sites` source NAT and the spoke routers' masquerade are gone. Each router's setting is kept in its provision script.
- **The map comes first.** A new Site or a new subnet takes the next free `192.168.N.0/24` and is recorded in the map before it is used. The map is phpIPAM, one section per Site, with its ranges including the `10.0.x` VLANs and the `10.3.2.x` tunnel addresses, and the Site table in `docs/architecture/networking.md`.
- **No renumbering.** The server VLANs keep `10.0.10/20/30`, and every existing range stays where it is.
- **Hub and spoke.** Sites keep one WireGuard tunnel each to OPNsense in Sofia. The tailnet stays the path for roaming clients.

## Considered options

- **Renumber the server VLANs into `192.168.N.0/24`.** We rejected it. The ranges are already unique, and a move touches every static address, export and allowlist for no routing gain.
- **A Tailscale mesh between the Sites.** We rejected it. Viktor saw Tailscale disconnect from time to time, London's WAN is carrier-grade NAT inside `100.64.0.0/10`, the tailnet's own range, and almost all Site traffic goes to or from Sofia, so a mesh saves no hop.
- **Keep the NATs and allowlist the NAT addresses.** We rejected it. An allowlist entry for `10.3.2.5` admits every device behind that router.

## Consequences

- Two NATs stay, because they do not hide one Site from another. Tailnet traffic to the Sites leaves OPNsense as `10.3.2.1`, because tailscaled forwards in user space. The Vermont complex keeps its NETMAP to `10.77.1.0/24` on rpi-sofia, because its network reuses `192.168.1.0/24` (ADR-0035).
- The Sofia Flint's source NAT to `192.168.1.1` stays: it covers only hairpin connections to the public address and the UPS's SNMP, not traffic between Sites.
- A far side that filters by source must admit the homelab's `10.0.0.0/8`, not `10.3.2.1`. London, Mladost 3 and Valchedrym already did. mx2 admits only `10.0.20.1/32`, the drain target, because mx2 starts every flow over its tunnel.
- Sofia services see spoke devices as `192.168.0.x` and `192.168.3.x`. Traefik's `home-lans-only` admits them and `local-only` does not, as designed.
- Spoke-to-spoke traffic transits Sofia and needs both spokes to route the other's range. No spoke routes all of them today, and no such traffic was seen in 14 days.
