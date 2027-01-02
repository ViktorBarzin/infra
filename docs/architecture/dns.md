# DNS Architecture

Last updated: 2027-01-01 (AdGuard Home on the Flint has no public fallback, so our names fail with SERVFAIL instead of a day-long cached NXDOMAIN while Technitium is down). Previously 2026-12-28 (the replicas follow the primary through the catalog zone `catalog.invalid`; the `technitium-config` Job sets the per-instance settings when they change, replacing the CronJobs `technitium-zone-sync`, `technitium-static-records`, `technitium-lan-anchor-sync` and `technitium-dynamic-updates`). Previously 2026-12-26 (Technitium's Postgres query log keeps 14 days, ADR-0062; ClickHouse `netsec.technitium` holds the DNS query history). Previously 2026-12-26 (AdGuard Home on the Flint answers household DNS: blocklists, a per-device query log in RAM, viktorbarzin.lan and viktorbarzin.me from Technitium with public resolvers as the fallback, and a watchdog that hands DNS to dnsmasq if AdGuard Home stops answering). Previously 2026-12-26 (household public lookups go from the Flint to Quad9 and Cloudflare 1.1.1.2, not Technitium, so the home keeps internet while the R730 is down; only viktorbarzin.lan and the private reverse zones still go to Technitium). Previously 2026-12-16 (the Flint passes each household client's address to Technitium as an ECS /32, so the query log and the DNS digest name the device). Previously 2026-12-15 (household clients resolve through the Sofia Flint's dnsmasq, which forwards to Technitium with Quad9 as its fallback). Previously 2026-12-11 (the internal viktorbarzin.me zone is derived from the public one, ADR-0047). Previously 2026-12-08 (troubleshooting: a new pod that fails its first lookup is usually Calico programming lag, now held off by the CNI pod-start wait). Previously 2026-11-14 (replicas follow the primary by NOTIFY within seconds, viktorbarzin.me SOA refresh 5 min, alert `TechnitiumReplicaSerialBehind`; Cloud App hosts get their internal CNAME from `external-dns-cloud`). Previously 2026-11-10 (OPNsense replaced pfSense as the edge firewall, ADR-0038: Unbound, Kea and the WAN DNS redirect run on OPNsense on the same addresses). Previously 2026-10-14 (external-dns now creates and deletes the records for `*.viktorbarzin.lan` Ingress hosts from the kube API, ADR-0033; the `technitium-dynamic-updates` CronJob keeps the TSIG keys and update policy on all three Technitium instances. Previously 2026-07-08: record cleanup: 13 verified-dead Cloudflare records deleted, zone now **185/200** of the free-plan cap — see "Zone record budget" below. Same day, ADR-0020 — mx2 is the deployed external vantage; `status.viktorbarzin.me` moves proxied-CNAME → grey-cloud A on mx2; new `test-failover` synthetic record. Previously 2026-04-19: WS C — NodeLocal DNSCache deployed; WS D — pfSense Unbound replaces dnsmasq; WS E — Kea multi-IP DHCP option 6 + TSIG-signed DDNS)

## Overview

DNS is served by a split architecture: **Technitium DNS** handles internal resolution (`.viktorbarzin.lan`) and recursive lookups, while **Cloudflare DNS** manages all public domains (`.viktorbarzin.me`). Kubernetes pods use **CoreDNS** which forwards to Technitium for internal zones. All three Technitium instances run on encrypted block storage. The replicas hold every zone of the primary through the catalog zone `catalog.invalid`: the primary sends NOTIFY to both on every change and they transfer within about 10 seconds, with each zone's SOA refresh (5 to 15 minutes) as the backstop. A **NodeLocal DNSCache** DaemonSet runs on every node and transparently intercepts pod DNS traffic, caching responses locally so pods keep resolving even during CoreDNS, Technitium, or OPNsense disruptions.

## Architecture Diagram

The public edge + offsite failover picture (steady-state, outage, mail and monitoring paths) is also drawn in [`public-edge-failover.svg`](public-edge-failover.svg) (as-built 2026-07-08, ADR-0019/0020). Its Worker labels show the 2026-07 coverage and the mx2 `/error.html` fetch; the current Worker is under "Outage behaviour" below. The mermaid below focuses on DNS resolution paths:

```mermaid
graph TB
    subgraph "External"
        Internet[Internet Clients]
        CF[Cloudflare DNS + edge<br/>viktorbarzin.me, 185/200 records<br/>outage-failover Worker on every public ingress host]
        CFTunnel[Cloudflared Tunnel<br/>3 replicas]
    end

    subgraph "Offsite — Oracle Frankfurt (ADR-0020)"
        MX2[mx2 92.5.132.215<br/>gatus external vantage + status page<br/>backup MX pri 20]
    end

    subgraph "LAN (192.168.1.0/24)"
        LAN[LAN Clients<br/>WiFi / Wired]
        TPLINK[TP-Link AP<br/>Dumb AP only]
    end

    subgraph "OPNsense (10.0.20.1)"
        pf_unbound[Unbound<br/>Resolver<br/>auth-zone AXFR]
        pf_kea[Kea DHCP4<br/>3 subnets, 9 reservations]
        pf_ddns[Kea DHCP-DDNS<br/>RFC 2136, not running]
    end

    subgraph "Kubernetes Cluster"
        NodeLocalDNS[NodeLocal DNSCache<br/>DaemonSet, 7 nodes<br/>169.254.20.10 + 10.96.0.10]
        CoreDNS[CoreDNS<br/>kube-system<br/>.:53 + viktorbarzin.lan:53]
        KubeDNSUpstream[kube-dns-upstream<br/>ClusterIP, selects CoreDNS pods]

        subgraph "Technitium HA (namespace: technitium)"
            Primary[Primary<br/>technitium]
            Secondary[Secondary<br/>technitium-secondary]
            Tertiary[Tertiary<br/>technitium-tertiary]
        end

        LB_DNS[LoadBalancer<br/>10.0.20.201<br/>ETP=Local]
        ClusterIP[ClusterIP<br/>10.96.0.53<br/>pinned]

        Config[technitium-config Job<br/>on apply, when inputs change]

        subgraph "Automation CronJobs"
            SplitHorizon[split-horizon-sync<br/>every 6h]
            DNSOpt[dns-optimization<br/>every 6h]
            PassSync[password-sync<br/>every 6h]
            Import[phpipam-import<br/>on registry change + daily]
        end
    end

    Internet -->|DNS query| CF
    CF -->|CNAME to tunnel| CFTunnel
    CF -->|"status A (grey-cloud)"| MX2
    MX2 -->|probes public hostnames<br/>edge-unreachable alerts| CF
    LAN -->|DNS query 53 to the Flint 192.168.1.1<br/>AdGuard Home forwards viktorbarzin.lan and .me only| LB_DNS
    pf_kea -->|lease event| pf_ddns
    pf_ddns -->|A + PTR| LB_DNS

    pf_unbound -->|AXFR viktorbarzin.lan| LB_DNS
    pf_unbound -->|public queries DoT :853| CF

    NodeLocalDNS -->|cache miss| KubeDNSUpstream
    KubeDNSUpstream --> CoreDNS
    CoreDNS -->|.viktorbarzin.lan| ClusterIP
    CoreDNS -->|public queries| pf_unbound

    LB_DNS --> Primary
    LB_DNS --> Secondary
    LB_DNS --> Tertiary
    ClusterIP --> Primary
    ClusterIP --> Secondary
    ClusterIP --> Tertiary

    Primary -->|catalog.invalid + NOTIFY, AXFR| Secondary
    Primary -->|catalog.invalid + NOTIFY, AXFR| Tertiary
    Config -->|settings| Primary
    Config -->|settings| Secondary
    Config -->|settings| Tertiary
```

## Components

| Component | Location | Version | Purpose |
|-----------|----------|---------|---------|
| Technitium DNS | K8s namespace `technitium` | 14.3.0 | Primary internal DNS + recursive resolver |
| CoreDNS | K8s `kube-system` | Cluster default | K8s service discovery + forwarding to Technitium |
| NodeLocal DNSCache | K8s `kube-system` (DaemonSet) | `k8s-dns-node-cache:1.23.1` | Per-node DNS cache, transparent interception on 10.96.0.10 + 169.254.20.10. Insulates pods from CoreDNS/Technitium/OPNsense disruption. |
| Cloudflare DNS | SaaS | N/A | Public zone management — 185/200 records (free-plan hard cap; see "Zone record budget") |
| OPNsense Unbound | 10.0.20.1 | OPNsense 26.7.8 (Unbound 1.26.2) | DNS resolver on VLAN 10/VLAN 20/WAN; AXFR-slaves `viktorbarzin.lan` from Technitium and serves it `for-downstream` (see "Zone serial" below); forwards `viktorbarzin.me` to Technitium; DoT upstream to Cloudflare. Declared in `playbooks/files/opnsense/unbound.yml` |
| Kea DHCP-DDNS | 10.0.20.1 | OPNsense 26.7.8 | Automatic DNS registration on DHCP lease. Not running on pfSense since 2026-07-18 and not configured on OPNsense (see "Dynamic updates" below) |
| external-dns | K8s namespace `technitium` | v0.23.0 (chart 1.23.0) | A + TXT ownership records for `*.viktorbarzin.lan` Ingress hosts, over TSIG-signed RFC 2136 (ADR-0033) |
| internal-view-sync | K8s namespace `technitium` | octoDNS 1.22.0 | Writes the whole internal `viktorbarzin.me` zone from the public Cloudflare zone, over TSIG-signed RFC 2136 (ADR-0047; see "Internal view of viktorbarzin.me") |
| phpIPAM | K8s namespace `phpipam` | v1.9.3 | Address inventory; publishes hand-row names, Device registry names and remote-site lease names (ADR-0032, ADR-0059) |

### Terraform Stacks

| Stack | Path | DNS Resources |
|-------|------|---------------|
| Technitium | `stacks/technitium/` | 3 deployments, services, PVCs, the `technitium-config` Job (catalog zone, TSIG keys, update policies, static records; `config.tf`), CronJobs, external-dns Helm release, CoreDNS ConfigMap, ExternalSecrets `technitium-api` (admin login), `technitium-dynamic-updates` (admin login and Kea key) and `technitium-pg-root` |
| NodeLocal DNSCache | `stacks/nodelocal-dns/` | DaemonSet (5 pods), ConfigMap, kube-dns-upstream Service, headless metrics Service |
| Cloudflared | `stacks/cloudflared/` | Cloudflare DNS records (A, AAAA, CNAME, MX, TXT), tunnel config |
| phpIPAM | `stacks/phpipam/` | `phpipam-import` CronJob |
| OPNsense | `stacks/opnsense/` | VM only. The Unbound configuration is `playbooks/files/opnsense/unbound.yml`, applied by `playbooks/opnsense.yml --tags unbound`; see `docs/runbooks/opnsense.md` |

## DNS Resolution Paths

### Zone serial — `viktorbarzin.lan` uses the date scheme, and must keep doing so

OPNsense does **not** forward `.lan` to Technitium. Unbound holds its own AXFR
copy (`auth-zone`, master `10.0.20.201`, `for-downstream: yes`) and answers VLAN
clients from it, refreshing on the zone's SOA refresh (900s). It accepts NOTIFY
from `10.0.20.201` (`allow-notify`) but receives none: the zone's NS record is the
Technitium **pod name**, so nothing points at the firewall.

That makes the serial load-bearing. A refresh only transfers when the master's
serial is **higher** than the cached one — a lower serial reads as "nothing new".
On 2026-08-15 the primary's plain counter had regressed below the copy pfSense
held (`64125` vs `684609`), so Unbound had not re-transferred since 2026-08-04
and **every `.lan` record created after that date was invisible to every LAN
client**, while queries straight to `10.0.20.201` were correct.

Fixed by switching the zone to Technitium's **date-based serial scheme**
(`useSerialDateScheme`), taking the serial to `2026081500`. Keep it there: a plain
counter can regress if the zone is ever recreated, and the failure is silent.

**Symptom to recognise:** an old `.lan` name resolves everywhere, a newly added
one resolves only at `10.0.20.201` and NXDOMAINs elsewhere with a fresh negative
TTL each time — which looks like negative caching and is not. Compare
`dig +short @10.0.20.201 viktorbarzin.lan SOA` with the serial Unbound returns
(`dig +short @10.0.10.1 viktorbarzin.lan SOA`); a lower number upstream is the
signature.

### K8s Pod → Internal Domain (.viktorbarzin.lan)

```
Pod → NodeLocal DNSCache (intercepts on kube-dns:10.96.0.10)
  → cache hit: serve locally (TTL 30s / stale up to 86400s via CoreDNS upstream)
  → cache miss: forward to kube-dns-upstream (selects CoreDNS pods directly)
     → CoreDNS: template matches 2+ labels before .viktorbarzin.lan → NXDOMAIN
     → CoreDNS: forward to Technitium ClusterIP (10.96.0.53)
     → Technitium resolves from viktorbarzin.lan zone
```

The ndots:5 template in CoreDNS short-circuits queries like `www.cloudflare.com.viktorbarzin.lan` (caused by K8s search domain expansion) by returning NXDOMAIN for any query with 2+ labels before `.viktorbarzin.lan`. Only single-label queries (e.g., `idrac.viktorbarzin.lan`) reach Technitium.

### K8s Pod → Public Domain

```
Pod → NodeLocal DNSCache (intercepts on kube-dns:10.96.0.10)
  → cache hit: serve locally
  → cache miss: forward to kube-dns-upstream (selects CoreDNS pods directly)
     → CoreDNS: forward to OPNsense (10.0.20.1), fallback 8.8.8.8, 1.1.1.1
     → OPNsense Unbound:
        - .viktorbarzin.lan → local auth-zone (AXFR-cached from Technitium)
        - public → DoT to Cloudflare (1.1.1.1 / 1.0.0.1 port 853)
```

### LAN Client (192.168.1.x) → Any Domain

```
Client gets DNS=192.168.1.1 (the Flint 4) from DHCP
  → GL's firewall redirects port 53 to AdGuard Home on :3053 (AGH sees the client)
    - ad and tracker names (OISD Big, StevenBlack) → 0.0.0.0
    - <name>.lan, private reverse lookups → dnsmasq 127.0.0.1:53 (leases)
    - viktorbarzin.lan, viktorbarzin.me → Technitium LB 10.0.20.201,
      from source 192.168.1.1 (split horizon: internal addresses)
    - everything else → Quad9 and Cloudflare's malware-blocking resolvers
      over DoH, asked in parallel
    - an upstream silent for 1 s, twice → SERVFAIL (no public fallback)
  AGH down (watchdog) → dnsmasq answers, upstreams 9.9.9.9 and 1.1.1.2
```

**Our names never go to a public resolver.** AGH has no `fallback_dns`, so
while Technitium does not answer, `viktorbarzin.lan` and `viktorbarzin.me`
lookups fail with SERVFAIL, which clients retry within seconds. With public
fallbacks, the root servers answered NXDOMAIN for `viktorbarzin.lan` with a
86400 s negative TTL; AGH and Home Assistant cached it, and Home Assistant
Sofia's REST sensors and the Proxmox host's log shipper stayed broken for up to
an hour after Technitium came back (every Cold start). The public names lose
only the third resolver behind the two DoH upstreams.

**The Flint is the default, not enforced.** DHCP hands out only the Flint,
so every device asks it unless someone sets a resolver by hand. A device with
a hand-set public resolver keeps it: that is a way out while the Flint's DNS
is down, and its lookups skip AGH's lists and get public answers for our
names.

Servers on the LAN take DHCP's resolver too, with no hand-set list. Home Assistant Sofia (`192.168.1.8`) has no nameservers on its interface, no DNS servers of its own and its public DNS fallback off, so its `.me` lookups get the internal addresses. A public resolver in that list sent its tuya-bridge polls through the Cloudflare tunnel whenever Technitium answered slowly.

**Household DNS must not depend on the R730.** On 2026-12-26 the R730 hung at
boot for 5 h. The Flint's dnsmasq asked Technitium first under strict-order,
did not cache (add-subnet), and the unanswered lookups filled all 150 of its
forward slots, so the home had no DNS although the Flint's WAN was up. Since
then the Flint answers every household lookup itself with GL's built-in
AdGuard Home (AGH) 0.107.73, and only homelab names go to Technitium.

How it is set up (all by `scripts/sofia-flint/provision.sh`, which an admin
runs with `homelab router apply sofia`):

- **AGH settings** are `scripts/sofia-flint/sofia-agh.yaml`, installed as
  `/etc/AdGuardHome/config.yaml`. A change in AGH's own web UI is put back on
  the next router apply (a `changed:` line in its summary). No rate
  limit (the default 20 per second per /24 would drop the household, which all
  shares 192.168.1.0/24). The household has no IPv6, so a
  user rule answers AAAA for public names with an empty NOERROR. AAAA for
  `viktorbarzin.lan` and `viktorbarzin.me` goes to Technitium like A, and
  fails with SERVFAIL while it is down, which clients do not cache. AGH's
  `aaaa_disabled` stays off: it also answers our names' AAAA with an empty
  NOERROR, carrying an SOA whose minimum is 86400 s, even while Technitium is
  down. Home Assistant Sofia's resolver (c-ares) cached that for its one-hour
  cap, so its R730, UPS and T4 sensors stayed unavailable for an hour after
  every Cold start.
- **AGH on, "handle client requests"**: provision turns it on through GL's
  RPC, `ubus call gl-session call '{"module":"adguardhome","func":"set_config","params":{"enabled":true,"dns_enabled":true}}'`,
  which is what GL's AdGuard Home page does. GL then redirects TCP and UDP 53
  to the Flint's own addresses on `br-lan` and `br-guest` to :3053 (iptables
  chain `adg_redirect`), moves dnsmasq's upstreams from GL's DNS page
  (`9.9.9.9 1.1.1.2`) to `server_old` and points dnsmasq at AGH
  (`127.0.0.1#3053`). The Flint's own lookups (NTP, No-IP DDNS) use the WAN's
  resolvers from `/tmp/resolv.conf` and do not touch AGH or dnsmasq.
