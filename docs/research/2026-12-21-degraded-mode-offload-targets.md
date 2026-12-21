# Where public apps can run while the Sofia R730 is down (2026-12-21)

Read-only research. Nothing was created, applied or committed. One `oci compute compute-capacity-report create` ran per Frankfurt AD (11:36 UTC). Repo facts cite file paths; vendor facts cite the vendor's own page, read on 2026-12-21.

## Answer

| Rank | Target | Runs | Cost | Effort |
|---|---|---|---|---|
| 1 | **Cloudflare edge copies** (Workers Cache API, as the shop already does) | Shop storefront now; Wrongmove public pages only if its quota allows | $0 | Low (shop: done) |
| 2 | **OCI second E2.1.Micro**, Frankfurt, Always Free | Vaultwarden read-only, shop read-only with its 25 MB Postgres | $0, cannot bill (no card on file) | Medium |
| 3 | **Koyeb or Render free web service** | One small stateless app each, data pulled from R2 or Neon | $0, sleeps when idle | Medium |
| 4 | **Neon Free** Postgres | Shop DB (25 MB); not Wrongmove (9.3 GB vs 1 GB cap) | $0, blocked at cap, not billed | Low |
| 5 | Sofia Pi / Synology / Flint 4 | Only the R730-only failure; dies in a site power or WAN outage | $0 | Medium |
| 6 | London Dell worker | Not usable: Tang and control plane are in Sofia, laptop is off for days by design | $0 | High |
| - | OCI A1, GCP, AWS, Azure, Fly.io, Northflank, Cloudflare Containers | Ruled out: no capacity, US-only, time-limited, or card-backed billing | see below | - |

**Wrongmove has no free target that holds it.** Its database is 9,335 MB with PostGIS and pgvector. Every free managed Postgres caps at 0.5 to 2 GB. The only free disk large enough is OCI block storage on a 1/8-OCPU Micro. Its degraded mode is a cached read-only copy at the edge, or nothing.

## What a degraded target must survive

Every R730 outage so far took more than the R730:

