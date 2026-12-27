# ADR-0055: A maintenance window moves every app that fits, by tier, with Authentik on the island

> Superseded in part by ADR-0066 (2026-12-27): the Island tiers and the maintenance-* PriorityClasses are gone. Each Twin takes its namespace's restart-group class, and namespace `island` is in group `1-critical`. Spec 005's twin.class-from-group replaces tier.classes.

- Status: accepted
- Date: 2026-12-22
- Amends: ADR-0053 ("One list" and the Island's parts)
- Related: `specs/005-maintenance-window/spec.md` (list.excludes, move.default, move.rules, move.siblings, tier.classes, tier.placement, island.services, island.forward-auth, island.authentik-no-worker, gate.window-wide), `GLOSSARY.md` (Moved app, Island service, Island tier, Absent service)

## Context

ADR-0053 moved a short allow list of apps, two today. A scan of the live cluster on 2026-12-22 covered 192 namespaces and 213 app Deployments. After the grilling of that day, 36 Deployments with public hosts were approved to move. Workers and internal APIs of those apps could not, because an entry needed a public host. Authentik forward auth blocked 32 Deployments, because Twins bypass Traefik. Authentik itself was the most common name that apps lose: 24 apps sign in through it.

Viktor wants the homelab to keep as much as it can during planned maintenance, and new apps to take part without list edits.

## Decision

- **Exclude list, not allow list.** Every Deployment outside the platform namespaces, Cloud's `p-*` namespaces and the exclude list moves when it passes the rules. Each exclude entry carries its reason.
- **The rules decide per Deployment.** Big data, NFS, a database over 1 GiB, MySQL or a name the Island does not serve keeps a Deployment in Sofia. A Deployment that stays is an Absent service for the rest of its namespace. One namespace can move in part, so the shop moves without Listmonk.
- **Three Island tiers as PriorityClasses.** Island services first, then user-facing apps (public, or with the app's own sign-in), then internal apps (behind forward auth, or with no host). The scheduler packs the Precision at `start` and evicts lower tiers to make room. Once the R730 is off nothing reschedules, so placement is final at `start`.
- **Authentik runs on the Island.** One server Twin, with no worker and no outpost controller. The island Caddy applies forward auth with Authentik's documented Caddy recipe. Sign-in stops while `start` and `end` copy Authentik's 395 MB database.
- **An empty Redis on the Island.** No Redis data is copied either way.
- **The gate covers every stack during a window, and reads only the Vault marker.** It no longer needs to know which apps moved. Vault runs on the R730, so the read fails while the R730 is off and the gate stays shut. Reading the KV marker on every stack would have given the ha-fleet worker the Cloudflare global key and cost about 300 Cloudflare calls per drift run. The KV marker stays for the outage Worker.
- **A host moves even when one of its Deployments stays.** `island-proxy` answers 503 on the staying Deployment's paths (spec move.partial-host). So pages.viktorbarzin.me moves while `/prep/api` is down for the window.
- **The bot guards are dropped on the Island.** The AI bot block, the Turnstile gate with its shared Anubis and the x402 crawler wall run in Sofia. During a window the public sites behind them, such as the blog, are served without them. Any other non-Authentik forwardAuth still blocks the window.

## Considered options

- **Keep the allow list and add apps by hand.** We rejected it. A new app would get only saved pages until someone edits the list, and the backends of listed apps would not move.
- **Move whole namespaces.** We rejected it. 67 namespaces have one Deployment with big data, which would keep the shop, Anca's budget, Stremio and learn in Sofia.
- **Let Kubernetes reschedule onto the Precision.** We rejected it again, as ADR-0053 did. The control plane, Postgres, NFS, Calico IPAM and Tang are on the R730.
- **A fixed memory or copy budget.** We rejected it in favour of tiers. The 36 approved Deployments reserve about 24.9 GiB of 48 GB, and the scheduler handles overflow by priority.
- **An island Traefik, or an Authentik outpost in proxy mode, for forward auth.** We rejected both. The island already has Caddy, and proxy mode needs edits in Authentik's database that `end` would copy back to Sofia.
- **An Authentik worker on the Island.** We rejected it. Its Kubernetes connection would try to manage the outposts, and its tasks can wait for the Sofia worker after `end`.

## Consequences

- The moved set changes when apps change. `check` prints it with tiers and memory, and `start` records it in the Vault state.
- An app that is not ready for the Island stays in Sofia and is reported. It does not move half-working.
- Every sign-in stops for the length of each Authentik copy. The drill measures it.
- Password-reset and invitation mail fails during a window, as other mail does.
- Five callers that use Authentik's in-cluster name lose it for a few minutes on each side of the window.
- Nothing applies or deploys anywhere while the marker is set or unreadable.
