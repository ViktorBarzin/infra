# VPN & Remote Access Architecture

Last updated: 2026-12-16

> **Amendment (2026-12-16): Sites route to each other without NAT** (ADR-0050).
> OPNsense no longer source-NATs the homelab VLANs to `10.3.2.1` toward the spokes,
> and the Mladost 3 and Valchedrym routers no longer masquerade, so every device sees
> the other side's real address. Each router's setting is kept in its provision script
> (`scripts/mladost3-openwrt/provision.sh`, `scripts/valchedrym-openwrt/provision.sh`,
> `scripts/london-flint/provision.sh`). Tailnet traffic to the Sites still leaves as
> `10.3.2.1`. The Site ranges are in [networking.md](networking.md), "Sites and their address ranges".

> **Amendment (2026-11-10): OPNsense replaced pfSense as the edge firewall** (ADR-0038).
> It took over pfSense's addresses, MACs and WireGuard key, so the hub address
> `10.3.2.1`, port 51821 and every peer config are unchanged. The Tailscale subnet
> router is now OPNsense: Headscale node 399 `opnsense`, `tag:infra`, `100.64.0.17`,
> with the same seven routes and the exit node (plugin os-tailscale, interface
> `tailscale0` assigned as opt5, `accept_dns` and `accept_routes` off). pfSense's node
> 10 (`100.64.0.9`) is offline. The WireGuard hub and the Tailscale node are declared in
> `playbooks/files/opnsense/wireguard.yml` and `tailscale.yml`, applied by
> `playbooks/opnsense.yml`; operations in [`docs/runbooks/opnsense.md`](../runbooks/opnsense.md).
> The 2026-08-03 amendment below describes the pfSense node as it was.

> **Amendment (2026-08-03) — pfSense is now a real Tailscale subnet router.**
> The body below claims Headscale clients already have "full access to the
> homelab network" (see the Headscale onboarding section's connectivity test).
> **That was not true.** No tailnet node advertised homelab routes: pfSense had
> the Tailscale package installed and staged but sat `Logged out` from ~2026-07-18
> with a spent pre-auth key, and nothing alerted. As of 2026-08-03 it is
> registered (`100.64.0.9`, `tag:infra`, no expiry) and advertises six routes —
> `192.168.1.0/24`, `10.0.10.0/24`, `10.0.20.0/24`, `192.168.0.0/24`,
> `192.168.8.0/24`, `192.168.9.0/24` — plus an exit node, all auto-approved via
> the ACL's `autoApprovers`.
>
> Three corrections that matter when reading the body below:
> - **The Headscale ACL is no longer in Vault.** Source of truth for the base
>   policy is `stacks/headscale/acl.hujson` (**git-crypt** encrypted; apply only
>   where it reads as plaintext), rendered by `stacks/headscale/main.tf`.
>   `secret/platform.headscale_acl` is a stale break-glass copy — do not edit
>   it. Since ADR-0059 phase 2 the live policy is that base plus Device roles,
>   pushed by the device registry ("Tailnet policy" below).
> - **Client `.lan` DNS is `10.0.20.201`, not `10.0.20.200`.** The `dns.split`
>   entries, the `technitium` `extra_record`, and the ACL `technitium` host all
>   pointed at `.200`, where nothing listens on :53 — so name-based LAN browsing
>   could not have worked regardless of routes. Fixed 2026-08-03.
> - **pfSense runs with `--accept-dns=false --accept-routes=false`** — a firewall
>   must not take DNS or routes from the VPN control plane.
>
> Design + verification evidence + honest limitations:
> [`docs/plans/2026-08-03-pfsense-tailscale-subnet-router-design.md`](../plans/2026-08-03-pfsense-tailscale-subnet-router-design.md).
> Operations: [`docs/runbooks/opnsense-tailscale-subnet-router.md`](../runbooks/opnsense-tailscale-subnet-router.md).
> Reproducer: `playbooks/pfsense-tailscale.yml`. Watchdog: Loop task `probe` in the Deployment
> `tailscale-subnet-router-probe` (every 6 h) → `TailscaleSubnetRouterDown` /
> `TailscaleLanUnreachableViaTailnet` / `TailscaleSubnetRouterProbeStale`.

> **Amendment (2026-08-16) — outbound egress is now a first-class service.**
> Everything below concerns INBOUND remote access (getting to the homelab). As
> of 2026-08-16 there is also a supported OUTBOUND path: any cluster workload
> can egress through the existing NordVPN subscription by setting
> `HTTPS_PROXY`/`ALL_PROXY` to
> `http://proxy-egress-uk.proxy.svc.cluster.local:8888` (SOCKS5 on
> `socks5h://…:1080`). It needs no privileges, sidecar or netns sharing —
> gluetun's userspace listener sits inside the tunnel and re-originates the
> request. One always-on UK gateway serves both this and the remote browsers
> from a single tunnel. Fails closed. Verified end to end, including that no
> request leaks to the home address while the gateway is down.
> **It does not defeat anti-bot walls** — a datacenter exit scores worse than a
> residential address on ASN reputation; use `homelab browser run` for those.
> Design: [`docs/plans/2026-08-16-cluster-vpn-egress-service-design.md`](../plans/2026-08-16-cluster-vpn-egress-service-design.md)
> · contract: `stacks/proxy/README.md`.