| Date | Cause | Also down |
|---|---|---|
| 2026-07-18 | Site grid failure, UPS ran out after 2h01m | Synology NAS lost power too; rpi-sofia stayed off and needed a person on site ([post-mortem](../post-mortems/2026-07-18-sofia-power-outage-unclean-shutdown.md) §1, §6) |
| 2026-10-23 | Garage segment lost the home router | Apartment side (NAS, Wi-Fi) stayed up (memory #16273) |
| 2026-12-15 | Sofia WAN and router drops during the Flint 4 cutover | The whole site (memories #20703, #20706) |

During any of these the operator's own tools are gone too. The devvm (VM 102) runs on the R730. Tier-1 Terraform state is in `pg-cluster-v18` and Tier-1 state keys come from Vault transit ([docs/agents/terraform.md](../agents/terraform.md) lines 81, 87, 91). So `cloudflared`, `backup-mx` and `tatkovagradina` cannot be applied mid-outage. **Failover must switch by itself at the edge, and the standby must hold copies of its secrets before the outage**, because Vault is unreachable once it starts.

## Current edge behaviour

- The zone Worker `outage-failover` intercepts only 530, 521, 522 and 523, and only for browsable GET/HEAD with `Accept: text/html`. Everything else passes through unchanged ([worker_failover.js](../../stacks/cloudflared/modules/cloudflared/worker_failover.js) lines 6-17). Bitwarden clients are API clients, so they get the raw 530 today.
- It runs on an allow-list of hosts, about 7,800 invocations a day against the 100k free quota ([worker.tf](../../stacks/cloudflared/modules/cloudflared/worker.tf) lines 34-75). `vaultwarden` is on the list (line 164).
- **`wrongmove` is excluded on purpose**: 5,000 visitors a day would spend the zone's shared 100k/day allowance (worker.tf, exclusion comment above `locals`; realestate-crawler spec 003 `edge.off-failover-worker`).
- The shop runs its own Worker in Ivan's Cloudflare account, so it has its own 100k/day. It keeps a 30-day per-colo copy of every page the server marks shared, and serves it with an "orders paused" banner on 5xx, 52x, 530 or a thrown fetch ([edge-worker.tf](../../stacks/tatkovagradina/edge-worker.tf), [edge-fallback.js](../../stacks/tatkovagradina/files/edge-fallback.js) lines 1-40). `/assets` and `/img` are immutable and cached by Cloudflare for a year.
- A Worker `fetch()` to a same-zone grey-cloud host failed on 2026-07-08 (worker_failover.js lines 36-40). Cloudflare documents that a same-zone fetch goes straight to the zone's origin and skips Worker routes, unless `global_fetch_strictly_public` is on ([compatibility flags](https://developers.cloudflare.com/workers/configuration/compatibility-flags/), [fetch](https://developers.cloudflare.com/workers/runtime-apis/fetch/), [routes](https://developers.cloudflare.com/workers/configuration/routing/routes/): "Routes cannot be the target of a same-zone fetch() call").
- **Workers VPC** is in beta, free on all Workers plans, and binds a Worker to a host:port behind a Cloudflare Tunnel ([Workers VPC](https://developers.cloudflare.com/workers-vpc/), updated 2026-12-08). This is the cleanest way for the outage Worker to reach a standby origin without a public hostname. Not tested here.
- Do not use a **tunnel replica** for a standby. Cloudflare sends traffic to the geographically closest healthy replica, with "no guarantee about which replica will be chosen" ([tunnel terms](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/tunnel-useful-terms/)). A Frankfurt replica would take live traffic while Sofia is healthy and serve stale data.

## Option 1: Oracle Cloud

### A1 capacity now

| AD | Shape | Result (2026-12-21 11:36 UTC) |
|---|---|---|
| EU-FRANKFURT-1-AD-1 | VM.Standard.A1.Flex 2 OCPU / 12 GB | `OUT_OF_HOST_CAPACITY` |
| EU-FRANKFURT-1-AD-2 | same | `OUT_OF_HOST_CAPACITY` |
| EU-FRANKFURT-1-AD-3 | same | `OUT_OF_HOST_CAPACITY` |

This matches the six failed placements of August 2026 ([immich-front-cache.md](immich-front-cache.md), last section). The tenancy limit reads `standard-a1-core-count` = 2 per AD (`oci limits value list`). Oracle's allowance is 1,500 OCPU-hours and 9,000 GB-hours a month, "equivalent to 2 OCPUs and 12 GB" ([Always Free resources](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm)).

### Pay As You Go

- **Capacity:** Oracle says the error "indicates a temporary lack of Always Free shapes in your home region" and that PAYG "gives you access to more types of Compute resources" ([resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm)). It does not promise A1 capacity. Forum reports that PAYG tenancies place A1 more easily are anecdotal and I did not verify them.
- **Cost inside the limits:** $0. "Oracle doesn't charge for Always Free resources after you upgrade, and will only charge you for resource usage above the Always Free limits" (same page).
- **Accidental charges:** neither Oracle page mentions a spending cap; the only control named is compartment quotas. After an upgrade, any resource past a free limit bills: an A1 above 2 OCPU/12 GB, a third Micro, block volumes past 200 GB total, a non-home-region volume, or any paid shape. Today the account is `FREE_TIER`, `PROMO`, with `payment-options: []` (`oci osp-gateway subscription-service subscription list`, run 2026-12-21), so it cannot bill.
- **Card history:** the July 2026 upgrade attempt put an £80 pre-authorisation on a Revolut card and the processor rejected it (memory #7324).

### Second E2.1.Micro

- Allowance: two E2.1.Micro, 1/8 OCPU and 1 GB each, 50 Mbps to the internet ([resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm)). Micro quota was 2, in AD-3 only (memory #7324); mx2 uses one ([stacks/backup-mx/main.tf](../../stacks/backup-mx/main.tf) lines 56, 228).
- Storage: 200 GB block total across all boot and block volumes. mx2's boot volume is 45 GB (`df` on mx2). A second 47 GB boot leaves about 108 GB, enough for a full Wrongmove copy on disk. Outbound transfer is 10 TB a month ([resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm)).
- mx2 today: 954 MB total, 513 MB used, 440 MB available, no swap (`free -m`, 2026-12-21). It runs postfix, nginx, gatus, xray, dnstt, tailscaled and a keep-alive load. Moving apps onto mx2 itself would starve the backup MX.
- **Idle reclamation:** an Always Free instance is reclaimed when 95th-percentile CPU, network and (A1 only) memory are all under 20% for 7 days (resourceref). A standby is idle by nature, so it needs mx2's `keepalive-cpu` pattern.
- **Fits:** Vaultwarden (about 50 MB) plus the shop (about 111 MiB) plus a small Postgres with its 25 MB database plus cloudflared. My estimate is 400-500 MB with the OS. Not measured.
- **Does not fit Wrongmove well:** the disk fits, but 9.3 GB of PostGIS and pgvector data on 1/8 OCPU and under 1 GB RAM would page from disk on every search. Wrongmove sign-in uses Authentik in Sofia ([stacks/real-estate-crawler/authentik.tf](../../stacks/real-estate-crawler/authentik.tf)), so sign-in fails during the outage anyway.
- **Sync path:** an hourly cluster CronJob pushes a Vaultwarden backup (`/vaultwarden backup` or sqlite `.backup`, plus `attachments/`, `rsa_key*`, `config.json`, per the [Vaultwarden wiki](https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault)) and a `pg_dump` of `tatkovagradina` over Tailscale, which mx2 already runs. Product images stay at the edge (`/img` cached a year); a Garage-to-standby copy is needed only for images never fetched.
- **Traffic:** a cloudflared tunnel on the Micro, reached from the outage Worker by Workers VPC or a same-zone proxied hostname, only after the primary returns 530/52x.
- **Vaultwarden note:** Bitwarden clients that are already logged in keep working read-only against their local encrypted copy, and they unlock offline; only a new login needs the server ([Using Bitwarden offline](https://bitwarden.com/help/using-bitwarden-offline/), [log in vs unlock](https://bitwarden.com/help/understand-log-in-vs-unlock/)). A standby helps new devices and the web vault. It must refuse writes, or edits made there are lost at failback. The wiki pages read show no read-only switch, so that needs a proxy rule that blocks non-GET API calls.
- **Risks:** reclamation, the 30-day account clause (memory #9614; the FAQ page returned 403 so I could not re-read it), 50 Mbps cap, a stale copy up to one sync interval old, secrets copied off-site.
- **Effort:** medium. New Micro in `stacks/backup-mx`, a sync CronJob, a Worker change.

## Option 2: other always-free compute

| Provider | Free compute | Sleeps | Egress | Card | What bills | Fits |
|---|---|---|---|---|---|---|
| GCP | 1 e2-micro, US regions only (us-west1, us-central1, us-east1), 30 GB disk | No | 1 GB/month from North America | Billing account required | Overage billed at standard rates | Poor: US latency, 1 GB egress. [GCP free features](https://docs.cloud.google.com/free/docs/free-cloud-features) |
| AWS (new accounts) | Free plan, $100 credits plus up to $100 more | No | - | Not stated on terms page | Free plan ends at 6 months or when credits run out; account closed 90 days later | No: time-limited. [AWS terms](https://aws.amazon.com/free/terms/) (updated 2025-07-09), [AWS docs](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier.html) |
| Azure | B1s, B2pts v2, B2ats v2 750 h/month for 12 months; Container Apps 180k vCPU-s, 360k GiB-s, 2M requests always free | Container Apps scale to zero | - | Yes ($1 hold) | Must move to PAYG within 30 days to keep the 12-month offers | Only Container Apps is lasting; card-backed. [Azure account](https://azure.microsoft.com/en-us/pricing/purchase-options/azure-account) |
| Fly.io | New Free plan (2026-11-23): $5 usage a month, up to 3 Machines, 5 GB volumes; 256 MB Machine is $2.19/month | Optional auto-stop | $0.02/GB from the $5 | $5 only after adding a card ($1 without) | Past $5 the org "moves to Developer automatically": billing starts silently | Fits shop or Vaultwarden, but past $5 it bills. [changelog](https://fly.io/changelog/introducing-the-free-plan/), [pricing](https://docs.fly.io/about/pricing) |
| Koyeb | 1 instance per org, 512 MB, 0.1 vCPU, 2 GB SSD, Frankfurt available; "not be used for production" | Scales to zero after 1 h idle | Not stated for free | Not stated | Paid use past included credit | One app; cold start unknown. [instances](https://www.koyeb.com/docs/reference/instances) (updated 2026-05-27), [pricing](https://www.koyeb.com/pricing). Koyeb is joining Mistral AI (site banner) |
| Render | 750 instance-hours/month, 512 MB, 0.1 CPU; free Postgres 1 GB expires after 30 days | Spins down after 15 min, about 1 min to wake | 5 GB/month | Not required | Without a card, overage suspends, not bills | One app; a one-minute cold start is acceptable only for a failover. [free](https://render.com/docs/free), [pricing](https://render.com/pricing) |
| Northflank | Sandbox: 2 services, 1 DB, up to $20/month of resources, no sleep | No | $0.06/GB | Required | Pay-as-you-go past the sandbox | Card-backed. [pricing](https://northflank.com/pricing) |

Koyeb and Render are the only lasting free tiers here without a card requirement found: Render says no card is needed, and the Koyeb pages read do not mention one. Each runs one 512 MB app that sleeps, so the first request of an outage waits for a cold start. The data still needs a free home: Neon for Postgres, R2 for files.

## Option 3: free managed Postgres

| Service | Free storage | PostGIS / pgvector | Idle | At the limit | Source |
|---|---|---|---|---|---|
| Neon | 1 GB per project, 20 GB per account, 100 CU-hours, 5 GB egress | Both supported | Suspends after 5 min | Writes fail or compute suspends; "Neon does not bill overages on the Free plan" | [plans](https://neon.com/docs/introduction/plans) (2026-12-19), [FAQ](https://neon.com/faqs/free-plan-limits-and-quotas), [extensions](https://neon.com/docs/extensions/pg-extensions) |
| Supabase | 500 MB, 2 active projects | Not checked | Paused after 1 week idle | Not stated | [pricing](https://supabase.com/pricing) |
| Aiven | 1 GB, 1 service, region not selectable | PostGIS row present, pgvector not stated | May be powered off when idle | Not stated | [free tier](https://aiven.io/docs/products/postgresql/concepts/pg-free-tier) |
| Prisma Postgres | 2 GB per workspace, 200k operations | Not stated | - | Queries stop until next month | [pricing](https://www.prisma.io/pricing) |
| CockroachDB | No lasting free tier for orgs after 2026-09-15; $400 for 30 days | - | - | Clusters pause, then delete | [pricing](https://www.cockroachlabs.com/pricing/) |
| Xata | No public pricing; joined ClickHouse | - | - | - | [pricing](https://xata.io/pricing) |
| OCI Autonomous DB | 2 x 20 GB, Oracle Database engine, not Postgres; OCI Database with PostgreSQL is not in Always Free | - | - | - | [resourceref](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm) |

Wrongmove's largest tables are `listing_payloads` 3,038 MB, `photo_embeddings` 1,952 MB, `area_crime` 862 MB, `property_prepared` 761 MB and `listing_image_hashes` 587 MB (`pg_total_relation_size`, 2026-12-21). Dropping payloads, embeddings and hashes still leaves about 3.8 GB, above every cap here. I did not check which tables the web pages need.

The shop's 25 MB database fits any of them. Neon is the best fit: Postgres with both extensions, and it blocks instead of billing. The pages read do not say whether it needs a card. It also suspends after 5 minutes idle, so the first query of an outage waits for a cold start.

## Option 4: Cloudflare-native

| Product | Free limit | Source |
|---|---|---|
| Workers | 100k requests/day, 10 ms CPU per request, 128 MB, 64 MiB uncompressed script, 50 subrequests | [limits](https://developers.cloudflare.com/workers/platform/limits/) (2026-12-17) |
| KV | 100k reads, 1k writes per day, 1 GB | [pricing](https://developers.cloudflare.com/workers/platform/pricing/) |
| D1 | 500 MB per database, 5 GB per account, 5M rows read and 100k written per day | [D1 limits](https://developers.cloudflare.com/d1/platform/limits/) |
| R2 | 10 GB-month, 1M Class A, 10M Class B ops, free egress | [R2 pricing](https://developers.cloudflare.com/r2/pricing/) |
| Hyperdrive | Free, 100k queries/day; needs a reachable Postgres, so useless with Sofia down | [Hyperdrive pricing](https://developers.cloudflare.com/hyperdrive/platform/pricing/) |
| Containers | Not on Free. Workers Paid **$5/month** includes 25 GiB-hours memory, 375 vCPU-minutes, 200 GB-hours disk; billing starts on subscribing | [Containers pricing](https://developers.cloudflare.com/containers/pricing/) (2026-12-07) |

**TanStack Start on Workers** is supported through `@cloudflare/vite-plugin` ([guide](https://developers.cloudflare.com/workers/framework-guides/web-apps/tanstack-start/), 2026-11-05). The shop is not portable as is. Its server code calls `Bun.*` APIs (for example `src/server/nitro-plugin.server.ts`, `src/server/catalog/import.server.ts`), uses `sharp` for `/img` resizing (`src/server/catalog/photos.server.ts`), and deploys with `nitro` (`package.json`). The 10 ms CPU cap is a second hurdle for SSR. A port is a rewrite of the server layer, which is not worth it when the edge copy already serves the storefront.

**Edge copies are the free Cloudflare option.** They cost one Worker invocation per page view and no hosting. The shop's Worker proves the pattern. For Wrongmove the blocker is quota, not technology: it shares the viktorbarzin.me 100k/day with every covered host. Moving Wrongmove to its own zone in another free account, as the shop is, would give it its own 100k/day. A cached page serves only pages someone already visited in that colo within 30 days, and nothing signed-in.

## Option 5: the London Dell worker

`dell-worker` is a Dell Precision 5530 laptop on Wi-Fi ([playbooks/host_vars/dell-worker.yml](../../playbooks/host_vars/dell-worker.yml)).

- Its State volume holds `/etc/kubernetes`, kubelet and containerd. Clevis unlocks it from a Tang server in the Sofia cluster, reachable only over the WireGuard tunnel. After 10 minutes without Tang it stops kubelet and containerd and closes the volume ([ADR-0045](../adr/0045-physical-nodes-tang-state-volume-pxe-ansible.md) lines 15-16). With Sofia down, every container on it stops within 10 minutes.
- The control plane (`k8s-master`), etcd, Vault and Postgres are all Sofia VMs (`kubectl get nodes`).
- It is an Opportunistic worker: "offline for days by design and nothing may depend on it" ([docs/agents/nodes.md](../agents/nodes.md) line 9). It was not in the cluster at the time of this check.
- London's WAN is carrier-grade NAT, 100.67.94.6/18 ([london-site.md](../architecture/london-site.md), Topology), so it can serve only through an outbound tunnel.
- Moving Tang to the London router was rejected for security: a stolen laptop on the London LAN could unlock (ADR-0045 line 24).

To use it, the laptop would need a second, standalone runtime outside the cluster with its own copies of data and secrets, which bypasses the State volume model. **Not recommended.**

## Option 6: Sofia hardware that outlives the R730

| Device | Spec | Survives |
|---|---|---|
| rpi-sofia | 1 GB RAM (965 MB), armv7l, 580 MB available | R730-only failure. Lost power or network on 2026-06-16, 2026-07-18 and 2026-12-15 (memories #6023, #20709, post-mortem §6) |
| Synology DS218 | 1.6 GB, ARM, no Docker (brief) | R730-only failure. Lost power on 2026-07-18 (post-mortem timeline 05:44:37) |
| Flint 4 | 2 GB (2,082 MB), aarch64, 1.48 GB available | R730-only failure. It is the home router, so an app on it shares fate with every Sofia device |

Memory from `node_memory_*` in Prometheus, 2026-12-21. These help only for planned R730 maintenance with the site otherwise up. Planned maintenance is also the one case where an operator can prepare by hand. Each device fails in a site power or WAN outage, which is most of the history above.

## How each option scales to more apps

| Option | Next app costs |
|---|---|
| Edge copies | One route per host; invocations against 100k/day per account. Zero hosting. Read-only and anonymous only |
| OCI Micro | About 1 GB RAM total, 1/8 OCPU. Two or three small apps, then full |
| OCI A1 | 12 GB, would hold Wrongmove; no capacity in any Frankfurt AD today |
| Koyeb / Render | One free app per org or workspace; more apps need more accounts or a paid plan |
| Neon | 1 GB per project, 100 projects; fine for small databases |

## Recommendation

1. **Shop:** keep the edge copy Worker as its degraded mode. It needs no hosting and already passed an outage test on 2026-12-18.
2. **Vaultwarden:** put a read-only copy on the second OCI Micro, synced hourly over Tailscale, reached from the outage Worker; logged-in clients already work offline.
3. **Wrongmove:** no free host fits 9.3 GB with PostGIS and pgvector; offer an edge copy of public pages in its own Cloudflare account, sign-in off.
4. **Fallback for a second small app:** Render free (no card) or Koyeb free, with Neon; cold start accepted.
5. **Skip:** OCI PAYG (no capacity promise, no spending cap), Fly.io (bills silently past $5), the London Dell and Sofia devices (share the outage).

## Not verified

- Whether PAYG improves A1 placement in Frankfurt.
- The Oracle 30-day inactivity clause today; the FAQ page returned 403.
- Workers VPC and same-zone proxied fetch as a failover path: documented, not tested.
- Real RAM of Vaultwarden, the shop and Postgres together on 1 GB.
- Which Wrongmove tables its public pages read.
