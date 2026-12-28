# ADR-0032: phpIPAM is an auto-filled address inventory, fed by one importer

- Status: accepted; amended 2026-10-13 (enrichment, see "Amendment: a full inventory") 2026-12-15 (see "Amendment: the Sofia Flint and household sign-in") and 2026-12-16 (see "Amendment: reverse names for the Sofia home LAN")
- Date: 2026-10-13
- Related: `docs/plans/2026-10-13-phpipam-inventory.md` (design and rollout), `docs/architecture/dns.md` ("London devices", "DHCP → DNS Auto-Registration")

## Context

Viktor asked for phpIPAM to keep track of every IP address in the network. On
2026-10-13 it did not:

- Two of its three jobs had written nothing since 2026-04-10.
  `phpipam-pfsense-import` and the old `phpipam-remote-import` used Alpine's
  MariaDB client, which cannot log in to the dbaas MySQL 8.4, and discarded the
  error. Both logged "Import complete" every hour.
- Only the London subnets were current, after `phpipam-remote-import` was
  rewritten earlier the same day (`stacks/phpipam/files/london_import.py`).
- Three networks with live addresses had no subnet: Sofia CCTV
  (`10.0.30.0/24`), Mladost 3 (`192.168.3.0/24`) and Headscale
  (`100.64.0.0/10`).
- phpIPAM's own scan agent was configured on every subnet and had not run since
  April; the web pod runs no cron.
- `phpipam-dns-sync` pushed every named row to Technitium every 15 minutes, so
  phpIPAM was also acting as a DNS source for Sofia, alongside Kea DDNS.

Most existing rows are hand rows that Viktor wrote: about 60 of the 70, each
with a human description ("SONY TV", "Paradox IP150+ Alarm").

## Decision

phpIPAM is an inventory. It shows every IPv4 address in use, filled
automatically. Kea, Terraform and the site routers stay authoritative for
configuration; nothing reads phpIPAM to assign an address.

1. **One importer.** `phpipam-import` runs every 5 minutes (every 30 minutes
   since 2026-10-15: most runs found no new address, and each pod start adds
   node-disk writes on the shared HDD; since 2026-12-28 the Device registry
   starts it when what it serves changes, and the CronJob runs once a day for
   the other sources). It has one reader
   per source and one engine for rows, names, expiry and DNS. A source that
   fails is reported and fails the run; the other sources are still applied,
   and the failed source's rows are left untouched.
2. **Scope.** Sofia home LAN, mgmt, k8s and CCTV VLANs; London LAN and guest;
   Valchedrym; Mladost 3; the WireGuard tunnel network; Headscale. IPv4 only.
   Pod and Service ranges are out of scope.
3. **Ownership by description.** A row the importer writes has a description
   starting with `-- `. Any other description makes it a hand row, which the
   importer never changes, renames or expires. Changing a row's description in
   the UI is how a person takes a row over.
4. **Two kinds of automation row.** A dynamic row (DHCP lease or ARP entry) is
   keyed by MAC, follows its device to a new address, and is deleted 24 hours
   after its device was last seen. A declared row (k8s node, MetalLB address,
   Kea reservation, WireGuard peer, Headscale node) is keyed by IP and stays as
   long as its source lists it.
5. **Names.** Precedence: hand row, then reservation name, then the hostname in
   the lease, then the existing DNS name, then none.
6. **DNS.** Names flow into phpIPAM from DHCP and DNS. The importer publishes to
   `viktorbarzin.lan` only (a) leases at the OpenWrt sites (London,
   Valchedrym, Mladost 3), which have no DDNS, with the London naming rules
   and a `-<site>` suffix on a clash, and (b) hand rows. It never overwrites a
   record it does not own; a hand row whose name is held elsewhere is logged
   and left unpublished. Headscale names stay in phpIPAM.
   `phpipam-dns-sync` is retired.
7. **Sofia home LAN.** Its DHCP server is the TP-Link router, which has no
   readable API. pfSense ping-sweeps `192.168.1.0/24` before each read so its
   ARP table lists every device that is up.
   (Superseded 2026-12-15: the GL.iNet Flint 4 replaced the TP-Link router and
   is read directly; see the amendment below. The ping sweep stays.)
8. **Layout.** Locations for the four sites, VLANs 10, 20 and 30, the two demo
   VLANs removed, and phpIPAM's own scan flags off. The importer sets these
   idempotently.