> **Amendment (2026-07-13) — not yet folded into the body below (a full rewrite
> is design Phase 0).** Two additions since this was written:
> - **mx2 is now VPN PoP-2, not "mail drain only."** The Oracle Always-Free box
>   also terminates VLESS-REALITY (`:8443`), Shadowsocks (`:8388`), and a dnstt
>   DNS tunnel (`:53/udp`), all egressing via Oracle's IP — a path that is
>   neither the home WAN nor Cloudflare (the diversification a censored-network
>   client needs). Server config + rebuild recipe:
>   [`backup-mx.md`](../runbooks/backup-mx.md) → "VPN OCI PoP-2".
> - **A config-distribution portal** ([vpn.viktorbarzin.me](https://vpn.viktorbarzin.me),
>   `stacks/vpn-portal`) now hands out every proxy config as auto-updating
>   subscription URLs (grouped by remote: Home / Cloudflare / OCI), registered
>   WireGuard devices for the roaming server until it retired on 2026-12-15,
>   and enrolls devices into the
>   Headscale tailnet on demand (short-lived pre-auth keys). Full design:
>   [`docs/plans/2026-07-13-vpn-consolidation-config-portal-design.md`](../plans/2026-07-13-vpn-consolidation-config-portal-design.md).

## Overview

Remote access to the homelab is provided through a hybrid VPN architecture: WireGuard site-to-site tunnels connect physical locations (Sofia, London, Valchedrym), while Headscale (self-hosted Tailscale control server) provides mesh overlay networking for roaming clients. Split DNS architecture ensures resilience: AdGuard serves as the global DNS resolver for all VPN clients, while Technitium handles internal `.lan` domains. This design prevents tunnel dependency for public DNS resolution — if the Cloudflared tunnel goes down, clients can still access the internet.

## Architecture Diagram

### VPN Topology

```mermaid
graph TB
    subgraph "Site-to-Site WireGuard (Hub-and-Spoke)"
        Sofia[Sofia OPNsense<br/>10.3.2.1<br/>tun_wg0]
        London[London GL-iNet Flint 2<br/>10.3.2.6<br/>192.168.8.0/24]
        Valchedrym[Valchedrym OpenWRT<br/>10.3.2.5<br/>192.168.0.0/24]
        Mladost3[Mladost 3 OpenWRT<br/>10.3.2.7<br/>192.168.3.0/24]
        MX2[mx2 backup MX<br/>10.3.2.10<br/>Oracle Cloud, mail drain only]

        Sofia ---|WireGuard Tunnel| London
        Sofia ---|WireGuard Tunnel| Valchedrym
        Sofia ---|WireGuard Tunnel| Mladost3
        Sofia ---|WireGuard Tunnel| MX2
    end

    subgraph "Headscale Mesh Overlay"
        HS[Headscale<br/>headscale.viktorbarzin.me<br/>K8s Service]
        Authentik[Authentik OIDC<br/>SSO Login]
        DERP[DERP Relay<br/>Region 999<br/>Embedded in Headscale]

        subgraph "Clients"
            Laptop[MacBook<br/>Tailscale Client]
            Phone[iPhone<br/>Tailscale Client]
            Remote[Remote VM<br/>Tailscale Client]
        end

        HS --> Authentik
        HS --> DERP
        Laptop -.mesh.- Phone
        Laptop -.mesh.- Remote
        Phone -.mesh.- Remote
        Laptop --> HS
        Phone --> HS
        Remote --> HS

        Laptop -.relay fallback.- DERP
        Phone -.relay fallback.- DERP
    end

    Sofia --> HS
```

### DNS Resolution Flow

```mermaid
sequenceDiagram
    participant Client as VPN Client
    participant AdGuard as AdGuard DNS<br/>(Global)
    participant Technitium as Technitium DNS<br/>(Internal .lan)
    participant Cloudflare as Cloudflare DNS<br/>(Public Domains)

    Note over Client: Query: immich.viktorbarzin.me
    Client->>AdGuard: DNS query
    AdGuard->>Cloudflare: Forward (not .lan)
    Cloudflare-->>AdGuard: A record (Cloudflare IP)
    AdGuard-->>Client: Response

    Note over Client: Query: nextcloud.viktorbarzin.lan
    Client->>AdGuard: DNS query
    AdGuard->>Technitium: Forward (.lan domain)
    Technitium-->>AdGuard: A record (10.0.20.200)
    AdGuard-->>Client: Response

    Note over Client,Technitium: If Cloudflared tunnel is down:
    Client->>AdGuard: DNS query (google.com)
    AdGuard->>Cloudflare: Forward (public DNS works)
    Cloudflare-->>AdGuard: A record
    AdGuard-->>Client: Response (no tunnel dependency)
```

## Components

| Component | Version/Type | Location | Purpose |
|-----------|-------------|----------|---------|
| WireGuard | Built-in (OPNsense/OpenWRT) | Sofia (OPNsense), London (GL-iNet Flint 2), Valchedrym (OpenWRT) | Site-to-site encrypted tunnels (hub-and-spoke) |
| Headscale | v0.29.8 (container) | K8s (headscale.viktorbarzin.me) | Tailscale control server, mesh coordinator |
| Tailscale | Client, 1.106 or later for a post-quantum handshake | User devices, mx2, OPNsense | Mesh VPN client |
| Authentik | OIDC provider | K8s | SSO authentication for Headscale |
| DERP Relay | Embedded in Headscale | K8s (region 999) | Relay for NAT traversal |
| AdGuard DNS | Container | K8s | Global DNS resolver with ad-blocking |
| Technitium DNS | Container | K8s (10.0.20.201) | Internal .lan domain resolver |

## How It Works

### WireGuard Site-to-Site

Four physical locations are permanently connected via WireGuard in a **hub-and-spoke** topology with Sofia as the hub. A single WireGuard instance (`tun_wg0`, device `wg0`) on OPNsense carries all peers on the `10.3.2.0/24` tunnel subnet:

- **Sofia** (hub): `10.3.2.1`, OPNsense, K8s cluster on `10.0.20.0/24`, management on `10.0.10.0/24`, LAN on `192.168.1.0/24`
- **London** (spoke): `10.3.2.6` — GL-iNet Flint 2 (GL-MT6000), LAN `192.168.8.0/24`, guest `192.168.9.0/24`
- **Valchedrym** (spoke): `10.3.2.5` — OpenWRT router, LAN `192.168.0.0/24`
- **Mladost 3** (spoke, since 2026-10): `10.3.2.7` — OpenWRT router (TP-Link TL-WDR4300 v1), LAN `192.168.3.0/24`
- **mx2 / backup MX** (road-warrior peer, since 2026-07-08): `10.3.2.10/32` — the Oracle Always-Free backup-MX relay (ADR-0019). Not a site: no LAN behind it; its side allows only `10.0.20.1/32`. The tunnel exists solely so mx2 can drain queued mail to the mailserver HAProxy (Oracle blocks egress TCP 25; the drain is UDP-encapsulated to OPNsense `:51821`). The peer is declared in `playbooks/files/opnsense/wireguard.yml`; on pfSense its reproducer was `scripts/pfsense-backup-mx-wg.sh`, against a hand-configured kernel `wg` in `/usr/local/etc/wireguard/tun_wg0.conf`. Runbook: [`backup-mx.md`](../runbooks/backup-mx.md).

Routes are configured as static routes on OPNsense (`playbooks/files/opnsense/routes.yml`). London, Valchedrym and Mladost 3 route Sofia-bound traffic through their WireGuard tunnels. No NAT on either end since 2026-12-16 (ADR-0050): Sofia sees each spoke device's own address, and each spoke sees the homelab's `10.0.x` addresses. A far side that filters by source must admit `10.0.0.0/8`. Traffic between spokes transits through Sofia (no direct tunnels), and only where both spokes route the other's range; none routes all of them today.

**Use cases**:
- Replication of Vault data between Sofia and London
- Offsite database replicas
- Accessing Proxmox hosts across locations

### Headscale Mesh Overlay

Headscale is a self-hosted alternative to Tailscale's commercial control plane. It provides:
- **Mesh networking**: Clients establish direct WireGuard connections to each other (peer-to-peer).
- **NAT traversal**: DERP relays provide connectivity when direct connections fail.
- **OIDC authentication**: Users log in via Authentik, no pre-shared keys.
- **ACL policies**: Fine-grained control over which clients can reach which destinations.

**Client onboarding** — self-service, no admin step:
1. User installs Tailscale client (official macOS/iOS/Android app)
2. Runs: `tailscale login --login-server https://headscale.viktorbarzin.me`
3. Browser opens to Authentik SSO login
4. On success the node registers itself and receives an IP in `100.64.0.0/10`

Every family node registers this way (`register_method: OIDC`); the user just has
to be listed in `oidc.allowed_users`. There is **no** approval round-trip and no
pre-auth key to hand out — a device enrols the moment its owner completes the
Authentik login. (`headscale nodes register` was the pre-OIDC flow and is
deprecated upstream in favour of `headscale auth register`; neither is part of
normal onboarding here.) Pre-auth keys are reserved for headless rebuilds that
cannot run a browser — mx2 uses one, see [`backup-mx.md`](../runbooks/backup-mx.md).

**Reachability**: a non-admin user's nodes reach the Sofia LAN, the internet via
the exit node, and **their own other devices** (the `autogroup:self` rule in
`acl.hujson`). They do not reach another user's devices. `group:admin` reaches
everything. Base policy: `stacks/headscale/acl.hujson`. A device linked to its
tailnet node in the device registry also reaches its Device role's
destinations, on top of its user's rules.

**Connectivity test**: `ping 10.0.20.100` (Sofia K8s API server) verifies full access to the homelab network.

### Tailnet policy

Headscale keeps the policy in its database: the env var
`HEADSCALE_POLICY_MODE=database` on the headscale container overrides
`policy.mode: file` in the Vault config. The live policy has two parts:

- **Base**: `stacks/headscale/acl.hujson`. An apply writes it to the ConfigMap
  `headscale-acl` and, as canonical JSON, to Vault `secret/headscale`
  `base_policy`.
- **Device roles**: the device registry (`stacks/wifi`, ADR-0059) adds a host
  `kd-<name>` per Known device linked to a tailnet node, and one grant per row
  of the role's table, the same table the site routers get. The admin role's
  `0.0.0.0/0` is written as `0.0.0.0/1` and `128.0.0.0/1`, because Headscale
  grants reject `0.0.0.0/0`. Per-user rules stay the floor; roles add to them.
  Roles use host aliases, not tags: a tagged node stops being user-owned and
  loses its user's rules.

The registry is the only writer. Every minute it compares the live policy
with base plus roles, runs Headscale's check, and sets the result through the
API. A failed check or call keeps the last good policy. It also restores any
other write and counts it as drift. `TAILNET_PUSH=off` in `stacks/wifi` stops
the push. Its API key is Vault `secret/wifi` `headscale_api_key`.

In database mode an empty database has no policy, and Headscale then allows
everything. The init container `policy-seed` therefore loads the ConfigMap's
base into an empty database before the server starts, and stops the pod on
any other database error. The Deployment's `Recreate` strategy keeps it from
running next to a live server.

Alerts: `HeadscalePolicyPushStale` (no sync for 1 h),
`HeadscalePolicyPushFailing` (every pass failed for 10 min, for example a role
grant that breaks a base test; `/admin` shows why), `HeadscalePolicyDrift`
(an out-of-band write was restored), `HeadscaleApiKeyExpiring` (14 days), and
`TailscaleProbeReachesApiServer`: the subnet-router probe's role-less
`tag:probe` node must not reach the k8s API server `10.0.20.100:6443` through
the tunnel (checked only while `10.0.20.0/24` is in its netmap).
Operations and undo: [`headscale-policy.md`](../runbooks/headscale-policy.md).

### Post-quantum key exchange

Results of the post-quantum plan (`docs/plans/2026-12-06-post-quantum-hardening.md`), step 7:

| Link | Key exchange | Check |
|------|--------------|-------|
| Tailscale, both nodes 1.106 or later | hybrid X25519 + ML-KEM-768 | `tailscale status --verbose` shows `hybrid-pq` on the peer's line |
| Tailscale, either node below 1.106 | X25519 only | the same line has no `hybrid-pq` |
| Tailscale control plane (node to Headscale) | X25519 only (Noise) | Tailscale has no PQ control protocol yet |
| Xray REALITY, Sofia (`xray-reality`, `176.12.22.76:8080`) and mx2 (`:8443`) | X25519MLKEM768 | ServerHello `key_share` group `0x11ec` |
| status page on mx2 (nginx) | X25519 only | needs OpenSSL 3.5, see below |

**Tailscale.** The hybrid handshake works through Headscale 0.29.8 with no server setting, including over a DERP relay. A node gets it by moving to 1.106 or later; it needs no flag. mx2 runs 1.106 from `pkgs.tailscale.com` (`apt-get install --only-upgrade tailscale`), and the subnet-router probe image is 1.106. OPNsense's `os-tailscale` package stays at 1.104 until its repo moves, so tailnet traffic through the Sofia subnet router and exit node is not yet PQ. List each node's client version read-only from the Headscale debug port: `kubectl -n headscale port-forward deploy/headscale 19090:9090`, then `curl -s 'localhost:19090/debug/nodestore?format=json'` and read `Hostinfo.IPNVersion`. That output holds node endpoints and public addresses, so keep it out of commits.

**REALITY.** A client with `fp: chrome` (uTLS) offers X25519MLKEM768 first, and both servers select it, so REALITY needs no PQ-specific inbound. Check it with a throwaway Xray client built from the portal's `vless://` format, `tcpdump` on its network namespace, and `tshark -d tcp.port==8080,tls -d tcp.port==8443,tls -Y 'tls.handshake.type==2' -T fields -e tls.handshake.extensions_key_share_group`. `4588` (`0x11ec`) is X25519MLKEM768; `29` is X25519.

**Status page.** mx2 runs Ubuntu 24.04 with OpenSSL 3.0.13 and nginx 1.24, and OpenSSL 3.0 has no ML-KEM. OpenSSL 3.5 puts X25519MLKEM768 first in its default groups, and nginx keeps that default when `ssl_ecdh_curve` is unset. Ubuntu 26.04 ships OpenSSL 3.5.5 and nginx 1.28.3. The route is a rebuild of mx2 on 26.04 (`operating_system_version` in `stacks/backup-mx/main.tf`, cloud-init as the recipe) or a `do-release-upgrade` in place.

### Break-glass tailnet (tailscale.com)

Headscale runs in the cluster, so it is gone when the homelab is. A second
tailnet on tailscale.com, under Viktor's own account (`tail87ee0.ts.net`), is the
way in for that case (plan `docs/plans/2026-12-26-home-resilience.md`). It is
separate from Headscale: different control server, different nodes, no shared
keys. A client is in one of the two at a time.

| Node | Tag | Role |
|---|---|---|
| `breakglass` (OCI Frankfurt, `stacks/breakglass`) | `tag:breakglass` | Claude Code and T3 (Tailscale Serve HTTPS) |
| `sofia-router`, the Sofia Flint (`100.104.225.3`, since 2026-12-26) | `tag:sofia-router` | subnet router for `192.168.1.0/24`; its own tailscaled service `sofia-tailscale`, not GL's app, with the router's own SNAT to `192.168.1.1` (`docs/architecture/networking.md`, "Tailscale on the home router"). Reachable over A1 or the backup WAN |
| `sofia-pi`, rpi-sofia (`100.109.213.89`, since 2026-12-26) | `tag:sofia-pi` | the break-glass host's second way into the flat; its tailscaled leaves over the Vermont complex line (`docs/runbooks/breakglass-host.md`, "Second way in: rpi-sofia"). No routes advertised |
| Viktor's Mac and phone | none (`autogroup:admin`) | clients |

The policy in `stacks/breakglass/tailscale.tf` is the whole policy: the
break-glass host reaches `192.168.1.0/24` and the router, Viktor's devices reach
the break-glass host, and nothing else. The route is auto-approved for
`tag:sofia-router`. Tagged nodes do not expire. Runbook:
`docs/runbooks/breakglass-host.md`.

### DERP Relay for NAT Traversal

**Problem**: Symmetric NAT or restrictive firewalls prevent direct WireGuard connections between clients.

**Solution**: Headscale runs an embedded DERP relay server (region 999, named "Home DERP"). DERP is Tailscale's NAT traversal protocol, implemented as an HTTPS-based relay.

**How it works**:
1. Clients attempt direct WireGuard connection via STUN/ICE.
2. If direct connection fails, both clients connect to the DERP relay via HTTPS.
3. Traffic is encrypted end-to-end with WireGuard, DERP only relays packets.
4. No additional ports needed — DERP uses the same HTTPS ingress as Headscale (443).

**Addresses in the region 999 node**: `ipv4` is the WAN address `176.12.22.76` and `ipv6` is Traefik's `2001:470:5a7f:20::203`, the address the `headscale.viktorbarzin.me` AAAA record points at. The IPv6 pass lists on the Flint and OPNsense allow TCP 443 to `::203`, so DERP works over IPv6. They do not allow UDP 3478, and coturn has no IPv6 address, so STUN for this region is IPv4 only. The `ipv6` value was the HE tunnel address `2001:470:6e:43d::2` until 2026-12-15. Since ADR-0048 that address is the Flint itself, so clients reached GL's web UI and reported an intercepted connection with a `console.gl-inet.com` certificate.

**Performance**: DERP adds latency (extra hop through Sofia K8s cluster), but ensures connectivity in all scenarios.

### Split DNS Architecture

**Design goal**: Prevent tunnel dependency for public DNS resolution. If the Headscale tunnel or Cloudflared tunnel fails, clients must still resolve public domains.

**Implementation**:
- **AdGuard DNS**: Global recursive resolver, serves all VPN clients. Includes ad-blocking and malicious domain filtering.
- **Technitium DNS**: Internal authoritative server for `.viktorbarzin.lan`, and a
  split-horizon view of the public `viktorbarzin.me` zone that answers with internal
  addresses (Traefik on `10.0.20.203`) instead of the public ones.

**Resolution flow**:
1. Client queries AdGuard for any domain.
2. If domain ends in `.lan`, AdGuard forwards to Technitium (10.0.20.201).
3. For all other domains, AdGuard resolves directly via upstream (Cloudflare 1.1.1.1).
4. AdGuard caches responses, reducing load on Technitium and upstream.

**Tailnet clients additionally split `viktorbarzin.me` to Technitium** (headscale
`dns.nameservers.split`, added 2026-08-31). Without it a tailnet client resolves
`.me` publicly, and public DNS answers every non-Cloudflare-proxied host with our
own WAN address — so the client has to hairpin off `176.12.22.76`, which NAT
loopback on the CPE in front of OPNsense does not reliably do. The failure is
partial and reads as flakiness: Cloudflare-proxied hosts keep working because
their traffic genuinely leaves and returns, while directly-served ones hang.

**Resilience**: Even if the tunnel to Sofia is down, clients can still resolve `google.com`, `github.com`, etc., because AdGuard talks directly to Cloudflare. Only `.lan` domains become unavailable.

### Access Control (Authentik Groups)

**Headscale Users** group in Authentik controls VPN access. Membership is invitation-only:
1. Admin creates user in Authentik.
2. Admin adds user to "Headscale Users" group.
3. User logs in via OIDC during `tailscale login`.
4. Headscale verifies group membership via OIDC claims.

Removing a user from the group revokes VPN access on next re-authentication (every 30 days).

## Configuration

### Terraform Stacks

| Stack | Path | Resources |
|-------|------|-----------|
| Headscale | `stacks/headscale/` | Deployment (with the `policy-seed` init container), Service, Ingress, ExternalSecrets `headscale-config` and `headscale-ui`, ConfigMap `headscale-acl` (base policy), Vault `secret/headscale` `base_policy` |
| AdGuard | `stacks/adguard/` | Deployment, Service, PVC |
| Technitium | `stacks/technitium/` | Deployment, Service, PVC |
| OPNsense (Sofia) | `stacks/opnsense/` (VM only) | WireGuard hub and Tailscale node in `playbooks/files/opnsense/wireguard.yml` and `tailscale.yml`, applied by `playbooks/opnsense.yml` |
| Break-glass tailnet | `stacks/breakglass/` | tailscale.com policy, tailnet settings and auth keys; the OCI break-glass VM (see below) |

### Headscale Configuration

**Config**: Vault `secret/platform` fields `headscale_config` (`config.yaml`) and `headscale_derp_map` (`derp.yaml`). The ExternalSecret `headscale-config` copies them into a Secret, and the pod mounts it with the ConfigMap `headscale-acl` (from `stacks/headscale/acl.hujson`) at `/etc/headscale`. The config still says `policy.mode: file`; the env var `HEADSCALE_POLICY_MODE=database` overrides it ("Tailnet policy" above), so Headscale reads `acl.yaml` only through the seed. The UI's `COOKIE_SECRET` and `ROOT_API_KEY` come from `headscale_ui_cookie_secret` and `headscale_ui_api_key` through the ExternalSecret `headscale-ui`. Edit a value in Vault; ESO syncs it within an hour (refresh 1h) and Reloader restarts the pod. The config, without values:
```yaml
server_url: https://headscale.viktorbarzin.me
listen_addr: 0.0.0.0:8080
metrics_listen_addr: 0.0.0.0:9090

oidc:
  issuer: https://authentik.viktorbarzin.me/application/o/headscale/
  client_id: <redacted>
  client_secret: <from Vault>
  scope: ["openid", "profile", "email", "groups"]
  allowed_groups: ["Headscale Users"]

derp:
  server:
    enabled: true
    region_id: 999
    region_code: "home"
    region_name: "Home DERP"
    stun_listen_addr: "0.0.0.0:3478"
  urls:
    - https://controlplane.tailscale.com/derpmap/default
  auto_update_enabled: true
  update_frequency: 24h

ip_prefixes:
  - 100.64.0.0/10

dns_config:
  nameservers:
    - 10.0.20.102  # AdGuard DNS
  domains:
    - viktorbarzin.lan
  magic_dns: true
```

**Vault**:
- `secret/platform`: `headscale_config` (holds the OIDC client secret), `headscale_derp_map`, `headscale_ui_cookie_secret`, `headscale_ui_api_key`, `headscale_probe_preauthkey`.
- `secret/headscale`: `base_policy`, written by `stacks/headscale` from `acl.hujson`; not a credential.
- `secret/wifi`: `headscale_api_key`, the device registry's API key.

**Ingress**: Standard `ingress_factory` with `protected = false` (OIDC is handled by Headscale itself).

### AdGuard Configuration

**Upstream DNS servers**:
- Cloudflare: `1.1.1.1`, `1.0.0.1`
- Google: `8.8.8.8`, `8.8.4.4`

**Conditional forwarding**:
- `viktorbarzin.lan` → `10.0.20.201` (Technitium)

**Ad-blocking lists**:
- AdGuard DNS filter
- OISD full list
- Developer Dan's ads and tracking list

**Custom rules**: Block telemetry for Windows, macOS, and smart TVs.

### WireGuard (OPNsense hub)

**Single instance `tun_wg0`** (device `wg0`, assigned as OPT2) with four peers (three sites + mx2) on subnet `10.3.2.0/24`. Listens on `*:51821` for both IPv4 and IPv6, but peers reach it over IPv4 only: all four use IPv4 endpoints, and since the HE tunnel moved to the Sofia Flint (2026-12-15, ADR-0048) neither the Flint nor OPNsense passes IPv6 to 51821. All four peers have a 25 s keepalive on the hub side and no configured endpoint there; they dial in.

**MTU.** The instance MTU is 1350, shared by every peer. It is sized for Calico's IPv6 VXLAN to dell-worker: a pod interface needs at least 1280 bytes for IPv6, and 1280 plus 70 bytes of IPv6 VXLAN is 1350. IPv6 is never fragmented in transit, so a tunnel below 1350 drops every full-size IPv6 pod packet; a namespace test on 2027-01-01 showed a 1280-byte tunnel passing no TCP at all and a 1350-byte one passing 2 MB each way. Every site's path carries the 1410-byte WireGuard packet (1350 plus 60 bytes over IPv4): DF pings found 1492 to Valchedrym (PPPoE) and 1500 to London, Mladost 3 and mx2. Until 2027-01-01 the MTU was 1200, which carried no IPv6 at all. A peer's own MTU sets only what it sends: London's is 1350 too (`scripts/london-flint/provision.sh`); Valchedrym, Mladost 3 and mx2 keep theirs.

**IPv6.** `wg0` holds `2001:470:5a7f:8::1/64` on the OPT2 assignment (`interface_address_v6`, set by `tasks/opnsense/interface_address6.php`), so London's /64 is on-link there, and the London peer's allowed IPs include it. OPNsense's interface configure flushes the instance's own tunnel addresses (its `10.3.0.1/32` is never on `wg0`), which is why both addresses live on the assignment. Filter rules pass VLAN 20's /64 to London's and back (`k8s-ipv6: VLAN 20 to London IPv6 over the tunnel`, `WireGuard: London IPv6 to VLAN 20`). The other peers carry no IPv6.

**Peer: London Flint 2**:
- WireGuard IP: `10.3.2.6`
- Remote endpoint: `vpn.viktorbarzin.me:51821` (A=176.12.22.76 only; its AAAA was removed on 2026-07-09 in `5da30b90`, so the peer connects over IPv4)
- Allowed IPs: `192.168.8.0/24, 192.168.9.0/24, 192.168.10.0/24, 10.3.2.6/32, 2001:470:5a7f:8::/64`
- Keepalive: 25 seconds (both sides)

**Peer: Valchedrym**:
- WireGuard IP: `10.3.2.5`
- Remote endpoint: none configured on the hub, so the router dials in. `wireguard.yml` has none, and neither had pfSense's config.xml, although this page listed `85.130.41.28:51820`.
- Allowed IPs: `10.3.2.5/32, 192.168.0.0/24`
- Keepalive: 25 seconds on the hub side

**Peer: Mladost 3** (added 2026-10-03 with `scripts/pfsense-mladost3-wg.sh` on pfSense):
- WireGuard IP: `10.3.2.7`
- Remote endpoint: none on the hub side. The router dials `vpn.viktorbarzin.me:51821`, so Mladost's own address can change freely and no DDNS or port forward is needed there.
- Allowed IPs: `10.3.2.7/32, 192.168.3.0/24`
- Keepalive: 25 seconds (both sides)

**Static routes on OPNsense** (`routes.yml`):
- `192.168.0.0/24` → gateway `valchedrym` (10.3.2.5)
- `192.168.3.0/24` → gateway `mladost3` (10.3.2.7)
- `192.168.8.0/24` → gateway `london_flint_2` (10.3.2.6)
- `192.168.9.0/24` → gateway `london_flint_2` (10.3.2.6)
- `192.168.10.0/24` → gateway `london_flint_2` (10.3.2.6)

**Note**: WireGuard on OPNsense is not in Terraform. The instance and peers are in `playbooks/files/opnsense/wireguard.yml`, applied by `playbooks/opnsense.yml` with the private key from Vault (`secret/opnsense` `wireguard_tun_wg0_private_key`, pfSense's key).

**Preshared keys** (since 2026-12-06, from the post-quantum plan `docs/plans/2026-12-06-post-quantum-hardening.md`): every peer has a WireGuard preshared key (PSK). A PSK adds a symmetric layer to the handshake, so a recording of today's tunnel traffic stays closed to a future quantum computer that breaks Curve25519. The four keys are in Vault `secret/opnsense` as `wg_psk_valchedrym`, `wg_psk_london`, `wg_psk_backup_mx` and `wg_psk_mladost3`. Each peer in `wireguard.yml` names its field in `preshared_key_vault_field`, and the playbook writes it to the OPNsense field `psk`. The API returns the stored PSK, so a second run reports no change. The peer and instance tasks are `no_log`, so the keys do not appear in `--check --diff`. A peer change reloads `wg0` with `wg syncconf` (the instance has `disableroutes`), so the other peers keep their sessions. Check: `ssh root@10.0.10.1 wg show wg0` shows `preshared key: (hidden)` for each peer. Each site keeps the same key in its own config: `network.sofia.preshared_key` on Mladost 3, `network.@wireguard_WG[0].preshared_key` on Valchedrym, `wireguard.peer_855.preshared_key` with `presharedkey_enable=1` on the London Flint, and `PresharedKey` in mx2's `/etc/wireguard/wg0.conf` (from `stacks/backup-mx/cloud-init.yaml.tftpl`).

**Key material reaches a router only over a post-quantum SSH session.** dropbear on the routers offers only `curve25519-sha256`, and a recording of that session would expose the PSK to the same future attacker. Each OpenWrt router therefore runs a second SSH server on port 2222 that accepts only `sntrup761x25519-sha512` or `mlkem768x25519-sha256`. dropbear keeps port 22 for everyday logins. Port 2222 is closed on every WAN zone.

| Router | PQ SSH server | Files |
|---|---|---|
| Mladost 3 (OpenWrt 23.05) | opkg `openssh-server` 9.8p1, which offers `sntrup761x25519-sha512@openssh.com` | `/etc/ssh/sshd_config`, `/etc/init.d/sshd`; port 2222 added to firewall rule `mladost3-mgmt-from-homelab` |
| Valchedrym (OpenWrt 21.02) | OpenSSH 10.6p2, static MIPS build | `/usr/lib/sshpq/`, `/etc/sshpq/sshd_config`, `/etc/init.d/sshpq` |
| London Flint (GL 4.x, OpenWrt 21.02 base) | OpenSSH 10.6p2, static aarch64 build | `/usr/lib/sshpq/`, `/etc/sshpq/sshd_config`, `/etc/init.d/sshpq` |

The 21.02 package feeds stop at OpenSSH 8.4p1, which has only the older `sntrup4591761x25519` that current clients no longer offer. The static builds come from the signed upstream tarball (`openssh-10.6p2.tar.gz`, key `7168B983815A5EEF59A4ADFD2A3F414E736060BA`), compiled with Zig 0.17.1 against musl: `--without-openssl --without-zlib --with-privsep-user=nobody --sysconfdir=/etc/sshpq --libexecdir=/usr/lib/sshpq`, `LDFLAGS=-static -s`, targets `mips-linux-musleabi -mcpu=mips32r2` and `aarch64-linux-musl`. `auth-passwd.c` needs `#include <stdlib.h>` added, and a cross build needs `ac_cv_func_malloc_0_nonnull=yes` (and the `calloc` and `realloc` forms). Both static routers list the four paths, including `/etc/rc.d/S60sshpq`, in `/etc/sysupgrade.conf`. These binaries get no opkg updates; rebuild them for an OpenSSH security release. Check a router: `ssh -v -p 2222 root@<router>` must log `kex: algorithm: sntrup761x25519-sha512@openssh.com` (the devvm's OpenSSH 9.6 does not offer ML-KEM). When a router is reachable only through another SSH hop, use `ssh -J <hop> -p 2222 root@127.0.0.1`: the inner session's key exchange protects the data, whatever the hop uses.

#### Changing a peer's key or PSK without losing the site

Valchedrym and London have no way in except their tunnel, so a key change keeps a second tunnel up until the first one works again. mx2 needs none of this: it has its own public SSH.

1. Generate the PSK on tmpfs and store it in Vault `secret/opnsense`. Never print it.
2. On the router, over the PQ SSH server, create a runtime-only second interface: `ip link add wgtmp type wireguard`; give it a key from `wg genkey`, a temporary PSK, the hub as peer with `allowed-ips 10.0.0.0/8`, and a spare tunnel address (`10.3.2.105`, `.106` and `.107` were used). Add `ip rule add from <address> lookup <table>` with `10.0.0.0/8 dev wgtmp` in that table, so replies from that address leave by `wgtmp`, and accept input on `wgtmp` from `10.0.0.0/8`. A reboot removes all of it.
3. Add a temporary peer for that key with only the spare `/32` to `wireguard.yml`, run the playbook with `--check --diff`, then apply it.
4. Confirm a handshake, then `ssh -p 2222 root@<spare address>`.
5. Over that second tunnel, set the new PSK on the live interface with `wg set <if> peer <hub key> preshared-key <file on /tmp>` and in UCI with `uci batch` from a pipe, then run the playbook for the main peer at once. The current session stays valid for up to 3 minutes, so the swap loses no packets (0 lost pings per site on 2026-12-06).
6. Confirm a fresh handshake on the hub and the site's services, then delete `wgtmp`, the rule and the table on the router, the temporary peer from `wireguard.yml`, and the temporary Vault field.

If the second tunnel does not come up, delete it and leave the main tunnel alone. On OpenWrt, a `nohup` revert dies when the network restarts; this procedure restarts no interface.

### WireGuard (London — GL-iNet Flint 2)

- Interface: `wgclient1` (proto `wgclient`, config `peer_855`)
- Local IP: `10.3.2.6/32`
- Remote endpoint: `vpn.viktorbarzin.me:51821` (IPv4 only since 2026-07-09, A=176.12.22.76)
- Allowed IPs: `10.0.0.0/8, 192.168.1.0/24, 192.168.0.0/24, 2001:470:5a7f::/48`
- MTU: 1350, as on the hub (`provision.sh` sets it and the /48 above)
- Keepalive: 25 seconds
- Policy routing: GL-iNet marks traffic via iptables mangle → routing table 1001 (ipset `dst_net10`). IPv6 uses the tunnel only from and to London's `2001:470:5a7f:8::/64` (dell-worker), by source rule; `dst_net10_6` stays empty so household IPv6 to Sofia keeps using the WAN (`london-site.md`, "IPv6 for dell-worker")
- No masquerade since 2026-11-22: London devices reach Sofia under their own addresses (`firewall.wgclient1.masq '0'`, `wireguard.peer_855.masq '0'`, set by `scripts/london-flint/provision.sh`). Since ADR-0049 (2026-12-16) OPNsense no longer source-NATs London traffic to the Sofia home LAN either: it reaches home LAN hosts through the Sofia Flint with its own address. Since ADR-0050 (2026-12-16) traffic the homelab VLANs start toward London keeps its own address too; see `london-site.md`, "No masquerade on the tunnel". Which London devices may open connections to Sofia is decided per device by the `site_agent` chain, which `site-agent` builds from the Device registry's roles (`scripts/site-agent/`, installed by `scripts/london-flint/provision.sh`; `london-site.md`, "Device roles").
- Persistence: `/etc/firewall.user` injects LOCAL_POLICY mangle rule (GL-iNet's `gl-tertf` creates TUNNEL10_ROUTE_POLICY but not the LOCAL_POLICY rule for router-originated traffic)

**GL-iNet AllowedIPs format**: UCI `list allowed_ips` entries are concatenated by the `wgclient` protocol handler. Use a **single comma-separated entry** (`'10.0.0.0/8,192.168.1.0/24,192.168.0.0/24'`), NOT multiple list entries. Multiple entries cause a parse error like `10.0.0.0/8192.168.1.0/24` (no separator).

**DNS**: AdGuardHome runs on the router. Upstream DNS should NOT include `1.1.1.1` — it creates conntrack conflicts with ICMP and GL-iNet's `carrier-monitor` health check floods Cloudflare, triggering ICMP rate limits. Use `9.9.9.9`, `8.8.4.4` instead. Health check IPs (`glconfig.general.track_ip`) should use `1.0.0.1` not `1.1.1.1`.

### WireGuard (Valchedrym — OpenWRT)

- WireGuard IP: `10.3.2.5`, interface `WG`
- Remote endpoint: Sofia public IP
- LAN: `192.168.0.0/24`
- Access: dropbear listens on `192.168.0.1:22` (LAN instance) and the WAN address, not on `10.3.2.5`, so `ssh root@192.168.0.1` works from Sofia and `ssh root@10.3.2.5` is refused. The WAN instance (firewall rule `allow ssh`, key login) is the way in when the tunnel is down: `ssh root@valchedrym.ddns.net`, the same host key as over the tunnel.
- No NAT toward Sofia since 2026-12-16 (ADR-0050): the `vpn` zone (network `WG` and `tailscale0`) and the `lan` zone have `masq '0'`, set by [`scripts/valchedrym-openwrt/provision.sh`](../../scripts/valchedrym-openwrt/provision.sh). Sofia sees Valchedrym devices as `192.168.0.x`, and the alarm (`.10`) and the video recorder (`.11`) see each Sofia client's own address; both take their gateway `192.168.0.1` from DHCP reservations. Traffic out `tailscale0` keeps its own source NAT (`firewall.@nat[0]`, `tailscale snat`, to `100.64.0.13`). The PQ SSH server answers on port 2222 of any address the `vpn` zone accepts. The router has about 6 MB of `MemAvailable`; a PQ SSH session takes about 2 MB.
- Monitoring: a blackbox ICMP job `valchedrym-icmp` probes 10.3.2.5 every 30 s, and `ValchedrymTunnelDown` posts after 10 minutes, inhibited during Sofia egress outages like `LondonTunnelDown`. An outage at the house (power, or the A1 PPPoE session dropping) cannot be fixed remotely; `ifstatus wan` on the router shows how long the WAN has been up.

#### Valchedrym as a second REALITY entrypoint

The router relays REALITY from its own public address to Sofia, so a client
has a second address for the same server: `valchedrym.ddns.net:443`, with
Sofia's REALITY profile otherwise unchanged (SNI `www.cloudflare.com`, same
UUID and key). Port 443 helps on a network that blocks Sofia's `:8080`.

```mermaid
flowchart LR
  C["client"] -->|"tcp/443"| V["Valchedrym OpenWrt<br/>valchedrym.ddns.net"]
  V -->|"DNAT + masquerade"| S["Sofia WAN<br/>176.12.22.76:8080"]
  S -->|"OPNsense NAT"| X["xray-reality<br/>10.0.20.200:7443"]
  X -->|"failed handshake"| CF["www.cloudflare.com:443"]
```

- **Rule**: uci `firewall.@redirect[8]`, name `vless + reality`, WAN tcp/443
  to `176.12.22.76:8080`. It lives only in the router's own config. The VPN
  portal does not hand out this address, so a client adds it by hand.
- **Address**: Valchedrym's WAN is a dynamic A1 address in `85.130.32.0/19`
  that changes about once a day. `valchedrym.ddns.net` follows it.
- **Masquerade**: Sofia sees every relayed connection with Valchedrym's
  address as the source, including internet scans of Valchedrym's port 443.
  REALITY passes each failed handshake on to `www.cloudflare.com:443` from
  the node that runs the xray pod. Two consequences, both handled in
  [network-security-monitoring.md](network-security-monitoring.md):
  `netsec-alerts` leaves out node to www.cloudflare.com:443, and CrowdSec
  allowlists Valchedrym's current address through `lapi_allowlist_dns`, so a
  relayed scan cannot ban the site.
- **Older forwards**: `@redirect[5]` (WAN 53 to `176.12.22.76:70`) and
  `@redirect[6]` (WAN 54 to `87.97.187.45:70`), both named `shadowsocks`.
  Sofia forwards nothing on port 70 (`playbooks/files/opnsense/nat_port_forwards.yml`),
  and Suricata saw no Valchedrym traffic to port 70 from 2026-11-03 to 11-17.

### WireGuard (Mladost 3 — OpenWRT)

- Router: TP-Link TL-WDR4300 v1, OpenWrt 23.05.0 (userland packages at the final 23.05 builds, kernel 5.15.134) with a USB extroot for packages. Kept on 23.05 by decision (2026-10-03): a sysupgrade would mean rebuilding the extroot, and nothing listens on the WAN side. Its Sofia-era config was reset to stock and backed up on the router at `/root/config-backup-sofia-era-20261003/`. It was the Sofia edge router before the TP-Link AX6000; the AX6000's cloned WAN MAC `10:fe:ed:9b:7d:3e` comes from it, and the GL.iNet Flint 4 that replaced the AX6000 on 2026-12-15 keeps that MAC.
- WireGuard IP: `10.3.2.7`, interface `wg0`, peer `vpn.viktorbarzin.me:51821`, keepalive 25s
- Allowed IPs: `10.0.0.0/8, 192.168.1.0/24, 192.168.8.0/24, 192.168.9.0/24` with `route_allowed_ips=1`. The site's own `192.168.3.0/24` stays out of this list, because routing it into the tunnel cuts the router off from its own LAN (the 2026-04-12 Valchedrym fix). Internet traffic stays on the local ISP.
- LAN: `192.168.3.0/24`, router `192.168.3.1`. WAN: DHCP with the previous D-Link's MAC `00:18:F3:68:52:92` cloned.
- Firewall: `lan → vpn` and `vpn → lan` forwarding. The `vpn` zone does not masquerade since 2026-12-16 (ADR-0050, set by [`scripts/mladost3-openwrt/provision.sh`](../../scripts/mladost3-openwrt/provision.sh)), so Sofia sees Mladost 3 devices as `192.168.3.x`; the Sofia Flint routes `192.168.3.0/24` back through OPNsense (ADR-0049). SSH (key only, dropbear on 22 and the PQ OpenSSH on 2222) and LuCI answer on the LAN and tunnel addresses for `10.0.0.0/8` sources. Since 2026-10-05 SSH is also open on the public address 77.85.22.145 to any source (firewall rule `mladost3-ssh-wan`, IPv4, key only; Viktor's choice over a Sofia + mx2 allowlist) as the way in when the tunnel is down: `ssh root@77.85.22.145`, or `ssh -J ubuntu@92.5.132.215 root@77.85.22.145` when Sofia's own internet is down (mx2 needs `-i ~/.ssh/backup-mx`). LuCI and everything else stay closed on the WAN.
- banIP 1.0.1 (OpenWrt's nftables ban tool, chosen over fail2ban because Python would take most of the router's ~46 MB spare RAM) guards the WAN: it watches logread for dropbear `Exit before auth from` and LuCI `failed login`, bans an address after 3 hits for 24 h (`ban_logcount=3`, `ban_nftexpiry=24h`), and loads the firehol level 1 blocklist (~3,900 entries). Never banned (`/etc/banip/banip.allowlist`): 10.0.0.0/8, 192.168.0.0/16, Sofia WAN 176.12.22.76, mx2 92.5.132.215 and the router's own address (`ban_autoallowuplink=ip`, not the whole ISP /21). Its events reach Loki as `{job="syslog", host="mladost3-openwrt"} |= "banIP"`. Unban: `nft delete element inet banIP blocklistv4 { <ip> }`, or LuCI → Services → banIP. Verified 2026-10-05: four failed logins from mx2 (before it was allowlisted) banned it within 4 s while key login from Sofia kept working. The address is ISP DHCP and has not changed so far; if it does, the hub's peer endpoint shows the new one once the tunnel is back. uhttpd serves plain HTTP on :80 with `redirect_https=0`, so the reverse-proxy ingress can reach it.
- DNS: dnsmasq forwards to `9.9.9.9` / `8.8.4.4`, with `rebind_domain viktorbarzin.me` so internal names (A = 10.0.20.203) resolve, as on Valchedrym.
- Names: `mladost3.viktorbarzin.lan` = 10.3.2.7, declared in `stacks/technitium/modules/technitium/static_records.tf`; `mladost3-openwrt.viktorbarzin.lan` = 192.168.3.1 (PTR in `3.168.192.in-addr.arpa`), a hand row in phpIPAM that `phpipam-import` publishes. LuCI is public at `mladost3.viktorbarzin.me` behind Authentik.
- Hostname `mladost3-openwrt`, the same name it carries in DNS, Loki, Prometheus and Uptime Kuma. It doubles as a residential external vantage for testing the homelab from outside (public 77.85.22.145, BTC/Vivacom AS8866): [`../runbooks/external-vantages.md`](../runbooks/external-vantages.md).
- Credentials: root SSH by key; LuCI root password in Vaultwarden `mladost3.viktorbarzin.me`.
- Backup: weekly automatic backups by `router-config-backup` on the PVE host (Sunday 04:30, to `/mnt/backup/routers/mladost3-openwrt/` and on to the Synology, 8 kept; see backup-dr.md). Each holds the settings and the installed-package list. A one-time full snapshot sits next to them in `full-20261127/`: raw flash (including the `art` Wi-Fi calibration), the stick's files, a ready stick image, and 23.05.0 firmware with the packages built in. It contains the WireGuard private key and the root password hash. Restore steps: [`docs/runbooks/mladost3-router-restore.md`](../runbooks/mladost3-router-restore.md). An older one-off copy of the config, `backup-mladost3-openwrt-2026-10-05.tar.gz`, is in Nextcloud (top level, no share link).
- Monitoring (2026-10-03): a hotplug hook `/etc/hotplug.d/iface/90-mladost3-syslog` (source in [`scripts/mladost3-openwrt/`](../../scripts/mladost3-openwrt/)) reconnects the log sender whenever `wg0` comes up, because at boot `logread` connects before the tunnel exists and would otherwise sit on a WAN-sourced socket (seen at the 2026-10-05 cutover; the hook is listed in `/etc/sysupgrade.conf` so backups carry it). It restarts only the `logremote` instance (`ubus call service delete` + `/etc/init.d/log start`), so logd and its 256 KB buffer (`system.log_buffer_size`) survive. Once per boot it logs the lines collected before the tunnel came up again under the tag `bootlog`, so the boot log reaches Loki as `{host="mladost3-openwrt", app="bootlog"}`; each line keeps its original time in its text, and Loki stamps the replay time. `logread -l N -r` cannot replay the backlog: it fails with `Failed to send log data`. Lines logged while the tunnel is down later are still lost. logd sends syslog over TCP to the in-cluster listener `10.0.20.208:514`, queryable as `{job="syslog", host="mladost3-openwrt"}` (the listener relabels by the router's hostname `mladost3-openwrt`). Prometheus scrapes its `prometheus-node-exporter-lua` at `192.168.3.1:9100` (job `mladost3-router`, instance `mladost3-openwrt`, firewall rule `mladost3-mgmt-from-homelab` allows 22/80/443/2222/9100 from 10/8), a blackbox ICMP job `mladost3-icmp` probes 10.3.2.7, and `Mladost3TunnelDown` posts to Slack after 10 minutes, inhibited during Sofia egress outages like `LondonTunnelDown`. Uptime Kuma also checks 192.168.3.1:80 (monitor `mladost3-openwrt (192.168.3.1)`).
- Boot: the USB stick enumerates about 12 s after power-on, later than extroot's first check, so `delay_root` is 30 in both the internal and the extroot `fstab`. With the old value (5) some boots fell back to the internal flash overlay, which holds the pre-2026 Sofia-era config. Shut it down with `halt`; every power pull costs an ext4 journal recovery on the stick.
- Stick dropout, 2026-10-07: the stick dropped off the USB bus at 18:27 UTC and re-enumerated as `sdb` within a second. The router did not reboot and no I/O errors came first, so a contact or power glitch is likelier than worn flash. `/overlay` stayed mounted on the vanished `sda1`, every overlay read failed, and the router kept routing from page cache until an on-site reboot on 2026-10-16. On a router in that state, every file it still uses exists only in page cache. A heavy read, such as a 256 MB `dd` of the stick on 2026-10-14, evicts those pages for good, and that is how SSH and LuCI were lost until the reboot. Run only tiny commands there, call applets as `/rom/bin/busybox <applet>`, and test the stick after a reboot.
- Self-heal (2026-10-16): `router-watchdog` (source and tests in [`scripts/mladost3-openwrt/`](../../scripts/mladost3-openwrt/)) reboots the router when nobody could otherwise reach or manage it. It is a procd service (`/etc/init.d/router-watchdog`, `/usr/sbin/router-watchdog`, all three paths in `/etc/sysupgrade.conf`) that runs a copy in `/tmp` under `/rom/bin/busybox` and uses only shell builtins and ROM applets, so it keeps working after the stick dies.
  - Stick dropout, checked every minute: `/overlay`'s device has vanished and a disk with the stick's ext4 UUID is back under another name. Since 2026-11-22 it does not reboot at once, because routing, Wi-Fi, DHCP and the tunnel keep running from memory (8.5 days in October). It reboots at the quiet hour 04:00 Sofia time (the lowest WAN traffic, about 43 kbps on a 14-day average), and sooner if the tunnel fails two checks 2 min apart, if `hostapd`, `dnsmasq`, `dropbear` or `netifd` is missing on two checks in a row, or after 24 h whatever the clock says. The hour comes from `/tmp/TZ`, never `/etc/TZ`, which resolves through the dead overlay. It keeps the stick's UUID in `/tmp/router-watchdog.state`, so a copy that procd restarts after the dropout still recognises the stick.
  - USB power: before a dropout reboot it switches both USB ports off for 5 s through `/sys/class/gpio/tp-link:power:usb1/value` and `usb2/value` (hub ports 1-1.1 and 1-1.2, LEDs `green:usb1` and `green:usb2`), so the stick restarts clean whichever port it is in, and always writes them back on. The stick has been in port 2 since 2026-11-27. If the stick stays gone it logs once and stays up, because a reboot would boot the Sofia-era config on internal flash, and it switches the ports off and on after 2 min and then every 30 min. When the stick returns, the quiet-hour wait starts.
  - Tunnel loss, checked hourly: it pings `10.3.2.1` and `10.0.10.1`, retries five times 2 min apart, then reboots if Sofia's public address `176.12.22.76` answers. It holds off for 6 h of continuous loss when Sofia is silent too, or when its own previous reboot did not bring the tunnel back (marker `/etc/router-watchdog.rebooted`, cleared on the next healthy check).
  - It never reboots within 10 min of boot, and reboots through sysrq (`s`, `u`, `b`), which needs no files. Deploy: copy `router-watchdog` to `/usr/sbin/` and `90-mladost3-syslog` to `/etc/hotplug.d/iface/`, then `/etc/init.d/router-watchdog restart`; run `test-router-watchdog.sh` (Docker, OpenWrt 23.05 image) first.
  - Logs: `{job="syslog", host="mladost3-openwrt", app="router-watchdog"}`, one `healthy` line per hourly check. The Loki alert `SiteRouterDiskOrWatchdog` posts to Slack on stick I/O errors, a USB reset or disconnect (kernel `usb 1-1.N:` lines), or any watchdog action, on every router that ships syslog. `SiteRouterWatchdogSilent` posts when the watchdog has logged nothing for 3 h while the router's other lines still arrive. Count the stick's disconnects: `{job="syslog", host="mladost3-openwrt", app="kernel"} |= "USB disconnect"` (the relay sends some lines twice).
  - Stop it: `/etc/init.d/router-watchdog stop` (and `disable` to keep it off after a reboot).

### WireGuard (in-cluster roaming server, retired 2026-12-15)

From 2025 to 2026-12-15 roaming devices could connect to
`vpn.viktorbarzin.me:51820` (and `:88` on the home router), the `wireguard`
pod in `stacks/wireguard` on MetalLB `10.0.20.207`, `wg0` `10.3.0.1/16`, with
portal devices from `10.3.5.0/24`. It had 3 peers and no handshake after
2026-12-06, so it was retired: the stack was destroyed and deleted, the
home router's forwards of 51820 and 88 and the OPNsense forward of 51820
were removed, and `10.0.20.207` is free. Roaming devices use the Headscale
tailnet, which falls back to DERP over 443 where UDP is blocked; permanent
sites stay on the OPNsense hub on `:51821`. To rebuild it, restore
`stacks/wireguard` from git history; its keys and static peers are in older
Vault versions (below).

### Vault Secrets

- Headscale OIDC client secret: `secret/headscale/oidc_client_secret`
- Site WireGuard keys live in `secret/viktor`: `mladost3_wg_private_key` / `mladost3_wg_public_key`, and `backup_mx_wg_*` for mx2. No London or Valchedrym router keys were found in Vault on 2026-10-03. An earlier version of this doc named `secret/pfsense/wg_privkey_*`, a path that does not exist. The hub's private key is `wireguard_tun_wg0_private_key` in `secret/opnsense`.
- Site-to-site hub preshared keys, one per peer, are in `secret/opnsense`: `wg_psk_valchedrym`, `wg_psk_london`, `wg_psk_backup_mx`, `wg_psk_mladost3`.
- Retired roaming server (`stacks/wireguard`, until 2026-12-15): its `wireguard_*`
  fields (private key, static peers, firewall script, peer PSKs) were removed from
  `secret/platform` and `secret/viktor` on 2026-12-15. They remain in the older
  versions: `vault kv get -version=96 secret/platform` and `-version=147 secret/viktor`.
  The server shared its private key with the OPNsense hub, whose copy is
  `wireguard_tun_wg0_private_key` in `secret/opnsense`.

## Decisions & Rationale

### Why Headscale Instead of Plain WireGuard?

**Alternatives considered**:
1. **WireGuard with static configs**: Requires manual key distribution, complex peer management.
2. **OpenVPN**: Slower, more overhead, less mobile-friendly.
3. **Commercial Tailscale**: SaaS, not self-hosted, less control over data.

**Decision**: Headscale provides:
- **Mesh networking**: Clients connect directly, not through a central server.
- **OIDC authentication**: No pre-shared keys, integrates with existing SSO.
- **Easy onboarding**: Users install official Tailscale app, no custom configs.
- **Self-hosted**: Full control over control plane and data.

**Trade-off**: More complex setup than plain WireGuard, but operational benefits outweigh initial complexity.

### Why Split DNS (AdGuard + Technitium)?

**Alternatives considered**:
1. **Single DNS server (Technitium only)**: Requires forwarding all public domains to upstream, creating single point of failure.
2. **Cloudflare only**: Fast, but no internal `.lan` domain support without zone delegation.
3. **Tailscale MagicDNS only**: Depends on Headscale control plane, fails if control plane is down.

**Decision**: Split DNS architecture provides:
- **Resilience**: If Headscale tunnel fails, public DNS still works via AdGuard → Cloudflare.
- **Ad-blocking**: AdGuard filters ads and malicious domains for all VPN clients.
- **Internal domains**: Technitium authoritatively serves `.lan`, no external dependency.

**Key benefit**: Zero tunnel dependency for public DNS. Users can browse the internet even if the homelab is completely offline.

### Why Embedded DERP Relay?

**Alternatives considered**:
1. **External DERP relays only (Tailscale's public relays)**: Free, but adds latency and exposes traffic metadata to Tailscale.
2. **No DERP, direct connections only**: Fails for symmetric NAT clients (mobile networks).

**Decision**: Embedded DERP (region 999) provides:
- **Privacy**: All relay traffic stays within the homelab.
- **Reliability**: Not dependent on Tailscale's public infrastructure.
- **No extra ports**: DERP uses HTTPS (443), same as Headscale API.

**Trade-off**: Adds CPU/memory overhead to Headscale pod, but minimal compared to benefits.

### Why OIDC Authentication Instead of Pre-Authorized Keys?

**Alternatives considered**:
1. **Pre-authorized keys**: Headscale generates keys, admin shares with users.
2. **Shared secret**: Single password for all users.

**Decision**: OIDC via Authentik provides:
- **Centralized access control**: Add/remove users in one place.
- **Audit trail**: Authentik logs all login attempts.
- **Group-based authorization**: Only "Headscale Users" group can access VPN.
- **SSO integration**: Users already have accounts in Authentik for other services.

**Key workflow**: Admin invites user → user logs in via Authentik → admin approves device → access granted. No key exchange needed.

## Troubleshooting

### Headscale Login Fails (OIDC Error)

**Symptoms**: `tailscale login --login-server` opens browser, but after Authentik login, shows "OIDC error: invalid state".

**Diagnosis**: Check Headscale logs: `kubectl logs -n headscale deploy/headscale`

**Common causes**:
1. **Client clock skew**: OIDC tokens have short validity (5 minutes). Ensure client's system time is accurate.
2. **Callback URL mismatch**: Authentik application must have `https://headscale.viktorbarzin.me/oidc/callback` in Redirect URIs.
3. **Group membership**: User is not in "Headscale Users" group in Authentik.

**Fix**: Sync system clock, verify Authentik application config, add user to group.

### Direct Connection Fails, Traffic Goes via DERP

**Symptoms**: `tailscale status` shows `relay "home"` instead of direct connection. Higher latency.

**Diagnosis**: Check DERP usage: `tailscale netcheck`

**Common causes**:
1. **Symmetric NAT**: Mobile networks or restrictive corporate firewalls block UDP hole-punching.
2. **Firewall blocking WireGuard**: UDP blocked on one or both clients.
3. **STUN failure**: Can't determine external IP and port.

**Fix**: This is expected behavior in many environments. DERP relay ensures connectivity. If latency is unacceptable, use site-to-site WireGuard instead.

### Can't Resolve .lan Domains from VPN

**Symptoms**: `nslookup nextcloud.viktorbarzin.lan` returns `NXDOMAIN`.

**Diagnosis**: Check DNS chain: Client → AdGuard → Technitium.

**Steps**:
1. Verify AdGuard is running: `kubectl get pod -n adguard`
2. Check AdGuard conditional forwarding: Query AdGuard directly: `nslookup nextcloud.viktorbarzin.lan <adguard-ip>`
3. Check Technitium: `nslookup nextcloud.viktorbarzin.lan 10.0.20.201`

**Common causes**:
1. **AdGuard not forwarding .lan**: Conditional forwarding rule missing or misconfigured.
2. **Technitium down**: Pod crash-looping or PVC corrupted.
3. **DNS propagation delay**: Technitium zone update not yet applied.

**Fix**: Verify conditional forwarding in AdGuard UI. Restart Technitium if needed. Check zone file in Technitium UI.

### VPN Client Can't Reach K8s Services

**Symptoms**: Can `ping 10.0.20.1` (OPNsense), but `curl https://immich.viktorbarzin.me` times out.

**Diagnosis**: Check connectivity at each layer:
1. **DNS**: Does `nslookup immich.viktorbarzin.me` return correct IP?
2. **Routing**: Can client reach MetalLB IP? `ping <loadbalancer-ip>`
3. **Firewall**: Is OPNsense blocking traffic from VPN subnet?

**Common causes**:
1. **Split DNS working too well**: Client resolves to Cloudflare IP instead of internal LAN IP. Expected for proxied domains — use direct domain (e.g., `immich-direct.viktorbarzin.me`).
2. **ACL policy**: Headscale ACL blocks client from accessing certain subnets.
3. **OPNsense NAT rule missing**: Traffic from VPN subnet not routed to VLAN 20. Since ADR-0049 OPNsense NATs nothing on WAN, and since ADR-0050 nothing toward the WireGuard sites except the tailnet.

**Fix**: For proxied domains, use non-proxied DNS names. Check Headscale ACL policy. Verify OPNsense NAT rules (`playbooks/files/opnsense/nat_outbound.yml`).

### DERP Relay Returns 502 Bad Gateway

**Symptoms**: Tailscale clients can't connect, DERP shows offline in `tailscale netcheck`.

**Diagnosis**: Check Headscale ingress: `kubectl get ingress -n headscale`

**Common causes**:
1. **Traefik middleware blocking DERP traffic**: Forward-auth interferes with WebSocket upgrade.
2. **Headscale pod not ready**: Liveness probe failing.
3. **Cloudflared tunnel issue**: DERP uses WebSockets, which require HTTP/1.1 upgrade support.

**Fix**: Ensure Headscale ingress has `protected = false` (no forward-auth). Check Headscale pod readiness. Verify Cloudflared supports WebSocket upgrades.

### WireGuard Site-to-Site Tunnel Disconnects

**Symptoms**: Can't reach services in London from Sofia. `ping 192.168.8.1` fails.

**Diagnosis**: Check the hub's WireGuard status: `ssh root@10.0.10.1 wg show wg0` lists each peer's endpoint, latest handshake and transfer. See `docs/runbooks/opnsense.md` for OPNsense access.

**Common causes**:
1. **AllowedIPs parse error on GL-iNet**: If `wg show wgclient1` shows no peers and interface is DOWN with `qdisc noop`, check `/etc/config/wireguard` peer config. AllowedIPs must be a single comma-separated entry, not multiple `list` entries (see London section above).
2. **IPv6 endpoint resolution** (does not apply today): `vpn.viktorbarzin.me` has had no AAAA record since 2026-07-09, so peers resolve IPv4 only. An AAAA added back would also need UDP 51821 in the Flint's IPv6 pass list (`scripts/sofia-flint/sofia-perimeter.firewall`) and in OPNsense's WAN rules (`filter.yml`).
3. **Keepalive packets dropped**: Firewall or ISP blocking UDP 51821.
4. **Public IP changed**: Dynamic IP on remote site changed, config still has old IP.
5. **GL-iNet policy routing lost**: After firewall reload, check if `TUNNEL10_ROUTE_POLICY` and `LOCAL_POLICY` mangle rules exist. If not, run `/etc/init.d/firewall restart` and check `/etc/firewall.user` execution.
6. **Kill switch active**: If WG interface is DOWN, table 1001 only has blackhole routes → all marked traffic dropped → IPv4 internet broken.

**Fix**: Check `wg show wgclient1` on London router. If no peers, fix AllowedIPs format and `ifdown/ifup wgclient1`. Verify handshake with `ping 10.3.2.1`.

## Related

- **Runbooks**:
  - `docs/runbooks/add-headscale-user.md`
  - `docs/runbooks/reset-derp-relay.md`
  - `docs/runbooks/update-wireguard-peer.md`
  - `docs/runbooks/breakglass-host.md`
- **Architecture Docs**:
  - `docs/architecture/networking.md` — Core network architecture
  - `docs/architecture/dns.md` — Full DNS architecture (coming soon)
- **Reference**:
  - `.claude/reference/authentik-state.md` — OIDC application configs
  - `.claude/reference/service-catalog.md` — Full service inventory
