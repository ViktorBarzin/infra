# Networking Architecture

Last updated: 2026-12-31 (Calico runs without BGP). Previously 2026-12-16 (Sites and their address ranges, ADR-0050), 2026-12-08 (new pods wait up to 30 s for Calico to program their network) and 2026-11-10 (OPNsense replaced pfSense as the edge firewall)

## Overview

The homelab network is built on three isolated segments behind OPNsense (management VLAN 10, Kubernetes VLAN 20, and the physically-legged dCCTV camera segment of ADR-0017), with OPNsense providing gateway services, Technitium for internal DNS, and Cloudflare for external DNS. Traefik is the Kubernetes ingress controller with a middleware chain of anti-AI bot-blocking, Authentik forward-auth, rate limiting, and retry. CrowdSec IP-reputation enforcement is **out-of-band** (not a Traefik hop): banned IPs are dropped in-kernel via nftables on direct hosts and blocked at the Cloudflare edge on proxied hosts (see `docs/architecture/security.md`). Public traffic arrives two ways: proxied hostnames through the Cloudflared tunnel, and non-proxied hostnames (A 176.12.22.76 / AAAA `2001:470:5a7f:20::203`) directly: IPv4 via the home router's and OPNsense's port forwards on 80/443 to Traefik, IPv6 natively through the HE tunnel to Traefik's dual-stack VIP (see IPv6 Ingress). The same direct path carries SSH on 443 to the bastion (see below).

### Edge firewall: OPNsense since 2026-11-10

OPNsense 26.7.8 is the edge firewall since 2026-11-10 (ADR-0038). It runs as Proxmox VM 100 on the addresses and MACs pfSense had, so no address changed at the cutover. pfSense VM 101, the old rollback, was destroyed on 2026-12-15 (ADR-0038 amendment). The VM is declared in `stacks/opnsense`, the configuration in `playbooks/files/opnsense/` (applied by `playbooks/opnsense.yml`); operations and the cutover steps are in `docs/runbooks/opnsense.md`.

### The Sofia network as a drawing

`https://infra.viktorbarzin.me/network` (Infra's Network view, signed-in Infra Users: Viktor and emo) draws the Sofia Site in 2D, from live data read once a day, or at once when a member presses Read now (at most once a minute across all members; a source whose login was refused waits for its daily retry): every Device, Cable and Wi-Fi link with ports; the switch chips, Bridges and VLANs; both routers with their subnets, routes and NAT; 13 Traffic paths animated along the real Cables; and every address in one table. It reads phpIPAM, the home router, OPNsense and Proxmox with read-only accounts (`.claude/reference/service-catalog.md`, row infra-map). phpIPAM's own drawing stays at `phpipam.viktorbarzin.me/topology/`.

## Sites and their address ranges

Every Site has its own ranges, and traffic between Sites is routed over WireGuard with no NAT, so each device sees the other side's real address (ADR-0050). A new Site or subnet takes the next free `192.168.N.0/24` and goes into this table and phpIPAM (`stacks/phpipam/files/phpipam_import.py`, one section per Site) before it is used; `test_phpipam_import.py` checks that the two agree.

| Site | IPv4 ranges | IPv6 ranges | Tunnel address |
|---|---|---|---|
| Sofia | `192.168.1.0/24` home LAN, `192.168.11.0/24` guest Wi-Fi, `192.168.12.0/24` IoT (reserved), `172.31.255.0/30` transit link, `172.31.255.4/30` backup-WAN link (home router `.5`, rpi-sofia `.6`, VLAN 40), `10.0.10.0/24` VLAN 10, `10.0.20.0/24` VLAN 20, `10.0.30.0/24` VLAN 30, `10.3.2.0/24` WireGuard tunnels, `172.31.254.0/24` break-glass WireGuard on the home router, `10.77.1.0/24` Vermont complex alias, `10.10.0.0/16` Kubernetes pods, `10.96.0.0/12` Kubernetes services | `2001:470:5a7f::/48` HE routed (`2001:470:5a7f:1::/64` held for the link home router to OPNsense, used only as `::1` and `::2` `/128`s on the two routers, no /64 on the home LAN, `2001:470:5a7f:20::/64` VLAN 20), `2001:470:6e:43d::/64` HE tunnel, `2001:470:6f:43d::/64` VLAN 10, `fdfe:e989:d3ce:1::/64` home LAN ULA (Matter), `fd62:f088:7d06:100::/56` Kubernetes pods, `fd62:f088:7d06:96::/112` Kubernetes services | `10.3.2.1`, the OPNsense hub |
| London | `192.168.8.0/24` LAN, `192.168.9.0/24` guest, `192.168.10.0/24` IoT (set up on the Flint, not in use) | `2a01:4b00:ab23:1200::/56` native, delegated by Hyperoptic; `2001:470:5a7f:8::/64` from Sofia's HE /48, carried by the site tunnel (OPNsense `::1` on `wg0`, dell-worker's Calico address `::20`, no RA on the London LAN) | `10.3.2.6` |
| Valchedrym | `192.168.0.0/24` LAN | none | `10.3.2.5` |
| Mladost 3 | `192.168.3.0/24` LAN | none | `10.3.2.7` |
| mx2 | `10.99.0.0/24` Oracle VCN | not tracked | `10.3.2.10` |
| none (roaming) | `100.64.0.0/10` Headscale tailnet | not tracked | none |

phpIPAM holds the Kubernetes pod and service ranges as ranges only, with no row per pod or service. Besides what the Sources report, it holds a few declared host rows (`STATIC_HOSTS` in the importer): the break-glass phone peer, mx2's VCN address, and the IPv6 gateway and tunnel addresses. The nodes' and VIPs' IPv6 addresses come from the Kubernetes API with their IPv4 ones.

`192.168.2.0/24` is the next free range. Two NATs stay because they hide no Site from another: tailnet traffic leaves OPNsense as `10.3.2.1` (tailscaled forwards in user space), and the Vermont complex keeps its NETMAP to `10.77.1.0/24` on rpi-sofia (ADR-0035). Spoke-to-spoke traffic transits Sofia only where both spokes route the other's range.

## Architecture Diagram

```mermaid
graph TB
    Internet[Internet]
    CF[Cloudflare DNS<br/>~50 domains]
    CFD[Cloudflared Tunnel<br/>3 replicas]
    Traefik[Traefik Ingress<br/>3 replicas + PDB]

    subgraph "Middleware Chain"
        AntiAI[Anti-AI bot-block<br/>fail-open]
        Auth[Authentik Forward-Auth<br/>3 replicas + PDB]
        RL[Rate Limiter<br/>429 response]
        Retry[Retry<br/>2 attempts, 100ms]
    end

    CSdrop[CrowdSec drop<br/>nftables / CF edge<br/>out-of-band, pre-Traefik]

    subgraph "Proxmox Host (bond0 = eno1 + eno2)"
        vmbr0[vmbr0 Bridge<br/>192.168.1.127/24]
        vmbr1[vmbr1 Internal<br/>VLAN-aware]

        subgraph "dCCTV - 10.0.30.0/24<br/>ADR-0017"
            Camera[vermont-garage<br/>10.0.30.70]
        end

        subgraph "VLAN 10 - Management<br/>10.0.10.0/24"
            OPNsenseMgmt[OPNsense<br/>10.0.10.1]
            DevVM[DevVM<br/>10.0.10.10]
            Registry[Registry VM<br/>10.0.20.10]
        end

        subgraph "VLAN 20 - Kubernetes<br/>10.0.20.0/24"
            OPNsense[OPNsense<br/>10.0.20.1<br/>Gateway/NAT/DHCP]
            Tech[Technitium DNS<br/>10.0.20.201 LB / 10.96.0.53 ClusterIP<br/>viktorbarzin.lan]
            MLB[MetalLB Pool<br/>10.0.20.200-10.0.20.220]

            subgraph "K8s Nodes"
                Master[k8s-master]
                Node1[k8s-node1]
                Node2[k8s-node2]
                Node3[k8s-node3]
                Node4[k8s-node4]
            end
        end
    end

    Service[Service]
    Pod[Pod]

    Internet -->|DNS query| CF
    CF -->|CNAME to tunnel| CFD
    CFD --> Traefik
    CSdrop -.->|banned IPs dropped before Traefik| Traefik
    Traefik --> AntiAI
    AntiAI --> Auth
    Auth --> RL
    RL --> Retry
    Retry --> Service
    Service --> Pod

    vmbr0 -.physical link.- bond0[bond0 active-backup<br/>eno1 → Flint LAN6<br/>eno2 → TL-SG105PE P5]
    vmbr0 --> vmbr1
    vmbr1 -.VLAN 10.- OPNsenseMgmt
    vmbr1 -.VLAN 10.- DevVM
    vmbr1 -.VLAN 20.- OPNsense
    vmbr1 -.VLAN 20.- Tech
    vmbr1 -.VLAN 20.- Master
    vmbr1 -.VLAN 20.- Node1
    Camera -.P4 → P1 → Flint LAN7 → LAN6 → eno1, or P5 → eno2, tag 30.- vmbr0
    vmbr0 -."OPNsense net3 = dCCTV 10.0.30.1 (vmbr0 tag 30)".- OPNsense
```

## Components

| Component | Version/Type | Location | Purpose |
|-----------|-------------|----------|---------|
| OPNsense | 26.7.8, Proxmox VM 100 | 10.0.20.1 | Gateway, NAT, firewall, Kea DHCP for VLANs 10/20/30, Unbound, HAProxy, Suricata IDS, WireGuard hub, Tailscale subnet router |
| phpIPAM | v1.9.3 | phpipam.viktorbarzin.me | Address inventory (ADR-0032): every address, its MAC, name, port or SSID and owner |
| vmbr0 | Linux bridge | 192.168.1.127/24 | Bridge on bond0, uplink to LAN |
| bond0 | Linux bond (active-backup) | eno1 + eno2 | eno1 primary (Flint LAN6), eno2 backup (TL-SG105PE P5); ARP monitoring, see "R730 uplink" below |
| vmbr1 | Linux bridge (VLAN-aware) | Internal | VLAN trunk for VM isolation |
| Technitium DNS | Container | 10.0.20.201 (LB) / 10.96.0.53 (ClusterIP) | Internal DNS (viktorbarzin.lan) + full recursive resolver |
| Cloudflare DNS | SaaS | External | ~50 public domains under viktorbarzin.me |
| Cloudflared | Container | K8s (3 replicas) | Tunnel ingress, replaces port forwarding |
| Traefik | Helm chart | K8s (3 replicas + PDB) | Ingress controller, HTTP/3 enabled |
| CrowdSec | Helm chart | K8s (LAPI: 3 replicas) | IP reputation. Out-of-band enforcement: `cs-firewall-bouncer` DaemonSet (in-kernel nftables drop, direct hosts) + Cloudflare edge WAF rule (proxied hosts). Fail-open |
| Authentik | Helm chart | K8s (3 replicas + PDB) | SSO, forward-auth middleware |
| MetalLB | v0.15.3 Helm chart | K8s | LoadBalancer IPs (10.0.20.200-10.0.20.220); most services share 10.0.20.200, six hold dedicated IPs with `externalTrafficPolicy: Local` (see the LB table below) |
| Registry Cache | Container | 10.0.20.10 | Pull-through for docker.io:5000, ghcr.io:5010 |

## WAN Bandwidth (measured 2026-08-09)

| Direction | Measured |
|---|---|
| Download | **201 Mbps** |
| Upload | **118.55 Mbps** |
| Ping | 48 ms |

Measured with `speedtest-cli` from the devvm. Recorded here because its absence
caused real wasted work: an Immich edge cache was designed in August 2026 around
an uplink figure of ~30 Mbps that had been *inferred from peak observed egress*
rather than measured. Peak demand is not a ceiling — a service that never needed
more than 30 Mbps produces the same graph as a 30 Mbps link.

Two consequences worth carrying:

- **An off-site cache or edge only adds serving capacity if its own link beats
  118 Mbps.** The `mx2` E2.1.Micro caps at 50 Mbps, so it subtracts. An Ampere
  A1 (~2 Gbps) would clear the bar.
- **Re-measure before relying on this**, and treat any "the uplink is saturated"
  claim as unproven until a speed test says so. Full write-up:
  `docs/research/immich-front-cache.md` (2026-08-09 amendment).

## CCTV Segment (dCCTV) — as-built 2026-07-03 (ADR-0017 rev 4)

Isolated camera segment for owned cameras at the Sofia site (first: `vermont-garage`, HiLook IPC-T241H-C inside the section V underground parking, on the front of garage 2.G03, looking along the aisle; its still shows this, while ADR-0017 says "garage entrance"). Decision + rejected alternatives + diagrams: `docs/adr/0017-cctv-segment-dedicated-pfsense-leg.md`.

**Physical path (as-built 2026-12-15, ADR-0017 rev 6)**: camera → TL-SG105PE **P4** (untagged VLAN 30, PoE) → **P1** (VLAN 1 untagged + VLAN 30 tagged) → Flint 4 **LAN7** → Flint 4 **LAN6** → R730 `eno1` → `bond0` → `vmbr0` (vlan-aware) → OPNsense `net3`/vtnet3 = `vmbr0 tag=30` = interface **dCCTV `10.0.30.1/24`**. When `bond0` fails over to `eno2`, the camera path is P4 → **P5** (VLAN 30 tagged) → `eno2` and stays on the switch. Switch ports: **P1 = uplink to Flint LAN7, P2 = MR200 `192.168.1.7`, P3 = UPS, P4 = camera, P5 = R730 `eno2`**. The iDRAC (`192.168.1.4`) is on MR200 port 2. 802.1Q (read live 2026-10-26): `tagMbrs [0x0,0x11]` (VLAN 30 tagged = P1 and P5), `untagMbrs [0x17,0x08]`, `pvids [1,1,1,30,1]`. Because `eno1` reaches the switch through the home router, VLAN 30 also crosses it; ADR-0017 rev 5 records the isolation question this raises. On the Flint 4, LAN6 to LAN9 are one switch chip bridged with `vlan_filtering 0`, so tagged frames pass between them unchanged; WAN/LAN2 and LAN3 to LAN5 sit on a second chip that likely drops tagged frames, so the R730 and the switch must stay on LAN6 to LAN9. All six Sofia cameras ran at 5 fps through this path on 2026-12-15. The rev 4 map (P1 = R730 eno1 trunk, P5 = apartment uplink) and the `eno2`/`vmbr2` fallback leg are superseded.

