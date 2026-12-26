# One device registry for all sites

Status: decided 2026-12-26, not yet built.

Each site keys its devices by MAC on its own: London's wifi app, the Sofia home router's reservations, the Valchedrym and Mladost 3 routers, phpIPAM rows, Home Assistant trackers and the netsec tables. iOS gives a phone a different private MAC for each SSID, and no SSID is shared between sites. So one iPhone is several unrelated devices, and its Home Assistant trackers went stale when London's SSIDs merged on 2026-11-22. Viktor wants one identity per physical device, whatever network it is on.

We keep one **Device registry** of **Known devices** (terms in `GLOSSARY.md`, "Device identity across sites"). The wifi app grows into it and is renamed `devices` (`devices.viktorbarzin.me`, with the old hostname redirecting). Every site router keeps serving DHCP itself; the registry is where reservations, names and roles are set.

## Decisions

1. **A Known device owns many MACs.** A new MAC starts a new unnamed Known device. The registry suggests a **Device merge** and a person confirms it; nothing merges automatically. An unnamed device with no owner and no role is deleted 30 days after it was last seen.
2. **The name is the stable address.** `<name>.viktorbarzin.lan` resolves to the device's address at the site where it was last seen. The site suffixes (`-london`) end for Known devices. The tailnet node is linked when the device has one, but Tailscale stays optional, because household phones switch it on and off by hand.
3. **DHCP is served locally and configured centrally.** A named device gets a **Site reservation** the first time it is seen at a site. An agent on each of the four site routers (Sofia, London, Valchedrym, Mladost 3) syncs reservations both ways: an edit in a router's UI is imported, and when both sides change the same reservation in one cycle, the registry wins and shows the overwritten edit.
4. **Device roles are global.** A role is enforced on every site router and, through tags, in the Headscale ACL. It gates traffic that leaves the device's own LAN; neighbours on one LAN stay reachable to each other. Each site starts in log mode and switches to enforce when its devices have roles.
5. **Consumers read the registry.** Both Home Assistants get one site-aware tracker per owned device over MQTT, in place of the per-MAC glinet trackers. netsec keeps MAC-keyed rows and resolves device and owner at query time, so a merge relabels history. phpIPAM takes names from the registry.
6. **Editing.** Viktor edits everything. An owner can name and merge their own devices. Only Viktor changes roles.

## Considered options

- **One central DHCP server with relays.** We rejected it. A tunnel or R730 outage would stop leases at the spokes. Local serving with central configuration gives one place to edit with no new failure mode.
- **The same IP address at every site.** We rejected it. Each site has its own range, so one address everywhere means stretching one layer-2 network over WireGuard. The name gives the same result without coupling the LANs.
- **phpIPAM as the registry.** We rejected it. ADR-0032 made it a read-only, address-first inventory. The wifi app already holds names, roles and fixed addresses by MAC and has a working router agent.
- **The registry writes reservations one way.** We rejected it. Viktor still wants to be able to edit a reservation in a router's own UI (ADR-0049 amendment of 2026-12-18), so router edits are imported.
- **Roles only in London.** We rejected it. A role that holds only at one site does not follow the device.

## Consequences

- This amends ADR-0049 (Sofia reservations are no longer UI-only) and ADR-0032 (Sofia gets A records for registry names).
- The Valchedrym router has about 6 MB of free memory and no ipset, and the Mladost 3 router runs from a USB extroot that has dropped out before. Agents there must stay small, and their enforcement must use plain iptables or nft rules.
- At Sofia the NAS and Proxmox are on the home LAN itself, so no role can gate access to them.
- Enforcing roles at Sofia, Valchedrym and Mladost 3 removes access that every device there has today. Log mode comes first for that reason.