- **Fallback**: AGH's `upstream_timeout` is 1 s, and dnsproxy tries a silent
  plain upstream twice, so a lookup for a Technitium name falls back to the
  public resolvers after about 2 s (measured 2.03 s with Technitium's replies
  dropped). `viktorbarzin.me` then gets public answers, cached for their TTL
  (up to 5 minutes) after Technitium is back; `viktorbarzin.lan` gets
  NXDOMAIN. Public names do not wait on Technitium at all.
- **dnsmasq** keeps the leases (`.lan` names, `local=/lan/`) and the servers
  file `/etc/dnsmasq.servers` (viktorbarzin.lan, 1.168.192.in-addr.arpa and
  10.in-addr.arpa to Technitium) for the lookups AGH hands it and for the time
  AGH is off. strict-order is off and `add-subnet=32` is gone.
- **Watchdog**: `sofia-agh-watchdog` (procd,
  `scripts/sofia-flint/sofia-agh-watchdog.sh`) asks AGH every 10 s for
  `agh-watchdog.invalid`, a rewrite AGH answers itself, so an outage of the
  internet line or of Technitium does not count. After 3 misses it turns AGH
  off with the same RPC (`false`); stopping the service alone would leave the
  redirect pointing at a closed port. dnsmasq then answers the household with
  9.9.9.9 and 1.1.1.2. It writes `/tmp/sofia-agh-failover`, which provision
  respects (it prints a WARNING instead of turning AGH on). Every 2 minutes it
  starts a copy of AGH by hand, without the redirect, and when that copy
  answers it turns AGH on again. It logs `failover: ...` and `failback: ...`
  under the tag `sofia-agh-watchdog`; Loki alert `FlintDnsFailover` fires on
  the first. Tested 2026-12-26 by stopping AGH (`kill -STOP`): 30 s without
  DNS, then dnsmasq answered; failback 2 min later with a 4 s gap while GL
  restarted AGH. A reboot clears the marker, and the next provision run turns
  AGH on again.
- **Flash**: the query log is in RAM only (`querylog.file_enabled: false`,
  5000 lookups, about an hour of household traffic) and the statistics are
  in `/tmp/stats.db`. The filter lists (about 7.5 MB) are on the flash in
  `/etc/AdGuardHome/data/filters` and are rewritten when a list changes, at
  most once a day.
- **Guests** (192.168.11.0/24) get Quad9 directly from DHCP and do not pass
  through AGH: they cannot reach the internal addresses Technitium hands out.
  The Proxmox host and rpi-sofia resolve through the Flint like any household
  device.

**Who asked what**: Technitium sees the Flint (`192.168.1.1`) for every
household lookup it gets; AGH does not pass the client on (no ECS). The
per-device record is AGH's query log, which Deployment `netsec-agh` copies
into ClickHouse `netsec.technitium` every 5 minutes (`instance = 'agh'`, see
"Query Logging"). On the Flint,
`/usr/bin/sofia-agh-querylog ['limit=N&older_than=<RFC 3339>']` prints it as
JSON (AGH's `GET /control/querylog`, newest first; each entry has `time`,
`client`, `client_info.name`, `question.name`, `question.type`, `status`,
`reason`, `upstream`, `elapsedMs`). GL runs AGH with `--glinet`, so the API
takes only GL's session cookie `Admin-Token=<token>`, valid while
`/tmp/gl_token_<token>` holds a Unix time (4 bytes, little-endian) less than
an hour old; the helper writes such a file for one request and deletes it.
From 2026-12-16 to 2026-12-26 dnsmasq passed each device's address to
Technitium as an EDNS Client Subnet /32 (`add-subnet=32`); Technitium still
trusts ECS from `192.168.1.1` (Loop task `password-sync`), but no longer
receives it.

OPNsense still redirects DNS to its WAN address to Technitium: the rdr is `DNS
forward to Technitium (preserve client IP)` in
`playbooks/files/opnsense/nat_port_forwards.yml`, carried over from pfSense. It
has no `public:` list, so the Flint does not forward it, and its WAN address is
`172.31.255.2` since ADR-0049; no home host uses it as a resolver.

**History**: from 2026-04-19 (Workstream D) pfSense Unbound answered
192.168.1.2:53 directly with no rdr, which took the Split Horizon translation
off the LAN path; the pre-Unbound state and that change are in
`docs/runbooks/opnsense-unbound.md`. The rdr was back on pfSense before the
cutover and was ported unchanged.

### Management VLAN (10.0.10.x) → Any Domain

```
Client gets DNS from Kea DHCP → OPNsense (10.0.10.1)
  → OPNsense Unbound:
    - .viktorbarzin.lan → auth-zone (local)
    - .viktorbarzin.me → forwarded to Technitium 10.0.20.201 (domain override)
    - other → DoT to Cloudflare (1.1.1.1 / 1.0.0.1 port 853)
```

### K8s VLAN (10.0.20.x) → Any Domain

```
Client gets DNS from Kea DHCP → OPNsense (10.0.20.1)
  → OPNsense Unbound:
    - .viktorbarzin.lan → auth-zone (local)
    - .viktorbarzin.me → forwarded to Technitium 10.0.20.201 (domain override)
    - other → DoT to Cloudflare (1.1.1.1 / 1.0.0.1 port 853)
```

## Technitium DNS — Internal DNS Server

### Deployment Topology

Three independent Technitium instances, each with its own encrypted block storage PVC (`proxmox-lvm-encrypted`, 2Gi each):

| Instance | Deployment | PVC | Web Service | Role |
|----------|-----------|-----|-------------|------|
| Primary | `technitium` | `technitium-primary-config-encrypted` | `technitium-web:5380` | Authoritative primary, zone edits happen here |
| Secondary | `technitium-secondary` | `technitium-secondary-config-encrypted` | `technitium-secondary-web:5380` | Replica: Secondary Catalog zone `catalog.invalid` |
| Tertiary | `technitium-tertiary` | `technitium-tertiary-config-encrypted` | `technitium-tertiary-web:5380` | Replica: Secondary Catalog zone `catalog.invalid` |

All three pods share the `dns-server=true` label, so the DNS LoadBalancer (10.0.20.201) and ClusterIP (10.96.0.53) route queries to any healthy instance.

### High Availability