**Addressing**: Kea DHCP pool `10.0.30.100-199`; devices get MAC reservations (camera `10.0.30.70`; the PE switch mgmt inherits the retired switch's `192.168.1.6` on the home LAN). OPNsense's Kea sends no DDNS updates (see "IPAM & DNS Auto-Registration"); `phpipam-import` records the leases in phpIPAM every 30 minutes.

**Firewall** (all on OPNsense):
- dCCTV in: pass `udp OPT4-net → 10.0.30.1:123` (NTP) — everything else hits the interface's default deny. Cameras cannot reach LAN, other segments, or the internet.
- WAN in (home LAN side): pass `192.168.1.8` (ha-sofia) → `10.0.30.70:80` (ISAPI/hikvision_next) and `:554` (RTSP). Since ADR-0049 the replies go back through the Flint by the default route, so these rules keep OPNsense's default reply-to.
- dKubernetes is allow-all, so cluster Frigate/go2rtc pulls RTSP with no extra rule (pod egress SNATs to node IPs).
- Home-LAN clients reach the camera UI through the home router's static route `10.0.0.0/8 via 172.31.255.2`, OPNsense's end of the transit link (ADR-0049), which covers 10.0.30.0/24; no separate camera route exists or is needed. The Flint 4 also routes the WireGuard site LANs that way (`network.sofia_rt_*`, set by `scripts/sofia-flint/provision.sh`; see "The Sofia Flint as perimeter firewall").

**Consumers**: cluster Frigate (`/srv/nfs/frigate/config/config.yml` — NOT Terraform) pulls `rtsp://10.0.30.70:554` main+sub as `vermont-garage`; HA integrates via Frigate plus direct hikvision_next for tamper events.

## Proxmox host to the cluster — 2026-11-12

The host (192.168.1.127) routes the networks behind OPNsense (`10.0.0.0/16`, `10.3.2.0/24` and the WireGuard site LANs, variable `pve_behind_opnsense` in `playbooks/pve-host.yml`, tags `routes` and `vlan20`) via `10.0.20.1` on its VLAN 20 leg `vmbr1.20`, and OPNsense routes `192.168.1.127/32` back via gateway `pve_vlan20` (`10.0.20.3`), so both directions take the same leg (ADR-0049, since 2026-12-16). The host's own connections to the homelab leave from `10.0.20.3`; connections to the host arrive with the client's own address, for example SSH from the devvm as `10.0.10.10`.

Before ADR-0049 the host routed `10.0.0.0/16` to OPNsense's old home LAN address `192.168.1.2` on `vmbr0`, and an OPNsense WAN rule with reply-to off sent the replies straight back. Before 2026-11-12 the host sent that traffic to its default gateway, the TP-Link at `192.168.1.1`, and OPNsense's reply-to also sent the replies back through the TP-Link. On 2026-11-11 and 2026-11-12 every connection the host opened to VLAN 20 failed from 00:00 UTC to about 00:06 and the nightly backup chain skipped 8 dumps; the TP-Link's part is inferred from the timing.

### The host's VLAN 20 leg — 2026-12-15

NFS from the cluster crossed OPNsense twice, VLAN 20 to its WAN leg and back, about 1.4 TB a week. The host now also has `10.0.20.3/24` on `vmbr1.20`, a VLAN interface on the internal bridge the VLAN 10 and 20 VMs use; `vmbr0` and `bond0` are unchanged (`playbooks/pve-host.yml`, tag `vlan20`). The leg has no gateway and IPv6 off, because OPNsense's VLAN 20 RAs would give the host an IPv6 default route that OPNsense rejects outbound. The host reaches VLAN 20 directly from `10.0.20.3`, and the other networks behind OPNsense through `10.0.20.1` as above.

Every VLAN 20 host routes `192.168.1.127/32` via `10.0.20.3`, so a request and its reply take the same leg:

| Hosts | How they get the route |
|---|---|
| DHCP: k8s-master, k8s-node1 to 3, PXE-rebuilt nodes, any new DHCP VM | Kea option 121 on VLAN 20 (`playbooks/files/opnsense/dhcp.yml`, `classless_static_routes`), which also lists the default route, since a client that gets option 121 ignores the router option |
| Static from Proxmox cloud-init: k8s-node4, k8s-node5, docker-registry | `playbooks/vlan20-nfs-route.yml`: a netplan drop-in plus the live route. A new static VLAN 20 VM joins `k8s_nodes` or `registry_cache` in `inventory.ini` and gets this playbook |

A VLAN 20 host without the route would send through OPNsense and get the reply directly from the host's VLAN 20 leg, and OPNsense would drop the half it sees. Check a host with `ip route get 192.168.1.127`: it must show `via 10.0.20.3`. On the host, `ss -tn state established '( sport = :2049 )'` lists NFS clients by their own VLAN 20 address.

## R730 uplink redundancy — 2026-10-23 (infra#142)

On 2026-10-23 AX6000 port 1 kept link but stopped forwarding from 05:02 to 10:31 EEST, which cut the whole rack off the LAN. The host now has a second path:

- `bond0` in active-backup mode: `eno1` (Flint 4 LAN6 since 2026-12-15; AX6000 port 1 before) is primary, `eno2` (TL-SG105PE P5 → P1 → Flint 4 LAN7) is backup. Link state alone would not have caught the 2026-10-23 failure, so the bond uses ARP monitoring (`arp_interval 1000`, targets `192.168.1.1` and `192.168.1.13`, `arp_validate all`). ifupdown2 3.3.0 ignores `bond-arp-*` for active-backup, so `/etc/network/interfaces` applies these through a `post-up` line. The file is not managed by Terraform; the pre-bond copy is `/root/interfaces.bak-bond-20261023` on the host.
- Failover test 2026-10-24: with the SRV1 cable pulled, `eno2` took over in the same second (one 1 s ping miss) and HA, the camera, the iDRAC and all k8s nodes stayed up for about 8 minutes; traffic returned to `eno1` on reconnect with no loss. The carrier-up-but-not-forwarding case has not been tested yet (it needs a `tc` drop on `eno1`).
- Alerts (group "R730 Host" in `stacks/monitoring/modules/monitoring/alert_rules/r730-host.yaml`): `R730OnBackupUplink` fires when `eno2` transmits packets within 5 minutes (it sends none while standby); `R730BackupUplinkDown` fires when one bond member has been down for 5 minutes and the host is not already running on `eno2`. Both reach people through the notify pipe (`docs/runbooks/notify-pipe.md`): Slack #alerts and Viktor's phone, and emo by email. The Bulgarian text he gets is the rules' `notification_*` annotations.
- Out-of-band watcher: when the rack is cut off, no alert from inside the cluster can leave. `home-uplink-watch.timer` on rpi-sofia (`192.168.1.10`) pings the home router (`192.168.1.1`), the R730, ha-sofia and the internet every minute and, after three failed runs, emails emo through the Vermont complex's own uplink (a temporary route in netns `guestns` via the complex gateway). It is configured on the Pi only, not in this repo. During a planned host restart, `homelab restart` quiet mode stops it and sets the transient `homelab-quiet-resume.timer` on the Pi to start it again at the hold's end time (`docs/runbooks/proxmox-host-restart.md`, "Quiet mode").

## Vermont complex alias (10.77.1.0/24) — 2026-10-17 (ADR-0035)

The Vermont complex network is also `192.168.1.0/24`, reachable only from rpi-sofia's netns `guestns`. rpi-sofia maps `10.77.1.x` 1:1 onto complex `192.168.1.x` (NETMAP), so homelab clients reach every complex device on every port without the overlap getting in the way.

```mermaid
flowchart LR
  DV["devvm 10.0.10.10"] --> PF["OPNsense<br/>default route to the Flint<br/>floating block for other sources"]
  PF --> FL["Flint<br/>route 10.77.1.0/24 via 192.168.1.10"]
  K8["k8s nodes 10.0.20.100-105<br/>(pods acs-archive, nvr-log-archive, ns vermont-access)"] -->|".111-.117 TCP 80, .150 TCP 81 only"| PF
  FL --> PI["rpi-sofia eth1<br/>VERMONT_NETMAP allowlist"]
  VM["VM 301 192.168.1.230"] --> PI
  PI -->|"NETMAP in guestns"| C["complex 192.168.1.x"]
```

- **OPNsense** (`playbooks/files/opnsense/`, the entries marked `managed_by: pfsense-vermont-alias.yml`, which set them on pfSense): floating `block quick out on wan` to `vermont_complex_alias` from any source other than alias `vermont_complex_clients` (only the devvm since 2026-10-19) (`aliases.yml`, `filter.yml`). Since ADR-0049 (2026-12-16) OPNsense has no route of its own for `10.77.1.0/24`: the traffic follows its default route to the Flint, which routes `10.77.1.0/24` via rpi-sofia `192.168.1.10` (`network.sofia_rt_vermont`, `provision.sh`), and OPNsense NATs nothing on WAN. The `rpi_sofia` gateway, the static route and the no-NAT rules went with that change.
- **Flint**: the route above, with `source 192.168.1.1` like the other `sofia_rt_*` routes.
- **rpi-sofia** (`playbooks/rpi-sofia-netmap.yml`): chain `VERMONT_NETMAP` on `-i eth1 -o veth-host -d 10.77.1.0/24` lets the same addresses (plus the Windows machine, VM 301, `192.168.1.230`) through. Replies to sources behind OPNsense leave by the Pi's default route, the Flint, which routes `10.0.0.0/8` to OPNsense.
- **Cluster**: from 2026-10-19 to 2026-11-11 the cluster had no access (the cluster iVMS and its ClusterNetworkPolicy `complex-alias-ivms-only` were retired). Since 2026-11-11 the daily access-event archive (`stacks/vermont-access`, infra#176) reads the seven access devices `10.77.1.111`-`.117` on TCP 80, and since 2026-12-27 the NVR log archive reads the NVR `10.77.1.150` on TCP 81 (ISAPI), and nothing else in the complex:
  - OPNsense: alias `vermont_acs_pollers` (the six k8s node addresses, since pods SNAT to their node) and `vermont_acs_devices`; a floating `pass quick out on wan` for that pair on TCP 80, placed just above the block rule, with reply-to off; alias `vermont_nvr` and a second rule of the same shape for the NVR on TCP 81. With reply-to the rule would send the traffic to the Flint's `172.31.255.1` by reply-to and not by the route; before ADR-0049 it sent the devices' replies to the TP-Link instead of to the node (infra#256). The cameras and the NVR's other ports stay behind the block.
  - rpi-sofia: the node addresses are in `vermont_allowed_sources` with `dst_range: 10.77.1.111-10.77.1.117` and `tcp_port: 80`, and again with `dst_range: 10.77.1.150-10.77.1.150` and `tcp_port: 81`, so the chain returns only that traffic to FORWARD.
  - Pods: ClusterNetworkPolicy `complex-alias-vermont-access-only` (Admin tier, priority 20) denies `10.77.1.0/24` to every namespace except `vermont-access`, and `vermont-access-devices-only` (priority 21) lets that namespace reach only the seven devices on TCP 80 and the NVR on TCP 81.
- The client lists live in `playbooks/files/opnsense/aliases.yml` and `playbooks/rpi-sofia-netmap.yml`, and the two must agree.

## IPAM & DNS Auto-Registration

Devices are automatically discovered, named, and registered in DNS without manual intervention.

The DDNS step in the diagram has been off since 2026-07-18, when pfSense regenerated `kea-dhcp4.conf` without it (dns.md, "Dynamic updates"), and it is not configured on OPNsense either: `playbooks/files/opnsense/dhcp.yml` has no DDNS settings, and on the live box `kea-dhcp4.conf` has none and `kea-dhcp-ddns` does not run (checked 2026-11-10). The phpIPAM import still reads OPNsense's Kea leases.

```mermaid
flowchart LR
    subgraph "Device Connects"
        Device[New Device<br/>joins WiFi/wired]
    end

    subgraph OPNsense["OPNsense (10.0.20.1)"]
        Kea[Kea DHCP4<br/>3 subnets<br/>9 reservations]
        DDNS[Kea DHCP-DDNS<br/>off since 2026-07-18, not configured on OPNsense]
        ARP[ARP Table]
    end

    subgraph K8s["Kubernetes"]
        Import[phpipam-import<br/>on Device registry change + daily]
        IPAM[phpIPAM<br/>Web UI + API]
        MySQL[(MySQL<br/>InnoDB)]
    end

    subgraph DNS["Technitium DNS"]
        Forward[viktorbarzin.lan<br/>A records]
        Reverse[*.in-addr.arpa<br/>PTR records]
    end

    Device -->|DHCP request| Kea
    Kea -->|IP + hostname| Device
    Kea -->|lease event| DDNS
    DDNS -->|RFC 2136<br/>A + PTR| Forward
    DDNS -->|RFC 2136<br/>A + PTR| Reverse
    Device -.->|traffic| ARP

    Import -->|SSH: Kea leases<br/>+ ARP table| OPNsense
    Import -->|insert/update<br/>IP + MAC + hostname + port| MySQL
    Import -->|hand-row and<br/>remote-site names| Forward
    IPAM --- MySQL
```

### Data Flow

| Step | Trigger | Source | Destination | Data | Latency |
|------|---------|--------|-------------|------|---------|
| 1. DHCP lease | Device connects | Kea DHCP4 | Device | IP + gateway + DNS | Immediate |
| 2. DNS registration | Lease granted | Kea DDNS (off since 2026-07-18; not configured on OPNsense) | Technitium | A + PTR records | Immediate |
| 3. Device import | `phpipam-import` (Device registry change; daily 04:41) | Kea leases + ARP, Sofia Flint 4, site routers | phpIPAM MySQL | IP + MAC + hostname + port or SSID | minutes for London and Sofia devices; ≤24 h for other sources |
| 4. Names to DNS | `phpipam-import` (same runs) | phpIPAM hand rows, remote-site leases; Sofia home LAN rows (PTR only) | Technitium | A + PTR | minutes for registry names and London and Sofia leases; ≤24 h for phpIPAM hand rows and remote-site leases |

### DHCP Coverage

| Subnet | DHCP Server | DNS option 6 | Reservations | DDNS | Notes |
|--------|------------|--------------|--------------|------|-------|
| 10.0.10.0/24 (Mgmt) | Kea on OPNsense | `10.0.10.1, 94.140.14.14` | 3 (devvm, pxe, ha) | No (TSIG; off since 2026-07-18) | VMs with static MACs |
| 10.0.20.0/24 (K8s) | Kea on OPNsense | `10.0.20.1, 94.140.14.14` | 7 (master, nodes 1-5, registry) | No (TSIG; off since 2026-07-18) | K8s cluster nodes |
| 192.168.1.0/24 (LAN) | **Flint 4 dnsmasq** | `192.168.1.1` | 52 (all home devices) | No | OPNsense's Kea does not serve WAN |
| 192.168.11.0/24 (guest) | **Flint 4 dnsmasq** | `9.9.9.9, 149.112.112.112` | 1 (RE305) | No | Isolated; Quad9 directly |
| 10.3.2.0/24 (VPN) | Static | — | — | No | WireGuard peers |
| 192.168.0.0/24 (Valchedrym) | OpenWRT | — | — | No | Remote site |
| 192.168.3.0/24 (Mladost 3) | OpenWRT | — | — | No | Remote site (since 2026-10) |
| 192.168.8.0/24 (London) | GL-iNet | — | — | No | Remote site |

## How It Works

### VLAN Segmentation

The Proxmox host uses a dual-bridge architecture:
- **vmbr0**: Bridge on `bond0` (`eno1` primary, `eno2` backup), connected to upstream LAN (192.168.1.0/24). Proxmox management IP is 192.168.1.127.
- **vmbr1**: Internal VLAN-aware bridge, acts as a trunk carrying:
  - **VLAN 10 (Management)**: 10.0.10.0/24 — Proxmox, DevVM
  - **VLAN 20 (Kubernetes)**: 10.0.20.0/24 — All K8s nodes, services, MetalLB IPs

VMs tag traffic on vmbr1 to isolate workloads. OPNsense bridges VLAN 20 to the upstream LAN via NAT.

### DNS Resolution

**Internal (Technitium)**:
- K8s LoadBalancer at **10.0.20.201** (dedicated MetalLB IP), ClusterIP at **10.96.0.53**
- Serves `.viktorbarzin.lan` zone with 30+ internal A/CNAME records
- Also acts as full recursive resolver for public domains
- `externalTrafficPolicy: Local` preserves client source IPs for query logging
- HA: primary + secondary + tertiary pods with anti-affinity, PDB minAvailable=2

**LAN client DNS path (192.168.1.0/24)**:
- The Flint 4's DHCP gives only DNS=192.168.1.1 (GL UI, Network > Subnet, main subnet DNS; `provision.sh` warns if it changes)
- GL's AdGuard Home on the Flint answers every household lookup (since 2026-12-26): GL redirects port 53 to it on :3053, it blocks with OISD Big and StevenBlack, keeps a per-device query log in RAM and asks Quad9 and Cloudflare 1.1.1.2 over DoH. Only `viktorbarzin.lan` and `viktorbarzin.me` go to Technitium (10.0.20.201), from source 192.168.1.1, so the split horizon still hands out internal addresses; when Technitium is silent, public resolvers answer after about 2 s. `.lan` names and private reverse lookups go to the Flint's dnsmasq. Settings, watchdog and failover: `dns.md`, "LAN Client"
- If AdGuard Home stops answering, `sofia-agh-watchdog` turns it off after 30 s and dnsmasq answers with 9.9.9.9 and 1.1.1.2 (GL's DNS page) until it answers again (alert `FlintDnsFailover`). No household lookup depends on the R730: on 2026-12-26 it hung at boot for 5 h, and dnsmasq, which asked Technitium first, left the home without DNS
- Technitium's query log shows `192.168.1.1` for the household's homelab names; the per-device record is AdGuard Home's query log on the Flint (`sofia-agh-querylog`)
- Guests (192.168.11.0/24) get Quad9 directly: they cannot reach the internal addresses that the split horizon hands out
- `192.168.1.2` no longer answers DNS: since ADR-0049 (2026-12-16) it is not OPNsense's address. OPNsense's rdr of TCP and UDP 53 on its WAN address to Technitium now sits on `172.31.255.2`, which no home host uses as a resolver

**Split Horizon / Hairpin NAT fix (192.168.1.0/24 → *.viktorbarzin.me)**:
- The AX6000 had no hairpin NAT, so LAN clients could not reach the public IP (176.12.22.76) for non-proxied domains. The Flint 4 does (from the Pi on 2026-12-15, `https://176.12.22.76/` reached Traefik), so the translation below is no longer required, and it still keeps LAN traffic off the WAN round trip
- Technitium's Split Horizon `AddressTranslation` post-processor translates `176.12.22.76 → 10.0.20.203` (Traefik LB) in DNS responses for 192.168.1.0/24 clients (was `.200` until 2026-05-30 Traefik dedicated-IP move)
- DNS Rebinding Protection has `viktorbarzin.me` in `privateDomains` to allow the translated private IP
- Only translates non-proxied domains (ha-sofia, immich, headscale, etc.). Cloudflare-proxied domains need no translation: Technitium's internal zone CNAMEs every ingress host, proxied ones included, to the apex, so LAN clients get `10.0.20.203` and skip Cloudflare
- Other clients (10.0.x.x, K8s pods) need no translation either: since 2026-06-10 their resolvers forward `viktorbarzin.me` to Technitium, which answers with the internal address (see `dns.md`, Split Horizon)
- Config synced to all 3 Technitium instances by the technitium Loop task `split-horizon-sync` (every 6h)
- **Known mail-name collision**: the translation also sends `mail.viktorbarzin.me` (and `imap.`/`smtp.`) to `.203`, but Traefik does not listen on mail ports there. iOS Mail on Barzini WiFi silently hangs. Fix in flight: dedicated OPNsense Virtual IP for the mail listener so DNS can point at a stable mail-only IP instead of relying on Traefik's LB IP.

**K8s cluster DNS path**:
- CoreDNS forwards `.viktorbarzin.lan` to Technitium ClusterIP (10.96.0.53)
- CoreDNS forwards public queries to OPNsense (10.0.20.1), 8.8.8.8, 1.1.1.1
- **In-cluster `forgejo.viktorbarzin.me` → Traefik ClusterIP**: a CoreDNS `rewrite name exact forgejo.viktorbarzin.me traefik.traefik.svc.cluster.local` (Corefile in `stacks/technitium/modules/technitium/main.tf`) keeps pod registry pulls/pushes/builds off the public-IP hairpin. The ETP=Local Traefik LB (`.203`) is not reliably hairpin-reachable from pods, and the public path (the bullet above) intermittently timed out **buildkit pushes** from Woodpecker build pods — which, unlike kubelet, do NOT use the per-node containerd Forgejo mirror. Resolving the Service by name auto-tracks the ClusterIP (no rot on a Traefik renumber); Traefik's `*.viktorbarzin.me` wildcard keeps SNI/TLS valid. Makes the per-pod woodpecker-server hostAlias belt-and-suspenders. (beads code-yh33)

**OPNsense Unbound (DNS resolver, `playbooks/files/opnsense/unbound.yml`)**:
- Listens on VLAN 10 (10.0.10.1), VLAN 20 (10.0.20.1), WAN (172.31.255.2 since 2026-12-16, 192.168.1.2 before) and localhost; DNS to the WAN address is redirected to Technitium before it reaches Unbound (see the LAN client path above)
- Holds `viktorbarzin.lan` as an auth-zone secondary of Technitium (primary 10.0.20.201, NOTIFY accepted from it, `fallback-enabled` so lookups fall back to normal resolution when the zone cannot be loaded)
- Forwards `viktorbarzin.me` to Technitium (10.0.20.201) for the split-horizon answers, and everything else to 1.1.1.1 and 1.0.0.1 over DNS-over-TLS
- `viktorbarzin.me` and `viktorbarzin.lan` are private domains, and the DNS rebind check is off as it was on pfSense, so private answers for those names are not stripped
- Serves the VLAN clients and OPNsense's own DNS needs
- Aliases: `technitium_dns` (10.0.20.201), `k8s_shared_lb` (10.0.20.200), `coturn_lb` (10.0.20.205), `rustdesk_lb` (10.0.20.209)

**External (Cloudflare)** — zone on the Free plan (200-record cap), ~87
records since the 2026-07-09 wildcard consolidation (ADR-0021):
- **Proxied hostnames** (orange cloud, via Cloudflare CDN/tunnel): served by
  ONE wildcard CNAME `*.viktorbarzin.me` → the cloudflared tunnel FQDN
  (declared in `stacks/cloudflared`). Individual proxied apps have NO
  per-name DNS record — the tunnel config routes `*.viktorbarzin.me` to
  Traefik, which routes by Host header. Only the apex `viktorbarzin.me`
  keeps an explicit proxied CNAME (a DNS wildcard never covers the apex;
  record owned by `stacks/blog` via the `ingress_factory` "@" carve-out),
  plus the permanent `test-failover` canary (ADR-0020), a CNAME to an
  all-zeros tunnel that always answers 530. Its sibling `failover-canary`
  (spec 004) has no record of its own: it is an ingress in `stacks/echo`
  reached through the wildcard, and it proves the Worker serves a **Saved
  page** when the origin answers 502.
  **Consequence: every recordless `.me` name resolves and reaches Traefik —
  "dark by missing DNS" is dead.** Internal-only ingresses must use
  `dns_type = "internal"` (below) or live on `viktorbarzin.lan`.
- **Non-proxied domains** (grey cloud, explicit A+AAAA to the WAN IP —
  explicit records shadow the wildcard): mail, forgejo, immich, headscale,
  vaultwarden, and other services needing direct connections (large
  uploads, non-HTTP protocols, QUIC). The central `config.tfvars` list
  (turn, vpn, xray-reality) is **A-only**: those serve non-web ports
  (51820/udp, 3478, 7443) that the IPv6 HAProxy bridge (443/80+mail) never
  carries, so AAAA records only misdirected v6-preferring clients.
- **Internal-IP domains** (grey cloud, A → `10.0.20.203` Traefik LB, `ingress_factory` `dns_type = "internal"`):
  - highlights-immich, highlights-immich-emo — publicly *resolvable* but only *routable* from home LANs / WG sites / VPN (spokes policy-route `10.0.0.0/8` down the tunnel, so kiosk devices with baked-in URLs need no per-site DNS overrides). The record is reachability, not a gate — enforcement is the `home-lans-only` Traefik ipAllowList (Sofia/London/Valchedrym/Mladost 3 LANs + 10/8) on the ingress. A denied browser page load gets the shared Error page "isn't available from your network" from the error-page plugin, not Traefik's bare `Forbidden` text. See `docs/plans/2026-07-04-immich-frame-lan-only-design.md`.
  - family, hermes-agent, torrserver — household-only apps whose
    explicit internal record **shadows the `*` wildcard** (without it they
    would resolve through the proxy and go public). Same `home-lans-only`
    enforcement.

### Ingress Flow

CrowdSec is **not** a step in this chain — banned IPs are dropped before the
request ever reaches Traefik (Cloudflare edge WAF rule on proxied hosts; host
nftables on direct hosts). The flow below is for a request that survives that
out-of-band gate.

```mermaid
sequenceDiagram
    participant Client
    participant CFedge as Cloudflare (edge: managed DDoS + Bot Fight)
    participant Cloudflared
    participant Traefik
    participant AntiAI
    participant Authentik
    participant RateLimit
    participant Retry
    participant Service
    participant Pod

    Client->>CFedge: HTTPS request to blog.viktorbarzin.me
    Note over CFedge: banned IP → blocked here (proxied hosts)
    CFedge->>Cloudflared: Forward via tunnel (QUIC)
    Cloudflared->>Traefik: HTTP to LoadBalancer IP
    Note over Traefik: on direct hosts, banned IPs already dropped in-kernel (nftables forward hook)
    Traefik->>AntiAI: anti-AI bot-block (fail-open)
    AntiAI->>Authentik: If allowed, check auth (protected=true)
    Authentik->>RateLimit: If authenticated, check rate limit
    RateLimit->>Retry: If within limit, continue
    Retry->>Service: Forward to Service
    Service->>Pod: Route to backend Pod
    Pod-->>Service: Response
    Service-->>Retry: Response
    Retry-->>RateLimit: Response
    RateLimit-->>Authentik: Response (strip auth headers)
    Authentik-->>AntiAI: Response
    AntiAI-->>Traefik: Response
    Traefik-->>Cloudflared: Response
    Cloudflared-->>CFedge: Response via tunnel
    CFedge-->>Client: HTTPS response
```

### Middleware Chain

CrowdSec IP-reputation enforcement runs **ahead of** this chain, as an entrypoint
middleware on `websecure` (`traefik-crowdsec@kubernetescrd`) rather than per
ingress — so it covers every router on the entrypoint, including the catchall and
the hand-rolled ingresses that never go through `ingress_factory`. It costs one
in-memory map lookup per request and returns 403 on a hit. Direct hosts are also
dropped in-kernel below Traefik by `cs-firewall-bouncer`. Every ingress created by
the `ingress_factory` module then follows this Traefik chain:

1. **Anti-AI bot-block** (`ai-bot-block` ForwardAuth, on by default via `ingress_factory`): blocks/tarpits known AI crawlers. **Fail-open** (currently a no-op allow-all that answers 200 — poison-fountain scaled to 0; see `docs/architecture/security.md`).
2. **Authentik Forward-Auth** (if `protected = true`): SSO authentication via OIDC. Non-authenticated users are redirected to login. Auth headers are stripped before forwarding to backend.
3. **Rate Limiting**: Per-IP throttling. Returns **429 Too Many Requests** (not 503) when limit exceeded. Default is `rate-limit` (average 10 req/s, burst 50). Services whose clients legitimately burst harder get a dedicated middleware via `skip_default_rate_limit = true` + `extra_middlewares`: Immich (`immich-rate-limit`, 1000/20000, photo uploads), ActualBudget (`actualbudget-rate-limit`, 50/300 — the Actual web app boots with ~70 parallel asset/migration revalidations; the default burst 429'd the tail and stalled every page load), authentik (`authentik-rate-limit`, 100/1000, on `/` and `/static` — the login SPA cold-loads ~70 flow-executor JS/CSS chunks from `/static`; the default burst 429'd the tail and a failed ES-module import left a blank login screen for cold/incognito/NAT-shared clients), tripit (`tripit-rate-limit`, 100/1000, photo-tab thumbnail bursts), health (`health-rate-limit`, 100/1000, SPA shell + API burst per page), dawarich (`dawarich-rate-limit`, 100/1000 — the Rails app self-serves all fingerprinted assets and the map adds an API burst per load; the default burst 429'd the asset tail and risked dropping mobile location POSTs on the same host), and grafana (`grafana-rate-limit`, 100/1000, set in the chart's ingress annotation: a dashboard fires one query per panel plus its JS chunks, and the default burst 429'd panels so they showed errors). A `tanstack_app` module app sets `ingress.rate_limit = { average, burst }` instead: the module makes `<name>-rate-limit` in the app namespace, keyed on `X-Client-Prefix` with real-ip in front. wealth uses 100/1000, because a cold Plan page makes about 60 requests, about 51 of them JS chunks.
4. **Retry**: 2 attempts with 100ms delay on transient failures (5xx errors, connection errors).

### Error pages

Every **Error page** comes from one template, `modules/error_page` (`error_page.html` for the page, `causes.json` for the words of each cause, `saved_bar.html` for the **Saved page** notice, a closable card in the bottom corner). Spec: `specs/009-error-pages/spec.md`; rollout stages: `specs/009-error-pages/plan.md`. The pieces:

- **Edge**: the `outage-failover` Worker renders the Outage page from the template and causes, and adds the Saved page notice to a served **Saved page** (spec 004). mx2 serves its own copy at `status.viktorbarzin.me/error.html`, rendered from the module into its cloud-init (`docs/runbooks/backup-mx.md`). The Outage page shows the live service list from `status.viktorbarzin.me`.
- **Plugin**: the local Traefik plugin `error-page` (`stacks/traefik/modules/traefik/error-page-plugin/`) is an entrypoint middleware on `websecure`. It runs after `crowdsec`, so a CrowdSec 403 never reaches it, and inside `origin-stamp`, so a swapped answer still carries `X-Homelab-Origin`. On a browser page load (GET or HEAD, no WebSocket upgrade, and `Sec-Fetch-Mode: navigate`, or no `Sec-Fetch-Mode` and an `Accept` naming `text/html`) it replaces a 500-504 with the Error page for that cause and keeps the status code. It replaces a 403 only on a host the site list marks network-only, which is a host behind an `ipAllowList`. Every other request, including `fetch()` calls, POSTs and WebSocket upgrades, gets the app's status, body and headers unchanged. The Middleware `error-page` in namespace `traefik` is owned by `stacks/cloudflared`, which builds the site list (host, name, description, network-only) from the live ingresses and feeds the same list to the outage Worker.
- **Unknown host**: the catch-all IngressRoute `catchall-error-pages` (HostRegexp `*.viktorbarzin.me`, priority 1, `stacks/traefik/modules/traefik/error-pages.tf`) runs the same plugin in `unknown-host` mode through the Middleware `error-page-unknown-host`, with the service `noop@internal`. Every request to a host with no router gets 404: the "No site at <host>" page on a page load, Traefik's plain `404 page not found` otherwise, so no path on a dead host reads 200.
- **Nothing per host**: no ingress or IngressRoute names an error-page Middleware. The plugin replaced tarampampam/error-pages, the `errors` Middlewares `error-pages` and `error-pages-403`, and the `ingress_factory` opt-out `skip_error_pages`, all deleted.

A text change is one edit in `modules/error_page`, and because it sits under `modules/`, CI then applies every platform stack.

Additional middleware:
- **HTTP/3 (QUIC)**: Enabled on Traefik, over IPv4 and, since 2026-11-03, IPv6 (see IPv6 Ingress below).

> **Setting `http3.enabled = false` takes the whole site down.** `websecure/TCP:443`
> and `websecure-http3/UDP:443` share a port *number*, and Kubernetes uses `port` as
> the strategic-merge key for `Service.spec.ports`. The two entries collide on that
> key, so a patch that removes the UDP entry removes the TCP one with it and every
> host behind the ingress stops answering. Measured 2026-08-31: Helm rendered
> `websecure/TCP:443` correctly in the very revision that took the ingress down
> (`helm get manifest traefik -n traefik --revision 72` lists it), the live Service
> lost it anyway, and `websecure`'s nodePort moved `31049 -> 30703` — the fingerprint
> of a delete-and-recreate rather than a patch. Traefik stayed healthy on `:8443`
> throughout with nothing mapping 443 to it. The `expose`-block explanation that
> circulated at the time is wrong: `helm template` with `http3.enabled = false`
> renders `websecure` fine, and adding `expose = { default = true }` renders
> identically.
>
> The same collision means Helm cannot heal the drift afterwards — with the port
> identical in the old and new manifests there is no diff to patch, so the missing
> UDP entry survived two further deploys and was restored by hand with an additive
> JSON patch (`kubectl patch --type=json`), which bypasses merge keys. To disable
> HTTP/3 for real, do it at the Cloudflare edge for proxied hosts, and for
> origin-direct hosts strip the `Alt-Svc` response header rather than touching this
> entrypoint. Verify any change here by rendering the Service with `helm template`
> first and confirming `websecure/TCP:443` is still in the output.

### Small-buffer devices behind the reverse proxy (lean-proxy)

Some devices behind `stacks/reverse-proxy` have request-header limits that
cannot be raised. The TP-Link Archer AX6000 that was behind `gw.viktorbarzin.me`
until 2026-12-15 answered `413 Request Entity Too Large` above 32 header fields,
and separately at a 4,096-byte header block (measured 2026-09-22). The GL.iNet
Flint 4 that replaced it stays on lean-proxy with cookie `Admin-Token`, its web
UI's session cookie. GL's nginx (`large_client_header_buffers 2 2k`) answers
400 to a header line over 2,048 bytes or a header block near 4 KB (measured
2026-12-15: a 1,990-byte Cookie passes, 2,100 fails), so domain-wide cookies
would break it without the hop. Its login works through this path (2026-12-15). The rest of this section describes the AX6000. A signed-in XHR POST that
arrives through Cloudflare already carries 32 fields when Traefik forwards it:
18 from the browser, 6 from Cloudflare and cloudflared, 2 from the
outage-failover Worker and 6 from Traefik. The auth-header strip removes the
five `X-authentik-*` lines, but any further field from the browser or the path
tips the request over.

For such hosts the reverse-proxy factory's `header_allowlist` variable points
the Ingress at **lean-proxy**, an openresty Deployment (2 replicas) in the
`reverse-proxy` namespace. Forward-auth and the strip still run in Traefik
first. lean-proxy then sends the device a fixed list of request headers and
only the cookies named in the allowlist, so growth upstream (domain cookies,
Cloudflare, the Worker, Traefik, browser headers) does not reach the device.

```mermaid
flowchart LR
  B[Browser] --> CF[Cloudflare edge + Worker] --> T[Traefik: forward-auth, strip]
  T -->|gw-lean:8080, plain HTTP| L[lean-proxy: allowlisted headers, device cookies only]
  L -->|HTTPS| R[home router 192.168.1.1]
  T -.->|every other host, unchanged| D[device Services]
```

Measured on 2026-09-22 with the Cloudflare-path POST plus one extra field:

| Where | Fields | Header bytes | Router answer |
|---|---|---|---|
| straight to the router, as the direct route sends it | 33 | 2,080 | 413 |
| through lean-proxy | 12 | 629 | 200 |
| through lean-proxy, 4,449-byte cookie jar | 12 | 628 | 200 |
| through lean-proxy, every allowlisted header present (capture upstream) | 25 | 1,062 | not sent |

How it fits together (`stacks/reverse-proxy/modules/reverse_proxy/lean_proxy.tf`
and `factory/`):

- A host opts in with `header_allowlist = { cookies = [...], extra_headers = [...] }`
  and `lean_proxy_selector` on its factory call. Its Ingress then points at a
  per-host `<name>-lean` Service, which keeps Traefik's per-service metrics per
  device. gw is on it with cookie `Admin-Token` (`sysauth` while the AX6000 was there). idrac stays direct (its limits are
  64 fields and 32,768 bytes), and the value to move it over is in a comment on
  its module.
- The per-host Service takes its selector from the Deployment, so an Ingress
  switches only after a lean-proxy rollout has succeeded. `create_before_destroy`
  on that Service makes a rollback (deleting `header_allowlist`) repoint the
  Ingress at the device Service before the lean Service and Deployment go away.
- A config change rolls the pods through a `checksum/config` annotation inside
  the apply, since openresty reads its config only at start.
- Each pod logs one `[warn]` line the first time it drops an unknown request
  header or cookie, or sees the device set a cookie outside the allowlist. A
  name the device needs shows up there after first use:
  `{namespace="reverse-proxy", container="nginx"} |= "lean-proxy" |= "[warn]"`.
  nginx writes the level in lower case, so a `"WARN"` filter matches nothing.
  Cookies scoped to `.viktorbarzin.me` (authentik, Anubis, Cloudflare) appear
  there once per pod as expected drops.
- The access log leaves the path out, because the router carries its session
  token (`;stok=`) in it. Warn and error lines still print the request line, as
  Traefik's access log does.

### HTTP/3 depends on a node sysctl (`net.core.rmem_max`)

Traefik terminates HTTP/3 on **one shared UDP socket per pod** (`:8443`), not a
socket per connection as TCP gets. quic-go asks that socket for a large receive
buffer, and the kernel silently caps the request at the node's
`net.core.rmem_max`. A node left at the Ubuntu default of `212992` yields a
socket of `425984` bytes (the kernel stores double), which is not enough
headroom for the incoming ACK bursts of concurrent large downloads.

When it overflows, the failure is silent and looks like nothing at all:

1. packets are dropped at the socket (`Udp RcvbufErrors` climbs)
2. quic-go loses ACKs, the congestion window collapses
3. the transfer stalls for ~30s and dies
4. Traefik has already written its `200` and `Content-Length`, so the access log
   records an ordinary success with a short body
5. the client saves a truncated file

Measured 2026-08-29 over 7 days of Immich original-asset downloads, comparing
bytes delivered against each asset's true size: **HTTP/3 truncated 54 of 69
transfers; HTTP/2 truncated 0.** Every truncation came from the pod on the one
node still at the default. After the fix, HTTP/3 truncations went to zero.
HTTP/2 is unaffected throughout because TCP gets a per-connection socket with
kernel autotuning instead of one shared UDP socket.

`playbooks/k8s-node-tuning.yml` declares `net.core.rmem_max` and
`net.core.wmem_max` at `7500000` (the value quic-go's documentation asks for) on
all six nodes via `/etc/sysctl.d/99-k8s-node-tuning.conf`. These are ceilings,
not defaults, so sockets still allocate only what they use. Before that playbook
existed **no node persisted the setting anywhere** — three sat at `4194304` and
three at the default, but all of them runtime-only, so the working nodes were
working by accident and would have reverted on their next reboot.

Applying the sysctl does not fix a running pod: quic-go reads the limit once,
when it creates the socket. Roll Traefik afterwards.

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/k8s-node-tuning.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/k8s-node-tuning.yml
kubectl rollout restart deployment/traefik -n traefik
```

**Reading the counter needs the pod's network namespace.** `/proc/net/snmp` is
per-netns and Traefik runs `hostNetwork: false`, so the node-exporter DaemonSet
(which runs `hostNetwork: true`) reads zero throughout — it sat at 0 for the
whole incident while the Traefik pod's own counter was at 449. Checking by hand:

```sh
PID=$(pgrep -x traefik | head -1)          # on the node
sudo nsenter -t $PID -n ss -uanpm | grep -A1 ':8443'   # expect rb=14680064, d0
sudo nsenter -t $PID -n cat /proc/net/snmp | awk '/^Udp:/'
```

Continuously, the `quic-socket-metrics` sidecar in each Traefik pod (node-exporter,
netstat collector only) exports it, and `TraefikQUICSocketDropping` alerts on any
non-zero rate. Containers in a pod share a network namespace, which is what lets
a sidecar see the right counters.

### Entrypoint Transport Timeouts

The `websecure` entrypoint sets `respondingTimeouts` in `stacks/traefik/modules/traefik/main.tf`:

| Timeout | Value | Bounds |
|---|---|---|
| `readTimeout` | `3600s` | Total time to read one request incl. body → **max upload duration** |
| `writeTimeout` | `0s` (disabled) | Total time to write the response → **max download duration (0 = unlimited)** |
| `idleTimeout` | `600s` | Keep-alive idle between requests (does *not* apply to active transfers) |

**Gotcha — these are HARD caps on total duration, not idle timeouts** (unlike nginx `proxy_*_timeout`, which reset on every read). A finite `writeTimeout` truncates *any* download that runs longer than it, regardless of progress. A prior `writeTimeout=60s` silently cut large Immich video downloads at the 60s mark (HTTP/2 stream reset). `writeTimeout=0` (Traefik's default) is required for unlimited-size downloads — Immich's own Traefik reverse-proxy guidance assumes it and never sets `writeTimeout`. `readTimeout` is kept finite (not 0) because an unbounded request read is the slow-loris vector; 3600s passes multi-GB uploads while keeping a backstop (Immich has no resumable upload, so the window must exceed real upload times). Single-asset downloads (`GET /api/assets/{id}/original`) serve `206 Partial Content`, so they are also resumable on a dropped connection; on-the-fly ZIP "download all" is not (no stable byte offsets).

### MetalLB & Load Balancing

MetalLB v0.15.3 allocates IPs from `10.0.20.200-10.0.20.220` (21 IPs) in **Layer 2 mode**; **16 are in use** (counted 2026-11-22). Most LoadBalancer services share **10.0.20.200** (`metallb.io/allow-shared-ip: shared`, `externalTrafficPolicy: Cluster`). **Five services hold dedicated IPs with `externalTrafficPolicy: Local`** to preserve the real client source IP (and, for Traefik, to make QUIC/HTTP3 work — a shared IP forbids the mixed ETP the UDP listener needs).

> **Why not consolidate to fewer IPs?** The four dedicated IPs can't be merged. MetalLB L2 only lets `ETP=Local` services share an IP if they have *identical pod selectors* (Traefik/KMS/Technitium/Frigate don't), and a shared `ETP=Local` IP announces from a single node — blackholing any service whose pods aren't on it. Traefik additionally can never leave a dedicated IP (QUIC needs the UDP listener on its own ETP=Local IP). Merging would cost client-IP preservation or HA, so the 5-IP layout is deliberate — not sprawl. Full analysis: `docs/plans/2026-06-03-lb-ip-hygiene-design.md`.

| IP | ETP | Services (ns/name → ports) |
|----|-----|----------------------------|
| **10.0.20.200** (shared) | Cluster | dbaas/postgresql-lb→5432 · beads-server/dolt→3306 · headscale/headscale-server→41641/UDP · servarr/qbittorrent-torrenting→50000 TCP+UDP · shadowsocks/shadowsocks→8388 TCP+UDP · tor-proxy/torrserver-bt→5665 TCP+UDP · xray/xray-reality→7443 · forgejo/forgejo-ssh→22 · android-emulator/android-emulator-adb→5555 · ecovacs-video-proxy/ecovacs-video-proxy→8554, 8080 (on-demand; no endpoints while the camera is off) · monitoring/alloy-journal-upload→19532 (systemd-journal-upload from ha-london, see `london-site.md`) |
| **10.0.20.201** (dedicated) | Local | technitium/technitium-dns→53 UDP+TCP |
| **10.0.20.202** (dedicated)¹ | Local | kms/windows-kms→1688 |
| **10.0.20.203** (dedicated) | Local | traefik/traefik→80, 443, 443/UDP (HTTP/3), 10200 (piper), 10300 (whisper) |
| **10.0.20.205** (dedicated) | Local | coturn/coturn→3478 TCP+UDP, 49152-49252/UDP |
| **10.0.20.206** (dedicated) | Local | chrome-service/chrome-media→59000/UDP (missing from this table until 2026-10-09) |
| **10.0.20.209** (dedicated) | Local | rustdesk/rustdesk→21115-21117 TCP, 21116/UDP (hbbs + hbbr, see `stacks/rustdesk`) |
| **10.0.20.204** (dedicated) | Local | frigate/frigate-rtsp→8554 RTSP (TCP+UDP), 8555 WebRTC/go2rtc (TCP+UDP) |
| **10.0.20.207** (dedicated) | Local | bite-to-watch/go2rtc-lan→8554 RTSP (TCP, login), 8555 WebRTC (TCP+UDP): the live Camera view from emo's iPad to Home Assistant (`stacks/bite-to-watch/go2rtc.tf`) |
| **10.0.20.208** (dedicated) | Cluster | monitoring/alloy-syslog→514 UDP+TCP (syslog from the London Flint; Helm-owned, see `london-site.md`) |
| **10.0.20.211** (dedicated) | Local | netsec/netsec-opnsense→5140 TCP (raw Suricata EVE and HAProxy JSON lines from OPNsense; source ranges 10.0.20.1/32, 10.0.10.1/32; see `network-security-monitoring.md`) |
| **10.0.20.210** (dedicated) | Cluster | crowdsec/crowdsec-lapi-edge→8080 TCP |
| **10.0.20.212** (dedicated) | Local | crowdsec/crowdsec-c2-mirror→41412 TCP (plain-text list of CrowdSec `c2-block` decisions for the Sofia Flint's `sofia_c2` sets; source range 192.168.1.1/32 since 2026-12-15, OPNsense before; see `network-security-monitoring.md`) |
| **10.0.20.216** (dedicated) | Local | crowdsec/crowdsec-ban-mirror→41412 TCP (plain-text list of CrowdSec `ban` decisions for the Sofia Flint's ban sets; source range 192.168.1.1/32; `stacks/crowdsec/modules/crowdsec/blocklist_mirrors.tf`) |
| **10.0.20.213** (dedicated) | Cluster | camera-import/sftpgo→22 TCP (SFTP from the Nikon Z5 II; LAN and tunnel only; see `docs/runbooks/camera-import.md`) |
| **10.0.20.214** (dedicated) | Local | tang/tang-dell-worker→80 TCP (Tang for the Dell worker's State volume, ADR-0045; source ranges 192.168.8.0/24, 10.0.10.0/24) |
| **10.0.20.215** (dedicated) | Local | wifi/wifi-proxy→443 TCP (the Device registry's sign-in proxy, nginx in front of the wifi app, for `devices.viktorbarzin.me` and `wifi.viktorbarzin.me`, where pages redirect to the new name and `/api/` stays for site-agent, so the app sees each device's own address; every device on a managed site's main LAN may reach it, see `london-site.md` "Device roles"). nginx answers 403 for `/api/registry/`, which only the `phpipam` and `claude-sessions` namespaces read in-cluster (`dns.md`, "Device registry names") |
| **10.0.20.213** (dedicated) | Cluster | camera-import/camera-import-sftp→22 TCP (SFTP inbox for the Nikon Z5 II, LAN and tunnel only; see `docs/runbooks/camera-import.md`) |

**Mailserver does NOT use a LB IP** — inbound mail enters via OPNsense HAProxy on `10.0.20.1:{25,465,587,993}` → NodePorts `30125-30128` (PROXY-v2; see "Mail Server" below). (Earlier revisions of this table wrongly listed mailserver on `.200` and KMS on `.200` — both corrected 2026-06-03.)

**OPNsense aliases** (`playbooks/files/opnsense/aliases.yml`) map to these IPs: `k8s_shared_lb`→.200, `technitium_dns`→.201, `k8s_kms_lb`→.202, `traefik_lb`→.203, `k8s_wireguard_lb`→.207 (plus a legacy `nginx`→.200 duplicate, cruft). NAT rules reference aliases, so repointing an alias cascades to its paired filter rule.

¹ **windows-kms is publicly WAN-exposed.** OPNsense forwards WAN TCP/1688 → `k8s_kms_lb` (.202) so any internet host can activate. The matching filter rule rate-limits per source (`max-src-conn 50`, `max-src-conn-rate 10/60`, `overload <virusprot>`). See `docs/runbooks/kms-public-exposure.md`.

#### LB-IP renumber checklist

These IPs are referenced by consumers that do **not** auto-follow when an IP moves — the 2026-05-30 Traefik `.200→.203` move broke five of them (cloudflared 502, woodpecker forge API, containerd pulls, the `.lan` + `.me` zones). **Before moving any LB IP, update every consumer below.** Bootstrap-critical literals (containerd mirror, PG state, node DNS) deliberately stay IP literals (DNS chicken-and-egg) — this list is their single source of truth.

- **`.203` Traefik:** assigner `stacks/traefik/modules/traefik/main.tf` · split-horizon translation `stacks/technitium/modules/technitium/main.tf` (`externalToInternalTranslation`) · prometheus apex-alert summary `stacks/monitoring/.../alert_rules/application-health.yaml` · containerd Forgejo mirror `playbooks/k8s-node-tuning.yml` (declared since 2026-09-03, applied by hand, and checked for drift by `scripts/k8s-node-drift-check` since 2026-09-05, every 6 h since 2026-12-30 — this entry said "reconciled hourly" in between, and nothing scheduled the playbook; previously the OOB per-node scripts `modules/create-template-vm/k8s-node-containerd-setup.sh` + `scripts/setup-forgejo-containerd-mirror.sh`, which never reconciled and left the six nodes with three different certs.d configurations) · cloudflared origin (already IP-independent → `traefik.traefik.svc`) · woodpecker forge alias (now reads the Traefik **ClusterIP** dynamically — no literal) · OPNsense NAT 80/443 → `traefik_lb`.
- **`.201` Technitium:** assigner `stacks/technitium/modules/technitium/main.tf` · DNS records `config.tfvars` (ns1/ns2/`viktorbarzin.lan`, dnscrypt forwarder) · `modules/create-template-vm/cloud_init.yaml` FallbackDNS · `scripts/provision-k8s-worker` · OPNsense NAT 53 (**literal `10.0.20.201`**, not the `technitium_dns` alias — known inconsistency).
- **`.202` KMS:** assigner `stacks/kms/main.tf` · OPNsense NAT 1688 → `k8s_kms_lb` · Cloudflare `vlmcs` public A → WAN → `.202`.
- **`.204` Frigate go2rtc:** assigner `stacks/frigate/main.tf` · go2rtc WebRTC ICE candidate in Frigate `config.yml` (on the `frigate-config` PVC, OOB — `webrtc.candidates: [10.0.20.204:8555]`) · HA-sofia Frigate integration `rtsp_url_template` (OOB — `rtsp://frigate:<password>@10.0.20.204:8554/{{ name }}`; go2rtc's RTSP login, Vault `secret/viktor#frigate_go2rtc_rtsp_password`, since 2026-12-06). **No DNS indirection**: go2rtc inserts the literal into the ICE host candidate and won't resolve a hostname (verified in go2rtc source), so the Service annotation is the single source of truth for this IP.
- **`.200` shared:** the 12 assigners above · HA London `Yiko camera` generic camera + `yiko_camera_ready` check (OOB in HA London config, `rtsp://…@10.0.20.200:8554/live`, `http://10.0.20.200:8080/snapshot.jpg`) · PG state backend `scripts/tg` + `scripts/migrate-state-to-pg` (`@10.0.20.200:5432`) · OPNsense NAT (shadowsocks/headscale-STUN/qbittorrent/xray) → `k8s_shared_lb`, outbound-NAT self rule.
- **`.207`:** free since 2026-12-15. It was the in-cluster roaming WireGuard (`stacks/wireguard`), retired with its forwards on the home router (51820, 88) and OPNsense (51820, alias `k8s_wireguard_lb`).
- **`.209` rustdesk:** OPNsense NAT (21115-21117/tcp + 21116/udp) → `rustdesk_lb`, and the same forwards on the home router · `stacks/technitium` internal `rustdesk.viktorbarzin.me` A record. Dedicated with ETP=Local so hbbs sees real peer addresses for hole punching.
- **`.205` coturn:** OPNsense NAT (TURN signaling 3478 tcp/udp + relay range 49152-49252/udp) → `coturn_lb` · `stacks/technitium` internal `turn.viktorbarzin.me` A record · `stacks/chrome-service` + `stacks/proxy` `COTURN_BACKEND_URL` (and the proxy's gluetun `FIREWALL_OUTBOUND_SUBNETS`). Moved off the shared `.200` on 2026-08-11: ETP=Cluster's SNAT made coturn see a node IP instead of the real peer, so it handed internal addresses out as STUN-derived candidates and no relay-based ICE pair could complete — both neko browsers sat at ICE `checking`. Same reasoning as Traefik's `.203`.

Critical services are scaled to **3 replicas**:
- Traefik (PDB: minAvailable=2)
- Authentik (PDB: minAvailable=2)
- CrowdSec LAPI
- PgBouncer
- Cloudflared

PodDisruptionBudgets ensure at least 2 replicas remain during node maintenance or disruptions.

### IPv6 Ingress (native, cluster dual-stack)

Since 2026-11-03 the cluster is dual-stack (`docs/plans/2026-11-02-cluster-dual-stack.md`). IPv6 enters over the Hurricane Electric 6in4 tunnel, which since 2026-12-15 ends on the Sofia Flint, not on OPNsense (see "IPv6 on the perimeter firewall" below). The Flint routes the HE prefixes to OPNsense's WAN, and OPNsense routes the /48 `2001:470:5a7f::/48` to VLAN 20 instead of proxying:

| Piece | Address | Notes |
|---|---|---|
| VLAN 20 | `2001:470:5a7f:20::/64` | OPNsense `::1`, nodes static `::100`-`::105` (`playbooks/k8s-node-ipv6.yml`), no RA |
| London | `2001:470:5a7f:8::/64` | On OPNsense's `wg0` (`::1`) and in the London peer's allowed IPs (`playbooks/files/opnsense/wireguard.yml`). Holds only dell-worker's Calico address `::20`; the London Flint routes it to the Precision (`london-site.md`, "IPv6 for dell-worker"). OPNsense passes VLAN 20 to this /64 and back, nothing else |
| Traefik VIP | `2001:470:5a7f:20::203` | `svc/traefik` and `svc/traefik-udp`, `RequireDualStack`, ETP Local; TCP 80/443 and UDP 443 (HTTP/3) |
| Mail VIP | `2001:470:5a7f:20::204` | `mailserver-v6`, IPv6-only, ETP Local, stock listeners 25/465/587/993; reached through an OPNsense IPv6 port forward from `::203`, because `mail.viktorbarzin.me` is one name for MX and webmail |
| Pods | `fd62:f088:7d06:100::/56` (ULA) | Calico pool `default-ipv6-ippool`, declared in `stacks/calico`. Calico runs without BGP: Felix programs every route to another node's pods, direct inside VLAN 20 and VXLAN to a node outside it, such as dell-worker, whose IPv6 VXLAN crosses the site tunnel to `2001:470:5a7f:8::20` |
| Services | `fd62:f088:7d06:96::/112` (ULA) | kube-apiserver `--service-cluster-ip-range` |
| MetalLB | `2001:470:5a7f:20::200`-`::220` | in the `default` pool with the IPv4 range |

The 28 non-proxied AAAA records point at `::203` (`public_ipv6` in `config.tfvars` and the `ingress_factory` and reverse-proxy factory defaults). The Flint passes only TCP 80/443 and UDP 443 to `::203` and the four mail ports to `::204`, and OPNsense repeats the same pass list on its WAN (`filter.yml`, the rules named "IPv6 in from the Flint", and the `::203` mail redirects in `nat_port_forwards.yml`, in `playbooks/files/opnsense/`). OPNsense also rejects new outbound IPv6 from VLAN 20, so node and pod traffic to the internet stays IPv4 (Go binaries ignore `gai.conf`). Traefik and Postfix/Dovecot see the real client IPv6 without PROXY protocol. Outbound mail stays IPv4.

The tunnel MTU matters for QUIC: quic-go (Traefik v3.7.14) sends 1280-byte UDP payloads at minimum, which do not fit a 1280-byte tunnel. HE's side of the tunnel was already 1480; pfSense's `gif0` was 1280 until 2026-11-03. The Flint's `he6` is 1480, and OPNsense advertises MTU 1480 on VLAN 10 (`radvd.yml`) so SLAAC hosts there size their packets for the tunnel.

**External checks** on mx2 (gatus `edge` group, Slack): `tcp://[2001:470:5a7f:20::203]:443`, `tcp://[2001:470:5a7f:20::203]:993`, and `ipv6 vip: http3 443`, an external endpoint fed every minute by `edge-h3-probe.timer` (`curl --http3-only` to `::203`), since gatus has no QUIC client.

**Defence layers, IPv4 and IPv6** (audited 2026-11-03, perimeter rows updated 2026-12-15; IPv6 goes through each layer IPv4 does):

| Layer | IPv4 | IPv6 |
|---|---|---|
| Perimeter (the Flint) | Forwards only the published ports to OPNsense WAN; CrowdSec bans dropped in the raw table | Chain `sofia_he6_fwd_in` passes only 80/443 TCP, 443 UDP to `::203` and 25/465/587/993 to `::204`; CrowdSec bans dropped in the raw table; everything else dropped |
| Second layer (OPNsense WAN) | The port forwards and their rules | The same pass list again, the rest to our prefixes blocked and logged |
| Anti-spoofing | Nothing outside the home LAN arrives with an RFC 1918 source | The Flint drops tunnel sources in `fc00::/7`, `ff00::/8`, `2001:470:5a7f::/48` and `2001:470:6f:43d::/64`, and lets only our prefixes leave |
| Suricata (IDS in pcap mode, alerts only; replaced pfSense's Snort) | on VLAN 10 (`vtnet1`) and VLAN 20 (`vtnet2`) only since 2026-11-11 (WAN dropped: every routed flow alerted twice; IPv6 from the internet is inspected as it enters VLAN 20; tuning in `docs/runbooks/opnsense.md`), ET Open plus the abuse.ch SSL Fingerprint Blacklist, Feodo Tracker and URLhaus lists; EVE alerts go to Loki through syslog (`tasks/opnsense/suricata.yml`) | IPv6 arrives on OPNsense WAN as plain IPv6, since the Flint ends the tunnel, and is inspected on VLAN 20. `HOME_NET` holds `2001:470:5a7f::/48`, `2001:470:6f:43d::/64` and the home LAN ULA |
| CrowdSec, node nftables bouncer | `ip crowdsec` table, single-address bans | `ip6 crowdsec6` table, single-address bans |
| CrowdSec, Traefik plugin | address and range bans | address and range bans; local IPv6 bans are copied to their /64 every 5 minutes (`crowdsec-reconciler` Deployment; the `crowdsec-ipv6-ban-widen` CronJob until 2026-12-27) |
| Rate limits | per client address | per client /64: `X-Client-Prefix` from the real-ip plugin, or `ipStrategy.ipv6Subnet = 64` where the limiter keys on the TCP peer |
| Proxy trust (real-ip, CrowdSec plugin, Traefik forwarded headers) | pod CIDR `10.10.0.0/16`, `10.0.0.0/8` | adds the pod ULA `fd62:f088:7d06:100::/56` (`fd62:f088:7d06::/48` for forwarded headers) |
| Source allowlists (`local-only`, `home-lans-only`) | `192.168.1.0/24`, `10.0.0.0/8` and the WG spoke LANs | `fc00::/7`, `fe80::/10` and the management VLAN's SLAAC prefix `2001:470:6f:43d::/64` (added 2026-11-09: the devvm reached `.lan` hosts over IPv6 from that prefix and got 403, which silenced its Loki shipping) |
| Outbound | NAT on the Sofia Flint, the only NAT since ADR-0049 | new outbound IPv6 from VLAN 20 is rejected, so egress stays IPv4 |

Known gap, shared by both families: the nftables bouncer's sets have no `interval` flag, so a range decision lands as its first address only (`23.91.105.0/24` is stored as `23.91.105.0`). Range bans are enforced by the Traefik plugin, which covers web traffic but not mail.

### Retired: the pfSense HAProxy IPv6 bridge

From 2026-03 to 2026-11-03 public IPv6 reached the cluster through HAProxy on pfSense, listening on the HE tunnel address `2001:470:6e:43d::2` and forwarding to the IPv4 cluster with PROXY protocol v2: first `socat` (until 2026-05-30, which masked every client as `10.0.20.1`), then a standalone HAProxy started by a boot `<shellcmd>` (down 2026-07-18 to 08-16 and 2026-10-23 to 11-02, both times because pfSense's nginx took `[::]:80`), and from 2026-11-02 six frontends in the HAProxy package. It was TCP only, so IPv6 clients were offered HTTP/3 (`alt-svc`) and could not use it. The six frontends, their `traefik_80` pool and the HE_IPv6 pass rules to the tunnel address were removed on 2026-11-03, once every AAAA record had moved to `::203`, and were not ported to OPNsense. HAProxy on OPNsense (`playbooks/files/opnsense/haproxy.yml`) keeps the IPv4 mail frontends and the SNI-routed internal `:443`, which is why Traefik still trusts PROXY v2 from `10.0.20.1`. OPNsense's GUI web server (lighttpd) listens on 8443 and also on `*:80` and `[::]:80` (checked 2026-11-10). Research and history: `docs/research/2026-11-02-reliable-ipv6-ingress.md`.

**Checking the native path:** `curl --resolve <host>:443:[2001:470:5a7f:20::203] https://<host>/` from outside (mx2 is the usual vantage, `docs/runbooks/external-vantages.md`), `curl --http3-only -6` for QUIC, `sofia-ipv6 check` and `ip6tables -S sofia_he6_fwd_in` on the Flint, and `pfctl -sr | grep 'on vtnet0' | grep inet6` on OPNsense. `ping6` is not a useful check of the services: both firewalls answer ICMPv6 regardless.

### IPv6 on the perimeter firewall

Since 2026-12-15 the Sofia Flint ends the HE tunnel and is the perimeter firewall for IPv4 and IPv6; OPNsense is the server firewall behind it (`GLOSSARY.md`, ADR-0048, plan `docs/plans/2026-12-15-sofia-perimeter-firewall.md`). The move fixed IPv6 uploads that stalled at about 327 KB: while OPNsense sent the 6in4 packets through the Flint's NAT, the hardware NAT chip built its tunnel entries with the private source `192.168.1.2`. With the tunnel ending on the Flint, the entries carry the public address and hardware NAT is on again.

| Piece | Value |
|---|---|
| Tunnel | HE tunnel 956057, `he6` (sit), local `eth2`'s DHCP address 176.12.22.76, remote `216.66.86.122`, MTU 1480. There is no endpoint updater: if the WAN address changes, update the client address at tunnelbroker.net |
| Tunnel /64 | `2001:470:6e:43d::/64`: HE `::1`, the Flint `::2`; IPv6 default route via `::1` |
| Link to OPNsense | Link-local on the home LAN segment: the Flint `br-lan` `fe80::2aee:52ff:fe56:8344` (MAC `28:ee:52:56:83:44`), OPNsense WAN `fe80::be24:11ff:fed7:3fba` (MAC `bc:24:11:d7:3f:ba`, fixed in VM 100's config). OPNsense's default IPv6 gateway `FLINT_GWv6` (`gateways.yml`) is the Flint's link-local. Each router keeps one public `/128` for its own traffic: the Flint `2001:470:5a7f:1::1`, OPNsense the WAN alias `2001:470:5a7f:1::2` (`misc.yml`, `virtual_ips`) |
| Routes on the Flint | `2001:470:5a7f::/48` and `2001:470:6f:43d::/64` via OPNsense's link-local on `br-lan` |
| Household | No RAs and no DHCPv6 from the Flint, and OPNsense advertises only the Matter ULA, so the household has no public IPv6 address |

No public `/64` sits on the home LAN segment. OPNsense's radvd advertises the `/64` of every IPv6 alias on an interface it advertises on, and skips `/128` aliases (`radvd.inc`). From 2026-12-15 to 2026-12-17 the link was `2001:470:5a7f:1::/64` with OPNsense's alias as a `/64`: radvd advertised it next to the ULA, and every household device took a public address with no route out. The Matter front-door lock lost its HA subscription about 50 times a day in that time. FreeBSD drops a neighbour solicitation whose source is not on-link, so with `/128` addresses the two routers must use link-local next hops.

All of it lives in `scripts/sofia-flint/`, installed by `provision.sh` and kept over firmware upgrades through `/etc/sysupgrade.conf`. Nothing runs `provision.sh` on a schedule (Router apply, GLOSSARY.md): an admin runs `homelab router apply sofia` from the devvm after landing a change to its files and after a firmware upgrade or a reset. The verb runs it from a fresh clone of infra master with the caller's Vault token and SSH key, then lists every repair (`changed:`) and warning. A run that stops part-way raises `RouterProvisionFailing` after an hour. The script never changes a setting a web UI owns; it warns:

| File on the Flint | Source | What it does |
|---|---|---|
| `/usr/bin/sofia-ipv6`, service `sofia-ipv6` | `sofia-ipv6.sh`, `sofia-ipv6.init` | Builds the tunnel, addresses and routes, then watches `ip monitor` and a 60 s tick and repairs any gap (`logread -e sofia-ipv6` shows `repairing: <gap>`). GL's sysctl restart applies `99-disable-ipv6.conf` and flushes every IPv6 address and route; the watcher puts them back within seconds. It reinstalls `kmod-sit` and `6in4` when a firmware upgrade removed them |
| `/etc/firewall.sofia-perimeter` | `sofia-perimeter.firewall` | A firewall include (`firewall.sofia_perimeter`, reload 1): the IPv6 pass list, the MSS clamp, proto 41 from HE only, no LAN host may run the tunnel, the ban and C2 rules. Runs under `flock` and waits for the xtables lock, because GL reloads the firewall several times at once while it boots |
| `/usr/bin/sofia-bans`, service `sofia-bans` | `sofia-bans.sh`, `sofia-bans.init` | Every 60 s pulls CrowdSec bans from the ban mirror `10.0.20.216:41412` into `sofia_ban4` and `sofia_ban6`, and CrowdSec `c2-block` decisions from the C2 mirror `10.0.20.212:41412` into `sofia_c2` and `sofia_c2_6`; hourly pulls Feodo Tracker's recommended list into `sofia_feodo`. It swaps a ban or Feodo set only on HTTP 200 with at least half the current entries. The C2 list expires to nothing as a matter of course, so it is swapped in at any size, and the mirror's `404 no decisions available` counts as an empty list |
| `/etc/dnsmasq.servers` | `provision.sh` | Per-domain DNS: `viktorbarzin.lan` and the private reverse zones to Technitium. The upstreams (GL's DNS page) and the DNS each subnet hands out (GL's Subnet page: main `192.168.1.1`, guest Quad9) are GL UI settings; `provision.sh` warns when they differ ("LAN client DNS path" above) |
| `/usr/lib/lua/prometheus-collectors/sofia_blocklists.lua` | `sofia_blocklists.lua` | Exports `sofia_blocklist_last_success_timestamp_seconds{list}` and `sofia_blocklist_entries{set,family}` |
| `/usr/lib/lua/prometheus-collectors/sofia_kmwan.lua` | `sofia_kmwan.lua` | Exports `sofia_kmwan_online{interface}` from `/proc/gl-kmwan/config` ("Backup WAN through rpi-sofia" below) |
| `network.secondwan`, `network.sofia_backupwan_vlan`, `network.sofia_backupwan_gw` | `provision.sh` | The backup WAN: VLAN 40 on switch0 ports `1t 5t`, `eth1.40` `172.31.255.5/30`, gateway rpi-sofia `172.31.255.6` with a permanent ARP entry ("Backup WAN through rpi-sofia" below) |
| service `sofia-tailscale`, `/usr/bin/sofia-tailscale`, `/etc/hotplug.d/kmwan/50-sofia-tailscale`, firewall `sofia_tailnet*`, `sofia_lan_tailnet`, `sofia_lan_tsport` | `sofia-tailscale.init`, `sofia-tailscale.sh`, `sofia-tailscale.kmwan`, `provision.sh` | The router on the tailscale.com tailnet ("Tailscale on the home router" below) |
| `network.sofia_transit` | `provision.sh` | The transit link to OPNsense (ADR-0049): `172.31.255.1/30` on `br-lan`, a second subnet on the untagged home LAN segment beside `192.168.1.1/24`. OPNsense's WAN is `172.31.255.2/30`. An interface of its own, so GL's LAN page cannot drop it |
| `network.sofia_rt_*` | LuCI, Network > Routing | IPv4 routes via OPNsense `172.31.255.2`: 10.0.0.0/8, Valchedrym 192.168.0.0/24, Mladost 3 192.168.3.0/24, London 192.168.8.0/24, 192.168.9.0/24 (guest) and 192.168.10.0/24; and the Vermont complex alias 10.77.1.0/24 via rpi-sofia `192.168.1.10`. Each has `source 192.168.1.1`, so the Flint's own traffic keeps the address the ban mirror and Technitium's split horizon expect. `provision.sh` creates a missing one and never changes one that exists. netifd can lose a route whose options change on reload (it adds the new one before it deletes the old); `/usr/bin/sofia-routes` (`sofia-routes.sh`) puts back any uci route the kernel lacks, after each interface event (`/etc/hotplug.d/iface/95-sofia-routes`) and every minute from cron |
| `/etc/sysctl.d/90-sofia-transit.conf` | `provision.sh` | `send_redirects` off on `br-lan`: a home host's packet for 10/8 enters and leaves on `br-lan`, and a redirect would send the host to OPNsense directly, which makes the path one-sided again |
| `/etc/config/port_forward` | GL UI, Security > Port Forwarding | The IPv4 port forwards ("Port forwards" below); `provision.sh` compares them with `forwards.py`'s list |
| `network.bgwg`, firewall `sofia_bgwg*` | `provision.sh` | The break-glass WireGuard on UDP 51830 (`docs/runbooks/breakglass-ssh.md`, "Break-glass WireGuard on the Flint") |
| `/etc/dropbear/authorized_keys` | `provision.sh` | The break-glass host's root key `breakglass-host->sofia-router-root` (Vault `secret/breakglass` `router_root_ssh_public_key`; dropbear 2024.86 has no `from=` option, so only the tailnet policy limits who reaches it), and four restricted keys: netsec's AdGuard Home collector (`stacks/netsec/files/sofia_agh_querylog.sh` only, public half Vault `secret/netsec` `agh_flint_ssh_pub`), the weekly config backup (`sysupgrade -b` only), phpIPAM's importer (`stacks/phpipam/files/sofia_flint_dump.sh` only, public half derived from Vault `secret/viktor` `phpipam_flint_ssh_key`) and Infra's Network view (`stacks/infra-map/files/sofia_flint_topology.sh` only, a daily read, plus at most one Read now press a minute, with no ping sweep, that prints allowlisted uci options and no secrets; public half derived from `secret/infra-map` `flint_ssh_key`) |

The UPS's SNMP card (`192.168.1.5`, `ups.viktorbarzin.lan`) answers only the managers on its NMS list, set in its web UI (`https://192.168.1.5`, Config > SNMP; login in Vault `secret/viktor` keys `sofia_ups_web_*` and Vaultwarden item `ups`). The list takes single addresses, not subnets. Since 2026-12-23 it holds the cluster nodes `10.0.20.100` to `10.0.20.109` (snmp-exporter polls from its node's address through Calico natOutgoing; six nodes, four spare), the NAS `192.168.1.13` (DSM reads the UPS for its battery-mode mail and safe shutdown), rpi-sofia's wired `192.168.1.10` and Wi-Fi `192.168.1.16` (the R730 power watchdog) and two older `192.168.0.x` entries, all read-only. The Flint routes the polls without NAT. A node outside `.100`-`.109` needs its own entry, or `UPSMetricsMissing` fires when snmp-exporter lands on it.

Bans are dropped in the raw table (`-i eth2` and `-i he6`), before conntrack and NAT, because GL accepts port-forwarded and UPnP connections ahead of its zone rules. Hardware NAT forwards an established flow without the rules, so a new ban stops new connections only. Forwarded connections to an address in `sofia_feodo`, `sofia_c2` or `sofia_c2_6` are rejected and logged with the prefix `sofia-c2: `, whatever their source (household, OPNsense's VLANs, the tailnet exit node, the WireGuard sites) and whichever WAN they would leave by. Until 2026-12-15 the Flint matched Feodo on `eth2` only, and OPNsense blocked the CrowdSec C2 list for VLAN 10 and 20 only, in alias `crowdsec_c2`. GL's `ssh_wan6` and `https_wan6` rules are deleted and its IPSec rules are IPv4 only. Alerts: `FlintSofiaBanListStale`, `FlintSofiaC2ListStale`, `FlintSofiaFeodoListStale`, `CrowdSecBanMirrorNotPulling`, `CrowdSecC2MirrorNotPulling`.

### Backup WAN through rpi-sofia

Since 2026-12-26 the home router has a second internet line: the Vermont complex's Prolan line, reached through rpi-sofia. Plan: `docs/plans/2026-12-26-home-resilience.md`, "Two internet lines".

```
Flint eth1.40 172.31.255.5 ──VLAN 40, tagged on the Pi's cable (switch0 port 1)──▶ rpi-sofia eth1
  └▶ netns guestns: backupwan 172.31.255.6 ── table 40 ── NAT out eth0 192.168.1.2 ──▶ complex gateway 192.168.1.1 ──▶ Prolan, public 2.56.52.209
```

| Part | How |
|---|---|
| Router side | GL's interface `secondwan`, already a member of kmwan (GL's multi-WAN, failover mode, metric 15, ping tracking of 1.1.1.1, 8.8.8.8 and two OpenDNS addresses) and of the `wan` zone (masquerade), is `eth1.40`, static `172.31.255.5/30`, gateway `172.31.255.6`. VLAN 40 is `network.sofia_backupwan_vlan` (switch0 ports `1t 5t`); `provision.sh` owns both, because GL's Multi-WAN page cannot pick a VLAN device, and adds the VLAN to the live switch with `swconfig` |
| Neighbour entry | `network.sofia_backupwan_gw` (`provision.sh`) is a netifd `neighbor` section that makes `172.31.255.6` a PERMANENT ARP entry on `eth1.40`, with the MAC of the Pi's USB Ethernet adapter (`00:e0:4c:06:44:60`, r8152). kmwan's probes bypass the kernel's neighbour layer, so a dynamic entry looked unused, and the neighbour GC deleted it whenever the IPv4 table grew past `gc_thresh1` (128 entries, mostly FAILED ones for absent LAN addresses). kmwan then sent nothing on the VLAN and marked `secondwan` offline for 3 s, about 40 times a day, deleting LAN conntrack entries at each status change (infra#352). A new adapter on the Pi needs its MAC in `provision.sh`, or the line stays down and `FlintSofiaBackupWanDown` fires. `provision.sh` warns when the entry is not PERMANENT |
| Who uses it | kmwan moves the router to it only while A1 fails its pings, and back when A1 answers. `sofia-perimeter` chain `sofia_backupwan` (FORWARD `-o eth1.40`) passes the whole flat: the home LAN `192.168.1.0/24`, the guest Wi-Fi `192.168.11.0/24`, the IoT Wi-Fi `192.168.12.0/24`, the networks behind OPNsense `10.0.0.0/8` (the devvm and the cluster keep their internet) and OPNsense's transit address `172.31.255.0/30`. It rejects the rest, logged with the prefix `sofia-backupwan: `. Until 2026-12-26 it passed only the home LAN and the guest Wi-Fi. The router's own traffic (AdGuard Home's upstreams, Tailscale, kmwan's probes) uses it. The HE tunnel never does: raw OUTPUT drops proto 41 on `eth1.40`, because HE accepts the tunnel from A1's address only |
| On a switch | kmwan runs `/etc/hotplug.d/kmwan/*` with `INTERFACE` and `STATUS`. `50-sofia-tailscale` logs `sofia-kmwan: <interface> <status>`, drops the proto 41 conntrack entry, drops flows masqueraded to `172.31.255.5` when A1 comes back (they would hang), and makes tailscaled rebind and reconnect. Other flows that started before a switch hang until the application retries |
| Pi side | `backup-wan.service` (`playbooks/rpi-sofia-netmap.yml`, third play; After, Requires and PartOf `camera-net.service`) creates the VLAN on `eth1` and moves it into `guestns` as `backupwan`. Only packets arriving on `backupwan` use table 40 (`ip rule iif backupwan`, priority 1040; default via the complex gateway); guestns' own default route, the camera DNAT, the NETMAP alias and home-uplink-watch's temporary routes are unchanged. guestns' existing `POSTROUTING -o eth0 -j MASQUERADE` NATs it. Chain `BACKUP_WAN_FWD` forwards only `172.31.255.5` to non-complex addresses and replies back; the complex side cannot open connections to the VLAN, and `BACKUP_WAN_IN` admits only ping to the Pi |
| Rate cap | 60 Mbit/s each way, because the complex cameras share the Pi's 100 Mbit/s leg: HTB on `backupwan` (download) and on guestns `eth0`, where camera and home traffic (class 1:20, priority 0) may use the whole link and marked backup traffic (class 1:10) at most 60 Mbit/s. Measured 2026-12-26 from the router: 55.7 Mbit/s down, 49.7 Mbit/s up (A1: 256 Mbit/s down) |
| Boot | `camera_net_setup2.sh` waits for the home router (`ping -I eth1 192.168.1.1`), not the internet: with A1 down at boot the internet comes back only once guestns exists |
| Alerts | `FlintSofiaOnBackupWan` (critical, 1 m) while kmwan sees `wan` offline and `secondwan` online; `FlintSofiaBackupWanDown` (warning, 15 m) while `secondwan` is offline or untracked. Both read `sofia_kmwan_online`. The cluster uses the backup line too, so Slack gets the alert during the outage |

A failover test on 2026-12-26 (kmwan `force_dead wan` for 70 s): household lookups and HTTPS from `192.168.1.127` moved to `2.56.52.209` within 2 s, with one DNS timeout at the switch; the devvm's HTTPS failed for the whole window, because homelab traffic was then rejected on the backup line; the break-glass host lost the tailnet path for about 3 s at each switch. Test it the same way: `. /lib/functions/kmwan.sh; force_dead wan`, then `restore_detect wan`, or run the whole drill, which reverts itself and measures each case: `docs/runbooks/home-resilience-drill.md`.

### Tailscale on the home router

Since 2026-12-26 the Flint is node `sofia-router` (`tag:sofia-router`, `100.104.225.3`) on Viktor's tailscale.com tailnet `tail87ee0.ts.net` (not Headscale), subnet router for `192.168.1.0/24`: the break-glass host's way into the home LAN (`docs/runbooks/breakglass-host.md`). Policy and keys: `stacks/breakglass/tailscale.tf`.

- It runs GL's tailscaled binary (1.92.5) from its own procd service `sofia-tailscale`: state in `/etc/sofia-tailscale` (kept over firmware upgrades), socket `/var/run/sofia-tailscale/tailscaled.sock`, tun `tailscale1`, UDP port 41642, logs in RAM (`TS_LOGS_DIR`). The CLI is `sofia-tailscale` (plain `tailscale` talks to GL's app). GL's Tailscale app stays off: its init script's boot link is removed, and `provision.sh` warns if `tailscale.settings.enabled` is 1. That app rewrites dnsmasq's domain to the ts.net suffix and runs `tailscale up --reset --accept-routes` on every interface event; its hotplug script does nothing while the flag is unset.
- Preferences: `--advertise-routes=192.168.1.0/24 --accept-routes=false --accept-dns=false --netfilter-mode=off`. With netfilter off, tailscaled makes no `ts-*` chains (GL's `tailscaled --cleanup` would delete them); firewall zone `tailnet` (device `tailscale1`, input accept, forward reject, forwarding to `lan`) and the `sofia-perimeter` SNAT of `100.64.0.0/10` to `192.168.1.1` on `br-lan` replace them, so the PVE keys' `from="192.168.1.1"` still holds. Rules `Block-LAN-to-tailnet` and `Block-LAN-to-tailscaled` keep the LAN out. tailscaled adds only its policy rules (5210-5270) and table 52 (`100.80.25.95`, `100.100.100.100`); the main table's routes via OPNsense stay as they are.
- Login: `provision.sh` runs `tailscale up` with Vault `secret/breakglass` `sofia_router_authkey` (single-use, spent) only while the backend state is `NeedsLogin`; otherwise it only checks state and preferences. The node key does not expire, so a reboot or a service restart needs no key (a restart reconnected in 2 s on 2026-12-26). A reset router needs a new key in Vault first.
- The connection to the break-glass host goes direct when both ends can reach each other's UDP port, otherwise through DERP (Frankfurt); nothing on the WAN is opened for it.

### SSH on 443 (Bastion)

`ssh.viktorbarzin.me` (non-proxied A/AAAA) is a jump-only sshd reachable on port 443 with SSH carried inside TLS, for networks that only allow outbound HTTPS. An `IngressRouteTCP` on the `websecure` entrypoint matches ``HostSNI(`ssh.viktorbarzin.me`)``, terminates TLS with the default wildcard certificate and forwards plain TCP to the `bastion` pod. Traefik tries TCP routers before HTTP routers on a shared entrypoint, and a specific `HostSNI` claims only that hostname, so every other request on 443 continues to the HTTP routers. No firewall change was needed on pfSense, and OPNsense carries the same rules: the 443 `rdr` (IPv4) and the HE_IPv6 pass rule to Traefik's `::203` (IPv6) deliver to Traefik.

From the bastion, clients `ProxyJump` to devvm (10.0.10.10), OPNsense (10.0.20.1) or the Proxmox host (192.168.1.127) on 22 only, enforced by sshd `PermitOpen` and a Calico egress policy with an explicit Deny (a Kubernetes egress NetworkPolicy has no effect in tier 3-edge/4-aux namespaces while `wave1-egress-observe-tier34` allows all egress at order 2000). Keys only, no shell, one account per client from Vault `secret/bastion`, a Traefik `inFlightConn` cap of 4 per client IP, and a Slack post per login. sshd sees Traefik's pod IP rather than the client's. The entrypoint's `readTimeout` does not cut long sessions: Traefik clears that read deadline once a connection is routed, and `writeTimeout` is 0. Runbook: [bastion-ssh.md](../runbooks/bastion-ssh.md); design: [2026-09-28-ssh-bastion-443-design.md](../plans/2026-09-28-ssh-bastion-443-design.md).

Since Calico 3.33 (2026-10-12) tigera-operator places every pod in `calico-system` behind its own `calico-system` policy tier (order 100, end-of-tier Deny, plus a `calico-system.default-deny` policy). The operator's allow rules admit the kube-controllers metrics port 9094 only from Tigera's own Prometheus namespace, so `stacks/calico` adds `calico-system.allow-prometheus-kube-controllers-metrics` in the same tier for our Prometheus server in `monitoring`. Any other new traffic into `calico-system` needs an allow in that tier too: a Kubernetes NetworkPolicy sits in the later `default` tier and is never reached. Edits to the operator's own policies are reverted on reconcile.

Calico 3.32 removed AdminNetworkPolicy and BaselineAdminNetworkPolicy (`policy.networking.k8s.io/v1alpha1`) enforcement. The CRDs are still served and the objects still apply cleanly, but they match no traffic. Cluster-scoped admin policy must be a `ClusterNetworkPolicy` (`v1alpha2`, `spec.tier: Admin` or `Baseline`; ports go under `protocols[].tcp.destinationPort`, and the allow action is `Accept`). Found in infra#123, where the devvm Lobby-port ANPs had silently stopped working.

### New pods wait until Calico has programmed their network

Felix, the Calico agent on each node, programs a new pod's interface (its iptables chains and its route) after the CNI plugin has created it. Until Felix finishes, the node drops the pod's packets. The CNI plugin waits for Felix's endpoint status file before it lets the containers start, for at most 30 seconds (`linuxPolicySetupTimeoutSeconds = 30` on the `Installation`, `stacks/calico`; `policy_setup_timeout_seconds` in each node's CNI config). After 30 seconds the plugin logs `Error waiting for endpoint to become ready. Unblocking pod creation...` and starts the containers anyway.

The wait is set because Felix is slow when many CronJob pods start together at :00 and :30. Each iptables apply then takes 1 to 3 seconds and the updates queue. On 2026-12-08, over 24 hours, 5,833 new pods took 0.5 s at the median, 6.3 s at p99 and 19.8 s at most to be programmed, and 68 of the 95 pods that took over 5 s started at :00. Before the wait, a pod's first packet, nearly always a DNS lookup, could leave before its interface was programmed: the netsec CronJobs failed with `Could not resolve host` while NodeLocal DNSCache and CoreDNS answered every query they received.

### terminal-api (Terminal Lobby machine API)

`terminal-api.viktorbarzin.me` (non-proxied A/AAAA) exposes Terminal Lobby's HTTP APIs to programs on the internet, first Meta Muse, without Authentik. Traefik routes an explicit path list (agent-api `/v1/` and `/openapi.json`, tmux-api minus its unauthenticated `/metrics`/`/health`/`/push*`/`/internal/`, session-events, file-api, skills-api) to the devvm and never routes ttyd or clipboard-upload. Layers: CrowdSec bouncer, identity headers stripped and no proxy secret injected (so only a Lobby bearer token authenticates), a per-client rate limit and concurrency cap, then Lobby's bearer check. There is no source-IP allowlist (removed 2026-10-07: Muse's egress moves between shared ranges, WARP then Fastly, and the list refused it each time). A CrowdSec scenario bans after repeated 401s; a Loki-ruler alert on refused tokens and a Prometheus alert on 403 volume post to Slack. A ClusterNetworkPolicy (tier Admin; Calico 3.32+ no longer enforces AdminNetworkPolicy, infra#123) keeps every namespace except traefik off the devvm Lobby ports, because Calico SNATs pod egress to the node addresses the devvm's nftables admits. Runbook: [terminal-api.md](../runbooks/terminal-api.md).

### IPv6 on the Sofia home LAN (ULA for Matter)

The home LAN (192.168.1.0/24) carries a private IPv6 prefix, `fdfe:e989:d3ce:1::/64`,
so that Matter devices have an address to talk on (infra #102, 2026-09-23). Matter is
IPv6-only, and the front-door lock (ASSA ABLOY/Yale, `192.168.1.61`, the only Matter node
on ha-sofia) does not answer on its link-local address, so it needs a routable prefix on
the LAN to be reachable from Home Assistant.

| | |
|---|---|
| Prefix | `fdfe:e989:d3ce::/48`, an RFC 4193 ULA with a global ID generated 2026-09-23. Subnet `1` is the home LAN. |
| Advertised by | OPNsense radvd on WAN (`vtnet0`, static `fdfe:e989:d3ce:1::1/64`), from link-local `fe80::be24:11ff:fed7:3fba` (MAC `bc:24:11:d7:3f:ba`) |
| RA contents | prefix on-link and autonomous (SLAAC), valid 86400 s, preferred 14400 s; router lifetime 0, default preference low; M and O flags off; no RDNSS or DNSSL; no `route ::/0` option since the cutover (see below); MTU 1500 |
| RA interval | 10 to 30 s. At the default of 200 to 600 s, which pfSense used and OPNsense's playbook falls back to when no interval is set, the lock slept through the first RAs; it configured its address within 80 ms of the first RA that reached it awake. |
| Declared in | `playbooks/files/opnsense/radvd.yml` (the `wan` entry), applied by `playbooks/opnsense.yml --tags radvd`. On pfSense it was `scripts/pfsense-sofia-lan-ula-ra.php` |

The LAN still has no IPv6 internet, and hosts keep using IPv4 for anything off the LAN.
A host whose only IPv6 source address is a ULA sorts IPv4 first for any name that has an
A record (RFC 6724 rule 5), and Android does not count a ULA as IPv6 connectivity at all.
Public IPv6 for the cluster arrives over the HE tunnel on the Flint (see "IPv6 on the perimeter firewall").

**The `route ::/0` option, pfSense only.** pfSense's RA generator (`services_radvd_configure()` in
`/etc/inc/services.inc`) added a default route information option (RFC 4191) to every RA
and had no setting that left it out. Hosts that honour RFC 4191, including Linux
kernels, Windows and NetworkManager (so ha-sofia), therefore installed a low-preference IPv6
default route via pfSense despite router lifetime 0, and radvd logged
`route 0::/0 lifetime (1800) conflicts with AdvDefaultLifetime (0), default routes will flap!`
for it. OPNsense's radvd adds no route option unless asked (`radvd.yml`), and the live
`/var/etc/radvd.conf` has no `route` block for `vtnet0` (checked 2026-11-10).

**Change the RA in `radvd.yml`, not in the GUI.** On pfSense, saving the WAN tab of
Services > Router Advertisement changed the router lifetime: its Router lifetime input had
`min=1`, so the browser refused the configured 0, and clearing the field gave 1800 s, which
made pfSense a default router for the LAN. OPNsense's GUI has not been checked for the same
behaviour; edit the YAML and run the playbook instead.

**The home router sends no RAs.** The Flint 4 that replaced the AX6000 on 2026-12-15 has
`dhcp.lan.ra` disabled and GL's IPv6 off, so OPNsense's RA is the only one on the LAN; the
Matter lock updated in Home Assistant after the swap. The AX6000 had kept advertising a
stray `2002::/64` with router lifetime 1800 from an old static address, and its LAN prefix
field could not hold a ULA.

**If native IPv6 from A1 returns**, keep the ULA. The Matter Server prefers a ULA over a
global address, and the ULA stays the same when the ISP prefix changes. The router
lifetime and the low route preference above leave the default route to the real router.

**Matter address order.** The Home Assistant Matter Server (matter.js 0.17.x) tries a
node's link-local address first, then ULA, then global, and waits 45 s before starting the
next attempt. For this lock a reconnect can spend about 45 s on the link-local address
before it uses the ULA.

**Checking it**:
- OPNsense: `grep -A25 'interface vtnet0' /var/etc/radvd.conf`.
- PVE host: `tcpdump -i vmbr0 -nn -vv 'icmp6 and ip6[40]==134 and ether src bc:24:11:d7:3f:ba'`
  shows the RA every 10 to 30 s.
- ha-sofia: `ip -6 addr show dev enp0s19` lists an `fdfe:e989:d3ce:1:` address, and
  `ping -6 fdfe:e989:d3ce:1:b244:9cff:fe14:de5` reaches the lock when its radio is awake.
  The lock is battery-powered and sleeps between beacons, so expect loss and up to about
  1 s of latency.

### Container Registry Pull-Through Cache

**Location**: Registry VM at 10.0.20.10

Docker Hub and GitHub Container Registry (GHCR) are mirrored locally to avoid rate limits and improve pull performance:
- **docker.io**: Port 5000
- **ghcr.io**: Port 5010

Containerd on all K8s nodes uses `hosts.toml` to redirect pulls to the local cache transparently.

**Caveat**: The cache holds stale manifests for `:latest` tags, which can cause version skew. Always use **versioned tags** (e.g., `python:3.12.0` or `app:abc12345`) in production.

## Configuration

### Terraform Stacks

| Stack | Path | Resources |
|-------|------|-----------|
| OPNsense | `stacks/opnsense/` | VM 100 (bpg/proxmox) with pfSense's MACs pinned; its configuration is `playbooks/opnsense.yml`, not Terraform |
| Technitium | `stacks/technitium/` | Deployment, Service, PVC |
| Traefik | `stacks/platform/` (sub-module) | Helm release, IngressRoute CRDs |
| CrowdSec | `stacks/crowdsec/` (+ the Traefik plugin in `stacks/traefik/`) | Helm release, LAPI + agent; `cs-firewall-bouncer` DaemonSet (nftables, direct hosts + non-HTTP) + the in-process `crowdsec` entrypoint middleware (all HTTP, incl. proxied) |
| Authentik | `stacks/authentik/` | Helm release, ingress, OIDC configs |
| MetalLB | `stacks/platform/` (sub-module) | Helm release, IPAddressPool |
| Cloudflared | `stacks/cloudflared/` | Deployment (3 replicas), tunnel config; runs `--no-autoupdate` (in-place self-updates exited the pods and severed all tunnel WebSockets, 2026-06-09/10) |
| ingress_factory | `modules/ingress_factory/` | IngressRoute + middleware chain |
| terminal-api | `stacks/terminal/terminal_api.tf`, `stacks/terminal/devvm_lobby_anp.tf` | IngressRoute + middlewares (header strip, rate limit, in-flight cap), agent-api Service/Endpoints, ClusterNetworkPolicies `devvm-lobby-ports*` (tier Admin), Cloudflare A/AAAA `terminal-api` |
| Bastion | `stacks/bastion/` | sshd Deployment, IngressRouteTCP + MiddlewareTCP on `websecure`, NetworkPolicy, ExternalSecret, Cloudflare A/AAAA `ssh` |

### Key Configuration Files

**OPNsense** (runbook: `docs/runbooks/opnsense.md`):
- Config: the VM in Terraform (`stacks/opnsense`); the configuration in `playbooks/files/opnsense/*.yml`, applied over the OPNsense REST API by `playbooks/opnsense.yml`; interface assignment and addresses, which have no API, by `scripts/opnsense-production-config.py`
- DHCP: Kea DHCP4 on the three internal segments (VLAN 10 = 10.0.10.0/24, VLAN 20 = 10.0.20.0/24, dCCTV = 10.0.30.0/24), declared in `dhcp.yml`; leases in `/var/db/kea/kea-leases4.csv`. WAN/192.168.1.0/24 is served by the Flint 4 home router, and OPNsense's Kea has no WAN subnet.
- **DNS option 6** (per-subnet, WS E 2026-04-19):
  - 10.0.10.0/24 → `10.0.10.1, 94.140.14.14` (internal Unbound + AdGuard Home public fallback)
  - 10.0.20.0/24 → `10.0.20.1, 94.140.14.14`
  - 192.168.1.0/24 → `192.168.1.1` (served by the home router, which forwards to Technitium with Quad9 as its fallback; since 2026-12-15)
  - Rationale: VLAN clients survive an internal resolver outage by falling through to AdGuard (`94.140.14.14`) — confirmed via null-route drill on 2026-04-19. Household clients get the same from the Flint's Quad9 fallback.
- 53 MAC→IP reservations on the Flint 4 (`dhcp.sofia_h_*`, 2026-12-26), 51 for 192.168.1.0/24 and 2 for the guest net 192.168.11.0/24; 52 of them carried over from the AX6000 on 2026-12-15. While the Device registry has Sofia at observe they are set in GL's UI. Once an admin flips Sofia to manage on `/admin/sites`, the registry imports the 51 main-LAN sections on the first managed report (a section with two MACs stays one Known device and one reservation) and from then on edits them by MAC, two ways; the guest-net sections stay out of it (Sofia Flint, "site-agent" below)
- DHCP DDNS: not configured on OPNsense (see "IPAM & DNS Auto-Registration"). On pfSense, Kea DHCP-DDNS sent **TSIG-signed** RFC 2136 updates to Technitium (key `kea-ddns`, HMAC-SHA256; secret in Vault `secret/viktor/kea_ddns_tsig_secret`) from a hand-managed `/usr/local/etc/kea/kea-dhcp-ddns.conf`, until pfSense dropped the settings on 2026-07-18. Zone `viktorbarzin.lan` + reverse zones require both a firewall-source IP AND a valid TSIG signature.
- Firewall rules (`filter.yml`): Allow K8s egress, block inter-VLAN by default

**Sofia home router** (GL.iNet Flint 4 GL-BE14000, GL firmware 4.9.4, at `192.168.1.1` since 2026-12-15; it replaced the TP-Link Archer AX6000):
- Ports: WAN/LAN1 = ISP (multi-gig `eth2`); WAN/LAN2 = rpi-sofia `eth1` (switch0 port 1, 1 Gbit/s; untagged home LAN plus VLAN 40 tagged for the backup WAN); LAN3 free; LAN4 and LAN5 = alarm (100 Mbit/s); LAN6 = R730 `eno1`; LAN7 = TL-SG105PE P1; LAN8 = NAS; LAN9 free; SFP+ free. LAN6 to LAN9 must carry the R730 and the switch, because only they pass VLAN 30 (see CCTV Segment).
- WAN: DHCP with client ID `01:` + the cloned WAN MAC `10:fe:ed:9b:7d:3e`. The ISP binds the lease to the client ID; without it, the first swap attempt got an offer and never an acknowledgement.
- Perimeter firewall: it ends the HE IPv6 tunnel and drops CrowdSec bans and Feodo C2 traffic (see "IPv6 on the perimeter firewall").
- Hardware NAT (`mtkhnat`) is on. It was off from the swap until the tunnel moved to the Flint, because the chip broke the 6in4 tunnel that OPNsense sent through this NAT. With it on, IPv4 downloads reach 33 MB/s against 12 MB/s on the CPU. IPv6 UDP into `he6` stays on the CPU: the chip binds it as an `IPv6_6RD` entry that loses most of the flow, so HTTP/3 over IPv6 stalled after about 50 KB (2027-01-01) while TCP and IPv4 were fine. `sofia-perimeter` marks those packets `0x99` in chain `sofia_he6_udp_cpu`, the mark the `mtkhnat` driver never binds.
- Connection table: `nf_conntrack_max` 65536 from `/etc/sysctl.d/90-sofia-conntrack.conf` (GL ships 23768; the table peaked at 19,733 on 2026-12-15). Alert `FlintSofiaConntrackHigh` above 85%.
- Guest Wi-Fi is its own subnet, `192.168.11.0/24`, isolated from the LAN (the AX6000's guest shared 192.168.1.0/24). Guest reservations: RE305 `192.168.11.9`, intercom Wi-Fi `192.168.11.205`.
- No IPv6 router advertisements (`dhcp.lan.ra` disabled); OPNsense advertises the LAN ULA (see IPv6 on the Sofia home LAN).
- Port forwards: GL's page Security > Port Forwarding, stored in `/etc/config/port_forward` (names `GL-<service>_<port>`), 22 forwards since 2026-12-23. GL's kernel module `port_forward.ko` does the DNAT, not fw3, and hardware NAT offloads the flows. The list must match OPNsense's (ADR-0049, amended 2026-12-18): `scripts/sofia-flint/forwards.py` renders the entries of `playbooks/files/opnsense/nat_port_forwards.yml` that have a `public:` list, plus its `opnsense_services` (WireGuard hub UDP 51821, tailscaled UDP 41641), each to the same port on OPNsense's `172.31.255.2`, and `provision.sh` prints a WARNING for each forward missing from the page or not in the list. A new public forward goes into `nat_port_forwards.yml` and GL's page both. GL's form takes at most 100 ports, so `forwards.py` splits the TURN relay range 49152-49252 into 49152-49251 and 49252. Internal-only forwards, such as DNS to Technitium, have no `public:` and stay off the Flint. No forward ends on the home LAN: the break-glass SSH forward (TCP 52222 to the Proxmox host) closed on 2026-12-23, step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`; break-glass goes over the WireGuard `bgwg`. GL's module DNATs a home LAN host's connection to the public address but does not source-NAT it, so `sofia-perimeter` source-NATs that hairpin to 192.168.1.1 for `192.168.1.0/24` as it does for `10.0.0.0/8`, the transit link and the WireGuard site LANs. The weekly `sysupgrade -b` archive holds a copy.
- LuCI: `https://192.168.1.1:8443` (uhttpd, LAN only; WAN 8443 is closed), installed on 2026-12-18 from GL's page System > Advanced Settings, with `luci-app-upnp`, `luci-app-ddns` and `luci-proto-wireguard` from GL's feed. It owns the static routes, UPnP and No-IP DDNS. Its Network > Interfaces page first asks to convert GL's `ifname` options and restart the network: never press Continue, because GL's own scripts read those options. So the transit and UPS interfaces and the break-glass WireGuard stay in `provision.sh`. A GL firmware upgrade removes the LuCI packages; `provision.sh` warns until they are back.
- Cutover script and plan: `scripts/sofia-flint/cutover.py`, `docs/plans/2026-12-14-sofia-flint4-cutover.md`
- Metrics: `prometheus-node-exporter-lua` with the netstat, openwrt and thermal collectors on `:9100`; Prometheus job `flint-sofia`, scraped every 30 s. `ScrapeTargetDown` covers a GL firmware upgrade, which removes opkg packages and the copied collectors. The feed's `wifi_stations` package exports nothing here, because GL runs the MediaTek Wi-Fi outside netifd. `scripts/sofia-flint/wifi_stations.lua` replaces it: it reads the `ra*`/`rai*`/`rax*` interfaces through iwinfo and adds `ssid` and `hostname` labels. Install it with `scp -O` to `/usr/lib/lua/prometheus-collectors/`, `chmod 755`, then `/etc/init.d/prometheus-node-exporter-lua restart`. The Wi-Fi drop and error counters read about 10,000 a minute on 2.4 GHz; the driver reports one value for both, so they do not show a fault.
- Home Assistant: ha-sofia reads these through Prometheus (`/config/rest_resources/flint_sofia.yaml` and `flint_sofia_wifi.yaml`, entities `sensor.flint_*`) and shows them on the dashboard "Мрежа и IT", view Flint.
- Logs: remote syslog to alloy-syslog, `{job="syslog", host="flint-sofia"}` (`system.log_ip`, TCP). logd sends to one host only, and alloy-syslog is down with the R730, so procd service `sofia-syslog-nas` (`scripts/sofia-flint/sofia-syslog-nas.init`, since 2026-12-26) sends a second copy over UDP to Log Center on the Synology NAS (192.168.1.13:514). Since 2026-12-30 it sends only while alloy-syslog refuses a TCP connection (checked at most once a minute), and then first the last 5 minutes of lines it kept in RAM: every stored line wakes the NAS disks, which should hibernate. Its relay (`scripts/sofia-flint/sofia-syslog-nas.lua`) sends lines at warning at most and writes the original level into the text (`wappd[6967]: [err] ...`): Log Center mails Emil and Viktor on every line at err or worse, it cannot exclude a host from that mail, and the GL MediaTek Wi-Fi stack logs routine events at err and crit. The Loki copy keeps the real levels. Log Center's receive rule (UDP 514, set up in DSM before 2026-12-26; no DSM change was needed) files it in the SQLite database `/volume1/Backup/Viki/logs/SYNOSYSLOGDB__ARCH.DB`, table `logs` (columns `host`, `prog`, `utcsec`, `msg`); read it with `ssh Administrator@192.168.1.13 sqlite3 /volume1/Backup/Viki/logs/SYNOSYSLOGDB__ARCH.DB "select datetime(utcsec,'unixepoch'),prog,msg from logs order by id desc limit 50"` or in DSM, Log Center > Logs. The Flint sends about 24k lines a day. Nothing writes the log to the Flint's flash
- Household DNS: AdGuard Home and its watchdog, see "LAN client DNS path" above
- site-agent (ADR-0059, phase 2 step 2; `docs/runbooks/site-agent.md`): the Device registry's agent (`scripts/site-agent/site-agent.sh`, procd service `site-agent`, firewall include `/etc/firewall.site-agent`, installed by `scripts/sofia-flint/provision.sh` with `SA_MANAGE=manage`, `SA_EGRESS=br-lan`). It long-polls the registry with its own token (Vault `secret/wifi` `router_token_sofia`) and reports the home LAN's leases and neighbour entries of MACs present now, and every dhcp host section, so Sofia devices become **Known devices** and get sightings. What it applies follows the registry's site setting. While `/admin/sites` has Sofia at observe, the registry sends only `version`, `mode`, `set` and `own` lines, with no `all` line, and the agent adds no rule and writes no reservation (it removes its own rules if it finds any). At manage, in log mode, it adds one jump from `forwarding_lan_rule`, `-s 192.168.1.0/24 -o br-lan -m set --match-set sa_egress dst -j site_agent`: only connections a Sofia LAN device starts toward the homelab nets are checked, because the OPNsense transit link (172.31.255.2) is on `br-lan` too. `sa_egress` holds 10.0.0.0/8, 172.31.255.2/32, 192.168.0.0/24, 192.168.3.0/24, 192.168.8.0/24, 192.168.9.0/24 and 192.168.10.0/24, with 10.77.1.0/24 (via rpi-sofia, not the homelab) as a hole. Connections the homelab starts toward Sofia (Traefik to ha-sofia, Prometheus to the NAS and SNMP, the registry's port checks) stay open. Log mode counts per device, destination and port and blocks nothing; no connection is cut. LAN-to-LAN traffic never reaches iptables (`bridge-nf-call-iptables=0`). `/etc/site-agent.force-log` holds log mode whatever the registry says. `site-agent status` and a `heartbeat` log line every 5 minutes show the mode and the jump count; `provision.sh` warns on a `rule-mismatch`.
- Presence: the agent's `presence` instance publishes one retained MQTT `device_tracker` per owned Known device, `home` while one of its MACs was associated (`iwinfo` assoclist) or a live neighbour (`REACHABLE`, `DELAY`, `PROBE`) within the last 10 minutes, to a Mosquitto on the Flint (`mosquitto-nossl`, listener 127.0.0.1:1883 only, user `site-agent`). That broker bridges out to ha-sofia's own broker, the HAOS Mosquitto add-on at 192.168.1.8:1883, as user `site-agent-sofia` (password Vault `secret/wifi` `mqtt_sofia_bridge`), with exactly two topics: `homeassistant/device_tracker/kd/+/config out 1` and `devices/# out 1`. Nothing comes back in, because ha-sofia's broker also carries the Paradox alarm topics. `/etc/mosquitto/mosquitto.conf` holds the bridge password and is mode 600. A GL firmware upgrade removes the Mosquitto packages; `provision.sh` reinstalls them.
- Kernel stall watchdog: GL's closed kernel module `gl_sdk4_tertf`, which keeps the per-client traffic table that GL's Clients page shows, can hang a CPU. Then every flow the router gives that CPU dies, about 30% of new connections, until a reboot. `sofia-stall-watchdog` (`scripts/sofia-flint/sofia-stall-watchdog.sh`, cron every minute, installed by `provision.sh`) reboots the Flint once the kernel has reported the stall twice, about 4 minutes in. It never reboots within 10 minutes of boot, and it resets through sysrq if procd does not get the router down within 90 s. Alert `FlintKernelStall` (Loki) fires on the stall reports and on the watchdog's `stall reboot` lines, on this Flint and the London Flint 2, which runs the same module without a watchdog. The module stays loaded: turning it off would cost only GL's Clients page, and the stall has been seen once.

**Technitium**:
- Config: Stored on `proxmox-lvm-encrypted` PVCs (migrated from NFS 2026-04-14)
- Zone file: `viktorbarzin.lan` (A records for all internal hosts)
- Reverse zones: `10.0.10.in-addr.arpa`, `20.0.10.in-addr.arpa`, `1.168.192.in-addr.arpa`, `2.3.10.in-addr.arpa`, `0.168.192.in-addr.arpa`
- Stub zone: `emrsn.org` (returns NXDOMAIN locally for corporate domain queries, avoids upstream forwarding)
- Dynamic updates: Enabled (UseSpecifiedNetworkACL) from the firewall's IPs (10.0.20.1, 10.0.10.1) and 192.168.1.2, which has not been OPNsense's since ADR-0049 and goes in step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`
- Forwarders: Cloudflare DNS-over-HTTPS (1.1.1.1, 1.0.0.1)
- Cache: 100K max entries, min TTL 60s, max TTL 7 days, serve stale enabled (3 days)
- Query logging: PostgreSQL (`technitium` database on `pg-cluster-rw.dbaas.svc.cluster.local`)
- Blocking: OISD Big List + StevenBlack hosts (~486K domains)
- Periodic tasks: one Loop in the primary's pod (`loop.tf`): `password-sync` (6h and on Vault password rotation), `split-horizon-sync` (6h, hairpin NAT fix), `dns-optimization` (6h, cache TTL + stub zones), `blocking-sync`, `internal-view-sync`, `dns-anomaly-monitor` (`dns.md`, "Automation")

**phpIPAM (IP Address Management)**:
- Stack: `stacks/phpipam/`
- Web UI: `phpipam.viktorbarzin.me` (Authentik-protected). Admin is a local phpIPAM login. emo signs in as his Authentik user with no second password: Apache copies `X-authentik-username` into `REMOTE_USER` (ConfigMap `phpipam-authentik-user`) and phpIPAM's Apache authentication trusts it; his group "Sofia household" reads the root section "Home Lab" and the Sofia section, and edits every Sofia subnet. People and grants are declared in `EDITORS` in `phpipam_import.py`.
- Database: MySQL standalone (`mysql.dbaas.svc.cluster.local`)
- Role: an auto-filled address inventory (ADR-0032, `docs/plans/2026-10-13-phpipam-inventory.md`). Kea, Terraform and the site routers stay authoritative; nothing assigns addresses from phpIPAM.
- Import: `phpipam-import`, started by the Device registry within a minute of a change to a name, MAC, sighting or reservation, and daily at 04:41 by its CronJob — Kea leases and reservations, OPNsense ARP, the Sofia Flint 4 directly (leases, reservations, ARP after a ping sweep of 192.168.1.0/24, `bridge fdb` and `iwinfo assoclist`, through a key the router pins to the one command in `stacks/phpipam/files/sofia_flint_dump.sh`; the port or SSID goes into the address field `port`, e.g. `LAN6`, `LAN7 > SW2 P3`, `LAN7 > MR200 Wi-Fi`, `Barzini (5 GHz)`, `Barzini2.4 > RE605X`), WireGuard peers, the London/Valchedrym/Mladost 3 routers' leases, static leases and ARP (all via the OPNsense SSH hop), k8s nodes and LoadBalancer IPs, Headscale nodes. DHCP/ARP rows expire 24 h after their device was last seen; declared rows stay while their source lists them; hand rows (description not starting with `-- `) are never touched.
- DNS: publishes the Device registry's names (read in-cluster from `stacks/wifi` `GET /api/registry/names`), the OpenWrt sites' lease names and hand-row names to Technitium (dns.md, "Device registry names", "London devices" and "DHCP → DNS Auto-Registration"); everything else is read from DNS.
- Enrichment: each row also gets MAC, Vendor, Model and OS (custom fields), a state tag (DHCP / Reserved / Used / Offline) and, for infrastructure, a link to a phpIPAM Device declared in `stacks/phpipam/files/devices.yaml`. Sources: IEEE OUI registry, the Home Assistant device registries (Sofia, London), Proxmox, Kubernetes node info. Hand rows only get empty fields filled.
- Sections: one per Site (ADR-0050), each a subsection of "Home Lab", which keeps the tailnet. `phpipam-import` creates them and moves each subnet into its Site's section.
- Subnets tracked, with Locations Sofia / London / Valchedrym / Mladost 3 / mx2 and VLANs 10/20/30 (the full list per Site is in "Sites and their address ranges" above): 192.168.1.0/24, 192.168.11.0/24 (Sofia guest Wi-Fi), 192.168.12.0/24 (Sofia IoT, not in use yet), 10.0.10.0/24, 10.0.20.0/24, 10.0.30.0/24, 10.3.2.0/24, 192.168.8.0/24 (London LAN), 192.168.9.0/24 (London Guest), 192.168.10.0/24 (London IoT, not in use), 192.168.0.0/24 (Valchedrym), 192.168.3.0/24 (Mladost 3), 10.99.0.0/24 (mx2 Oracle VCN), 100.64.0.0/10 (Headscale). phpIPAM's own scan agent is off.
- Topology page: `phpipam.viktorbarzin.me/topology/`, a live diagram of sites, subnets and network devices (`stacks/phpipam/files/topology/`), drawn top down from the Internet through the home router (`main-router`) and the 192.168.1.0/24 LAN to OPNsense, with the WireGuard sites below OPNsense. The page polls `data.php` every 30 s while open; `data.php` reads phpIPAM's database and pings every network device address through the blackbox exporter (`BLACKBOX_URL` on phpipam-web), so device status and tunnel round-trip times are seconds old, while subnets and address counts are as fresh as the last import. The files ship in the `phpipam-topology` ConfigMap, mounted into the web pod at `/phpipam/topology`.
- Locations map: Tools → Locations shows the five Sites; `phpipam-import` fills town-level coordinates where a Location has none.
- Registry kind: each subnet the Device registry maps carries the custom field `custom_registry_kind` (home, guest, iot, management, servers, cameras or tailnet; `Net.registry_kind` in `phpipam_import.py`). `phpipam-import` adds the column when it is missing and writes the kind on every run; a subnet without a kind stays off the registry's access map. Today: home for 192.168.1.0/24, 192.168.8.0/24, 192.168.0.0/24 and 192.168.3.0/24; guest for 192.168.11.0/24 and 192.168.9.0/24; iot for 192.168.12.0/24 and 192.168.10.0/24; management, servers and cameras for VLANs 10, 20 and 30; tailnet for 100.64.0.0/10.
- API: REST API enabled. App `claude` (permission 3, `ssl_code`) is the agents' phpIPAM MCP on the devvm. `/api` on `phpipam.viktorbarzin.me` sits behind Authentik like the UI (a client there gets a login redirect), so machine clients on the LAN and VPN use `https://phpipam-api.viktorbarzin.me/api/<app>/...` (`module.ingress_api`: path `/api` only, internal DNS, `allow_local_access_only`, no Authentik; the app code in the `token` header is the gate). `phpipam-import` puts the `claude` app back to `ssl_code` and permission 3 on every run (`ensure_agent_app`) but never creates it or sets its code, which lives in wizard's MCP settings (`~/.config/agents/mcp/phpipam.env`, Vault `secret/workstation/wizard/files`); `ssl_token` mode accepts only a user-login session token and failed every MCP call (infra#366). App `wifi` is the Device registry's: read only (`app_permissions` 1), `ssl_code` auth, custom fields as top-level keys (`app_nest_custom_fields` 0). The registry calls the in-cluster service `http://phpipam.phpipam.svc.cluster.local` with the code in the `token` header and `X-Forwarded-Proto: https`, which phpIPAM honours (`IPAM_TRUST_X_FORWARDED`), and reads sections, subnets and VLANs every 30 minutes. `phpipam-import` writes the app and its code on every run (`ensure_api_apps`); the code is generated by `stacks/phpipam` (`module.wifi_api_code`) into Vault `secret/generated/phpipam/api-wifi` `app_code`, and reaches the job as `WIFI_API_CODE` and the registry as `PHPIPAM_API_CODE` (ExternalSecret `wifi-phpipam`). Without `WIFI_API_CODE` the job leaves the app as it is. Rotate by bumping `wo_version`.

**Traefik Middleware**:
- Helm values: `stacks/platform/traefik-values.yaml`
- Middleware CRDs: Generated by `ingress_factory` module
- HTTP/3 config: `experimental.http3.enabled=true`

**MetalLB**:
- Helm values: `stacks/platform/metallb-values.yaml`
- IPAddressPool CRD: `10.0.20.200-10.0.20.220`
- All 11 LB services consolidated on `10.0.20.200` with `metallb.io/allow-shared-ip: shared`
- Requires matching `externalTrafficPolicy` (all use `Cluster`) for IP sharing

**Vault Secrets**:
- Cloudflare API token: `secret/viktor/cloudflare_api_token`
- Authentik OIDC secrets: `secret/authentik`
- CrowdSec LAPI key: `secret/crowdsec/lapi_key`

## Decisions & Rationale

### Why Dual-Bridge VLAN Architecture?

**Alternatives considered**:
1. **Single flat network**: Simpler, but no isolation between management and workload traffic.
2. **Routed network with physical VLANs**: Requires switch with VLAN support.

**Decision**: vmbr0 (physical) + vmbr1 (VLAN trunk) gives isolation without requiring managed switches. Management traffic (Proxmox, DevVM) stays on VLAN 10, K8s workloads stay on VLAN 20. Failures in K8s don't affect access to Proxmox or storage.

### Why Cloudflared Tunnel Instead of Port Forwarding?

**Alternatives considered**:
1. **Traditional port forwarding (80/443)**: Exposes public IP, requires firewall rules, DDoS risk.
2. **VPN-only access**: Limits accessibility for public services like blog.

**Decision**: Cloudflared tunnel provides:
- No public IP exposure
- DDoS protection via Cloudflare
- TLS termination at Cloudflare edge
- Zero firewall configuration
- Works behind CGNAT

### Why Split DNS (Technitium + Cloudflare)?

**Alternatives considered**:
1. **Cloudflare only**: Works but introduces external dependency for internal resolution.
2. **Technitium only**: Can't handle public domains without zone delegation.

**Decision**: Technitium handles internal `.lan` domains with near-zero latency. Cloudflare handles public domains with global DNS. K8s nodes use Technitium as primary, which forwards non-.lan queries to Cloudflare.

### Why CrowdSec Enforces In Traefik for HTTP (and Fails Open)

Enforcement is split by what can identify the client, and for web traffic that is
only Traefik. Full history in `docs/architecture/security.md`.

- **All HTTP (which means all proxied hosts)** → the in-process `crowdsec`
  middleware on the `websecure` entrypoint. `cloudflare_proxied_names = []`, so
  every HTTP host rides the zone wildcard and is proxied; proxied traffic arrives
  from the in-cluster cloudflared pod, so at L3 the node sees `10.10.x.x` and a
  host-level drop has nothing to match on. The plugin takes the client IP from the
  unspoofable TCP peer — trusting `Cf-Connecting-Ip`/`X-Forwarded-For` only from
  the cloudflared pod CIDR — which is the same peer-trust model as `real-ip`, and
  is unimplementable in a ForwardAuth backend whose peer is always a Traefik pod.
- **Direct hosts and non-HTTP ports** → `cs-firewall-bouncer` DaemonSet drops
  banned IPs in the host nftables, in **both the `input` and `forward` hooks**. The
  `forward` hook is the load-bearing one: with Traefik on a dedicated LB IP at
  `externalTrafficPolicy=Local`, client packets are DNAT'd to the Traefik **pod**
  and transit the node's `forward` chain (not `input`) — which is exactly why the
  ingress must preserve the **real client IP** end-to-end (ETP=Local + PROXY-v2
  for IPv6; see the Traefik LB IP and IPv6 ingress notes above). The same real
  client IP is what the Traefik plugin reads for non-proxied requests.

Proxied hosts were enforced at the **Cloudflare edge** until 2026-08-18, via an IP
List plus a zone WAF rule. That channel was retired because the Lists API holds a
hard ~72h floor between successful item writes, which left the edge list
disagreeing with CrowdSec for 107 of 216 observed hours; in-cluster the same unban
now takes effect in ~33s. Cloudflare's managed DDoS L7 protection and Bot Fight
Mode are unrelated to that and remain in place.

Both surfaces **fail open**: if LAPI is unreachable the firewall-bouncer stops
receiving new decisions (existing drops persist) and the Traefik plugin keeps
serving its last known decision set — never blocking legitimate traffic.
Availability > strict bot blocking. Fail-open being *structural* is why this is an
in-process plugin and not a ForwardAuth: Traefik's `forward.go` returns 500/502
when an auth backend is unreachable and offers no way to make that allow, which is
why `auth-proxy` and `bot-block-proxy` exist as shims around it.

### Why HTTP/3 (QUIC)?

**Benefit**: Reduces latency on lossy connections (mobile, Wi-Fi) and enables multiplexing without head-of-line blocking. Minimal overhead since Traefik handles it natively.

### Why Pull-Through Registry Cache?

**Problem**: Docker Hub rate limits (100 pulls/6h for anonymous, 200 pulls/6h for free accounts) caused CI/CD failures.

**Solution**: Local registry cache at 10.0.20.10 mirrors all pulls. Containerd transparently redirects requests. Zero application changes needed.

**Trade-off**: Stale `:latest` tags — requires discipline to use versioned tags (8-char git SHAs for app images).

## Troubleshooting

### Ingress Returns 502 Bad Gateway

**Symptoms**: Cloudflared tunnel is up, Traefik logs show `dial tcp: lookup <service> on 10.0.20.201:53: no such host`.

**Diagnosis**: DNS resolution failed. Check:
1. Is Technitium pod running? `kubectl get pod -n technitium`
2. Can nodes resolve the service? `kubectl exec -it <any-pod> -- nslookup <service>.viktorbarzin.lan`
3. Is the Service correctly created? `kubectl get svc -n <namespace>`

**Fix**: If Technitium is down, restart it. If the Service is missing, check Terraform apply status.

### Traefik Shows "Service Unavailable" for All Requests

**Symptoms**: All ingress routes return 503, Traefik dashboard shows no backends available.

**Diagnosis**: Middleware chain is blocking traffic. (CrowdSec is **not** in the
chain — a CrowdSec/LAPI outage cannot cause 503s; it only stops new bans.) Check:
1. Authentik status: `kubectl get pod -n authentik` (ForwardAuth fails closed if the auth server is unreachable)
2. `bot-block-proxy` status: `kubectl get pod -n traefik -l app=bot-block-proxy` (anti-AI ForwardAuth target — also fails closed if down)
3. Traefik logs: `kubectl logs -n kube-system deploy/traefik`

**Fix**: If Authentik is down and ingress uses forward-auth, pods won't pass health checks. Scale Authentik to 3 replicas or temporarily disable forward-auth middleware.

### MetalLB Doesn't Assign IP to LoadBalancer Service

**Symptoms**: Service stays in `<pending>` state, no IP assigned.

**Diagnosis**: Check MetalLB logs: `kubectl logs -n metallb-system deploy/controller`

**Common causes**:
1. **IP pool exhausted**: 21 IPs available (10.0.20.200-10.0.20.220), check `kubectl get svc -A | grep LoadBalancer`
2. **Missing allow-shared-ip annotation**: Services must have `metallb.io/allow-shared-ip: shared` and `metallb.io/loadBalancerIPs: 10.0.20.200`
3. **Mismatched externalTrafficPolicy**: All services sharing an IP must use the same ETP (currently `Cluster`). Error: "can't change sharing key"
4. **MetalLB controller crash-looping**: Resource limits too low

**Fix**: If pool exhausted, either delete unused Services or expand the IPAddressPool CRD. For sharing key errors, ensure new services use `externalTrafficPolicy: Cluster` and both `metallb.io/` annotations.

### DNS Resolution Loops (Technitium → Cloudflare → Technitium)

**Symptoms**: Slow DNS responses, `dig` shows multiple CNAMEs in a loop.

**Diagnosis**: Misconfigured forwarder or zone overlap.

**Fix**: Ensure Technitium forwards all non-.lan queries to Cloudflare (1.1.1.1), and Cloudflare zones don't contain `.lan` records.

### Cloudflared Tunnel Disconnects Frequently

**Symptoms**: Intermittent 502 errors, Cloudflared logs show `connection lost, retrying`.

**Diagnosis**: Check:
1. Network stability: `ping 1.1.1.1` from a K8s node
2. Cloudflared resource limits: `kubectl top pod -n cloudflared`
3. Cloudflare tunnel status in dashboard

**Fix**: If resource-limited, increase memory/CPU. If network-related, check OPNsense logs (Loki `{job="syslog", host="opnsense"}`) for NAT table exhaustion or ISP issues.

### Rate Limiter Blocks Legitimate Traffic

**Symptoms**: Users report 429 errors during normal usage (e.g., Immich uploads, ActualBudget's "Server returned an error while checking its status" boot screen).

**Diagnosis**: Check Traefik middleware config for the affected IngressRoute.

**Fix**: Give the service a dedicated higher-limit middleware (don't loosen the shared default): define `<service>-rate-limit` in `stacks/traefik/modules/traefik/middleware.tf`, then set `skip_default_rate_limit = true` + `extra_middlewares = ["traefik-<service>-rate-limit@kubernetescrd"]` on its `ingress_factory` call. Shared default is average 10 req/s / burst 50; Immich uses 1000/20000, ActualBudget 50/300, and tripit/health/authentik/dawarich/grafana each 100/1000 (SPA or asset-heavy page loads bursting past the default from one client IP). A `tanstack_app` module app uses its `ingress.rate_limit` input (wealth: 100/1000).

### Large Downloads or Uploads Truncate / Fail Partway

**Symptoms**: Large file transfers (e.g. Immich videos, Nextcloud sync) fail at a consistent wall-clock point regardless of file — a download stops at exactly N seconds × throughput bytes; an upload fails ~1 min in. Browser shows "network error"; `curl` exits 18/92 (truncated / HTTP/2 stream reset).

**Diagnosis**: Check the `websecure` entrypoint `respondingTimeouts` (see Entrypoint Transport Timeouts). These are **hard total-duration caps**, not idle timeouts — a finite `writeTimeout` cuts downloads, a finite `readTimeout` cuts uploads, both regardless of progress. Reproduce deterministically: `curl --limit-rate 6M` a file large enough to exceed the cap; it dies at the cap.

**Fix**: `writeTimeout=0` (unlimited downloads), `readTimeout` ≥ longest expected upload (currently `3600s`). Not Cloudflare (Immich is non-proxied) and not the pfSense IPv6 bridge (its 1h timeouts are inactivity-based).

### A LAN Host Cannot Reach One Specific Internet Address

**Symptoms**: One device on 192.168.1.0/24 gets no answer at all from one public IP (no ICMP, no TCP on any port), while every other address, including its siblings in the same /24, works. Other hosts behind the same router reach that IP fine. Seen on infra #96 (2026-09-13 to 2026-09-22): ha-sofia could not reach `140.82.121.34`, one of the two ghcr.io addresses, so Home Assistant Core and add-on updates failed whenever DNS returned it.

**Diagnosis** (AX6000, the home router until 2026-12-15): The TP-Link Archer AX6000 at `192.168.1.1` ran **HomeCare → Antivirus**, and its Malicious Content Filter and Intrusion Prevention System can each hold a block on a single device/destination pair. These blocks do not appear in the Antivirus history, and cycling the IPS off and on does not clear one. Distinguish it from a host-side firewall by testing from a second address on the same NIC (`ip addr add`, then `curl --interface`): if the second address works and the first does not, the block is keyed on the source IP at the router.

**State on the AX6000 (2026-09-22 to 2026-12-15)**: Malicious Content Filter **off** and Intrusion Prevention System **off**, deliberately; Infected Device Quarantine on.

**Fix on the AX6000**: switch off the two toggles above. The Flint 4 has no HomeCare; GL's own filtering (the `gl_dpi*` and `gl_block` configs, parental control in its UI) is the first thing to check there, and it has not been seen to block anything.

## Related

- **Runbooks**:
  - `docs/runbooks/restart-traefik.md`
  - `docs/runbooks/reset-crowdsec-bans.md`
  - `docs/runbooks/add-dns-record.md`
- **Architecture Docs**:
  - `docs/architecture/dns.md` — DNS architecture (Technitium, CoreDNS, Cloudflare, Split Horizon)
  - `docs/architecture/vpn.md` — VPN and remote access
  - `docs/architecture/storage.md` — NFS and iSCSI architecture (coming soon)
- **Reference**:
  - `.claude/reference/service-catalog.md` — Full service inventory
  - `.claude/reference/proxmox-inventory.md` — VM and LXC details
