# Uptime Kuma — Context

Glossary for the uptime-kuma monitoring context. Terms only — no implementation
detail. Decisions live in `docs/adr/`.

## Glossary

**Active check (poll)** — Uptime Kuma actively probes a target on an interval
(HTTP / TCP / ping / DB). This is *polling*, not "scraping." Prometheus *scrapes*
exporters; Kuma *polls* targets. (Note: Prometheus does **not** scrape Kuma — a
separate monitoring lane.)

**Monitor** — one configured target plus its check definition.

**Internal monitor** — probes a service on its in-cluster address
(`*.svc.cluster.local`). Answers "is the service itself healthy?"

**`[Internal]` monitor** — an internal monitor that `internal-monitor-sync`
discovered from a Service annotated `uptime.viktorbarzin.me/internal-monitor`.

Kuma has no per-ingress (`[External]`) monitors since 2026-12-31 (ADR-0001,
amendment). Reachability from the internet is tested only from outside the
cluster: gatus on mx2 and HetrixTools.

**Notifier** — Kuma's Slack notification, posting to #alerts. Linked only to
monitors whose failure no Prometheus alert reports.

**Heartbeat** — one recorded check result (up/down + latency), persisted to the
datastore.

**External-access divergence** — the condition where a service is healthy
*internally* but unreachable from the internet. Outside probes (gatus on mx2)
report it (ADR-0070).