- **Pod anti-affinity**: `required` on `kubernetes.io/hostname` — all 3 pods run on different nodes
- **PodDisruptionBudget**: `minAvailable=2` — at least 2 DNS pods survive voluntary disruptions
- **Recreate strategy**: Each deployment uses `Recreate` (RWO block storage)
- **Catalog zone** (since 2026-12-28, RFC 9432): the primary holds the Catalog zone `catalog.invalid`, and every Primary and Forwarder zone is a member. Each replica holds a Secondary Catalog zone of the same name with the `technitium-primary` ClusterIP as its primary. When the catalog changes, the replica creates, retypes or deletes its copies: a Primary zone becomes a Secondary, and a Forwarder zone (e.g. `ntp.org`, which Technitium creates on first start to skip DNSSEC validation for NTP) becomes a SecondaryForwarder. A Forwarder mirrored as a plain Secondary is authoritative with only SOA + FWD records and answers NXDOMAIN for every name under it (infra#169: all of `*.ntp.org` failed on both replicas). Measured on 15.6.2: a new member zone reaches both replicas in about 8 s, a record change in about 10 s, a deleted zone leaves them in about 11 s. The `technitium-zone-sync` CronJob did this every 30 minutes until then.
  - **A new zone replicates only as a member.** Create it with the API's `catalog=catalog.invalid` parameter, or pick the catalog in the web UI. `phpipam-import` creates the reverse zones it needs this way. The `technitium-config` Job also adds every Primary and Forwarder zone it finds on the primary, but it runs only when the stack is applied with changed inputs.
  - **Disabling a member zone on the primary removes it from the replicas**; enabling it brings it back. Deleting it on the primary deletes the replicas' copies.
  - **Never delete a replica's Secondary Catalog zone**: Technitium deletes every zone it created with it. Fix its primary address with zone options instead; the Job does that.
  - A zone a replica held before the catalog, or one made there by hand, is not the catalog's: it keeps answering and following the primary, but it does not leave when the primary deletes it, and the Job prints a `note` line for it. To hand it to the catalog, take the replica out of the LB, delete the zone there and resync `catalog.invalid` on it (`/api/zones/resync`); the copy is back in under a second.
- **NOTIFY** (since 2026-11-14): the Catalog zone has `notify=SpecifiedNameServers` with the ClusterIPs of `technitium-secondary-dns` and `technitium-tertiary-dns`, and member zones use it, so every zone change notifies both replicas. Both replicas have `notifyAllowedNetworks` = the pod network 10.10.0.0/16: a replica checks a NOTIFY's source against the zone's primary address (the `technitium-primary` ClusterIP), and the primary sends from its pod IP. Before 2026-11-14 no NOTIFY reached a replica: `viktorbarzin.me` had `notify=None`, and the other zones notified their NS hosts (the primary pod's first-start name), which resolve to nothing. On 2026-11-14 a CNAME the hourly ingress sync wrote at 03:00 was still NXDOMAIN on both replicas at 03:14 (9 of 9 queries to 10.0.20.201), and appeared at the 03:30 resync.
- **Zone transfers**: the Catalog zone allows them from any address, and member zones on all three instances use that, so OPNsense Unbound's transfer of `viktorbarzin.lan` through 10.0.20.201 works on whichever instance answers. Before 2026-12-28 the tertiary refused it.
- **SOA timers of `viktorbarzin.me`**: refresh 300 s, retry 60 s (were 1 day each), minimum 300 s (was 7200 s), kept by the `technitium-config` Job (`soa` in `config.tf`). The refresh is how often a replica checks the primary when a NOTIFY is lost. The minimum is the negative-cache TTL: a client that looked a name up before its record existed now gets the new record after at most 5 minutes, where OPNsense Unbound held the NXDOMAIN for 1 h (its default cap) and Technitium-direct clients for 2 h. The other zones keep Technitium's defaults (900/300/900).
- **`technitium-config` Job** (`config.tf`, script `files/technitium-config/technitium_config.py`): sets what neither AXFR nor the catalog carries, on all three instances. On the primary: the Catalog zone and its NOTIFY list, catalog membership of every zone, the TSIG keys and update policies ("Dynamic updates" below), the SOA timers and apex NS of `viktorbarzin.me`, the static records and empty reverse zones (`static_records.tf`). On each replica: the Secondary Catalog zone, `notifyAllowedNetworks`, the TSIG keys and the update ACL of the zones Kea writes. It reads before it writes, and runs during an apply only when its inputs change: the script, the declared settings (including the Service ClusterIPs and the live Traefik LB IP), the external-dns key, or the UID of a config volume, so a rebuilt volume is set up in the same apply. A failed run fails the apply. It replaced four CronJobs on 2026-12-28: `technitium-zone-sync` (every 30 minutes), `technitium-static-records`, `technitium-lan-anchor-sync` and `technitium-dynamic-updates` (hourly each), about 100 pods a day. To run it again, see `docs/runbooks/technitium-apply.md`.

### Services

| Service | Type | IP | Selector | Purpose |
|---------|------|-----|----------|---------|
| `technitium-dns` | LoadBalancer | 10.0.20.201 | `dns-server=true` | External LAN access, `externalTrafficPolicy: Local` |
| `technitium-dns-internal` | ClusterIP | 10.96.0.53 (pinned) | `dns-server=true` | CoreDNS forwarding, survives Service recreation |
| `technitium-primary` | ClusterIP | auto | `app=technitium` | Zone transfers (AXFR) + API access to primary only |
| `technitium-web` | ClusterIP | auto | `app=technitium` | Web UI (port 5380) + DoH (port 80) |
| `technitium-secondary-web` | ClusterIP | auto | `app=technitium-secondary` | Secondary API access |
| `technitium-tertiary-web` | ClusterIP | auto | `app=technitium-tertiary` | Tertiary API access |
| `technitium-secondary-dns`, `technitium-tertiary-dns` | ClusterIP | auto | `app=technitium-secondary` / `-tertiary` | Port 53 of one replica: NOTIFY target, and the `technitium-soa` probe |

### Zones

**Primary zones** (managed on primary, replicated to secondary/tertiary):

| Zone | Type | Records | Notes |
|------|------|---------|-------|
| `viktorbarzin.lan` | Primary | 30+ A/CNAME | Internal hosts (idrac, grafana, proxmox, vaultwarden, etc.) |
| `10.0.10.in-addr.arpa` | Primary | PTR | Reverse DNS for management VLAN |
| `20.0.10.in-addr.arpa` | Primary | PTR | Reverse DNS for K8s VLAN |
| `1.168.192.in-addr.arpa` | Primary | PTR | Reverse DNS for the Sofia home LAN, kept by `phpipam-import` since 2026-12-16: one PTR per named phpIPAM row (hand rows and Flint leases), a Device registry name ahead of a lease name and a hand row's ahead of both. Lease names get no A record; registry names do (ADR-0032 as amended by ADR-0059, "Device registry names") |
| `2.3.10.in-addr.arpa` | Primary | PTR | Reverse DNS for VPN |
| `0.168.192.in-addr.arpa` | Primary | PTR | Reverse DNS for Valchedrym site |
| `8.168.192.in-addr.arpa`, `9.168.192.in-addr.arpa` | Primary | PTR | Reverse DNS for the London LAN and guest networks (created and kept by `phpipam-import`, see "London devices"); `0.168.192` and `3.168.192` are kept by it too |
| `3.168.192.in-addr.arpa` | Primary | PTR | Reverse DNS for Mladost 3 site (kept by `phpipam-import` since 2026-10-13, see the row above) |
| `10.in-addr.arpa` | Primary (empty) | — | Answers NXDOMAIN authoritatively for 10/8 addresses no narrower zone covers, also to non-recursive (RD=0) queries, which Technitium's built-in private reverse zone answers REFUSED. The Sofia Flint's dnsmasq re-sends a REFUSED query ~1,500 times. Created and kept by the `technitium-config` Job, `empty_reverse_zones` in `static_records.tf` |
| `emrsn.org` | Primary (stub) | — | Returns NXDOMAIN locally (avoids 27K+ daily corporate query floods) |

**Dynamic updates** (RFC 2136, TSIG required). Two writers, each with its own HMAC-SHA256 key:

| writer | key | sends to | allowed |
|---|---|---|---|
| external-dns | `external-dns` (Terraform `random_id`, `stacks/technitium/modules/technitium/dynamic_updates.tf`, a Residual secret in the stack state; Secret `external-dns-tsig`) | the primary, via ClusterIP `technitium-primary` | A, AAAA, CNAME, TXT under `*.viktorbarzin.lan` |
| internal-view-sync | `internal-view` (Vault `secret/generated/technitium/internal-view-tsig`, `modules/vault/generated_secret`; Secret `internal-view-tsig`) | the primary, at its own pod IP (the task runs in the primary's pod; through ClusterIP `technitium-primary` it would hairpin with the node's address, which the ACL refuses) | ANY in `viktorbarzin.me` |
| Kea DHCP-DDNS | `kea-ddns` (Vault `secret/viktor` `kea_ddns_tsig_secret`) | LB 10.0.20.201, so any instance; a replica checks the signature with its own copy of the key and forwards to the primary | ANY under `*.viktorbarzin.lan` and the three Kea reverse zones |

The update ACL is the firewall addresses (10.0.20.1 and 10.0.10.1; 192.168.1.2 left the list on 2026-12-23, step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`) plus the pod network 10.10.0.0/16 on the primary (external-dns, and replicas forwarding Kea updates), and the firewall addresses on the replicas. Key policies exist on the primary only, since Technitium accepts them on primary zones only. On the replicas only the zones Kea writes get the firewall ACL; `viktorbarzin.me` stays at `update=Deny` there. Zone options and TSIG keys are per-instance settings that neither AXFR nor the catalog copies, and a replica zone the catalog creates starts at `update=Deny`. The `technitium-config` Job therefore sets the full key list and these options on all three instances (declared in `dynamic_updates.tf`); the hourly `technitium-dynamic-updates` CronJob did until 2026-12-28. When that CronJob first ran on 2026-10-14, all three had drifted back to `update=Deny` with no policies, so neither writer could update. Kea itself is also off: pfSense regenerated `kea-dhcp4.conf` on 2026-07-18 without the DDNS settings added by hand on 2026-04-19, and OPNsense's Kea has no DDNS configured (`playbooks/files/opnsense/dhcp.yml` has none, and `kea-dhcp-ddns` was not running on 2026-11-10). Re-enabling it is a separate task; the Technitium side accepts its updates again from 2026-10-14.

### Resolver Settings

| Setting | Value | Rationale |
|---------|-------|-----------|
| Forwarders | Cloudflare DoH (1.1.1.1, 1.0.0.1) | Encrypted upstream DNS |
| Cache max entries | 100K | Ample for homelab |
| Cache min TTL | 60s | Reduces re-queries for short-TTL domains (e.g., headscale: 18s) |
| Cache max TTL | 7 days | Long cache for stable records |
| Serve stale | Enabled (3 days) | Resilience during upstream failures |

### Ad Blocking

Blocking is configured on the primary and copied to the replicas:
- Built-in block lists: **OISD Big List** (~486K domains) and the **StevenBlack hosts list**, answered as NXDOMAIN.
- The **Advanced Blocking** app: an `everyone` group (StevenBlack, `^ads\.`) and a `kids` group for `192.168.10.20` (StevenBlack's social list).
- The **Drop Requests** app: drops `viktorbarzin.lan` questions from outside the private ranges.

Change blocking on the primary (web UI or API). The Loop task `blocking-sync` (`blocking_sync.tf`, every 6h at :20) copies the built-in blocking settings and both app configs to secondary and tertiary, and installs any of those apps a replica is missing. It sends only the blocking keys, so the replicas' forwarders and recursion settings stay their own (today the primary forwards to Cloudflare DoH and the replicas resolve recursively).

**Sofia household**: since 2026-12-26 household lookups do not reach Technitium's lists. AdGuard Home on the Flint blocks with the same two lists, OISD Big (`https://big.oisd.nl/`) and StevenBlack (`https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts`), updated every 24 h, and answers blocked names with `0.0.0.0` (TTL 10 s) instead of NXDOMAIN; the public upstreams (Quad9, Cloudflare 1.1.1.2) also drop malware domains. The `kids` group has no counterpart there: `192.168.10.20` is a London address. See "LAN Client".

Until 2026-11-04 only the primary blocked. `DNS_SERVER_ENABLE_BLOCKING=true` turned blocking on for the replicas, but they had no lists, and the LB sends about 7 in 10 lookups to them (last-hour share measured that day: tertiary 46%, secondary 25%, primary 29%). An ad domain tested against each pod was blocked by the primary and answered by both replicas.

### Query Logging

| Backend | Status | Retention | Purpose |
|---------|--------|-----------|---------|
| MySQL (`technitium` DB) | Disabled | — | Legacy, disabled by the password-sync Loop task |
| PostgreSQL (`technitium` DB on CNPG) | Enabled on all three instances | 1 day (ADR-0062, amended 2026-12-27) | Query log store (`dns_logs`, an UNLOGGED table: no WAL, emptied by a crash or failover), read by Grafana and copied to netsec every 6 hours |

All three instances write to the same `dns_logs` table. Since 2026-12-26 AdGuard Home on the Flint answers the home LAN, so `dns_logs` holds only what reaches Technitium: pods, VLAN 10 and 20, and the `.lan`, `.me` and reverse names AdGuard Home forwards. AdGuard Home's own query log (memory only) is copied every minute into the same ClickHouse table as `instance = 'agh'` by Deployment `netsec-agh` (`docs/architecture/network-security-monitoring.md`, "AdGuard Home query log"). Since 2026-11-11 `netsec-technitium` (`stacks/netsec`, a Loop task in the `netsec-agh` pod since 2026-12-30, a CronJob before) copies `dns_logs` into ClickHouse (every 6 hours since 2026-12-27, every 15 minutes before; a run copies everything since the last one, inside the one day Postgres keeps) `netsec.technitium` (365 days, plus `technitium_hourly` kept forever), which is where to query lookup history beyond one day or together with the other network data (`homelab netsec sql`, `docs/architecture/network-security-monitoring.md`). The `server` column holds each instance's server name, which is the pod name it first started with (`technitium-658c8944b9-lmd52` for the primary); strip the two pod suffixes to get the deployment name.

- **ClickHouse holds the DNS query history; Postgres keeps 1 day** ([ADR-0062](../adr/0062-dns-query-history-lives-in-clickhouse.md); 90 days until 2026-12-26, 14 until 2026-12-27). Lookups older than one day exist only in `netsec.technitium`. A row the copy misses can be filled only while Postgres still has it: `docs/runbooks/network-ids.md`, "Rows the copy missed".
- The primary runs a side-loaded build named **Query Logs (Postgres)** 1.0 (installed from a zip on 2026-04-12). It owns retention: it deletes rows older than `maxLogDays` (1) by timestamp, with one `DELETE` per cleanup run. Its connection string sets no command timeout, so that `DELETE` gets Npgsql's 30 s default. A backlog of many days runs past it, rolls back and starts again on the next run, so before lowering `maxLogDays` delete the extra rows by hand, one day per statement, with a lower and an upper bound on `timestamp`. A statement with only the upper bound walks the index entries of every row already deleted, which stay until vacuum: on 2026-12-26 that took one day's delete from 1 s to 43 s within ten days. Pace the statements on etcd's WAL fsync p99 and the CNPG replica lag: during that trim, the 71 s statement coincided with an etcd p99 of 8 s.
- Secondary and tertiary run the store app **Query Logs (PostgreSQL)** (installed by Loop task `blocking-sync`, configured by `password-sync`) with `maxLogDays=0`. The store app trims by counting old rows and then deleting that many of the lowest `dlid`s, which removes rows inside the window when several instances run it at once, so it does no retention here.
- All three apps run with `maxQueueSize=50000` (set by Loop task `password-sync`). The queue is an in-memory channel of queries not yet inserted, about 3 KB each, so it is sized to fit inside the instances' 1Gi limit: roughly 150 MiB, or two hours of normal traffic through a Postgres outage. When it is full the app drops log rows; DNS answers are unaffected. At the earlier 1,000,000 a 7 s flood of about 150k queries from the Flint grew the primary by 450 MiB and OOMKilled it (2026-12-16).
- Backups: no Postgres backup holds the rows of `dns_logs`. It is UNLOGGED, so it is not in the WAL archive or the base backups, and since 2026-12-28 the nightly `postgresql-backup` dump keeps its definition but not its rows. `netsec.technitium` in ClickHouse is the record.
- Size: 1 day is about 250-360k rows. At 90 days (31.9M rows, 2026-12-26) the table took 18 GB on disk, 13 GB of it in ten indexes, and its nightly dump was 6.7 GB. The files did not shrink after the cut: Postgres reuses the freed space inside the table, and only `VACUUM FULL`, which locks the table, would return it to the volume.

Grafana dashboard (`grafana-technitium-dashboard` ConfigMap) visualizes query logs from the Postgres datasource; since 2026-12-26 that is Technitium's own load, not the household's. It can show at most the one day Postgres keeps; its quick ranges still list 2, 7 and 14 days, which show nothing past that day. A Grafana datasource is auto-provisioned via sidecar.

### Web UI & Ingress

- **Web UI**: `technitium.viktorbarzin.me` (Authentik-protected via `ingress_factory`)
- **DNS-over-HTTPS**: `dns.viktorbarzin.me` (separate ingress, port 80)
- **Homepage widget**: Technitium widget showing totalQueries, totalCached, totalBlocked, totalRecursive

## Split Horizon (Hairpin NAT Fix)

### Problem

The TP-Link AP (dumb AP on 192.168.1.x) does not support hairpin NAT. LAN clients resolving non-proxied `*.viktorbarzin.me` domains get the public IP `176.12.22.76`, but can't reach it because the TP-Link won't route back to the local network.

### Solution

Technitium's **Split Horizon AddressTranslation** app post-processes DNS responses for 192.168.1.0/24 clients, translating the public IP to the internal Traefik LB IP:

```
176.12.22.76 → 10.0.20.203
```

(Was `10.0.20.200` until Traefik's 2026-05-30 move to its dedicated `.203` LB IP.)

**DNS Rebinding Protection** has `viktorbarzin.me` in `privateDomains` to allow the translated private IP without being stripped as a rebinding attack.

### Scope

- **Affected**: Non-proxied domains (ha-sofia, immich, headscale, calibre, vaultwarden, etc.) for 192.168.1.x clients
- **Not affected**: Cloudflare-proxied domains need no translation, because Technitium never returns a public IP for them. The Internal view answers every proxied host, through its `*` wildcard, with Traefik's `10.0.20.203`, so LAN clients reach Traefik directly and skip Cloudflare. Only clients on public resolvers get Cloudflare edge IPs.
- **10.0.x.x clients (k8s nodes, devvm, other VMs)** — handled at the resolver since 2026-06-10: **OPNsense Unbound carries a domain override forwarding the whole `viktorbarzin.me` zone to Technitium** (`10.0.20.201`, `domain_overrides` in `playbooks/files/opnsense/unbound.yml`). Technitium's Internal view answers every app host with the live Traefik LB IP (`internal-view-sync`, ADR-0047; the `apex-dns` blackbox scrape is the drift canary for the apex — a `dns_apex` module asking Technitium for the apex A record every 60s and failing unless the answer is the live LB IP, replacing the `viktorbarzin-apex-probe` CronJob on 2026-08-16). Every client of OPNsense Unbound, all VLANs and k8s nodes included, therefore gets internal answers with **zero per-host configuration** (no `/etc/hosts` pins, no resolved drop-ins; both earlier same-day approaches were removed, nodes are stock). Names not behind Traefik keep distinct records in the zone (e.g. `mail.viktorbarzin.me → 10.0.20.1`, verified working on :993/:25; since 2026-06-10 its :443 also works internally: OPNsense carries an SNI-routed HAProxy frontend on 443 (`internal_https_443` in `playbooks/files/opnsense/haproxy.yml`) that sends hostname traffic to Traefik and bare-IP/no-SNI traffic to the webGUI on :8443; see `docs/runbooks/mailserver-opnsense-haproxy.md`). See `docs/runbooks/opnsense-unbound.md` for the override's history + rollback (written for pfSense; OPNsense operations are in `docs/runbooks/opnsense.md`), and `docs/post-mortems/2026-06-10-tuya-bridge-forgejo-pull-hairpin.md` for the incident that motivated this (kubelet forgejo pulls riding the broken hairpin; the containerd hosts.toml mirror cannot fix it — Traefik 404s bare-IP requests and the registry auth realm is an absolute public URL).
  - **devvm**: also covered by a `~viktorbarzin.me → 10.0.20.201` resolved routing domain (predates the resolver override, provisioned by `setup-devvm.sh`) — redundant-but-harmless belt-and-suspenders.
  - **in-cluster PODS are ordinary internal clients too** (since 2026-06-10 evening): CoreDNS's dedicated `viktorbarzin.me:53` block (in `stacks/technitium`, TF-managed) forwards to the Technitium ClusterIP (`10.96.0.53`, same as the `.lan` block), so pods get the same split-horizon answers as everyone else. This works because on k8s 1.34 **pods CAN reach the ETP=Local Traefik LB IP** — kube-proxy short-circuits in-cluster traffic to LB IPs via the cluster path (verified from pods on three non-Traefik nodes; re-verify after major k8s upgrades — the canary is `TraefikPathDown`, whose blackbox probe goes from a pod to the LB IP 10.0.20.203). forgejo stays pinned to Traefik's **ClusterIP** in the same block so CI pushes survive a Technitium outage. History: the block briefly forwarded to `8.8.8.8/1.1.1.1` (morning of 2026-06-10), which kept pods on public IPs and the broken TP-Link NAT loopback — 27 non-proxied `[External]` uptime-kuma monitors dark (beads code-yh33). In-cluster probes test only the internal path, for every name; edge-path fidelity is the job of a true external vantage. **Since 2026-07-08 that vantage is deployed: gatus on mx2** (Oracle Frankfurt, [ADR-0020](../adr/0020-mx2-outage-failover-and-external-vantage.md)) probes the public hostnames from outside, serves `status.viktorbarzin.me`, and fires edge-unreachable Slack alerts — superseding the earlier ha-london aspiration.
  - **Trade-off**: `viktorbarzin.me` resolution via OPNsense depends on in-cluster Technitium (3 replicas). During a full cluster outage the zone SERVFAILs LAN-wide — acceptable, the services behind it are down anyway; node bootstrap images pull via the IP-addressed `10.0.20.10` mirrors, so cold-start self-unwinds.
  - **Residual nondeterminism**: nodes keep `94.140.14.14` as a secondary resolver (netplan/qm `--nameserver`). If systemd-resolved fails over to it during an OPNsense DNS blip, `.me` answers are public again until it switches back — a rare, self-healing window, accepted.

Config is synced to all 3 Technitium instances by Loop task `split-horizon-sync` (every 6h).

### Internal view of viktorbarzin.me

The internal `viktorbarzin.me` zone on Technitium is the **Internal view** (`GLOSSARY.md`). It is derived from the public Cloudflare zone, the **Public view**, by one writer: the Loop task `internal-view-sync` (`stacks/technitium/modules/technitium/internal_view.tf`, [ADR-0047](../adr/0047-internal-view-is-derived-from-public-view.md)). Each run, octoDNS reads the Public view with a read-only token, the processor `files/internal-view/internal_view.py` maps the addresses, and octoDNS writes the difference to the primary over RFC 2136 with the TSIG key `internal-view`. It deletes every record the Public view does not explain, so hand edits are reverted.

| Public record | Internal answer |
|---|---|
| Proxied CNAME to the cluster tunnel (the apex's target; includes the apex and `*`), or A to the WAN IP `var.public_ip` | A to the live Traefik LB IP |
| AAAA to Traefik's IPv6 VIP `var.public_ipv6` | none (the LAN path is IPv4; LAN-only allowlists refuse the global IPv6 source) |
| Proxied CNAME to another tunnel (`fleet-ha1`), or a host of a Worker route whose script is not `outage-failover` (`mta-sts`). A route with no script is a bypass and does not count | its public A answer, resolved through 1.1.1.1 |
| Anything else: TXT, MX, NS, DKIM CNAMEs, `*.pages.dev` CNAMEs, A to other addresses | copied, TTL included |

**Overrides** (`local.internal_view_overrides`) give a name another internal address: `git` 10.0.20.200 (Forgejo SSH), `mail` 10.0.20.1 (OPNsense SNI routing), `turn` 10.0.20.205, `rustdesk` 10.0.20.209, `vlmcs` 10.0.20.202, and `public` for `vpn` and `xray-reality` (non-web ports on the WAN, which OPNsense reflects).

Consequences:

- **Superset rule kept.** The mail-auth records (SPF, MX, `_dmarc`, DKIM) are copied, so the mailserver sees the same policy as the internet. Before 2026-06-10 the zone lacked them, and rspamd quarantined inbound `@viktorbarzin.me` mail.
- **Unknown names** resolve to Traefik on both views, through the wildcard, and get its 404.
- **Private names** belong in `viktorbarzin.lan`.
- **Timing**: hourly at :20, and `scripts/tg` asks for a run after an apply that changed a Cloudflare record or Worker route, or the task's own resources (`scripts/tg-after-apply` reads the apply's output and touches `/tmp/internal-view-sync.requested` in the Loop container; an apply that changed no record asks nothing). Loop task `internal-view-sync-requested` starts the run once no apply has asked for 120 s, so a CI run that applies many stacks starts one run. A run that fails, for example on `connection refused` while the primary's DNS server restarts, retries every 30s for up to 15 min before it fails. octoDNS refuses a plan that changes more than 30% of the zone; that refusal is not retried. Operations: `docs/runbooks/internal-view-sync.md`.

## NodeLocal DNSCache## NodeLocal DNSCache

A DaemonSet in `kube-system` (`node-local-dns`, image `registry.k8s.io/dns/k8s-dns-node-cache:1.23.1`) runs on every node including the control plane. Each pod uses `hostNetwork: true` + `NET_ADMIN` and installs iptables NOTRACK rules so it transparently serves DNS on both:

- **169.254.20.10** — the canonical link-local IP from the upstream docs
- **10.96.0.10** — the `kube-dns` ClusterIP, so existing pods (which already use this as their nameserver) hit the on-node cache with no kubelet change

Cache misses go to a separate `kube-dns-upstream` ClusterIP service (not `kube-dns`, to avoid looping back to ourselves) that selects the CoreDNS pods directly via `k8s-app=kube-dns`.

Priority class is `system-node-critical`; tolerations are permissive (`operator: Exists`) so the DaemonSet runs on tainted master and other reserved nodes. Kyverno `dns_config` drift is suppressed via `ignore_changes` on the DaemonSet.

**Caching**: `cluster.local:53` caches 9984 success / 9984 denial entries with 30s/5s TTLs. Other zones cache 30s. If CoreDNS is killed, nodes keep answering cached names — verified on 2026-04-19 by deleting all three CoreDNS pods and running `dig @169.254.20.10 idrac.viktorbarzin.lan` + `dig @169.254.20.10 github.com` from a pod (both returned answers).

**Kubelet clusterDNS**: **Unchanged** — still `10.96.0.10`. NodeLocal DNSCache co-listens on that IP so traffic interception is transparent; switching kubelet to `169.254.20.10` would require a rolling reconfigure of every node and provides no additional cache benefit over transparent mode.

**Query log for the network IDS**: the `.:53` block (names outside the cluster) logs every query with the `log` plugin and a `netsec-dns` marker. Alloy sends those lines to the netsec Vector, and from there to `netsec.dns_queries` in ClickHouse; they are kept out of Loki. See `docs/architecture/network-security-monitoring.md`, phase 4.

**Metrics**: A headless Service `node-local-dns` (ClusterIP `None`) exposes each pod on port `9253` for Prometheus scraping (annotated `prometheus.io/scrape=true`).

## CoreDNS Configuration

CoreDNS is managed via Terraform in `stacks/technitium/modules/technitium/` — the Corefile ConfigMap lives in `main.tf`, and replicas, anti-affinity and the PDB are in `coredns.tf` (a `null_resource` that runs `kubectl patch` against the kubeadm-managed Deployment).

```
.:53 {
  errors / health / ready
  kubernetes cluster.local in-addr.arpa ip6.arpa  # K8s service discovery
  prometheus :9153                                  # Metrics
  forward . 10.0.20.1 8.8.8.8 1.1.1.1 {
      policy sequential                             # try upstreams in order
      health_check 5s                               # mark unhealthy in 5s
      max_fails 2
  }
  cache {
    success 10000 300 6
    denial 10000 300 60
    serve_stale 86400s                        # resilience during upstream outage
  }
  loop / reload / loadbalance
}

viktorbarzin.lan:53 {
  template: .*\..*\.viktorbarzin\.lan\.$ → NXDOMAIN  # ndots:5 junk filter
  forward . 10.96.0.53 {                             # Technitium ClusterIP
    health_check 5s
    max_fails 2
  }
  cache (success 10000 300, denial 10000 300, serve_stale 86400s)
}
```

**Scaling**: 3 replicas, `required` anti-affinity on `kubernetes.io/hostname` (spread across 3 distinct nodes). PodDisruptionBudget `coredns` with `minAvailable=2`. kubeadm's default is `preferred` anti-affinity, and under it the scheduler put all 3 pods on k8s-master.

How the placement stays in place:

| Path | When it runs | What it does |
|---|---|---|
| `coredns.tf` `null_resource.coredns_scale_and_affinity` | Every plan reads the live Deployment. A replica count other than 3, a missing required term, or a leftover `preferred` term makes the next apply run it. | One JSON patch sets `spec.replicas` and the whole `spec.template.spec.affinity`. Then it waits for `rollout status` and checks for 3 pods on 3 nodes. Any failure stops the apply. |
| k8s-version-upgrade postflight (`coredns-sync.py`) | After each Kubernetes upgrade, after the image sync | Re-applies the rule from the `kube-system/coredns-affinity` ConfigMap, with DNS checks and rollback (`docs/runbooks/k8s-version-upgrade.md`). |

The rule has one source: `local.coredns_affinity` in `coredns.tf`, which also writes the `coredns-affinity` ConfigMap. After a repair, the patch writes the annotation `infra.viktorbarzin.me/coredns-placement-repaired` on the Deployment. The next plan reads that annotation, so it shows no change. A drift therefore shows in the nightly drift detection, and one apply clears it.

**Kyverno ndots injection**: A Kyverno policy injects `ndots:2` on all pods cluster-wide to reduce search domain expansion noise. The template regex is a second layer of defense for any queries that still get expanded.

**Failover behaviour**: With `policy sequential` on the root forward block, CoreDNS tries OPNsense first; if `health_check 5s` detects OPNsense as down, it fails over to 8.8.8.8 then 1.1.1.1 within ~5s rather than timing out per-query. Combined with `serve_stale`, pods keep resolving cached names for up to 24h even with full upstream failure.

## Cloudflare DNS — External Domains

All public domains are under the `viktorbarzin.me` zone. DNS records are **auto-created per service** via the `ingress_factory` module's `dns_type` parameter. A small number of records (Helm-managed ingresses, special cases) remain centrally managed in `config.tfvars`.

### How DNS Records Are Created

```
stacks/<service>/main.tf
  module "ingress" {
    source   = ingress_factory
    dns_type = "proxied"    # ← auto-creates Cloudflare DNS record
  }
```

- **`dns_type = "proxied"`**: Creates CNAME → `{tunnel_id}.cfargotunnel.com` (Cloudflare CDN)
- **`dns_type = "non-proxied"`**: Creates A → public IP + AAAA → IPv6
- **`dns_type = "none"`** (default): No DNS record

The Cloudflare tunnel uses a **wildcard rule** (`*.viktorbarzin.me → Traefik`) — no per-hostname tunnel config needed. Traefik handles host-based routing via K8s Ingress resources.

### Record Types

Counts are exact as of the 2026-07-08 record cleanup (zone total **185**):

| Type | Records | Target | Example |
|------|---------|--------|---------|
| Proxied CNAME (tunnel) | 99 | `{tunnel_id}.cfargotunnel.com` | blog (apex), hackmd, homepage, ntfy |
| Non-proxied A | 30 (live, 2026-09-04) | `176.12.22.76` (public IP) | mail, headscale, immich |
| Non-proxied AAAA | 26 (live, 2026-09-04) | IPv6 (HE tunnel) | Same set as non-proxied A (minus the IPv4-only names: turn, vpn, xray-reality, vlmcs) |
| Internal-IP A (`dns_type = "internal"`) | 2 | `10.0.20.203` (internal Traefik LB) | highlights-immich kiosks — publicly resolvable, routable only from home/WG/VPN |
| MX | 2 | `mail.viktorbarzin.me` (pri 1), `mx2.viktorbarzin.me` (pri 20, ADR-0019) | Inbound email + offsite store-and-forward backup |
| TXT (SPF) | 1 | `v=spf1 include:spf.brevo.com ~all` | Email authentication (Brevo relay) |
| TXT (DKIM) | 4 | RSA keys (`mail2026b`, `mail` and `mail2026` until 2026-12-13, `cf2024-1`) | Email signing; `cf2024-1` belongs to Cloudflare Email Routing and is not in Terraform (Brevo selectors are the 2 CNAMEs below) |
| CNAME (DKIM, Brevo) | 2 | `b{1,2}.viktorbarzin-me.dkim.brevo.com` | brevo1/brevo2 selector delegation |
| TXT (DMARC) | 1 | `v=DMARC1; p=quarantine; pct=100` | Email policy |
| TXT (MTA-STS) | 1 | `v=STSv1; id=20261031` | MTA-STS policy pointer; the policy itself is served by the `mta-sts` Worker on `mta-sts.viktorbarzin.me` (`mta_sts.tf`) |
| TXT (Brevo verification) | 1 | `brevo-code:…` | Relay domain verification |
| A (keyserver) | 1 | `130.162.165.220` (Oracle VPS) | PGP keyserver |
| A (mx2) | 1 | `92.5.132.215` (Oracle VM, reserved IP) | Backup MX + external vantage (ADR-0019/0020) |
| CNAME (CF Pages) | 2 | `<project>.pages.dev` (Cloudflare Pages) | bridge, stem95su — Valia sites (ADR-0018), managed by `stacks/valia-sites` |
| A (status) | 1 | `92.5.132.215` (mx2, grey-cloud) | Status page served from mx2 (ADR-0020) — moved from proxied CNAME 2026-07-08 so it resolves + serves through a homelab **and** tunnel outage |
| CNAME (test-failover) | 1 | all-zeros tunnel UUID (proxied) | Permanent synthetic always-530 host — end-to-end verification of the failover Worker (ADR-0020); see the drill in `runbooks/backup-mx.md` |

### Zone record budget (free-plan 200 cap)

The free plan hard-caps the zone at **200 records** (error 81045 on overflow — first hit 2026-07-04). Standing at **185/200** after the 2026-07-08 cleanup, which deleted 13 verified-dead records (crowdsec/finance/redis from the legacy tfvars list; orphaned deemix, lidarr, soulseek, rybbit-api, wrongmove-api, registry ×2; 2 stale `_acme-challenge` tokens). Cleanup method that works: dump the zone via API (keep the dump as a restore backup), cross-reference every name against live cluster Ingresses/IngressRoutes, then probe — dead names serve the Traefik 404 catch-all, which answers **HTTP 200 with a "404 Not Found" body** on HEAD/plain requests, so don't trust status codes alone. Remember each new `dns_type = "non-proxied"` service costs 2 records (A+AAAA). When the cap bites again: next cleanup → wildcard-record migration → paid plan.

### Proxied vs Non-Proxied

- **Proxied (orange cloud)**: Traffic routes through Cloudflare CDN → Cloudflared tunnel → Traefik. Benefits: DDoS protection, caching, no public IP exposure.
- **Non-proxied (grey cloud)**: DNS resolves directly to public IP. Required for services needing direct connections (mail, VPN, WebSocket-heavy apps).
- **Outage behaviour (ADR-0020, since 2026-07-08; Saved pages since 2026-12-21, spec 004)**: during a homelab outage, proxied hosts no longer show Cloudflare's raw 530/1033. The `outage-failover` Worker runs on a route per public ingress host plus the apex, generated from the live Ingresses and IngressRoutes; made-up names and Cloud `p-*` hosts have no route. For browser GET/HEAD HTML requests it serves the **Saved page** of the URL on a failed fetch, 530, 521-523 or 502-504. With no copy, 530 and 521-523 get the site's **Outage page**, rendered from the shared `modules/error_page` template (spec 009) and named from the ingress homepage annotations. A served **Saved page** starts with a bar saying when the copy was stored. A 502-504 without the `X-Homelab-Origin` header that Traefik adds to every answer never reached the cluster and also gets the outage page; Cloudflare strips that header when it replaces an origin's 502 or 504 with its own page, so in practice only a cluster 503 passes through, and during a **Maintenance window** that gets the outage page too. Heavy sync, API and asset paths have routes with no script and are never touched. Grey-cloud hosts still time out. Automatic DNS flip to mx2 was rejected (see the ADR). Their story is MX pri 20 for mail + status-page visibility.

### Which names stay grey, and why (2026-09-04, code-6m20)

ADR-0026 observed that most direct A/AAAA names were direct for reasons about
authentication rather than about Cloudflare, and left the follow-up untracked.
This is that pass. Every name whose A record pointed at the WAN IP on
2026-09-04 was classified against one question: does Cloudflare's proxy break
this specific service? Forward-auth breaking a native client is a Traefik
concern and does not answer it, because a proxied name gains no auth.

Measured on the live zone that day: 35 names carried an A record to
`176.12.22.76`, 31 of them with a matching AAAA, for 66 of the zone's 95
records. Five names moved to `dns_type = "proxied"` and gave up their explicit
records, leaving **30 names / 56 records**. That remaining set is the scope of
the DDNS updater tracked as `code-dvla`, since a proxied name creates no record
and needs no update when the WAN IP moves (ADR-0021).

Moved to proxied: `health`, `health-api`, `k8s-portal`, `novelapp`,
`plotting-book`. Each is a small text or JSON web app with no large bodies, no
long-held requests and no non-browser client that Cloudflare's bot management
would challenge.

| name | why it stays direct | basis |
|---|---|---|
| `turn` | STUN/TURN on UDP 3478. The proxy carries HTTP(S) on its published port list only. | protocol |
| `vpn` | The site-to-site WireGuard hub on UDP 51821 (the roaming server on 51820 retired 2026-12-15). | protocol |
| `xray-reality` | REALITY on TCP 7443; the transport depends on the client completing TLS against the origin. | protocol |
| `vlmcs` | KMS activation on TCP 1688, NAT'd to the vlmcsd MetalLB IP (`stacks/kms`). | protocol |
| `mail` | MX target for the zone at priority 1, plus SMTP, IMAP and submission. Proxying would point inbound mail at Cloudflare addresses. | protocol |
| `immich` | 413 at 104,857,600 bytes, measured in ADR-0026. Also the CDN large-file terms (memory #8163). | measured |
| `forgejo` | A fresh full push of `infra.git` is 183 MB (ADR-0026). | measured |
| `files` | Synology NAS transfers routinely exceed the edge body cap. | body size |
| `send` | End-to-end encrypted file drop; large files are the feature. | body size |
| `stremio` | infra#80 chose the direct path to stay outside the CDN video terms; CrowdSec nftables covers the origin. | recorded decision |
| `poison` | The trap exists to be scraped. Cloudflare bot management in front would defeat it. | recorded decision |
| `traefik` | The dashboard is wanted most when the tunnel is the thing that broke. Same reasoning as `status` in ADR-0020. | recovery path |
| `ci` | Woodpecker is how a fix gets deployed, including a fix to the tunnel. | recovery path |
| `audiobookshelf`, `audiblez`, `ebook2audiobook`, `f1`, `music-assistant`, `music-emo`, `music-viktor` | Audio and video delivery. The same CDN terms question already answered for `immich` and `stremio` applies, and the conversion jobs behind `audiblez` and `ebook2audiobook` also hold a request open for minutes. | CDN terms |
| `ha-london`, `ha-sofia`, `headscale`, `qbittorrent`, `soulseek` | Long-held or streaming HTTP: Home Assistant websockets, the Tailscale map long-poll, torrent and P2P transfers. Cloudflare's 100 s first-byte timeout has not been measured against any of them. | open question |
| `kms`, `webhook` | The clients are not browsers: PowerShell `iwr \| iex` for the activator scripts, third-party webhook POSTs for the handler. Cloudflare bot management could challenge either. | open question |

The last two groups are open questions rather than settled constraints. Each
can be answered by measuring one host, and any that clears moves out of the
DDNS scope.

### Zone Settings

- **HTTP/3 (QUIC)**: Enabled globally via `cloudflare_zone_setting.http3` in `stacks/cloudflared` (it was `cloudflare_zone_settings_override` until the provider moved to v5 on 2026-10-16)

## DHCP → DNS Auto-Registration

Devices get automatic DNS registration without manual intervention. See [networking.md § IPAM & DNS Auto-Registration](networking.md#ipam--dns-auto-registration) for the full data flow diagram.

Summary:
1. **Kea DHCP** on OPNsense assigns IP (9 reservations across 3 subnets, `playbooks/files/opnsense/dhcp.yml`). DHCP option 6 (DNS servers) is pushed with two IPs per internal subnet: internal resolver + AdGuard public fallback (`94.140.14.14`) — clients survive an internal DNS outage.
2. **Kea DDNS** sends **TSIG-signed** RFC 2136 dynamic update to Technitium (A + PTR records) — immediate. Key `kea-ddns` (HMAC-SHA256); Technitium enforces both source-IP ACL and TSIG signature on `viktorbarzin.lan` + reverse zones. Off since 2026-07-18 on pfSense and not configured on OPNsense (see "Dynamic updates" above), so DHCP names currently reach DNS through phpipam-import only.
3. **phpipam-import** (ADR-0032; started by the Device registry when a name or an address changes, and daily by its CronJob) records every address in phpIPAM from Kea, OPNsense ARP (after a ping sweep of the home LAN), the Sofia Flint 4 (read for phpIPAM; its lease names are not published), the site routers, Kubernetes, WireGuard and Headscale. Names flow into phpIPAM from DHCP and DNS; it publishes to Technitium only the Device registry's names ("Device registry names" below), the OpenWrt sites' lease names (below) and the names on hand rows (rows whose description does not start with `-- `), marking the records it owns outside the site ranges with the record comment `phpipam`. It never overwrites a record it does not own. `phpipam-pfsense-import`, `phpipam-remote-import` and `phpipam-dns-sync` were replaced by it on 2026-10-13.

### London devices

Every device that takes a lease from the London Flint (LAN 192.168.8.0/24, guest 192.168.9.0/24) is named `<name>.viktorbarzin.lan`, and resolves the same way from London, Sofia, the devvm and pods. Since 2026-10-13.

One public name answers differently in London: the Flint answers `ha-london.viktorbarzin.me` with the Pi, 192.168.8.103, and no IPv6 address, so London devices skip the round trip through Sofia (`docs/architecture/london-site.md`, "Home Assistant on the London LAN").

```mermaid
flowchart LR
  D[London device] -->|DHCP| F[Flint dnsmasq<br/>leases + curated names]
  F -->|each run, SSH via OPNsense| I[phpipam-import<br/>files/phpipam_import.py]
  I -->|one row per MAC| P[(phpIPAM<br/>London LAN / London Guest)]
  I -->|A + PTR, changes only| T[Technitium primary<br/>viktorbarzin.lan]
  T -->|AXFR| R[secondaries, OPNsense Unbound]
  LC[London client] -->|"*.viktorbarzin.lan"| F
  F -->|forwarded over the tunnel| T
```

- **Names.** A hand row's name wins, then a Device registry name ("Device registry names" below), published as the registry holds it. A device the registry has not named gets a curated name: a Flint static lease (`uci` dhcp `host`) with a `name`, keyed by MAC; site-agent writes London's from the registry (`docs/architecture/london-site.md`, "Device names and Site reservations"); until 2026-11-22 `provision.sh` declared them with `ensure_host`. Otherwise the hostname the device announces, lowercased to `[a-z0-9-]`. Such a lease name that already exists outside London (any record type, including Sofia's Kea DDNS names, registry names and the Ingress records external-dns writes) gets `-london`; a name several London devices announce gets each one's last four MAC hex digits (`kp115-3011`). A device that announces no name stays unnamed until it is given a curated one.
- **Ownership.** `phpipam-import` is the only writer of A records that point into London (and, by the same rules, into Valchedrym `192.168.0.0/24` and Mladost 3 `192.168.3.0/24`, with `-valchedrym` and `-mladost3` as the site suffixes for lease names). It writes only what differs, and deletes London A records that no current device or hand-made row claims, so a renamed or moved device does not leave its old name behind. Rows it creates in phpIPAM carry a description starting with `-- ` (`-- dhcp london --`, `-- reservation london --`, `-- arp london --`); hand-made rows (`ha-london`, `rpi-london`, `openwrt-london`) are read as fixed names and never changed. A departed device keeps its row and name for 24 hours.
- **London clients.** The Flint forwards `viktorbarzin.lan`, `1.168.192.in-addr.arpa` and `10.in-addr.arpa` to `10.0.20.201` over the tunnel (from `/etc/dnsmasq.servers`), so London clients see the same answers Sofia does. Every other name goes to AdGuard public DNS over TLS (`docs/architecture/london-site.md`, "DNS upstream"). Bare names and `<name>.lan` are still answered by the Flint from its own leases, including while the tunnel is down. GL's firewall drops dnsmasq's TCP fallback (`tcp_dns_leak_drop`), so a forwarded answer larger than 1232 bytes fails; A lookups are far below that.
- **Code and tests.** `stacks/phpipam/files/phpipam_import.py` and `fetch_sources.sh`, tests in `test_phpipam_import.py` next to them (`cd stacks/phpipam/files && python3 -m unittest test_phpipam_import`). `DRY_RUN=1` prints every write instead of making it. Before the rows, each run asserts the layout: sections, locations, VLANs, each subnet's `custom_registry_kind` field (`Net.registry_kind`) and the read-only API app `wifi` (`networking.md`, phpIPAM).
- **Before 2026-10-13** the remote import ran hourly with a MariaDB client that could not log in to MySQL 8.4 and discarded the error, so it had written nothing since 2026-04-10; London names were three hand-made records plus three in `technitium-static-records`. `phpipam-pfsense-import` (Sofia) uses the same client and has the same failure; Kea DDNS keeps Sofia's names in DNS independently of it.

### Device registry names

The Device registry (the wifi app, `stacks/wifi`, ADR-0059) holds one name per **Known device**, whatever MACs it uses (`GLOSSARY.md`, "Device identity across sites"). `<name>.viktorbarzin.lan` points at the device's address at the site where it was last seen, at London and at Sofia alike. The importer publishes the name as the registry holds it and adds no site suffix; a name a person chose may name a site, such as `projector-london` (`name.no-site-suffix`, `name.resolves-last-seen`).

- **Source.** Each `phpipam-import` run reads `GET http://wifi.wifi.svc.cluster.local:3000/api/registry/names` with its own bearer token (env `REGISTRY_TOKEN`, from Vault `secret/wifi` `registry_token_phpipam`, which the app accepts on that path only). The answer is TSV, `name site ip macs`, one row per named device at its last-seen site; a device with no current address there is left out. Only pods in the `phpipam` and `claude-sessions` namespaces reach the path: the `wifi` NetworkPolicy admits them on port 3000, and nginx on 10.0.20.215 and the Traefik ingress answer 403 for `/api/registry/` (`consumer.cluster-only`).
- **Publishing.** Each name is written once per run, as an A record and a PTR, in the same pass as the other names: London addresses through the London rules above, Sofia home LAN addresses (192.168.1.0/24) as A records marked `phpipam` beside the hand-row names, with the PTR in `1.168.192.in-addr.arpa`. The device's MACs get the registry name only at that site and no name at any other. Registry names are claimed before lease names, so no lease takes one. A name with an address in no tracked range, or on the tailnet, is skipped with a `WARN` line.
- **Precedence.** A hand row with the same name keeps it, and the run logs `WARN registry name ... is a hand row's`. A name another writer holds elsewhere in the zone is not written (`WARN name ... is held elsewhere in DNS`); the registry refuses a name on its reserved list when it is set (`name.unique`), but in phase 1 it does not yet ask Technitium, so a clash with another writer's record shows up here first. A registry name that moves between sites is not a clash with its own old `phpipam` records.
- **When the registry cannot be read**, the run marks the source `registry` failed, and every DNS pass, A or PTR, only adds missing records: it changes and deletes none, so the registry's names stay as they were. The run exits non-zero (`CronJobFailingRepeatedly`). Without `REGISTRY_URL` or `REGISTRY_TOKEN` it skips the registry and runs as before.
- **Latency.** A rename or a move reaches DNS within minutes, and resolvers that cached the old answer follow within the 300 s TTL (`outcome.name-follows-in-1h`). The registry starts a run 30 s after a change to a name, a MAC, a sighting or a reservation (wifi `inventory.import-on-change`, contracts/consumers.md "phpIPAM import trigger"): it copies the CronJob's job template into a Job `phpipam-import-registry-<suffix>` through the Role `phpipam-import-trigger` (`stacks/phpipam`), and waits while another run is going. The script's MySQL lock (`RUN_LOCK`) keeps two runs from writing at once. The CronJob's own daily run covers the sources the registry does not see. A failing trigger raises `DeviceRegistryPhpipamTriggerFailing`.
- **Valchedrym and Mladost 3** follow in phase 2, when their routers report to the registry; until then their names come from their routers' leases with the site suffixes.

## Automation: the technitium Loop and CronJobs

The technitium namespace's periodic tasks are one **Loop** (ADR-0069, `docs/agents/loops.md`): supercronic in the `loop` container of the primary's pod (`stacks/technitium/modules/technitium/loop.tf`, image job-runtime). Each task reaches all three instances over their web Services. `LoopTaskFailing` and `LoopDown` watch it. Run a task now: `kubectl -n technitium exec deploy/technitium -c loop -- sh -c 'LOOP_TASK=<task> sh /scripts/run.sh'`; its past output: `kubectl -n technitium logs deploy/technitium -c loop | grep 'LOOP_TASK=<task> '`.

| Loop task | Schedule | Purpose |
|---------|----------|---------|
| `internal-view-sync` | `20 * * * *` | Internal view of viktorbarzin.me from the Public view (see "Internal view of viktorbarzin.me") |
| `internal-view-sync-requested` | every minute | Runs internal-view-sync 120 s after the last `scripts/tg` apply that asked for it |
| `password-sync` | `0 */6 * * *` | Vault-rotated PG password → Technitium config, configure PG logging on all three instances; keeps `dns_logs` UNLOGGED |
| `password-sync-on-rotation` | every minute | Runs password-sync when the mounted `technitium-db-creds` password differs from the one last pushed (the Tuesday rotation, and once at pod start) |
| `blocking-sync` | `20 */6 * * *` | Copy the primary's block lists, Advanced Blocking and Drop Requests configs to the replicas; install the replicas' query-log app |
| `dns-anomaly-monitor` | `25 * * * *` | Last-hour dashboard stats summed over all three instances → Pushgateway |
| `split-horizon-sync` | `15 */6 * * *` | Split Horizon + DNS Rebinding Protection on all 3 instances |
| `dns-optimization` | `30 */6 * * *` | Min cache TTL 60s, emrsn.org stub zone |

| CronJob | Schedule | Namespace | Purpose |
|---------|----------|-----------|---------|
| `phpipam-import` | `41 4 * * *`, and on Device registry change | phpipam | Address inventory (ADR-0032): every source → phpIPAM; Device registry names, site lease names and hand-row names → Technitium A + PTR; other Sofia home LAN row names → PTR only. Also keeps each subnet's `custom_registry_kind` and the read-only API app `wifi` that the Device registry reads the networks with (`docs/architecture/networking.md`, phpIPAM). Alerts: `CronJobFailingRepeatedly` for failing runs, `PhpipamImportStale` after 90 min without a run starting |

### Password Rotation Flow

Vault's database engine rotates the Technitium **PostgreSQL** password every 7 days
(static role `pg-technitium`). The flow:

```
Vault DB engine rotates password
  → db-rotation-watcher force-syncs the ExternalSecret within seconds
    (else its refreshInterval=15m poll) from static-creds/pg-technitium
  → K8s Secret technitium-db-creds updated; the kubelet updates the file
    mounted in the loop container within about a minute
  → Loop task password-sync-on-rotation (every minute) sees a new password and
    runs password-sync (also every 6h on its own):
    1. Logs into Technitium API
    2. Uninstalls MySQL + SQLite query-log plugins (migrated to PG)
    3. Checks PG plugin is loaded (warns if missing)
    4. Configures PG query logging: the primary's app with 1-day retention,
       the replicas' app with retention off (see Query Logging)
    5. Sets maxLogFileDays=7 on all three instances (see below)
```

> **The ExternalSecret MUST track `pg-technitium`, not `mysql-technitium`.**
> Until 2026-08-05 it read `static-creds/mysql-technitium` — a leftover from when
> query logging went to MySQL — while step 4 injected that value into the
> **PostgreSQL** connection string. A MySQL role's password can never authenticate
> to Postgres, so every query-log flush threw `Npgsql 28P01` and the exception
> traces accumulated in `/etc/dns/logs/` until the 5Gi primary config PVC was full.
> Technitium's `LogManager` opens the day's log file *before* it binds `:53`, so
> a full config PVC is a hard startup failure that no restart can clear: the DNS
> primary crashlooped for 27.6h (2026-08-04 02:00 → 08-05 UTC). DNS kept serving
> throughout via secondary + tertiary.
>
> Three guards now exist: the corrected Vault role, `maxLogFileDays=7` (was the
> 365-day default), and a 10Gi autoresize ceiling (was 5Gi, already exhausted).

### PostgreSQL Query-Log Database

The `technitium` database is created idempotently by the `technitium-pg-db-init`
Job (`CREATE DATABASE technitium OWNER technitium`). The **role** is created and
rotated by Vault, but the **database** was never created until 2026-08-05 — so
query logging was silently dead (no rows, and a broken Grafana
`technitium-postgres` datasource) even when the password was right. The role has
`rolcreatedb=false`, so the Job bootstraps with the CNPG root credential from
Vault. The app's connection string carries no `Database=`, so Npgsql defaults to
the username `technitium` — which is why the missing database and the wrong
password produced the same-looking auth-path failure.

## Monitoring

| Metric Source | Dashboard | Alerts |
|---------------|-----------|--------|
| Technitium query logs (PostgreSQL) | Grafana `technitium-dns.json` | — |
| CoreDNS Prometheus metrics (:9153) | Grafana CoreDNS dashboard | `CoreDNSErrors`, `CoreDNSForwardFailureRate`, `CoreDNSOnOneNode` (Ready pods on fewer than 2 nodes) |
| Technitium DNS pod availability | — | `TechnitiumDNSDown` |
| blackbox SOA probe, job `technitium-soa` (each instance x `viktorbarzin.me`, `viktorbarzin.lan`) | — | `TechnitiumReplicaSerialBehind` (a replica's serial differs from the primary's for 10 min), `TechnitiumSOAProbeFailed` |
| external-dns metrics (`app_kubernetes_io_instance` = `external-dns`) | — | `ExternalDNSLan*` |
| `internal-view-sync` Loop task (Pushgateway) | — | `InternalViewSyncStale`, `InternalViewSyncRefused` |
| `dns-anomaly-monitor` Loop task (Pushgateway) | Grafana Network Traffic | `DNSQueryRateDropped`, `DNSHighErrorRate`, `DNSAnomalyMonitorDown`, `DNSAnomalyMonitorStale` |
| `blocking-sync` Loop task (Pushgateway) | — | `TechnitiumBlockingSyncFailed`, `TechnitiumBlockingSyncStale` |
| `dns-digest` CronJob (monitoring ns, daily 08:00 London) | Slack #alerts, only when there is something to report | `DNSDigestStale`, `DNSDigestBlind` |
| gatus on mx2 (ADR-0020) | Public hostnames probed from outside, `status.viktorbarzin.me` | Slack edge-unreachable alerts |

The `technitium-config` Job pushes no metrics: it runs inside a Terraform apply, and a failed run fails that apply. A replica that lost its catalog copy of `viktorbarzin.me` or `viktorbarzin.lan` shows up in the SOA probe alerts above.

### DNS volume alerts

`dns-anomaly-monitor` (`stacks/technitium/modules/technitium/anomaly_monitor.tf`) logs in to each instance, reads `/api/dashboard/stats/get?type=LastHour`, and PUTs the sums to the Pushgateway as `dns_anomaly_total_queries`, `_server_failure`, `_nx_domain`, `_blocked` and `_no_error`, plus `dns_anomaly_up` (1 when every instance answered), `dns_anomaly_instances_up` and `dns_anomaly_check_timestamp`. The volume gauges are pushed only when all three instances answered, so a partial read cannot look like a traffic drop.

- Since 2026-12-26 these gauges are Technitium's own load (pods, VLAN 10 and 20, AdGuard Home's forwards), about 60% of the earlier volume; household DNS volume is watched by `NetsecAghStale`.
- `DNSQueryRateDropped`: under 10% of the median of the last 24 hours (a median, so the end of a flood does not read as a drop and a long outage keeps firing). `DNSHighErrorRate`: more than 100 SERVFAIL in the last hour that are also more than 2% of its queries (one client looking up dead domains reaches 100 at about 0.5%; real outages ran at 4.4% or more).
- `DNSAnomalyMonitorDown` / `DNSAnomalyMonitorStale`: the monitor cannot read every instance, or has not reported for 3h (it runs hourly).

History. Until 2026-11-04 the monitor ran in the monitoring namespace and called `/api/stats/get` (a path Technitium 15.x no longer serves) with an empty token. jq turned the `invalid-token` reply into zeros, so it reported 0 queries for at least 180 days and none of its alerts could fire. The 2x spike rule and the 50% drop rule were removed rather than revived (Viktor): replayed over the 7 days before, they would have fired in 13 half-hour windows, none of them an outage. The top-domains "DGA" heuristic was dropped too; `dns-digest` checks every name against a threat feed instead.

### Daily DNS digest

`dns-digest` (`stacks/monitoring/modules/monitoring/dns_digest.py`, tests `dns_digest_test.py`) checks the last 24 h of lookups at both sites against HaGeZi's Threat Intelligence Feeds list (about 1.8M malware, phishing and C2 domains; an entry covers its subdomains), read from HaGeZi's GitLab mirror (`gitlab.com/hagezi/mirror`, `dns-blocklists/wildcard/tif-onlydomains.txt`) since the GitHub repo went away; a 404 on the feed fails the run. Sofia's lookups come from ClickHouse `netsec.technitium` over HTTP as the read-only `netsec_alerts` user, London's from the Flint's dnsmasq log in Loki (`docs/architecture/london-site.md`). That table holds Technitium's log and, since 2026-12-26, the household's lookups from AdGuard Home on the Flint (`instance = 'agh'`, under each device's own address); the household's `.lan` and `.me` lookups that AdGuard Home forwards to Technitium appear there under `192.168.1.1`, because AdGuard Home passes no client subnet. Sofia's window is the 24 full hours that ended an hour before the run, because the copies into netsec lag by up to 15 minutes; consecutive runs cover consecutive windows. From 2026-12-16 to 2026-12-26 Technitium logged every household lookup under the device's own address (an EDNS Client Subnet /32); between 2026-12-15 and 2026-12-16 they were all listed under `192.168.1.1`. The VLAN hosts keep their own addresses. A Sofia address becomes a name through reverse DNS. `phpipam-import` keeps a PTR for every named phpIPAM row in `192.168.1.0/24`, leases included, so a device is listed by address only when it announced no usable name and has no hand row. The post lists threat-feed matches per site and device with whether the lookup was blocked, London DNS errors that point at a real problem, GL content-protection blocks, and hours in which a query log recorded nothing (per Sofia instance, `agh` included from 2026-12-26 11:00 UTC through `SOFIA_INSTANCES` `agh@<start>`, and for London). It posts nothing on a quiet day. Each successful run PUTs `dns_digest_last_success`, `dns_digest_names_checked{site}` (`London`, `Sofia`, and `Sofia household` for the AdGuard Home rows alone), `dns_digest_feed_entries` and `dns_digest_threat_matches`; `DNSDigestStale` (no success in 26h) and `DNSDigestBlind` (a site checked no names, or the feed is nearly empty) fire when it stops working.

Replayed before rollout over London's 30 days (19,933 names) and Sofia's 90 days (25,849 names), the feed matched two names, both from Sofia, both real and both already blocked: `cdn.polyfill.io` (the compromised polyfill CDN, 20 lookups from the devvm on 2026-09-23, a browser session) and `pahtef.tech` (malvertising on a news site, 2026-11-01).

Run by hand with `DRY_RUN=1` (prints the post and the metrics instead of sending them). From the devvm, port-forward `svc/clickhouse` in `claude-sessions` and `svc/loki` in `monitoring`, and set `CH_URL`, `LOKI_URL` and `CH_PASSWORD` (Secret `dns-digest-clickhouse` in `monitoring`).

## Troubleshooting

### DNS Not Resolving Internal Domains

1. Check NodeLocal DNSCache pods first — pod queries go through these: `kubectl -n kube-system get pod -l k8s-app=node-local-dns -o wide`
2. Check Technitium pods: `kubectl get pod -n technitium`
3. Check all 3 are healthy: `kubectl get pod -n technitium -l dns-server=true`
4. Test via NodeLocal DNSCache from a pod: `kubectl exec -it <pod> -- dig @169.254.20.10 idrac.viktorbarzin.lan`
5. Bypass NodeLocal DNSCache (test CoreDNS directly): `kubectl exec -it <pod> -- dig @<kube-dns-upstream-ClusterIP> idrac.viktorbarzin.lan` (`kubectl get svc -n kube-system kube-dns-upstream`)
6. Check CoreDNS logs: `kubectl logs -n kube-system -l k8s-app=kube-dns`
7. Verify ClusterIP service: `kubectl get svc -n technitium technitium-dns-internal`

### A New Pod Fails Its First Lookup

A short job that fails with `Could not resolve host`, `Temporary failure in name resolution` or ClickHouse `DNS_ERROR` in its first seconds, and then succeeds on its next run, is most often a pod whose network was not programmed yet, not a DNS fault. Check two things:

1. The node cache saw no failure: `coredns_dns_responses_total{k8s_app="node-local-dns", rcode="SERVFAIL"}` did not rise on the pod's node at that minute.
2. Felix programmed the pod after the failure: in Loki, `{namespace="calico-system"} |= "<pod name>"` shows `Reporting combined status` with `status="up"` later than the error line.

Since 2026-12-08 the Calico CNI holds a new pod's containers until Felix has programmed the pod, for at most 30 s ([networking.md](networking.md), "New pods wait until Calico has programmed their network"). A failure of this kind now means that Felix took longer than 30 s. The CNI log on the node then has `Unblocking pod creation`.

### LAN Clients Can't Resolve

Household clients ask the Flint (`192.168.1.1`), where AdGuard Home answers (see "LAN Client"). Start there:

- `ssh root@192.168.1.1 'uci show adguardhome; ls /tmp/sofia-agh-failover; logread -e sofia-agh-watchdog | tail -4'`: `enabled` and `dns_enabled` are `1` when AGH serves. A marker file means the watchdog turned AGH off and dnsmasq answers; the log says when, and the watchdog turns AGH on again once it answers
- `ssh root@192.168.1.1 'dig +short @127.0.0.1 -p 3053 agh-watchdog.invalid; dig +short @127.0.0.1 -p 3053 idrac.viktorbarzin.lan; dig +short @127.0.0.1 -p 3053 doubleclick.net'` must print `127.0.0.1`, `192.168.1.4` and `0.0.0.0`. A `.lan` failure alone is Technitium (the section above); everything failing is AGH (`logread -e AdGuardHome`)
- What one device asked: `ssh root@192.168.1.1 sofia-agh-querylog 'limit=1000' | jq '.data[] | select(.client=="192.168.1.x")'`
- dnsmasq's public upstreams, used while AGH is off: `uci get dhcp.@dnsmasq[0].server_old` (AGH on) or `.server` (AGH off) must read `9.9.9.9 1.1.1.2` (GL's DNS page, mode Manual). A general upstream on the R730 takes the household's internet down with it whenever AGH is off (2026-12-26); `provision.sh` warns about it
- `ssh root@192.168.1.1 'dig +short @127.0.0.1 idrac.viktorbarzin.lan'` (dnsmasq) must print `192.168.1.4`; NXDOMAIN in 0 ms means the `/viktorbarzin.lan/` line is missing and GL's `local=/lan/` answered

Clients behind OPNsense that query its addresses reach Unbound, or Technitium through the rdr on its WAN address; for those check the rdr and Unbound on OPNsense:

1. Verify the rdr: `ssh root@10.0.10.1 "pfctl -s nat | grep 'port = domain'"`, expect `rdr on vtnet0 ... -> 10.0.20.201 port 53` for TCP and UDP
2. Verify OPNsense Unbound is running: `ssh root@10.0.10.1 "sockstat -l -4 -p 53 | grep unbound"`, expect listeners on `172.31.255.2:53`, `10.0.10.1:53`, `10.0.20.1:53`, `127.0.0.1:53`
3. Verify the auth-zone is loaded: `ssh root@10.0.10.1 "unbound-control -c /var/unbound/unbound.conf list_auth_zones"`, expect `viktorbarzin.lan. serial N`
4. Test from a VLAN: `dig @10.0.10.1 idrac.viktorbarzin.lan` (should return with `aa` flag)
5. Test Unbound's public upstream: `dig @10.0.10.1 example.com +dnssec` (should have `ad` flag, DoT via Cloudflare working)
6. If auth-zone can't AXFR: check Technitium `viktorbarzin.lan` zone options → `zoneTransferNetworkACL` contains `10.0.20.1` and `10.0.10.1`
7. See `docs/runbooks/opnsense.md` for OPNsense operations; `docs/runbooks/opnsense-unbound.md` has the pfSense-era Unbound history

### Hairpin NAT Not Working (LAN → *.viktorbarzin.me Fails)

**Since 2026-06-10 this is largely solved at the resolver**: OPNsense Unbound
carries a domain override forwarding the entire `viktorbarzin.me` zone to
Technitium, so any client that queries the firewall gets the internal Traefik
answer. Household clients get it too: AdGuard Home on the Flint sends
`viktorbarzin.me` to Technitium (see "LAN Client"); while Technitium is down
they get public answers and reach non-proxied hosts through the Flint's port
forwards. If hairpin still fails for a client, first check which resolver it
actually uses: a client with its own static or encrypted DNS bypasses
Technitium. Options for those:

(Historical context: 2026-04-19 Workstream D made Unbound answer LAN
queries directly, which had removed the Technitium Split Horizon
post-processing from the LAN path until the 2026-06-10 domain override
restored internal answers at the zone level.)

1. **Switch service to proxied Cloudflare** (preferred) — set `dns_type = "proxied"` in the `ingress_factory` module call; DNS now resolves to Cloudflare edge, hairpin-independent.
2. **Add a host override on OPNsense Unbound**: an entry in `host_overrides` in `playbooks/files/opnsense/unbound.yml` for `<service>.viktorbarzin.me → 10.0.20.203` (Traefik LB IP), applied with `playbooks/opnsense.yml --tags unbound`. This is equivalent to what Split Horizon does, applied at the resolver.
3. **Technitium Split Horizon** already applies to clients whose queries reach Technitium, which includes every household client through the Flint; the earlier rdr removal and its rollback are in `docs/runbooks/opnsense-unbound.md`.

K8s-side Split Horizon is still configured and applies when `*.viktorbarzin.me` queries DO reach Technitium (e.g., from pods that query via CoreDNS → Technitium forwarding for `.viktorbarzin.me` via OPNsense). Verify Technitium split-horizon app:

1. Verify Split Horizon app is installed on all instances
2. Check the last runs: `kubectl -n technitium logs deploy/technitium -c loop | grep 'LOOP_TASK=split-horizon-sync '`
3. Run it now: `kubectl -n technitium exec deploy/technitium -c loop -- sh -c 'LOOP_TASK=split-horizon-sync sh /scripts/run.sh'`
4. Test: `dig @10.0.20.201 immich.viktorbarzin.me` — should return 10.0.20.203 for 192.168.1.x source

### Zone Not Replicating to Secondary/Tertiary

`TechnitiumReplicaSerialBehind` fires when a replica's SOA serial differs from the primary's for 10 minutes. With NOTIFY working a replica follows in seconds.

0. Compare serials: `dig +short @10.0.20.201 viktorbarzin.me SOA` several times (the LB picks an instance), or the `probe_dns_serial{job="technitium-soa"}` series in Prometheus. Query each instance's API, not the LB: `kubectl -n technitium port-forward svc/technitium-<secondary|tertiary>-web 5380`.
1. On the replica, the zone must be a member of `catalog.invalid` (zone list, Catalog column) and `catalog.invalid` must be a Secondary Catalog zone with the `technitium-primary` ClusterIP as primary. A zone missing there means the primary does not list it: check its Catalog option on the primary.
2. NOTIFY: the primary's `catalog.invalid` has Notify = Specified Name Servers with the two `technitium-*-dns` ClusterIPs, and the replica has `notifyAllowedNetworks` 10.10.0.0/16 (Settings, Zone Transfer). A replica log line "refused a NOTIFY request since the request IP address was not recognized" means that setting is missing.
3. Read the last `technitium-config` Job log (`kubectl -n technitium logs -l app=technitium-config`): a `FAILED` line names the step. Run it again as in `docs/runbooks/technitium-apply.md`.
4. To catch one zone up at once, resync it on the replica (`/api/zones/resync?zone=<zone>`). Never delete the replica's `catalog.invalid` zone: that deletes every zone it holds.

### High NXDOMAIN Rate in Logs

Common causes:
- **ndots:5 expansion**: Pods query `host.search.domain.viktorbarzin.lan` — mitigated by CoreDNS template + Kyverno ndots:2
- **Corporate domains (emrsn.org)**: 27K+ daily queries — mitigated by stub zone returning NXDOMAIN locally
- **Ad blocking**: Expected for blocked domains

### Adding a New DNS Record

For internal `.viktorbarzin.lan` records:
0. A service behind Traefik needs nothing: give its Ingress a `*.viktorbarzin.lan` host (`root_domain = "viktorbarzin.lan"` on `ingress_factory`) and external-dns writes the A record on the primary within seconds, and deletes it when the Ingress goes away. The replicas follow in seconds by NOTIFY; OPNsense's Unbound copy follows on its SOA refresh, up to 15 minutes. Hosts on a Traefik IngressRoute with no Ingress object are not covered; declare those in `static_lan_a_records` (`stacks/technitium/modules/technitium/static_records.tf`), which the `technitium-config` Job writes during the apply.
1. In the phpIPAM web UI (`phpipam.viktorbarzin.me`), set the hostname on the address and give it a description that does not start with `-- ` (that makes it a hand row, which the importer never changes)
2. The next `phpipam-import` run publishes it to Technitium, unless the name already points elsewhere (it logs a warning and leaves it). phpIPAM edits start no run, so that is the daily 04:41 run or the next one the Device registry starts; to publish now, start one: `kubectl -n phpipam create job phpipam-import-manual-$(date +%s) --from=cronjob/phpipam-import`
3. A London or Sofia device is better named in the Device registry (`devices.viktorbarzin.me`: the device's owner on its own page, or Viktor on `/admin`), which names it at whichever site it was last seen; a Valchedrym or Mladost 3 device with a static lease on its site router
4. Or add directly in Technitium web UI (`technitium.viktorbarzin.me`), or declaratively in `static_lan_a_records` (`static_records.tf`, `.lan` only)

### Cloud App hosts

A Cloud App host `<name>.viktorbarzin.me` is an Ingress in a `p-*` namespace. It has no DNS record of its own: publicly it rides the Cloudflare wildcard, and internally the Internal view's copy of that wildcard answers it with Traefik, so a new App resolves on the LAN at once.

For external `.viktorbarzin.me` records:
1. Add `dns_type = "proxied"` (or `"non-proxied"`) to the `ingress_factory` module call in the service stack
2. Run `scripts/tg apply` on the service stack — DNS record is auto-created
3. For non-standard records (MX, TXT), add a `cloudflare_dns_record` resource in `stacks/cloudflared/modules/cloudflared/cloudflare.tf`
4. For a Valia site (off-infra Cloudflare Pages), add the entry to `local.sites` in `stacks/valia-sites/main.tf` (`docs/runbooks/valia-sites.md`)
5. Never add a `viktorbarzin.me` record in Technitium: `internal-view-sync` copies the public record to the LAN within an hour, or about 3 minutes after the `scripts/tg apply` that changed it. A name whose LAN address must differ is an Override in `stacks/technitium/modules/technitium/internal_view.tf`

## Incident History

- **2026-04-14 (SEV1)**: NFS `fsid=0` caused Technitium primary data loss on restart. Fixed by migrating all 3 instances to `proxmox-lvm-encrypted`, adding zone-sync CronJob (30min AXFR). See [post-mortem](../post-mortems/2026-04-14-nfs-fsid0-dns-vault-outage.md).
- **2026-04-19 (hardening, not outage)**: Workstream D — pfSense Unbound replaces dnsmasq as the pfSense DNS service. Unbound AXFR-slaves `viktorbarzin.lan` from Technitium so LAN-side resolution survives a full K8s outage. WAN NAT rdr `192.168.1.2:53 → 10.0.20.201` removed (Unbound listens on WAN directly). DoT upstream via Cloudflare. See `docs/runbooks/opnsense-unbound.md` and bd `code-k0d`.
- **2026-04-19 (hardening, not outage)**: Workstream E — Kea DHCP now pushes TWO DNS IPs (internal + AdGuard public fallback `94.140.14.14`) via option 6 to the internal subnets (10.0.10/24, 10.0.20/24); 192.168.1/24 was already dual-IP (served by TP-Link). Kea DHCP-DDNS now TSIG-signs its RFC 2136 updates (key `kea-ddns`, HMAC-SHA256) and the Technitium zones require both source-IP ACL AND TSIG signature. See `docs/runbooks/opnsense-unbound.md` § "Kea DHCP-DDNS TSIG" and bd `code-o6j`.

## Related

- [Networking Architecture](networking.md) — VLAN topology, IPAM auto-registration, ingress flow, MetalLB
- [Mailserver Architecture](mailserver.md) — DNS records for email (MX, SPF, DKIM, DMARC)
- [Security Architecture](security.md) — Kyverno ndots policy
- [Monitoring Architecture](monitoring.md) — CoreDNS metrics, outside-in monitoring
- Runbook: `docs/runbooks/add-dns-record.md` (referenced but not yet created)

### git over SSH (2026-09-06)

`git.viktorbarzin.me` is an A-only, non-proxied record for git traffic, added so
`forgejo.viktorbarzin.me` can move behind Cloudflare without breaking git.
Cloudflare caps request bodies at 100 MB on our plan and a full push of
`infra.git` is 183 MB; SSH does not pass through Cloudflare, so neither that cap
nor the 100 s first-byte timeout applies to git.

Both halves are needed, and the internal one is easy to miss:

| view | answer | set where |
|---|---|---|
| public | 176.12.22.76 | `cloudflare_dns_record.git`, `stacks/forgejo/main.tf` |
| internal | 10.0.20.200 | the `git` Override of `internal-view-sync`, `stacks/technitium/modules/technitium/internal_view.tf` |

Without the Override the Address rule would answer Traefik's address on the
LAN, which does not carry port 22. Path
from outside: `git.viktorbarzin.me` -> 176.12.22.76 -> home router (the Flint) forward
forward 22 -> 172.31.255.2:22 (OPNsense's transit address, ADR-0049) -> OPNsense rdr -> `k8s_shared_lb`
(10.0.20.200:22) -> `forgejo-ssh` Service -> forgejo pod :2222.

Forgejo's built-in SSH server is public-key only, so there is no password to
brute force.

**Woodpecker is unaffected by the Cloudflare move.** It talks to
`https://forgejo.viktorbarzin.me`, which resolves to the in-cluster service
address 10.111.111.95 from every pod, so its API calls and clones never reach
Cloudflare. Verified from the `woodpecker` namespace on 2026-09-06.
