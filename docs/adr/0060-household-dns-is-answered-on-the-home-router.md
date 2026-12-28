# ADR-0060: Household DNS is answered on the home router, not in the homelab

- Status: accepted
- Date: 2026-12-26
- Related: `docs/plans/2026-12-26-home-resilience.md`, `docs/architecture/dns.md`, ADR-0061

## Context

On 2026-12-26 the R730 was off for five hours. The home router's dnsmasq sent every household lookup to Technitium first, with `strict-order` and no cache. The unanswered lookups filled its 150 query slots, so the Quad9 fallback never ran and the household lost DNS while the internet line was up. Viktor wants home internet and DNS to work whatever the homelab is doing.

## Decision

- **AdGuard Home on the home router answers every household lookup.** It is GL's built-in package, in "handle client requests" mode, so it sees each device's address. It resolves the internet itself over DoH to Quad9 and Cloudflare in parallel, and it holds the household blocklists (OISD Big, StevenBlack).
- **Technitium answers only homelab names**: `viktorbarzin.lan`, `viktorbarzin.me` split horizon and private reverse zones. Public resolvers are AdGuard Home's fallback when Technitium is silent, so an outage costs only `.lan` names.
- **A watchdog turns AdGuard Home off through uci when it stops answering.** dnsmasq then serves with public upstreams.
- **The per-device record moves with it.** A cluster job reads AdGuard Home's in-memory query log over SSH into `netsec.technitium` (`instance='agh'`). Gaps while the cluster is down are accepted.
- **`provision.sh` owns AdGuard Home's settings.** A change in its web UI is reverted on the next hourly run.

## Considered options

- **Keep Technitium first and add a watchdog that switches dnsmasq to public upstreams.** Rejected by Viktor in favour of a resolver that lives on the router, so household DNS has no path through the R730 at all.
- **AdGuard Home in front of Technitium, forwarding everything there first.** Rejected: every lookup would still wait on Technitium's timeout while it is down.

## Consequences

- Technitium's household volume dropped to about 60% of its old level. Its volume alerts now measure Technitium's own load.
- The filter lists (about 7.5 MB) sit on the router flash and are rewritten at most once a day. The query log and statistics stay in RAM.

## Amendment, 2026-12-28

Nothing runs `provision.sh` on a schedule any more (Router apply, GLOSSARY.md). A change in AdGuard Home's web UI is reverted on the next `homelab router apply sofia`, not within the hour.
