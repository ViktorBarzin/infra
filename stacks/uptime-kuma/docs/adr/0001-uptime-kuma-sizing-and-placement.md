# ADR-0001: Uptime Kuma is intentionally lean — sizing & placement

## Status
Accepted (2026-06-13)

## Context
A review was prompted by a suspicion that Kuma was "scraping too much / causing
unnecessary traffic," itself triggered by a socket.io login-timeout incident on
the monitor-sync CronJobs. Measured state at review time:

- **227 active monitors**; 209 of them at 300s intervals; **~1 check/sec** aggregate.
- Datastore: the **shared `mysql.dbaas`** (MariaDB), **~77 MB**, ~1 heartbeat
  write/sec, 30-day retention.
- **122 `[External]` monitors** (full public path) + ~105 internal.

The data did **not** support a load problem — Kuma is already lean. The
login-timeout incident was a Kuma 2.x socket.io quirk (kuma's single Node event
loop briefly stalling), fixed separately by wrapping login in a retry — not a
load issue.

## Decisions
1. **Keep Kuma as-is; do not reflexively cut monitors or intervals.** Poll rate
   (~1/s) and DB footprint (77 MB) are modest.
2. **`[External]` monitors stay per-service** (one per externally-reachable
   service), **not** a small canary set. Rejected cutting to ~6-10 canaries:
   although the Cloudflare → tunnel → Traefik path is shared infra that fails as a
   unit, per-service external probes also catch *single-service* external
   misconfig (one service's DNS / auth carve-out / route), which canaries miss.
   The ~35k Cloudflare requests/day this generates is accepted for that coverage.
3. **Datastore stays on the shared `mysql.dbaas`.** Rejected moving to
   self-contained SQLite or a dedicated DB. The coupling — Kuma depends on the
   single-instance MySQL it also helps monitor, including during that MySQL's
   8.4.9 wipe-maintenance (bead code-963q) — is acknowledged but accepted as
   low-impact for now.

## Amendment (2026-12-10): synced monitors check every 600 s
Decision 1 is amended for the monitors the sync CronJobs own. A disk-write
review measured Uptime Kuma at 69% of the row writes on `mysql.dbaas`
(967,833 of ~1.41M in 35 h; each check writes a heartbeat row and updates three
stat rows). Viktor accepted 10-minute outside detection, so the `[External]`
and annotation-discovered `[Internal]` monitors moved from 300 s to 600 s, and
the syncs converge existing monitors to that interval. The static
`local.internal_monitors` list keeps its own intervals (60 s for most entries).

The hand-made monitors (made in the UI, no sync owns them) moved to 600 s the
same day: 77 at 300 s, then the three ha-sofia probes and PVE NFS at 30 s.
`internal-monitor-sync` now applies a 600 s floor to them
(`files/interval_floor.py`): each run raises every active, non-push monitor
below 600 s to 600 s. It skips paused monitors, the monitors the syncs own,
and the names in `local.fast_monitor_names`. That allowlist holds the monitors
kept faster on purpose: Mail SMTP at 60 s and seven mail, exporter and app
checks at 120 s. To keep a new monitor fast, add its exact name there.
Monitors above 600 s and push monitors keep their intervals.

## Amendment (2026-12-31): the `[External]` monitors are removed
Decision 2 is reversed. The 154 `[External]` monitors resolved
`*.viktorbarzin.me` through split-horizon DNS to the internal Traefik LB
10.0.20.203, so they never tested Cloudflare or the tunnel, they had no
notification, and they made about 50k requests a day. Viktor removed them with
`external-monitor-sync`, its ConfigMap and RBAC, and the `ingress_factory`
`external_monitor` variables and annotations. Per-service health now comes from
readiness probes and Prometheus (`PodStuckNotReady`, the 5xx ratio per
service), the shared Traefik layer from the `traefik-path` probe, and the
internet path only from outside probes (gatus on mx2, HetrixTools). The same
rule applies to hand-made monitors: one that only repeats an app's readiness
probe, or probes an app that is gone, is deleted rather than kept (14 such
monitors went on 2027-01-01, ADR-0070).

The Slack notifier, which lives in Kuma's database, moved from
#downtime-alerts to #alerts, and stays linked only to monitors no Prometheus
alert covers: `Prometheus` and the Valchedrym device checks.

## Consequences
- All three decisions are **cheap to reverse**; revisit if measured load on
  `mysql.dbaas` or Cloudflare ever becomes a real (not gut-feel) problem. This
  ADR exists mainly so that review isn't re-run from scratch.
- **Known gap:** the *internal* monitor-sync creates/updates monitors but does
  **not** prune orphans. Internal monitors for deleted
  services linger and need periodic manual cleanup — e.g. the stale
  "Goldilocks (VPA)" monitor (target removed with VPA on 2026-06-12) was deleted
  by hand on 2026-06-13. A *scoped* internal-prune (only deleting monitors the
  sync owns, never hand-made ones) is a possible future improvement.