9. **Alerting.** The existing `JobFailed` alert, plus `PhpipamImportStale` when
   the import has not succeeded for 30 minutes.
   (Amended 2026-12-14: failing runs are reported by `CronJobFailingRepeatedly`,
   and `PhpipamImportStale` now fires when no run has started for 90 minutes, so
   the two no longer report the same failure. One unreachable site router is
   reported by that site's tunnel alert.)
   (Amended 2026-12-28: the CronJob runs daily and the Device registry starts
   the runs in between, so `PhpipamImportStale` fires when the daily run has
   not started for 26 hours, and `DeviceRegistryPhpipamTriggerFailing` when
   the registry cannot start a run for 30 minutes.)
   (Amended 2026-12-18: so a site router that answers neither SSH nor ping
   from the firewall no longer fails the run. `fetch_sources.sh` marks it
   `---OFFLINE---` and the importer skips it, leaving its rows as they are.
   Before, a Valchedrym ISP outage of an hour or two failed three or more
   runs and kept `CronJobFailingRepeatedly` firing for 6 hours on top of
   `ValchedrymTunnelDown`. A router that answers ping but not SSH still fails
   the run.)

## Consequences

- One writer for London, Valchedrym and Mladost 3 names, and for hand-row
  names. Kea DDNS keeps writing the Kea networks' names; the ingress sync keeps
  writing ingress names.
- The importer needs the pfSense SSH key it already uses, a Technitium token, a
  Headscale API key (`secret/platform` `phpipam_headscale_api_key`) and a
  ServiceAccount that can list nodes and Services.
- Records the importer owns outside the site ranges carry the Technitium record
  comment `phpipam`, so it can remove them when a hand row is renamed or
  deleted. Records `phpipam-dns-sync` wrote in the past have no comment and are
  adopted when a hand row claims the same name and address.
- Rows of departed phones disappear after a day, so phpIPAM answers "what is on
  the network now", not "what was on .57 last month".
- An ARP-only device on the Sofia LAN has no hostname unless DNS or a hand row
  names it.

## Amendment: a full inventory (2026-10-13)

Viktor asked for every field phpIPAM can hold to be filled, from MAC addresses
to models, so the inventory is complete rather than a list of addresses. Agreed
the same day:

1. **Hand rows get empty fields filled.** The importer fills a hand row's MAC,
   Vendor, Model, OS and Device link only where they are empty, and keeps its
   state tag and last-seen time current. It still never changes the hostname,
   description or note a person wrote. This narrows decision 3 above.
2. **Fields.** MAC (from leases, ARP, reservations and Proxmox VM NICs);
   Vendor, Model and OS as phpIPAM custom fields on addresses and Devices;
   the state tag (DHCP for a lease, Reserved for a reservation, Used, and
   Offline for a hand row not seen for 24 hours).
3. **Sources.** The IEEE OUI registry (offline, in the job image) for a MAC's
   vendor, with locally administered MACs shown as "private MAC"; the Home
   Assistant device registries in Sofia and London, matched by MAC; Proxmox
   (VM, cores, memory, OS type); Kubernetes node info (OS, kernel, CPU,
   memory, GPU). Precedence: vendor from Home Assistant, then Proxmox, then
   OUI; model from Home Assistant, then Kubernetes, then Proxmox; OS from
   Kubernetes, then Proxmox, then Home Assistant firmware.
4. **Devices for infrastructure only**, declared in
   `stacks/phpipam/files/devices.yaml` (routers, switches, access points,
   servers, VMs, storage, power, management controllers). The importer creates
   or updates one phpIPAM Device per entry and links the listed addresses and
   MACs to it. Phones, plugs and other clients stay as addresses with their
   vendor and model. Devices made in the UI and not in the file are left alone.
5. **Enrichment sources are optional.** They own no rows, so one that fails is
   logged and skipped and its fields keep their last value; it does not fail
   the run.

## Amendment: the Sofia Flint and household sign-in (2026-12-15)

Viktor asked for phpIPAM to be the place where emo finds every Sofia home
device, its network, address, port or SSID and owner, before the household
LAN is split into VLANs. On 2026-12-15 the home LAN rows held only what
OPNsense's ARP table shows: 22 of 64 rows had no name, no row had a port or an
owner, the guest subnet was not tracked, and emo had no phpIPAM login.

1. **The Flint is a Source.** The GL.iNet Flint 4 (192.168.1.1) is OpenWrt,
   so the importer reads it like the other site routers, plus two more tables:
   the bridge table (`bridge fdb`) and the Wi-Fi clients (`iwinfo assoclist`).
   Its rows say `sofia-flint`. The job connects straight to the router, as the
   cluster routes to the home LAN, with its own key (Vault `secret/viktor`
   `phpipam_flint_ssh_key`). The router pins that key to the one read-only
   command in `stacks/phpipam/files/sofia_flint_dump.sh`, with no port
   forwarding and no terminal, as it does for the backup key.
2. **Names stay in phpIPAM.** Unlike the remote sites, the Flint's names are
   not published to DNS: `192.168.1.0/24` already has hand-row names and
   static records, and the Flint's reservation names are often firmware
   defaults. Names that say nothing (`wlan0`, `network-device`, `espressif`,
   an address written with dashes) are skipped in favour of the next source.
3. **Port.** Each Sofia home address gets the address field `port`, shown in
   the UI: the Flint port (`LAN6`, `LAN8`, `LAN2-5` for the four-port switch
   block, which keeps no per-port table), the device behind LAN7 from the
   garage switch's port map (`LAN7 > SW2 P3`), `LAN7 > MR200 Wi-Fi` for any
   other device learned on LAN7, the SSID and band (`Barzini (5 GHz)`), or
   `<SSID> > RE605X` for a client behind a TP-Link extender, which shows on the
   Flint with the extender's MAC. The port is live state, like the state tag
   and last-seen time, so it is kept current on hand rows too. A row the Flint
   no longer sees keeps its last port.
4. **Subnets.** `192.168.11.0/24` (guest Wi-Fi) and `192.168.12.0/24` (IoT,
   not in use yet) are tracked in Sofia.
5. **Household sign-in.** People other than Admin sign in as their Authentik
   user. Every request already passes Authentik, and Traefik replaces any
   `X-authentik-username` header a client sends, so Apache copies it into
   `REMOTE_USER` and phpIPAM's Apache authentication trusts it. The importer
   keeps the list in `EDITORS`: one group per site, read on the section and
   write on that site's subnets. emo is in "Sofia household". Admin stays a
   local login, so the break-glass `admin` header from the auth-proxy fallback
   matches no Apache-authenticated user. A pod inside the cluster can reach the
   phpipam Service without Traefik and could send the header itself; that is
   the same trust the cluster gives every in-cluster client of a forward-auth
   app.
6. **Owners.** The `owner` field was filled once by hand from emo's sheet "IPs
   & DELL service tags" and the household device list. The importer does not
   write it; a row it deletes (a dynamic row not seen for 24 hours) loses it.
   Reservations and hand rows keep it.

## Amendment: reverse names for the Sofia home LAN (2026-12-16)

The DNS digest names a Sofia address through reverse DNS. On 2026-12-16
`1.168.192.in-addr.arpa` held 35 PTR records, copied once from the hand rows
on 2026-10-13 and kept by no job since. Devices on dynamic leases (phones,
Viktor's Mac) had none, and 192.168.1.150 still said `lwip0` after the address
had passed to another device. Viktor asked for names that stay current.

1. **phpipam-import owns the PTR records of `1.168.192.in-addr.arpa`.** Each
   phpIPAM row in `192.168.1.0/24` with a name gets one PTR to
   `<name>.viktorbarzin.lan`: hand rows with their hand-typed name, Flint rows
   with the name decision 5 and the 2026-12-15 amendment pick. A PTR for an
   address with no named row is removed, so a departed device loses its PTR
   with its row, 24 hours after it was last seen.
2. **No A records for lease names.** Decision 2 of the 2026-12-15 amendment
   stands for the forward zone. `192.168.1.0/24` has A records from three
   writers, some with no owner mark, so a lease name could take a name a person
   uses. The digest needs only the PTR. A lease name therefore answers
   `dig -x` but not a forward lookup.
3. **How to name a device.** Edit its row in phpIPAM: a hand row keeps its
   name, and the PTR follows within one run. Do not add a `192.168.1.x` entry
   to `static_ptr_records` in the technitium stack: the two jobs would rewrite
   each other's record.

## Amendment: every range, IPv6 included (2026-12-16)

Viktor asked for phpIPAM to be the one view of every address range in use.
Five were missing: the break-glass WireGuard on the home router, the Vermont
complex alias, the Kubernetes pod and service ranges, the IPv6 prefixes, and
any row in mx2's VCN. Decision 2 changes as follows.

1. **Declared ranges, no new Source.** The importer declares these ranges in
   `NETWORKS`, each in its Site's section. It makes no new live read and no
   call to an outside API.
2. **Kubernetes ranges hold no rows.** `10.10.0.0/16`, `10.96.0.0/12` and the
   two ULAs are ranges only (`ranges_only`), so no pod or service gets a row.
3. **IPv6 ranges, a few IPv6 rows.** The HE `/48` holds its `/64`s as
   phpIPAM child subnets. IPv6 rows come from two places only: the k8s
   Source's node and LoadBalancer addresses, and `STATIC_HOSTS`, the gateways
   and tunnel ends that the router config already declares. No neighbour
   table, SLAAC or privacy address is read.
4. **Static rows.** `STATIC_HOSTS` also holds the break-glass phone peer and
   mx2's VCN address (assigned by Oracle; it changes only when the instance
   is rebuilt). Their description starts `-- static`. They are declared rows,
   so a row leaves phpIPAM when its entry leaves the list.
5. **Storage.** The importer writes an address as its decimal value, as
   phpIPAM does, instead of `INET_ATON`, which takes IPv4 only.

## Amendment: names come from the device registry (2026-12-26)

ADR-0059 adds a device registry that names Known devices at every site. Once it is built, the importer takes names from it ahead of reservation and lease names, and a registry name gets an A record in `viktorbarzin.lan`, Sofia included. The Sofia PTR-only rule above still holds for lease names the registry has not reviewed. The site suffixes end for registry names, which are unique across sites.

## Open questions

- Whether a ping sweep every 5 minutes disturbs any of the Sofia LAN's IoT
  devices. None is known to; the sweep is one ICMP echo per address.
- Whether some Sofia LAN devices answer neither ARP nor ping while idle (some
  battery devices sleep), and so drop out of phpIPAM after 24 hours. A hand row
  keeps any device that matters.
