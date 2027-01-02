# Monitoring & Alerting Architecture

## Overview

The monitoring stack provides comprehensive observability for the home Kubernetes cluster through metrics collection (Prometheus), visualization (Grafana), log aggregation (Loki), alerting (Alertmanager), and uptime monitoring (Uptime Kuma). GPU metrics are collected via NVIDIA's dcgm-exporter. The system tracks infrastructure health, application performance, backup success, and resource utilization with intelligent alert inhibition to reduce noise during cascading failures.

## Architecture Diagram

```mermaid
graph TB
    subgraph "Metric Sources"
        K8S[Kubernetes API Server]
        NODES[Node Exporters]
        PODS[Application Pods]
        GPU[NVIDIA GPU via dcgm-exporter]
        UPS[UPS Exporter]
        NFS[NFS Exporter]
        EMAIL[Email Roundtrip Probe<br/>CronJob every 10m]
    end

    subgraph "Monitoring Stack (platform stack)"
        PROM[Prometheus<br/>Scrape & Store]
        LOKI[Loki<br/>Log Aggregation]
        AM[Alertmanager<br/>Alert Routing]
        GRAFANA[Grafana<br/>14+ Dashboards<br/>OIDC via Authentik]
        UPTIME[Uptime Kuma<br/>HTTP Monitors]
    end

    subgraph "Alert Flow"
        INHIBIT[Inhibition Rules<br/>Node Down → Suppress Pod Alerts]
        NOTIFY[Notifications]
    end

    K8S -->|ServiceMonitors| PROM
    NODES -->|Metrics| PROM
    PODS -->|Metrics| PROM
    PODS -->|Logs| LOKI
    GPU -->|GPU Metrics| PROM
    UPS -->|UPS Metrics| PROM
    NFS -->|NFS Metrics| PROM

    PROM -->|Query| GRAFANA
    PROM -->|Alerts| AM
    LOKI -->|Query| GRAFANA

    AM --> INHIBIT
    INHIBIT --> NOTIFY

    EMAIL -->|Pushgateway| PROM
    EMAIL -.->|Push| UPTIME
    PODS -.->|HTTP Health| UPTIME
```

## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| Prometheus | v3.17.0 from chart `prometheus` 31.3.1 (chart 31 since 2026-11-27, 30 since 2026-11-23, 29 since 2026-10-09; upgrade path in `docs/plans/2026-10-09-software-currency-design.md`). Same release: Alertmanager v0.35.1, kube-state-metrics v2.21.0, node-exporter v1.13.1, pushgateway v1.11.4, config-reloader v0.96.0. **Memory: 3Gi request, 6Gi limit** (4Gi until 2026-12-30). The limit holds Prometheus's heap, the 2Gi WAL tmpfs and the page cache that compaction and queries read through; at 4Gi a compaction of 3-6 GB blocks thrashed its cache (`ContainerMemoryThrashing`). **Retention 5 years or 400 GB, whichever comes first** (`server.retention: 5y`, `storage.tsdb.retention.size=400GB`, since 2026-11-09; history starts 2026-05, when the 433Gi `prometheus-data-proxmox` volume was created). The TSDB grows about 0.12-0.28 GB/day and writes about 1.1-1.8 GB/day to that volume, which sits in the sdc thin pool (HDD RAID1). The chart's default scrape jobs are off (`scrapeConfigs: null`), since every job is declared in `serverFiles`. `get nodes/proxy` for the kubelet scrape jobs comes from the Terraform ClusterRole `prometheus-server-nodes-proxy`, because chart 29 no longer grants it. The tuya-bridge jobs set `fallback_scrape_protocol` because that exporter answers `text/html`. Unread high-cardinality families are dropped at ingest with `metric_relabel_configs` (2026-12-10, ~37k of ~228k head series): Tetragon's per-binary event and latency breakdowns and the Loki shipper histogram buckets on `kubernetes-pods`, four per-entity families on `haos`, and `node_systemd_unit_state` on `devvm`. Grep the repo and the Grafana dashboards before you add to these lists. kube-state-metrics runs only the collectors whose output the keep list uses (`kube-state-metrics.collectors`, 2026-12-26), so a new `kube_*` rule needs its collector listed there too. Not Keel-managed | `stacks/monitoring/modules/monitoring/` | Metrics collection and storage, scrape configs for all services |
| Grafana | 13.2.3, chart grafana-community/grafana 13.5.0 (pinned 2026-10-10; moved from the deprecated grafana.github.io chart 10.5.15 / Grafana 12.3.1). Image tag pinned to the non-distroless `{{ .Chart.AppVersion }}` because the folder-ACL `null_resource` execs curl in the container. Grafana keeps its state in the `grafana` database on the shared Postgres (`grafana_pg_db_creds`, Vault `pg-grafana`). It moved there from MySQL on 2026-12-26 as a fresh start, so alert history, dashboard versions and short links before that date are gone; see "What Grafana keeps in code" | `stacks/monitoring/modules/monitoring/` | Visualization, 14+ dashboards (API server, CoreDNS, GPU, UPS, etc.) |
| Loki | **DEPLOYED 2026-05-18** (SingleBinary mode, ruler enabled → Alertmanager). **Memory: 1Gi request, 8Gi limit** (the LimitRange max). The limit is also Loki's read cache: the chunks and index it reads are page cache charged to its cgroup, so heavy queries at 6Gi thrashed it (`ContainerMemoryThrashing`, 2026-12-28). A long history scan fills any limit the same way (a 2-month `query_range` sweep took usage from 1.45 to 7.1 GiB while the Go heap stayed at 0.69 GiB, 2027-01-01), so such scans are accepted as disk-bound: Loki is left out of `ContainerMemoryThrashing`, and `LokiRulerEvaluationsFailing` (warning) fires when the ruler fails more than 3 evaluations or misses any iteration in 30 minutes, the point where slow reads start to cost alerts. **Retention 26 weeks since 2026-11-09** (`retention_period: 4368h`, `max_query_length: 4369h` in `loki.yaml`; 30d before), except `{service_name="claude-code"}`, which a `retention_stream` keeps at 30 days because it carries full prompt text (ADR-0025; the long-term session copy is the claude-sessions ClickHouse store, ADR-0039). `max_structured_metadata_size` is 1MB (64KB default) since 2026-12-27, because those Claude Code records carry the prompt and the assistant response as structured metadata and records of 68-513 KB were being dropped (`reason=structured_metadata_too_large`, alert `LokiDiscardingSamples`). The proxy visit-collector's 90d override was removed the same day. **PVC `storage-loki-0` on `proxmox-lvm` autoresizes 50Gi → 200Gi** (`kubernetes_annotations.loki_autoresizer` in `loki.tf`, set on the live PVC because the StatefulSet volumeClaimTemplate is immutable). Sizing on 2026-11-09: 17.3 GB used at 30d, ~0.49 GB/day of stored chunks from ~4.4 GB/day raw, so ~90 GB at 26w and ~120 GB with the growth since August. Not backed up: the `monitoring` namespace is excluded by policy (`backup-dr.md`). Re-enabled from previous "operational overhead" disable. Ships logs via Alloy DaemonSet (now on all nodes including master after 2026-05-19 toleration add). **Ruler remote-writes recording-rule samples to Prometheus** since 2026-07-06 (`loki.rulerConfig.remote_write` in `loki.yaml` + `web.enable-remote-write-receiver` on prometheus-server; ruler WAL at `/var/loki/ruler-wal` on the PVC) — first user is the share-link analytics row below. Ingester WAL at `/var/loki/wal` on the PVC and `max_chunk_age: 2h` since 2026-10-02; before that the WAL was an in-memory emptyDir and `max_chunk_age` was 24h, so replacing loki-0 at 11:19:40 that day lost ~9h of low-volume streams (agent-api, agent-api-trace, tmux-api) that never idled or filled a chunk. `tests/loki-wal-durable.test.sh` checks the values. **Disk writes (2026-12-10)**: the ingester checkpoints every 30m (`ingester.wal.checkpoint_duration`; the 5m default rewrote the ~30 MB in-memory state 288 times a day, 8.8 GB/day of the PVC's ~17.6 GB/day on the sdc HDD), Loki logs at `warn` (`loki.server.log_level`; at `info` its per-query stats lines were 1.2-9.4 GB/day that Loki then ingested itself; the same numbers are in the `loki_logql_querystats_*` metrics), and loki-canary is off (`lokiCanary.enabled: false`, with `test.enabled: false`, which the chart requires; nothing read its metrics). **GOTCHA: the chart key is `loki.rulerConfig`, NOT `loki.ruler`** — the values sat under the ignored `loki.ruler` key from install (2026-05-18) to 2026-07-06, so the live ruler ran with `alertmanager_url=""` and **every Loki-ruler alert (Security Wave 1, CloudflaredTunnelConnLoss, t3, Matrix, Vaultwarden) evaluated but was never delivered**; the 2026-07-06 rename resurrected that lane. Chart pinned to 7.0.0 in the same change; moved to 7.3.0 (Loki 3.6.11) on 2026-10-10, then to the grafana-community/loki chart 18.15.1 (Loki 3.7.8) on 2026-10-12; Renovate bumps it from there. Since chart 20.0.0 the values schema rejects unknown top-level keys, so `loki.yaml` carries no `minio` or `bloomCompactor` keys (removed 2026-11-10). Heavy ad-hoc queries: go through `kubectl port-forward svc/loki 3100` — the `loki.viktorbarzin.lan` ingress 504s at ~60s, and querying through the ingress logs the query URL into the very traefik stream being searched. | `stacks/monitoring/modules/monitoring/` | Log aggregation and querying |
| Alertmanager | Chart-pinned (Renovate) | `stacks/monitoring/modules/monitoring/` | Alert routing with cascade inhibitions |
| Uptime Kuma | Pinned (Renovate) | `stacks/uptime-kuma/` | Internal monitors (databases, ports, LAN hosts, annotated Services), push monitors, status page |
| Trivy Operator metrics | trivy-operator 0.35.0 (chart 0.37.0) | `stacks/trivy-operator/` (scrape annotation), keep allowlist and `trivy_vulnerability_id` filtering in `prometheus_chart_values.tpl` | `trivy_*` vulnerability, exposed-secret, config-audit, RBAC and infra-assessment counts; internet reachability from `kube_ingress_annotations` (dns-type annotation). Details in [trivy.md](trivy.md) |
| dcgm-exporter | Configurable resources | `stacks/monitoring/modules/monitoring/` | NVIDIA GPU metrics collection |
| Email Roundtrip Probe | Python 3.12 | `stacks/mailserver/modules/mailserver/` | E2E email delivery verification via Mailgun API + IMAP |
| Forgejo Registry Integrity Probe | Alpine 3.20 + curl/jq | `stacks/monitoring/modules/monitoring/main.tf` | CronJob daily at 04:30 UTC (after the 04:00 package cleanup; every 30m until 2026-12-27): walks `/v2/_catalog` on `forgejo.viktorbarzin.me` (HTTP via in-cluster service), HEADs every tagged manifest + index child; emits `registry_manifest_integrity_*` metrics to Pushgateway. Replaces the legacy `registry-integrity-probe` against `registry.viktorbarzin.me:5050` decommissioned in Phase 4 of forgejo-registry-consolidation 2026-05-07. |
| blackbox-exporter (Authentik walling-off guard) | `prom/blackbox-exporter:v0.30.0` (Renovate) | `stacks/monitoring/modules/monitoring/authentik_walloff_probe.tf` | Single-purpose blackbox-exporter. Its `http_no_authentik_redirect` module probes each must-stay-public carve-out URL with `no_follow_redirects` and FAILS (`fail_if_header_matches` on `Location`) iff the response redirects to Authentik. Scraped by job `blackbox-authentik-walloff` (1m); feeds alert `AuthentikWallingOffPublicPath`. Target list = `local.authentik_walloff_targets` in the same file. Its `http_2xx` module also drives job `traefik-pq-tls`, which checks that Traefik negotiates the hybrid post-quantum group `X25519MLKEM768` (alert `TraefikPQKeyExchangeMissing`; `probe_tls_key_exchange_info` needs v0.30.0 or later). |
| Share-link analytics (Immich) | Loki recording rules + Python 3.12 CronJob | `stacks/monitoring/modules/monitoring/{loki.tf,share_link_analytics.tf,share_link_geo.py}` | "Who viewed my shared album?" — three cooperating pieces (2026-07-06): (1) **Traefik keeps `User-Agent` + `Referer`** in access logs (`stacks/traefik` `accessLog.fields.headers.names`; headers otherwise default-drop) so devices/browsers/preview-bots are distinguishable — plus `X-Authentik-Username` and `X-Auth-Fallback` since the log became **JSON on 2026-09-01**, and `Sec-Fetch-Dest` + `Sec-Fetch-Mode` since 2026-10-31 (the Immich download-truncation detector uses them to tell a viewer image load from a download) (`accessLog.format = "json"`), which is what made recording a principal header possible at all; (2) **Loki ruler recording rules** `immich:share_link_opens:count1m` / `immich:share_link_requests:count1m` (per-`slug`, scoped to the `immich-immich` router token, 2xx/304-only opens) remote-write to Prometheus so per-link counters are kept as metrics (Loki and Prometheus both keep 26w since 2026-11-09) — totals via `sum_over_time(...[90d])`; (3) **`share-link-geo` CronJob** (daily 06:45 UTC, monitoring ns, alert-digest pattern: stock python:3.12-alpine, pure stdlib) counts per-(slug,ip) over the 30 whole UTC days before the run. It reads each day from Loki once (one 24h instant query per kind) and keeps it in the `share-link-geo-days` ConfigMap (one key per day, written through a Role limited to get and patch on that ConfigMap), so a normal run reads only the day that just ended; the first run, or a run after the ConfigMap is lost, reads all 30 days, a run after missed days reads only those, and days that leave the window are deleted. Until 2026-12-29 every run re-read all 30 days in 72h chunks, Loki's largest daily read burst. It then geolocates with DB-IP Country Lite (CC-BY 4.0, no key), excludes internal + Meta preview-fetcher CIDRs, and PUTs `immich_share_link_unique_ips{,_by_country}` / `immich_share_link_{opens,requests}_window` / `immich_share_link_excluded_ips` gauges to the Pushgateway. Deliberately NOT an Alloy geoip stage — an mmdb dependency at log-shipper startup couples log shipping to a download/mount. Alert: `ShareLinkGeoStale` (>49h without success). **Slug/IP extraction is ANCHORED to the JSON key name** (`"RequestPath":"`, `"ClientHost":"`), not to a position, because User-Agent and Referer are attacker-controlled; Traefik escapes `"` as `\"` inside every value, so that literal key sequence cannot occur inside a header value and `[^"]*` cannot cross out of one field into another (verified 2026-09-01 by sending `User-Agent: x","RequestPath":"/s/EVILSLUG"` through traefik:v3.7.1 — neither rule matched). **`&` reaches Loki HTML-escaped as `\u0026`**, so the `?slug=` query must accept both separators; matching a bare `&` alone silently returns zero. | Share-link visitor analytics |
| snmp-exporter | `prom/snmp-exporter:v0.30.1` (Renovate) | `stacks/monitoring/modules/monitoring/snmp_exporter.tf` + `ups_snmp_values.yaml` | SNMP→Prometheus bridge. Modules in `ups_snmp_values.yaml`: `huawei` (UPS), `if_mib`/`ip_mib`, and **`dell_idrac`** (R730 iDRAC, merged from `prometheus_snmp_chart_values.yaml` 2026-06-05 + hand-added fan-RPM `coolingDeviceReading` / amperage location lookup). Scrape jobs: `snmp-ups` (30s, module=huawei), **`snmp-idrac` (1m, module=dell_idrac, auth=public_v2)** — the FAST primary source for R730 health/thermal/power/fan/voltage since the 2026-06-05 Redfish→SNMP migration (~3.7s/scrape vs Redfish ~18.5s). Relabels all metrics to `r730_idrac_<mibName>`. |
| idrac-redfish-exporter | `ghcr.io/mrlhansen/idrac_exporter:3.0.0` (upstream image, Renovate-managed; on 3.x since 2026-11-10, whose config nests each metrics group as `<group>: {enabled: true}`) | `stacks/monitoring/modules/monitoring/idrac.tf` | **Slow remnant** (10m scrape, job `redfish-idrac`) since the 2026-06-05 SNMP migration — was the sole iDRAC source at a 3m interval, demoted once SNMP took over the fast path. Trimmed to `system,sensors,power,storage,network,memory`. Serves only what SNMP can't (indicator LED, NIC link-speed Mbps, machine/BIOS info, per-drive storage table). **HA Sofia's R730 sensors moved off this exporter to a fast Prometheus SNMP query on 2026-06-05** (see the iDRAC subsection under "How It Works"), so the `sensors` collector here is now vestigial. |

## How It Works

### Metrics Collection

Prometheus scrapes metrics from all cluster components and applications using ServiceMonitor CRDs and scrape configs. Every new service deployed to the cluster receives:
1. A Prometheus scrape configuration (via ServiceMonitor or static config)
2. A readiness probe, which `PodStuckNotReady` turns into an alert. An ingress-backed workload needs an HTTP one: the Loop task `ingress-readiness-audit` (Pushgateway pod, every 6h) names each workload behind an Ingress or IngressRoute without one in `IngressBackendWithoutHttpReadiness`, unless it carries `monitoring.viktorbarzin.me/no-http-readiness: "<reason>"`. A service that answers few requests and fails most of them raises `ServiceMostly5xx` (at least 5 5xx and over 50% in 15m)

### Outside-in monitoring

Uptime Kuma has no per-ingress monitors. Until 2026-12-31 the `external-monitor-sync` CronJob made an `[External] <name>` monitor for every public ingress; they probed through the internal LB 10.0.20.203 every 600 s, so they never tested Cloudflare, alerted nobody and made about 50k requests a day, and they were removed with the CronJob and the `ingress_factory` annotations that fed it. App health now comes from each pod's readiness probe (`PodStuckNotReady`) and the per-service 5xx ratio; the shared Traefik layer from `TraefikPathDown` (job `traefik-path`); ingress backends that are LAN hosts from `ExternalBackendDown` (job `external-backends`). Only probes from outside test the internet path: gatus on mx2 (ADR-0020, edge-unreachable Slack alerts) and HetrixTools. HetrixTools keeps 3 monitors: SMTP on the mail host and 2 pings of the home addresses, and no website monitors, since Gatus probes those paths.

Every `[Internal]` monitor that `internal-monitor-sync` discovers checks every 600 s (300 s until 2026-12-10); each sync run moves a monitor whose interval differs back to 600 s. The static list in `local.internal_monitors` keeps its own intervals. Hand-made monitors (made in the UI, owned by no sync) also check every 600 s since 2026-12-10: `internal-monitor-sync` raises every active, non-push monitor below 600 s to 600 s each run (`files/interval_floor.py`), except the names in `local.fast_monitor_names` (Mail SMTP at 60 s and eight checks at 120 s). To keep a new monitor faster, add its exact name to that list; a renamed one drops off it and the sync logs a WARN. Paused monitors and monitors above 600 s are left alone.

Kuma's Slack notifier (`Uptime Kuma Slack Notifier`, in Kuma's database) posts to #alerts with Alertmanager's webhook (#downtime-alerts until 2026-12-31). Only monitors that no Prometheus alert covers stay linked to it: `Prometheus` (the dead-man outside Prometheus) and the Valchedrym device checks.

Data flows from targets through Prometheus storage to Grafana dashboards. Applications emit logs to stdout/stderr which are aggregated by Loki and queryable through Grafana's log viewer.

### Cluster log aggregation (Alloy → Loki) + the "Cluster Logs" dashboard

Pod logs are tailed off the nodes' `/var/log/pods` by the **Grafana Alloy**
DaemonSet (`alloy.yaml`) and shipped to Loki with labels `namespace` / `pod` /
`container` / `app`; node system logs arrive as the `node-journal` job (labels
`node` / `unit` / `level`) and the Sofia Pi's as `job="systemd-journal",
host="rpi-sofia"` (labels `unit` / `level`). The Logs dashboard's journal panels
match both with `host=~"|rpi-sofia"`, leaving out the Home Assistant hosts.

**Read positions live in RAM since 2026-12-27.** Alloy rewrites each of its 7
positions files every 10 s with an fsync, a fixed interval in Alloy's code, and
each fsync forced an ext4 journal commit on the node's HDD-backed system disk.
The positions now sit in `/run/alloy` (tmpfs, survives pod restarts). Sidecar
`alloy-positions-backup` copies them to `/var/lib/alloy` on the node disk every
5 minutes and when the pod stops; init container `alloy-positions-restore`
copies them back when the tmpfs is empty after a node reboot.

**URL passwords are masked before storage (since 2026-11-11, infra#154).** A
`stage.replace` right after `stage.cri` in `loki.process "pod_logs"` turns any
`scheme://user:password@host` into `scheme://user:<redacted>@host` for every
namespace. go2rtc inside Frigate had logged full RTSP URLs with the camera
passwords on each reconnect. Lines shipped before the stage age out with the
26-week retention; they were deliberately not deleted. Journals do not pass
through this stage.

> **Gotcha (regression found + fixed 2026-06-05):** `loki.source.file` does
> **not** expand globs. The pod-log pipeline must place a **`local.file_match`**
> component between `discovery.relabel` (which writes the
> `/var/log/pods/*<uid>/<container>/*.log` glob into `__path__`) and
> `loki.source.file`. Without it, `loki.source.file` `stat()`s the literal `*`
> path and ships **zero** pod logs — for a stretch only the journals reached
> Loki. A `stage.cri {}` stage parses the containerd CRI wrapper so Loki stores
> clean messages + real timestamps. If application logs ever vanish from Loki
> again, check Alloy logs for `loki.source.file ... stat failed`. On first
> discovery Alloy reads existing files from the start → a brief burst of
> `entry too far behind` 400s from Loki (old lines rejected, recent accepted);
> it self-settles. Alloy read-positions are ephemeral, so a pod restart repeats
> the bounded catch-up read — watch sdc IO (the 2026-05-26 storm surface; mem
> limits are the safeguard).

The pod-log `local.file_match` components re-scan `/var/log/pods` every 60 s
(`sync_period`; the default is 10 s), and their `loki.source.file` tailers poll
an idle file at most every 5 s and a busy one every 250 ms (`file_watch`). A CPU
profile on 2026-12-06 put 31% of Alloy's CPU in the glob re-scan and about 17%
in idle-file polling, against a few percent for the log lines themselves. The
cost: a new pod's first lines reach Loki up to 60 s late. No lines are lost,
because Alloy reads a new file from the start.

Search/observe everything via the **"Cluster Logs"** Grafana dashboard
(`dashboards/cluster-logs.json`, *Logs* folder): `$namespace`/`$app`/`$pod`
dropdowns + free-text regex `$search`, log-volume-by-namespace, error/warn rate,
top namespaces/pods by errors, a live filterable logs panel, and a journals row.
Error/warn panels use case-insensitive regex line-filters because pod logs carry
no `level` stream label.

**Journals from hosts outside the cluster** (2026-11-19): the London Flint and
the Mladost 3 router send syslog to `alloy-syslog` (10.0.20.208:514).
ha-london (HAOS) uploads its whole systemd journal instead: the
`journal_upload` add-on (`ha-addons/journal_upload/`) runs the host's own
`systemd-journal-upload` against `alloy-journal-upload` (10.0.20.200:19532).
The `alloy-journal` pod (`alloy_journal.tf`, `alloy-journal.yaml`) has a
`journal-remote` container (image `ghcr.io/viktorbarzin/journal-remote`, source
`images/journal-remote/`) that writes the upload to journal files on a
RAM-backed emptyDir (since 2026-12-12; on the node disk they cost about 8 GB a
day of HDD writes), and Alloy reads them with `loki.source.journal` into
`{job="systemd-journal"}` with labels `host`, `unit`, `container`, `app` and
`level`. HAOS hosts all call themselves `homeassistant`, so `host` comes from
the machine id. The uploader keeps its cursor on the host, so tunnel outages
and pod restarts lose nothing it has not yet sent. Alloy's own cursor into those
files (`alloy.storagePath`, `/var/lib/alloy`) sits on a second RAM-backed
emptyDir since 2026-12-27. In the chart's default `/tmp/alloy`, the container
layer, Alloy's fsync of it every 10 s forced an ext4 journal commit on the node's
system disk: all 30 commits on k8s-node4 in each 5-minute window measured. The
cursor now lives exactly as long as the files it points into, so an Alloy
container restart resumes at the cursor and a new pod starts with neither.
A pod restart can leave an
uploader stuck on a dead connection; the add-on restarts it after 10 minutes
without progress (README, "How it works"). Loki group "Off-cluster host
journals": `HostOutOfMemoryKill` (pages, any `systemd-journal` host) and
`HostJournalSilent` (ha-london and ha-sofia, 30 minutes without a line).

**Surfaced in ha-sofia** for Emo: two RESTful sensors
(`/config/rest_resources/loki_cluster_{errors,warnings}.yaml`) query Loki for
cluster error/warn line counts (5-min window) → `sensor.cluster_log_errors_5m` /
`sensor.cluster_log_warnings_5m`, for a compact trend card on the Барзини status
view plus a Grafana-link button. Those sensors reach Loki via the Traefik LB IP
`10.0.20.203` + a `Host: loki.viktorbarzin.lan` header (`verify_ssl: false`).
**Update 2026-06-10:** `loki.viktorbarzin.lan` is now **registered in Technitium**
as a CNAME → `ingress.viktorbarzin.lan` (the anchor whose A record follows the
live Traefik LB IP on each apply of `stacks/technitium`), added via the Technitium API and AXFR-replicated to all 3
instances — so it resolves by name LAN-wide. The **PVE host** and **devvm** log
shippers (see "External host: pve" below) use the name directly, with **no
`/etc/hosts` pin**. This HA sensor still pins the LB IP in its config
and can drop to the name on next touch (`verify_ssl: false` / `insecure_skip_verify`
stays — the internal `.lan` cert isn't publicly trusted). **Update 2026-10-14:** external-dns
(ADR-0033) now writes the record for every `*.viktorbarzin.lan` Ingress host from
the kube API, as an A record to the Traefik LB IP, and deletes it when the Ingress
goes away. loki and the other exporter hosts were handed over to it the same day,
so they are A records now rather than CNAMEs to `ingress.viktorbarzin.lan`.

### External host: rpi-sofia (Sofia Raspberry Pi)

`rpi-sofia` is a physical Raspberry Pi 3 at the Sofia home site (not in the cluster — it's the Frigate camera DNAT gateway + solar-inverter path + HA MQTT sensor publisher). It is monitored **off-box** into the cluster, set up 2026-06-05 after a ~5h hang whose cause couldn't be reconstructed because the Pi's *local* journal had silently stopped writing back in April (an aging 2017 SD card intermittently flips the rootfs read-only). Everything below ships telemetry to the cluster so the **next** failure is captured centrally, surviving the SD card.

**Metrics** — Prometheus static scrape job `rpi-sofia` → `rpi-sofia.viktorbarzin.lan:9100` (apt `prometheus-node-exporter`). A `vcgencmd` textfile collector on the Pi (`/usr/local/bin/rpi-throttle-textfile.sh` + a 1-min systemd timer) adds Pi-specific gauges node_exporter lacks: `rpi_under_voltage_now`/`_occurred`, `rpi_throttled_now`/`_occurred`, `rpi_soc_temp_celsius`, `rpi_core_volts`.

**Logs** — since 2027-01-01 the Pi's stock `systemd-journal-upload` sends the **full systemd journal** to the `alloy-journal` receiver in the cluster (LoadBalancer `10.0.20.200:19532`, `alloy_journal.tf`), the same path as ha-london and ha-sofia; before, a hand-installed promtail pushed it through Traefik about once a second. `playbooks/rpi-sofia-netmap.yml` (tag `journal_upload`) installs it, points it at the receiver and keeps its cursor in RAM (`/run/systemd-journal-upload/state`), like the journal itself (`Storage=volatile`), so after a reboot it sends the new boot's journal from its start. `journal-upload-watchdog.timer` restarts the uploader when its cursor has not moved for 10 minutes while newer entries exist (the stuck-connection case the HA add-on also handles), and `HostJournalSilent` (host `rpi-sofia`) fires after 30 silent minutes. Stream selector: `{job="systemd-journal", host="rpi-sofia"}`, with `unit`, `level` (error/warning/notice/info) and `app` (the syslog identifier). Coverage (~440 entries/hr):
- **Kernel / non-unit messages** (the `unit=""` / `(none)` stream) — `dmesg`-level lines, i.e. the `mmc`/`EXT4-fs` read-only-remount and under-voltage kernel warnings that precede a hang. This is the primary forensic signal.
- **All systemd units** — `prometheus-node-exporter`, `systemd-journal-upload`, `dnsmasq`, `cron`, `ssh`, `systemd-logind`, `avahi-daemon`, `rng-tools`, `vncserver-x11`, login `session-*.scope`, etc.

Query examples (Grafana → Loki): `{job="systemd-journal", host="rpi-sofia"}`, `{job="systemd-journal", host="rpi-sofia", level=~"error|warning"}`, `{job="systemd-journal", host="rpi-sofia", unit="powercheck.service"}`.

**Dashboard** — `dashboards/rpi-sofia.json` ("RPi Sofia", Hardware folder): status, undervoltage/throttle, SoC temp, load, memory, root-fs free + read-only, network.

**Alerts** (group `RPi Sofia` in `alert_rules/rpi-sofia.yaml`): `RpiSofiaDown` (`up==0`), `RpiSofiaFilesystemReadonly` (`node_filesystem_readonly{mountpoint="/"}==1` — the SD-failure signature), `RpiSofiaUndervoltage` (`increase(rpi_under_voltage_occurred[1h])>0` — edge-triggered on the sticky bit; the live `rpi_under_voltage_now` bit is too transient to catch at 1-min sampling, so it fires on a *new* brown-out and auto-resolves ~1h later instead of latching until reboot), `RpiSofiaHighTemp`.

**Recovery** — a systemd hardware watchdog (`RuntimeWatchdogSec=14s`, bcm2835 max ~15s) auto-reboots the Pi on a hard hang instead of leaving it dead for hours.

> The cluster side (scrape job, alerts, Loki ingress, dashboard) is Terraform-managed in `stacks/monitoring/`. The **Pi-side** pieces (node_exporter, the textfile collector + timer and the watchdog config) are configured by hand on the Pi — it is not under Terraform; only its complex-network part (camera-net, the socat relays, vermont-netmap) and its journal upload are declared, in `playbooks/rpi-sofia-netmap.yml`, and the R730's power watchdog (`powercheck.timer`) in `playbooks/rpi-sofia-watchdog.yml` — and are backed up off-box at `/home/wizard/rpi-sofia-backup/`. The real reliability fix (reflash/replace the SD card) needs on-site access.

### External host: pve (Proxmox hypervisor, 192.168.1.127)

`pve` is the Proxmox VE host — the hypervisor running **every** VM (pfSense, the 5 k8s nodes, the devvm, HA, Windows). It is not in the cluster. Since 2026-06-10 its **full systemd journal ships to cluster Loki**, closing a gap (the most critical host previously had no central logging) and giving the Wave-1 **S1** security rule its data source (`docs/architecture/security.md`).

**Why now:** emo's Claude agent was granted **root SSH** to the host (a dedicated shared-root key `emo-pve-agent@devvm`, fingerprint `SHA256:Wd+m0EABlm4RDDykDh85PIYSqe0Al8Hr9AZ+7Ksy4HQ`, reachable as `ssh pve` from the devvm) so he can manage the host (e.g. the R730 fan daemon) via his agent. To keep an audit trail, **snoopy** (enabled via `/etc/ld.so.preload` → `libsnoopy.so`; config `scripts/pve-snoopy.ini`) logs every `execve()`, and the host's log shipper sends it to Loki. Since 2026-12-26 (spec 008) snoopy writes to `/run/snoopy/snoopy.log`, a root-only file in RAM, instead of journald: it was 70% of the journal's lines, and the journal is on disk again. `/etc/tmpfiles.d/snoopy.conf` recreates `/run/snoopy` at boot, and `snoopy-rotate.timer` keeps the file under 64M plus one rotated copy.

**Logs** — Grafana Alloy (since 2027-01-01; promtail before), pinned in `playbooks/pve-host.yml` (tag `alloy`) at the cluster's Alloy version, config `scripts/pve-alloy.alloy`, unit `scripts/alloy-host.service`, UI on `127.0.0.1:12345` only. It batches pushes for 10 s (promtail pushed about once a second) and keeps its positions in RAM (`/run/alloy`), because its hard-coded 10 s positions fsync would force root-disk journal commits; after a host boot it re-reads up to 12 h of the on-disk journal, and Loki drops the identical entries. Ships the journal (path deliberately unset, so it follows `/var/log/journal` now that the journal is persistent again, capped at 256M, or `/run/log/journal` if that ever changes back; Alloy needs a restart to see a journal directory created after it started) and, in its `snoopy` file source, snoopy's file, to `https://loki.viktorbarzin.lan/loki/api/v1/push` (`insecure_skip_verify` — the internal `.lan` cert isn't publicly trusted; the name resolves via the Technitium CNAME above, no `/etc/hosts` pin). Relabels: `unit`, `level`, `identifier`; sshd lines (`identifier=~"sshd.*"`) are re-jobbed to `sshd-pve` so the S1 rule matches. Streams:
- `{job="pve-journal", host="pve"}` — full host journal (kernel, pvestatd, fan-control, NFS, etc.).
- `{job="pve-journal", identifier="snoopy"}` — **command audit** (every execve: `uid login tty sid cwd cmdline`). Since 2026-09-24 the shipper replaces secret-shaped values with `[REDACTED]` before shipping: bearer, basic and token `Authorization` values, JWTs, `password=`/`secret=`/`token=`/`api_key=` values and `--password`/`--token`/`--secret`/`--api-key` arguments. snoopy's file (RAM only, root only) keeps the full line. Until then the fan-control loop's Home Assistant token reached Loki on every poll. Since 2026-12-26 these lines come from the `snoopy` file source, which reads the time from the line's `%{datetime}` prefix (second precision) and drops the prefix; both sources forward to one `redact` component, the only one that writes to Loki, so the line and the query are the same as before. The stream has no `unit` label any more.
- `{job="sshd-pve"}` — sshd auth; an `Accepted publickey ... SHA256:<fp>` line ties a session to a key (e.g. emo's fp above). Feeds S1.

**Attribution caveat:** all SSH is shared-root, so snoopy `uid`/`login` are always `root`; attribute a command to a person by correlating its `sid`/timestamp with the matching `{job="sshd-pve"}` Accepted-publickey line (key fingerprint). Since ADR-0049 (2026-12-16) emo's agent and the devvm arrive with the devvm's own address `10.0.10.10`; before, OPNsense source-NATed them to `192.168.1.2`. The S1 allowlist covers `10.0.10.10` exactly, VLANs 20 to 23, the home LAN and the tailnet, so legitimate access does not alert.

Query examples (Grafana → Loki): `{host="pve"}`, `{job="pve-journal", identifier="snoopy"}` (command audit), `{job="sshd-pve"} |= "Accepted publickey"`.

> Not Terraform. `playbooks/pve-host.yml` installs the shipper, its unit and its config (validated with `alloy validate`, restarted on change; tag `alloy`) and the fan-control daemon, and since 2026-12-26 the journald drop-in, `/etc/snoopy.ini` and snoopy's tmpfiles line and rotation (tag `host-boot`). `PveJournalSilent` watches `{job="pve-journal", identifier!="snoopy"}`, so snoopy's file cannot hide a dead journal shipper, and its sibling `PveSnoopySilent` (warning) fires when `{job="pve-journal", identifier="snoopy"}` is silent for 30 min. The snoopy enable (`/etc/ld.so.preload`) is still set up by hand on the host (Loki resolves via the Technitium CNAME — no `/etc/hosts` pin). Source-of-truth files: `scripts/pve-alloy.alloy`, `scripts/alloy-host.service` and `scripts/pve-snoopy.ini`.

### External host: devvm (10.0.10.10)

Grafana Alloy (since 2027-01-01; promtail before), config `scripts/devvm-alloy.alloy`, unit `scripts/alloy-host.service`, both installed by `playbooks/devvm.yml` (tag `alloy`), UI on `127.0.0.1:12345` only. It batches pushes for 10 s and keeps its positions in RAM (`/run/alloy`), like the journal (`Storage=volatile`); the two file sources start at the end of a file they hold no position for, so a reboot does not re-ship them. Streams: `{job="devvm-journal"}` (the whole journal), `{job="sshd-devvm"}` (sshd), `{job="devvm-drill-journal"}` (a rebuild drill VM, `docs/runbooks/devvm-drill.md`) `{job="agent-api-trace"}` (a metadata projection of agent-api's trace file) and `{job="devvm-t3", user="<user>"}` (each user's T3 log). The journal carries command lines: sudo logs each one, with `ENV=NAME=value` for `sudo NAME=value`, and systemd logs every agent shell command as `Started run-<id>.scope - /bin/zsh -c ...`. Since 2026-11-11 every line passes the masking (the `mask_secrets` component, the only one that writes to Loki), which replaces Vault, GitHub and AWS tokens, JWTs, private key blocks, `Authorization`/`Bearer` values, URL passwords and the values of secret-looking names with `[REDACTED]` before shipping (`tests/devvm-alloy-redact.test.sh`). The local journal (RAM only) keeps the full line. Lines shipped before the masking went live (22:57 UTC that day) that hold a Vault, GitHub or AWS token, a JWT, a private key, an `Authorization` value or a secret-named `ENV=` pair are covered by Loki delete request `60b1d8a8` (filter-and-delete; the compactor removes them after the 24 h cancel period). Deletion is open on this Loki: `curl -X POST -G https://loki.viktorbarzin.lan/loki/api/v1/delete --data-urlencode 'query=<selector> |~ "<regex>"' --data-urlencode start=<unix> --data-urlencode end=<unix>`, listed with a GET on the same path.

Two guards in group "DevVM" (`alert_rules/devvm.yaml`, all `warning`) watch for leftovers and silent drift on the box:

| Check | Runs | Metric | Alerts |
|---|---|---|---|
| `devvm-tmp-usage` (`playbooks/files/devvm/`), `ExecStartPost` of the hourly `/tmp` sweep `tmpfiles-clean-tmp.service` | hourly, as root | textfile `devvm_tmp_entries.prom`: `devvm_tmp_entry_bytes{path}` for each top-level `/tmp` entry of 100 MB or more after the sweep, `devvm_tmp_entries_last_run_timestamp_seconds` | `DevvmTmpEntryLarge` (an entry over 500 MB for 2h), `DevvmTmpUsageStale` (no write for 3h, which also means the sweep failed) |
| `scripts/devvm-drift-check`, `devvm-drift-check.timer` | daily 05:30 UTC, as wizard, `Nice=10`, idle IO | Pushgateway job `devvm-drift-check`: `devvm_drift_changed_tasks`, `devvm_drift_failed_tasks`, `devvm_drift_could_not_check`, `devvm_drift_last_run_timestamp_seconds` | `DevvmPlaybookDrift` (would change > 0), `DevvmPlaybookCheckFailing` (a failed task, or no verdict), `DevvmDriftCheckStale` (36h), `DevvmDriftCheckNeverRun` |

`DevvmTmpFull` (same group, `warning`) watches `/tmp` as a whole from node_exporter's own filesystem metrics: under 10% free for 15m. It covers what `DevvmTmpEntryLarge` cannot, a tmpfs filled by thousands of small scratch entries none of which is large (infra#375). `/tmp` is an 8G tmpfs, so a large entry there is RAM the page cache cannot use; `tmp.conf` ages everything there at 12h, and idle pages go to zswap; an entry that stays large needs its own shorter rule, as the Vite compile cache has in `tmpfiles-build-caches.conf`. The drift check is the k8s and VM 300 checks' shape for `playbooks/devvm.yml`: it exports `origin/master` with `git archive` (`playbooks`, `scripts`, `cli`), takes `/tmp/devvm-playbook.lock` (waits up to 20 min), and runs `--check --diff -e devvm_allow_stale_checkout=true`, because the export has no `.git` for the playbook's checkout pre-task. It reads Vault with wizard's `~/.vault-token`. It reports and does not repair. The journal names each task that would change or failed: `journalctl -u devvm-drift-check`.

### Dell R730 iDRAC: SNMP-primary + Redfish remnant (migrated 2026-06-05)

The R730 iDRAC (`192.168.1.4` / `idrac.viktorbarzin.lan`) is monitored by **two** Prometheus jobs, both relabeled to the `r730_idrac_*` prefix (which historically hid which source served what). Design/plan: `docs/plans/2026-06-05-idrac-snmp-migration-{design,plan}.md`.

- **`snmp-idrac` (FAST, primary, 1m / 30s):** snmp-exporter `dell_idrac` module against `:161` (v2c, community `Public0` = `auth=public_v2`). ~3.7s/scrape. Serves all dynamic + health + alerting metrics: `r730_idrac_temperatureProbeReading` (tenths-°C, ÷10), `coolingDeviceReading` (fan RPM, label `coolingDeviceLocationName`), `amperageProbeReading{amperageProbeLocationName="System Board Pwr Consumption"}` (watts), `powerSupplyCurrentInputVoltage`, `globalSystemStatus`, `systemPowerState`, `powerSupplyStatus`, `physicalDiskComponentStatus`, `systemStateMemoryDeviceStatusCombined`, etc.
- **`redfish-idrac` (SLOW remnant, 10m / 45s):** the old mrlhansen exporter, trimmed, kept only for metrics SNMP can't serve (indicator LED, NIC Mbps, machine/BIOS info, per-drive storage table). Its `sensors` collector is now **vestigial** (HA moved off it — see next bullet) and could be dropped.
- **HA Sofia R730 sensors → Prometheus SNMP (2026-06-05):** ha-sofia's 7 REST sensors (`/config/rest_resources/idrac_redfish_exporter.yaml` — CPU/exhaust/inlet temp, power, 2× PSU voltage, fan speed) were re-pointed from the slow on-demand Redfish exporter (`scan_interval: 120`, ~16-22s/fetch, intermittent `unavailable` blips) to a **fast Prometheus query of the SNMP values** (`scan_interval: 30`, instant): `https://prometheus-query.viktorbarzin.lan/api/v1/query?query={__name__=~"r730_idrac_…"}`, one query → JSON, each sensor filters by metric+label (temps ÷10). The `prometheus-query.viktorbarzin.lan` ingress is **local-only, `auth=none`, path-scoped to `/api/v1/query`** (added in `prometheus.tf`) so HA can query the API without the Authentik gate on `prometheus.viktorbarzin.me`. Its Technitium CNAME (→ `ingress.viktorbarzin.lan`) was added **manually via the API**, before external-dns took over `.lan` Ingress records on 2026-10-14 (see the Loki note above). HA-side file is auto-version-controlled by the ha-sofia HomeAssistantVersionControl add-on; pre-migration copy saved at `/config/idrac_redfish_exporter.bak-pre-snmp`.

**Gotchas:**
- **Enum values differ from the old Redfish metrics.** DellStatus: `3 = OK` (was Redfish `1`); `systemPowerState`: `4 = on` (was `2`). All iDRAC alert exprs were rewritten accordingly (`!= 3`, `!= 4`).
- The alert `iDRACSNMPMetricsMissing` was historically a misnomer (checked a Redfish metric); it now correctly probes `absent(r730_idrac_globalSystemStatus)`. `iDRACRedfishMetricsMissing` now probes `absent(r730_idrac_powerSupplyCurrentInputVoltage)`.
- **SSD life % + SEL are genuine SNMP gaps but were already inert** (Redfish reported `0`/empty), so the SSD-wear alerts on `r730_idrac_idrac_storage_drive_life_left_percent` could never fire; they were removed on 2026-11-09. The SEL dashboard panel is unchanged. Since 2026-11-09 SSD wear, and SMART data for every drive, come from the PVE host instead: `disk-smart-status` exports `smart_*` metrics through node_exporter's textfile collector (job `proxmox-host`), and the "R730 Drives" alert group reads them (`DiskSSDWearHigh`, the wear-pace alerts `DiskSSDWearPace`, `DiskHDDWorkloadAboveRating` and `DiskWorkloadJump`, and the rest; list and thresholds in `docs/runbooks/proxmox-host.md`, "Drive health"). The same day `iDRACStorageUnhealthy` and `iDRACBatteryUnhealthy` were added on the `globalStorageStatus` and `systemStateBatteryStatusCombined` roll-ups, which had been scraped without an alert.
- Why SNMP: the Redfish exporter (`metrics: all: true`) walked every subtree on each scrape — ~18.5s avg / 28s peak against the slow BMC — which forced the infrequent interval. SNMP is a single fast walk.

### Alert Cascade Inhibition

Alertmanager implements intelligent alert suppression to prevent alert storms during cascading failures:

```mermaid
graph LR
    NODE_DOWN[Node Down Alert] -->|Inhibits| POD_ALERTS[Pod Alerts on That Node]
    COMPLETED[Completed CronJob Pod] -->|Excluded from| POD_READY[Pod Not Ready Alerts]
```

When a node goes down, all pod-level alerts for pods scheduled on that node are suppressed, reducing noise and focusing attention on the root cause.

### Who hears about an alert

Since 2026-11-20 every alert goes to the notify pipe (`stacks/notify`), and
each person chooses on https://notify.viktorbarzin.me which alerts reach them
and on which Channels: Phone (HA Companion), Email or Slack. Viktor's 222
paged alerts from before that day became his Slack choices, posting to
#alerts. No label in a rule decides it; a new rule reaches nobody until
someone switches it on, and a critical or security alert that reaches nobody
posts one line to #alerts. Six root-cause alerts also post straight to
#alerts. Unchosen alerts are still evaluated and show in Alertmanager, Grafana
and `/cluster-health`. Design: `docs/plans/2026-11-20-notify-one-flow-design.md`;
runbook: `docs/runbooks/notify-pipe.md`.

### Repeat notifications from flapping alerts

Alert-on-change routing (`repeat_interval: 8760h` for warning/info) dedupes an
alert that *stays* firing. It does not help an alert that resolves and fires
again, because each cycle is a new alert instance and `send_resolved` turns each
one into two Slack posts. Two rule shapes flap this way:

**Event-count rules (Loki).** `count_over_time({...} |~ "..." [5m]) > 0` with
`for: 0m` fires on an event and resolves the moment the lookback window empties,
then fires again on the next event. The firing duration equals the window, which
is the diagnostic signature — measured 2026-08-10, `WorkstationClaudeAuthInvalid`
fired for exactly 15m on all 24 of its occurrences (its window was `[15m]`).
Fix: make the window longer than the interval between the events it detects, so a
recurring condition is one continuous alert. `KernelOOMKiller` went `[5m]` →
`[2h]` (spanned an hourly OOM loop), `WorkstationClaudeAuthInvalid` `[15m]` →
`[7h]` (spans the ~6h per-user sync timer).

**Threshold rules (Prometheus).** A value sitting near its threshold crosses it
repeatedly. Fix: `keep_firing_for`, which holds the alert firing after the
expression stops matching (Prometheus ≥ 2.42; validate rule changes with
`promtool check rules` inside the prometheus pod, which pins the running
version). Applied to `ATSOverload`, `ClusterCannotTolerateNonGpuNodeLoss` (6h),
`HighSystemLoad`, `HighPowerUsage` (GPU), `ServerHighPowerUsage` (R730),
`ImmichSmartSearchSlow`, `GPUVRAMLow`, `PodCrashLooping`, `PodStuckPending`,
`IngressTTFBHigh`, `HighService4xxRate`, `AnubisChallengeStoreErrors`.

`IngressTTFBHigh`/`IngressTTFBCritical` were rebuilt on **2026-08-15** and are
worth reading as a cautionary example. They averaged `duration_seconds_sum /
_count` over a 5-minute window, guarded only by `rate(...) > 0.05` — three
requests a minute. At that volume a 5m window holds ~15 requests, so whichever
one happened to be slow *became* the average: one Home Assistant stream, one
matrix `/sync`, one crawler call. That produced **81 firings in 7 days across 8
services**, and every service probed at 13-143 ms while its alert was firing.
They now take a **p95 over 30m** from
`traefik_service_request_duration_seconds_bucket` (kept in the scrape for this
purpose, ~1.3k series). `keep_firing_for` dropped 1h → 15m at the same time,
since it existed to damp the mean's fire/resolve churn.

A second pass on **2026-09-28** dealt with what a p95 of *total response time*
still picks up that is not slowness. Traefik's histogram times each response
from start to finish, so it also counts:

- **Failed requests.** `reverse-proxy-ha-london` returned only 502/499/504 for
  nine days while ha-london was off its LAN. Those requests waited out connect
  timeouts and paged as "slow", 11 critical episodes in 14 days. The p95 now
  ignores 5xx (`code!~"5.."`), and the new **`IngressUpstreamDown`** reports the
  outage itself: at least 5 failures (5xx or 499) and not one success, over 30m
  or, to hold through quiet hours, 12h. The first success clears it.
  `HighServiceErrorRate` and `IngressErrorRate5xxHigh` never fired for
  ha-london, because their traffic floors sit above its ~900 requests a day. An
  Alertmanager inhibit rule stops the same service also paging as slow while it
  is down. `IngressUpstreamDown` excludes streams for the same reason: a
  stream a client closes ends as 499. WebSocket routes count too, because a
  session that worked is counted as code 0, never 2xx: the T3 app's `/ws`
  (`t3code-<host>-native-ws-*`) fired it on 2026-12-16 with 5 x 499 next to 22
  working sessions. Code 0 is not treated as success in general, since an
  upstream that dies closes its open WebSockets with code 0 too. headscale's
  DERP relay (`headscale-headscale-derp-*`) is the same kind of route, so it
  is left out of the 12h arm (2026-12-27): with no 2xx to clear it, a 5-minute
  blip held the alert for 12h. Its clients reconnect every few seconds, so a
  real outage keeps producing 502s; its 30m arm therefore also needs an error
  in the last 5m (2026-12-30), because a headscale rollout (one pod, RWO
  volume, Recreate) leaves a 2-3 min gap of 502s that no 2xx follows, and
  without the 5m check every rollout fired the alert. MeshCentral
  (`meshcentral-meshcentral-80`) is left out of the 12h arm for the same
  reason: its agents on `/agent.ashx` log as code 0, and a 2xx comes only when
  someone opens the web UI. Agents retry about twice a minute, so the 30m arm
  catches an outage. The outage Worker's canary
  (`echo-failover-canary-*`, `stacks/echo`) is left out of both arms: it
  answers 502 on purpose to any request carrying
  `x-set-response-status-code: 502`, which is how the Saved-page and
  error-page checks fake an outage. The Precision's T3 routes
  (`t3code-t3-precision-*`, `stacks/t3code/precision.tf`) have their own 30m
  arm that holds only while node `dell-worker` is Ready (2027-01-02): the
  laptop is off by default, every route answers 502 then, and a T3 app that
  has it added keeps polling it about once a minute. A T3 server that fails
  on a running laptop still fires.
- **No backend at all.** A route whose service has no Ready pod gets its 503
  from Traefik before any service request, so it shows on
  `traefik_router_requests_total` only and none of the service-based rules
  above see it. **`IngressRouteNoBackend`** reports it, per service: at least
  5 answers of 502-504 and no success on its routes over 30 minutes, with no
  request reaching the service, and a 502-504 within the last 15 minutes
  (so it drops when the failures stop, not 30 minutes later), held 15
  minutes. A backend that answers, even
  with errors, has service requests and belongs to `IngressUpstreamDown`. Until
  2026-12-27 the errors Middleware carried this signal on the error-pages
  service's series; the error-page plugin answers inside Traefik (spec 009).
  Over the 7 days before it was added, 23 services met it for 15 minutes or
  more, most during the node4 drain of 2026-12-27 that left 36 pods Pending.
- **Streams.** `terminal-session-events` (SSE, 220-260s per response),
  `woodpecker` (`/api/stream/events`) and `paperless-mcp` (`GET /mcp`, up to
  1,001s) keep one response open by design, and are excluded. So is
  `browser-bridge` (since 2026-12-10): its CLI long-polls
  `GET /v1/actions/<id>?wait=25000` over plain HTTP, held open until the action
  finishes in the user's browser (p50 7ms, p95 8s).
- **Work that is long by nature.** `loki` (log queries), `prometheus-server`
  (since 2026-12-11: ad-hoc analytical queries through
  `prometheus-query.viktorbarzin.lan`, mostly agents' 26-week
  `homelab metrics query` calls; p50 5ms, both 30-day episodes were such
  bursts), `claude-sessions-clickhouse` (since 2026-12-18, the same case: the
  session store's HTTP port carries only `homelab claude-sessions sql` and the
  ingest at ~0.008 req/s, so only a burst of analytical queries clears the
  0.05 req/s floor; p50 0.06s, both 30-day episodes were such bursts,
  `ClaudeSessionsIngestStale` covers the ingest), `chrome-fleet` (since
  2026-12-18: the chrome-service broker's `POST /acquire` creates a worker pod
  and answers once Chrome in it is Ready, 5-10s cold; the service idles at
  ~0 req/s, so only a burst of cold acquires clears the floor; the
  `ChromePool*` alerts cover the broker), `agent-pool` (since 2026-12-21:
  the model Pool of ADR-0052; each request lasts as long as the model's
  answer, p50 4.3s and p95 29s on its first day; `IngressUpstreamDown` and
  Uptime Kuma `[Internal] agent-pool` cover it), `tv` (replay
  chunks; `TvIngressStalled` is its latency signal) and the error-pages
  service, whose latency is other upstreams' timeouts, are excluded.
- **Synthetic load tests.** Routes named `*-load-test-*` (since 2026-12-18)
  are temporary IngressRoutes that let only the devvm skip a site's rate
  limiter during a deliberate load test (e.g.
  `stacks/real-estate-crawler/wrongmove-load-test-window.tf`). Their only
  traffic is the test pushing the app past capacity, so they are excluded;
  real users take the site's normal Ingress, which stays covered. Since
  2026-12-19 the edge-volume alert `ScrapeVolumeAnomaly` leaves them out too,
  and so do the 5xx ratio alerts `HighServiceErrorRate` and
  `IngressErrorRate5xxHigh`, by service name.
- **Payload transfer on a low-traffic proxy.** `reverse-proxy-ha-london`
  (since 2026-12-10, joining `ha-sofia`): it serves a few requests a minute, so
  one cold load of the HA app (~60 chunks and images fetched at once from a
  Raspberry Pi 3 on Wi-Fi through the London tunnel, 1.6-2.6s each) decides the
  30m p95. Over 30 days its p95 sat above 3s about an hour a day while the
  median p50 in those samples was 0.14s. `IngressUpstreamDown`,
  `LondonTunnelDown` and `LondonInternetDrop` still cover it.
  `learn-learn-80` (pages.viktorbarzin.me, since 2026-12-11) is the same
  case: a static site whose Bundles carry images, so one open of a photo
  Bundle (~90 images of ~100 KiB fetched at once, 1.0-1.5s each, 0.03s alone)
  decides the 30m p95 at ~0.1 req/s. 30d median p50 5ms.

Backtested over 14 days, the warning went from 46 episodes to 16 and the
critical from 22 to 6. What remains is on services with genuinely slow requests:
authentik (mostly at night), claude-memory recall, tripit `/api/trips` and
homepage widgets.

Two things generalise from it. A **mean is not a latency signal on a
low-traffic service** — any new latency alert here wants a quantile, and a
minimum-volume guard is not a substitute. And per the kured caveat below, an
alert that flaps also holds the node-reboot gate closed, so latency-alert noise
is not only Slack noise.

`AnubisChallengeStoreErrors` is the same lesson on a different axis, found
**2026-09-11**. It read every 5xx from a service whose name contains `anubis`,
at `> 0`, and the comment justifying that sensitivity said the only legitimate
path through Anubis is a challenge or a redirect to the upstream. That was true
of the seven instances in place when it was written. It stopped being true once
Anubis was put in front of `tv` (then `f1-stream`), which proxies third-party stream
origins and correctly answers 502 when one of them refuses: **88 such 502s in
24h**, each firing a critical that `keep_firing_for: 1h` then held open, and
each holding the kured reboot gate closed with it.

The status code separated the two populations cleanly. Over 7 days
`f1-stream-anubis` carried **0** 500s and **876** 502s, while every other
instance was the reverse (`forgejo` 39/6, `blog` 21/0, `wrongmove` 2/0,
`homepage` 1/0). The rule now reads `code="500"`, which keeps the
challenge-store coverage it exists for, and `TvRelayUpstreamFailing` watches
the 502/504 rate on that service at 0.3 req/s for 15m, set from its own 7-day
distribution (p50 0, p99 0.033, max 0.833). What generalises: **an alert on a
middleware is an alert on everything that middleware fronts**, so adding a
proxying app behind a shared middleware is a reason to re-read the rules that
match it by name. Two open items are recorded rather than silenced: forgejo's
39 and the blog's 21 500s over that window are not characterised, and no
`store` error appears in either pod's log for the same period.

One caveat worth knowing: kured halts node reboots while any firing alert is
outside its `alertFilterRegexp` allowlist (`^(Watchdog|RebootRequired|
KuredNodeWasNotDrained|InfoInhibitor|KernelOOMKiller)$`). Holding an alert
firing for longer therefore also holds the reboot gate closed for longer. For
`ClusterCannotTolerateNonGpuNodeLoss` that is the behaviour you want — if the
cluster cannot afford to lose a node, it should not drain one — but if OS
patching starts lagging, check what is being held open before widening a
threshold.

### One alertname, one meaning

`HighPowerUsage` was defined **twice** — once for the T4 GPU (group `Nvidia
Tesla T4 GPU`) and once for R730 server power (group `Power`) — and both were
live. Alertmanager groups by `alertname`, so the two could batch into one
notification, inhibit-rule target lists could not address one without the
other, and a Slack line reading `[INFO] HighPowerUsage` did not say whether the
server or the GPU was hot; only the summary text distinguished them. The R730
rule is now `ServerHighPowerUsage` (2026-08-10), and the
`NodeMaintenanceInProgress` inhibit list carries both names. It was the only
duplicate in the 298-rule set — worth re-checking when adding rules, since
nothing enforces uniqueness.

Neither change silences anything or moves a threshold: the same conditions still
notify, once per episode instead of once per oscillation. Measured baseline
before the change: 447 `#alerts` messages in 7 days (349 alert events), with
every alert showing equal firing and resolved counts.

**Alerts must name the thing that broke.** Two were aggregating by a label that
did not exist, so they could not say what to look at:

- `WorkstationClaudeAuthInvalid` used `sum by (unit)`, but the
  `{job="devvm-journal", identifier="claude-auth-sync"}` stream carries no `unit`
  label (only host, identifier, job, service_name, detected_level). Every user
  collapsed into one series and the summary rendered as `...failed on` with
  nothing after it. The user is in the line body (`user=<name> FAIL ...`) and is
  now extracted with `| regexp`.
- `KernelOOMKiller` reported only the node. The killed process name is in the
  journal line's parenthesised comm field and is now extracted into `proc`.

When adding a rule that groups by a label, confirm the label exists on the live
stream first — an empty group key silently degrades to "one series, no detail".

### Metric units: the ATS reads deciwatts

`automatic_transfer_switch_load_power_watts` is in **0.1 W units despite its
name**. `tuya_bridge` publishes raw Tuya datapoints unscaled
(`metrics_definition.py` calls `metrics[code].set(float(val))`), and this device
reports deciwatts; `load_current_amps` is likewise deciamps.

Anchor for the conversion (2026-08-10): the raw 1-day average is 2218. Read as
watts that would be 2218 W from this one ATS, against a whole-house
`fuse_main_active_power` averaging 0.651 kW — 3.4× the entire house, so the raw
value cannot be watts. Real load is therefore ~222 W average, p95 ~331 W,
max ~350 W.

`dashboards/ups.json` already divides by 10. `ATSOverload` did not, so it
compared a deciwatt value against `3000` (tripping at 300 W of real load) and
its summary reported "3351W" for a 335 W load. The rule now divides by 10 in
both the expression and the message, keeping the same 300 W trip point. The
device's rated continuous capacity is not recorded in this repo — revisit the
300 W threshold once it is known.

### GPU Monitoring

NVIDIA GPU metrics are collected via dcgm-exporter with configurable resource limits (`dcgmExporter.resources`). Metrics include GPU utilization, memory usage, temperature, and power consumption.

The gpu-operator's dcgm-exporter DaemonSet (`nvidia` namespace) serves them
through the `nvidia-exporter` Service, and the `nvidia` scrape job prefixes
each name with `nvidia_tesla_t4_`. The exporter runs with
`DCGM_EXPORTER_KUBERNETES=false` (`stacks/nvidia/modules/nvidia/values.yaml`),
so the device metrics carry no `pod`, `namespace` or `container` label. With
pod mapping on, the time-sliced T4 got the label of one sharing pod, picked
again on every scrape, so the series changed every few minutes. That split
the dashboard lines and reset the `for` timers of the GPU alerts. Per-pod
VRAM comes from `gpu-pod-exporter` (`gpu_pod_memory_used_bytes`). Data from
before 2026-12-05 still carries the flipping labels, so the dashboards
aggregate with `max by (gpu)`.

`GPUAllocatableBelowExpected` (warning, added 2026-10-09) fires when
`max by (node) (kube_node_status_allocatable{resource="nvidia_com_gpu"}) < 100`
holds for 10m. The T4 is time-sliced into 100 slots by the `time-slicing-config`
ConfigMap, so a lower number means the device plugin lost that config (for
example after a gpu-operator chart upgrade) or the driver or device plugin is
down. Over the 180 days before it was added, the expression matched 224
two-minute samples, 1 of them in the last 60 days. Wiring of the config:
`docs/architecture/compute.md` (GPU Workloads).

### Database Version Pinning

MySQL, PostgreSQL, and Redis images carry exact pins. Renovate lands patch and minor releases through the CI rails (backup, apply, verify, revert on failure) and holds MySQL and Postgres majors of the servers and their dump clients for a supervised upgrade. psql-only clients follow the server's major without a hold (2026-11-10).

## Configuration

### Key Config Files

- **Monitoring Stack**: `stacks/monitoring/modules/monitoring/`
  - Prometheus scrape configs (`prometheus_chart_values.tpl`)
  - Prometheus alert and recording rules: one file per rule group in `alert_rules/`, loaded through the `prometheus-alert-rules` ConfigMap and hot-reloaded without a Helm revision (`docs/agents/monitoring.md`, "Where Prometheus alert rules live")
  - Grafana dashboard definitions
  - Alertmanager routing and inhibition rules (`prometheus_chart_values.tpl`)
  - Uptime Kuma configuration

### Prometheus Scrape Configs

Every service must expose metrics and be registered in Prometheus via ServiceMonitor or static scrape config. Standard pattern:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: my-service
spec:
  selector:
    matchLabels:
      app: my-service
  endpoints:
  - port: metrics
```

### Grafana Dashboards

14+ pre-configured dashboards covering:
- Kubernetes API Server
- CoreDNS
- GPU metrics
- UPS status
- Node metrics
- Pod resource usage
- Application-specific metrics

### What Grafana keeps in code

Everything a person needs in Grafana is provisioned, so Grafana's own database holds only history (alert state, dashboard versions, short links, sessions) and can start empty:

| Item | Where |
|---|---|
| Dashboards and their folders, including "Home Server" | `dashboards/*.json`, folder per file in `local.dashboard_folders` (`grafana.tf`), synced by the dashboard sidecar |
| Data sources | `grafana_datasource=1` ConfigMaps; "Prometheus" (uid `PBFA97CFB590B2093`) in `grafana.tf`, "Loki" (uid `P8E80F9AEF21F6940`) in `loki.tf` |
| Alert rule "High GPU Temperature", 4 contact points, the notification policy, template `ha_template` | `grafana_alerting.yaml`, mounted at `/etc/grafana/provisioning/alerting`; the Home Assistant webhook credentials come from Vault `secret/platform` (`grafana_ha_webhook_token`, `grafana_ha_webhook_password`) through ExternalSecret `grafana-alerting-secrets` |
| Private folders "Finance (Personal)", "Security (Personal)", "Finance (Anca)" | `null_resource.grafana_admin_only_folder_acl` |
| Org Admin for `vbarzin@gmail.com` and `emil.barzin@gmail.com` | `null_resource.grafana_org_admins`; every other login signs up as Viewer |

Provisioned items are read-only in the UI. A dashboard or alert made in the UI lives only in the database: export it into these files to keep it. The two null_resources carry `local.grafana_database` as a trigger, so they run again when Grafana moves to another database.

### Alert Definitions

#### Infrastructure Alerts
- **OOMKill**: Container killed due to out-of-memory
- **PodReplicaMismatch**: Deployment/StatefulSet replica count doesn't match desired
- **ClusterCannotTolerateNonGpuNodeLoss**: N-1 memory-request headroom: some non-GPU node's movable requests exceed the free capacity on the other pool nodes. Since 2026-12-08 the numerator leaves out DaemonSet pods (they are not rescheduled; `unless kube_pod_info{created_by_kind="DaemonSet"}`, as `kube_pod_owner` has no series here) and the free side leaves out the lost node's own free memory. Since 2026-12-10 it is priority-aware: preemption of the low classes (nice-to-have, nice-to-have-gpu, ci, guest; ADR-0066) and unclassed pods is the load-shedding step on a node loss, so the numerator counts only protected pods (`unless kube_pod_info{priority_class=~"|nice-to-have|nice-to-have-gpu|ci|guest"}`) and each surviving node's low non-DaemonSet requests count as free room. Viktor accepted that low pods stop when a worker is lost. The value is the shortfall in bytes. The GPU node is excluded from the numerator (its GPU tenants are pinned to it) and, since 2026-11-02, counted in the denominator, because its `nvidia.com/gpu` taint is PreferNoSchedule again and evicted pods can land there. Between 2026-09-06 and 2026-11-02 the taint was NoSchedule and the node was excluded from both halves. (`ClusterMemoryRequestsHigh` still does not exist.)
- **CoreDNSOnOneNode** (warning, 10m): Ready CoreDNS pods on fewer than 2 nodes, counted by `node` from the kube-dns scrape targets. One node failure would then take cluster DNS down to NodeLocal DNSCache's stale answers. Placement: `stacks/technitium/modules/technitium/coredns.tf`.
- **StorageForecastFull** (warning, 1h, group `Storage forecast` evaluated every 15m): the 7-day or 28-day linear trend of the PVE host's `pve/data` or `sas/data` thin pool, `/srv/nfs` or `/mnt/backup` reaches full within 30 days (the 28-day instance only while the 7-day slope is also falling; either window only while free space now is within 5 points of the target's size above the fitted line, so bulk-freed space ends it); the value is days left. Runbook: `docs/runbooks/proxmox-host.md`, "Storage forecast".
- **ThinPoolFillingFast** (critical, 2h, same group): the last hour's slope of the Proxmox exporter's `sas-lvm` or `local-lvm` usage fills the thin pool within 24 hours; the value is hours left. Runbook: `docs/runbooks/proxmox-host.md`, "Filling within hours".
- **NodeLowFreeMemory**: `node_memory_MemAvailable_bytes` on a k8s node under 4 GiB for 10m. Defined 2026-09-06; the name had been in two `inhibit_rules` target lists since before that with no rule producing it. This watches real free memory, which is a different question from the request accounting above.
- **ContainerNearOOM** (removed 2026-09-23): working set above a share of the container's memory limit for 15m, defined 2026-09-06 at 85% and raised to 95% on 2026-09-19. It was removed to cut alert noise because the containers it reported were almost never the ones that got killed. In its last 7 days it warned for 10 containers, one of which (prometheus-server) was later OOM-killed and reported by `ContainerOOMKilled` anyway, while 3 of that week's 4 kills came with no warning. At 95% it fired 4 times in 4 days, all for the CNPG primary, which peaked at 99.3% of its limit and was not killed. Working set counts active page cache, which the kernel reclaims before a kill, and Postgres fills its cgroup with page cache by design. There is no pre-kill memory signal today: `ContainerOOMKilled` and `KernelOOMKiller` report a kill after it happens. A replacement would need anon memory (`container_memory_rss`), which the cadvisor keep list does not scrape yet.
- **ContainerOOMKilled**: a container was OOM-killed
- **ContainerMemoryThrashing** (warning, `for: 5m` on a 10-minute rate, `keep_firing_for: 15m`, one alert per namespace and container, since 2026-12-27): a container at 97% or more of its memory limit (`container_memory_usage_bytes` over `kube_pod_container_resource_limits`) spends more than 20% of its time stalled on IO (`rate(container_pressure_io_stalled_seconds_total[10m])`). The kernel evicts a container's pages only at its limit: the first live case, the netsec-technitium pull job, sat at 99.7-99.8% of 256Mi with 83% IO stall, while forgejo at 92-95% of 2Gi never reached its limit and still stalled 15-33% on slow disks, hence 97%. That pull job thrashes in every 15-minute run and its pod is gone before a per-pod `for: 10m` completes, hence the shorter `for` and the grouping without `pod`. Such a container keeps re-reading its binary and files from disk, at up to the 60 MiB/s QEMU read cap on the node's system disk. In the 7 days to 2026-12-27 four of them cost 62.6M node-disk reads, 57% of all node system-disk reads, and one ran 8 hours. The fix is a higher memory limit in the owning stack. Memory PSI does not see this: a thrashing meet-kevin-watcher spent 41% of 91 s stalled on IO and 0.8% on memory, because the kernel counted only 3.4k of its 422k file refaults as working set. The cadvisor job keeps the two metrics for container cgroups only, about 530 series each. Trivy image scan pods (`scan-vulnerabilityreport-*`) are excluded (2026-12-28): they sit at their 1Gi limit with page cache of the layers they unpack once (working set 128-355 MiB), and a higher limit would fill the same way. Namespace `pg-restore-test` is excluded (2026-12-31): it holds only the weekly restore test's throwaway objects, and its rclone-s3 streams each backup object from NFS once (~45 GB through 512Mi), so it sits at its limit with page cache it never rereads and stalls on those one-pass reads (0.52 on 2026-12-31). The restore's effect on live services shows in `HDDSaturated`. Namespace `dbaas` is skipped while a restore pod (`restore-*`) runs in `pg-restore-test` (2027-01-01): a full restore writes ~30 GB to the uncapped scratch class on sdd, beside the live CNPG volumes, and the primary stalled 41-53% on IO while sdd sat 93-99% busy. Viktor accepted that load when the capped classes broke CNPG's recovery check (412efb243), so the alert would only restate it. Loki (`container="loki"`) is excluded (2027-01-01): its limit is also its chunk read cache, so any long history query fills it and waits on disk, and no limit holds a multi-month scan at ~0.5 GB of chunks per day. `LokiRulerEvaluationsFailing` watches the effect that matters instead, failed or missed Loki-ruler evaluations.
- **PodUnschedulable** (critical, 5m): a critical or user-facing pod, or its `-gpu` twin, that the scheduler cannot place (`kube_pod_status_unschedulable`); pods of the low classes (nice-to-have, nice-to-have-gpu, ci, guest) and unclassed pods are left out because they are expected to wait on a node loss. Until 2026-12-14 it read `kube_pod_status_conditions`, which kube-state-metrics does not export, and could not fire.
- **PodStuckPending**: pod scheduled but not starting (FailedMount / attach-wedge / image-pull / init); pods the scheduler cannot place are excluded (`kube_pod_status_unschedulable`, PodUnschedulable's job; that exclusion was a no-op until 2026-12-14); osm-routing `osrm-refresh`/`otp-refresh` pods are exempt for 2h from Job start (init-container pipelines with 10-min download retries)
- **CPUTemp**: CPU temperature threshold exceeded
- **SSDWrites**: Excessive SSD write volume
- **NFSResponsiveness**: NFS mount latency issues
- **UPSBattery**: UPS battery charge low

#### Application Alerts
- **4xx/5xx Error Rates**: HTTP error rate threshold exceeded

#### Email Monitoring Alerts
- **EmailRoundtripFailing**: E2E email probe returning failure for >65m (two hourly runs in a row)
- **EmailRoundtripStale**: No successful email round-trip in >140m (2h threshold + for:20m)
- **EmailRoundtripNeverRun**: Email probe has never reported (40m)

#### Registry Integrity Alerts
- **RegistryManifestIntegrityFailure**: Private registry serving 404 for manifests it advertises (orphan OCI-index children) — fires after 30m of `registry_manifest_integrity_failures > 0`. Remediation: rebuild affected image per `docs/runbooks/registry-rebuild-image.md`.
- **RegistryIntegrityProbeStale**: Probe hasn't reported in >1h (CronJob broken)
- **RegistryCatalogInaccessible**: Probe cannot fetch `/v2/_catalog` (auth failure or registry down)

#### Immich Smart Search Alerts
- **ImmichSmartSearchSlow**: Immich's real `searchSmart` query >3s for 15m. The gauge times the query Immich actually issues — asset join, `ownerId`/`visibility`/`deletedAt` filters, and the `ORDER BY embedding <=> $1, asset.id ASC` tiebreaker — against the largest library on the instance. Before 2026-09-06 it timed a bare indexed ANN scan with none of that, which runs in 70-95 ms while the real query takes ~1s, so the gauge under-reported real latency by roughly 15x. Baseline after the change: 834-1088 ms, median 971 ms. Note the tiebreaker makes the vchordrq index unusable for ordering, so Postgres computes the distance for every asset the owner has; that is upstream behaviour, present on `main`, not a local misconfiguration.
- **ImmichSmartSearchIndexSlow**: the bare indexed ANN scan >1s for 15m (normal 0.07-0.095s). This is the old ImmichSmartSearchSlow semantic, now on the series it actually described. It firing means the index or buffer cache is degraded; it staying quiet while ImmichSmartSearchSlow fires means the index is healthy and the cost is the query plan. The read path has **two** halves in `shared_buffers` and either going cold is enough to trip this. `clip_index` (vchord, ~805MB on 2026-12-13) holds the quantized codes vchordrq scans; `smart_search`'s **TOAST** relation (~768MB) holds the full-precision vectors it then re-ranks with. They share `shared_buffers` (4096MB since 2026-12-13) with `face_index` (~708MB) and `face_search`'s TOAST (~670MB): when the four plus the asset tables outgrow the pool, they evict each other and Immich's 00:00 nightly jobs tip it over. If `clip_index` residency drops below 100% with no host swap, check `pg_buffercache` for free buffers before anything else, and re-budget `shared_buffers` in `stacks/immich/main.tf`. **Immich v4.0.0 (2026-12-19) changed this layout:** embeddings became `halfvec(768)` stored inline, so `smart_search`'s TOAST is empty, the vectors sit in its ~300MB heap, and `clip_index` (built with `rerank_in_table`) shrank to ~38MB; the sizes above are the v3.x layout. `immich_smart_search_toast_cached_pct` therefore measures the `smart_search` heap and its TOAST together (main fork only), whichever holds the vectors. Check both gauges, `immich_clip_index_cached_pct` and `immich_smart_search_toast_cached_pct` — a hot `clip_index` beside a cold TOAST is a known shape and was the cause of the nightly 00:07–02:30 slowness through August 2026. Remediation: confirm the `search-probe` task of the Loop in the `immich-postgresql` pod (every 4 hours) is succeeding (`LoopTaskFailing` quiet), since it runs the prewarm on each run. Manual fix, noting that `pg_prewarm` does **not** descend into TOAST, so the table name alone warms only a 13MB stub:
  ```sql
  SELECT pg_prewarm('clip_index');
  SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='smart_search' AND relnamespace='public'::regnamespace;
  ```
- **ImmichClipIndexColdCache**: `clip_index` <50% resident in shared_buffers for 15m (leading indicator; same remediation).
- **ImmichSmartSearchToastColdCache**: the `smart_search` TOAST <50% resident for 15m. The other leading indicator, added 2026-09-06 — until then nothing measured this relation, so the re-rank could run cold with every gauge reading healthy.
- **ImmichSearchProbeStale**: the search probe (Pushgateway job `immich-search-probe`) hasn't reported in >9h (two missed 4-hourly runs; Loop task failing or Loop down). Inhibits the two above so frozen Pushgateway gauges don't false-fire.

#### Immich HTTP Error Alerts
- **ImmichHTTP4xxElevated**: real 4xx (excluding 499) above 5/min for 15m. Baseline is 0/min. Remediation: group the last hour's 4xx by path — `homelab logs query '{namespace="traefik"} |= "immich-immich-immich-viktorbarzin-me@kubernetes" |~ "HTTP/[0-9.]+\" 4[0-9][0-9] "' --since 1h`. A wall of `/api/assets/<id>/thumbnail` 404s means the generation pipeline dropped work; cross-check `immich_thumbnail_stuck_assets`.
- **ImmichHTTP5xxElevated**: 5xx above 1/min for 10m. Baseline is zero. Fires well below `IngressErrorRate5xxHigh`'s 5% ratio, so it is the early warning; an Immich version roll can produce a short 502 burst that should clear inside the 10m hold.
- Both are inhibited by their generic ratio counterpart (`IngressErrorRate5xxHigh`, `HighService4xxRate`) on the same `service`, so an escalation to critical doesn't also page as a warning.

These are **absolute rates, not ratios**, and that is the point. Immich is already inside `HighService4xxRate` (>30%), `HighServiceErrorRate` (>10%) and `IngressErrorRate5xxHigh` (>5%) — excluded from none of them — yet across the 7 days around the 2026-08-31 missing-thumbnail incident all three only ever reached `pending`, so 1,139 thumbnail 404s never produced an alert. A ratio cannot work here: Immich idles around 5 req/min, so a few 404s from scrolling past the 110 known-dead photos take the 4xx ratio to 93% on a 5m window and 76% on 30m, and raising the traffic floor doesn't help because the denominator is small most of the day. **499 is excluded from the 4xx rule** and that exclusion is what makes the threshold usable — Traefik logs a browser cancelling an in-flight image as 499, which is ordinary photo-grid scrolling (718 in one day), and every routine "burst" over the measured week turned out to be scroll-cancels. Measured baselines over 7 days on 15m windows: real 4xx median 0/min, p95 0.08, p99 0.74, max 63.8, above 5/min in exactly 4 windows (all the incident); 5xx median 0/min, max 1.17, one window above 1/min. Backtested, the 4xx rule is true in two episodes (both 2026-08-31, 15:18–15:28 and 18:43–19:38) and the 5xx rule never sustains its 10m hold. Three known permanent contributors are deliberately left inside the numbers because they total ~0.6/min, far under the floor, and their disappearance would itself be informative: the 110 destroyed-original photos, the `/share/<key>/photos/<id>` deep-link 404 ([upstream immich#27786](https://github.com/immich-app/immich/issues/27786)), and ~900/day of `GET /api/map/markers?…&fileCreatedBefore=` 400s from the web UI sending an empty date.

#### Immich Thumbnail Reconciler Alerts
- **ImmichThumbnailRepairNotTaking**: `immich_thumbnail_repairable_assets > 0` for 26h — photos whose original still decodes but which have no thumbnail, so the nightly repair ran and did not take. Remediation: read the last `immich-thumbnail-reconcile` Job's `repair` container logs for the failing HTTP status (a 400 with "no asset.update access" means the owner's key is wrong or expired).
- **ImmichThumbnailRepairUnowned**: `immich_thumbnail_repair_unowned > 0` for 26h — a repairable photo belongs to a user whose API key we don't hold. `POST /api/assets/jobs` enforces `asset.update` per asset and admin does not inherit it across users, so add `<user>_api_key` to Vault `secret/immich` (the ExternalSecret syncs it into `immich-secrets` within 15m) and wire it into the `repair` container's owner list.
- **ImmichThumbnailReconcileStale**: reconciler hasn't reported in >48h (CronJob broken). Inhibits the two above so frozen Pushgateway gauges don't false-fire.
- Deliberately NOT alerted: `immich_thumbnail_unrepairable_assets` (110 as of 2026-09-01). Those originals are missing, zero-filled or truncated, so no retry recovers them; alerting would mean a permanently-firing alert that trains everyone to ignore the family. It stays a gauge you can graph.

`immich-thumbnail-reconcile` (immich ns, `40 4 * * *`) is the self-heal for photos the job pipeline dropped. Immich chains metadataExtraction → thumbnailGeneration over BullMQ, which is durable for the common failures — Redis runs `appendonly=yes` on a PVC so a restart replays the queue, and BullMQ re-queues a job whose worker died mid-flight. It does not cover a job that exhausts its retries (it sits in the `failed` set and nothing looks again) or an asset whose job was never enqueued because the server died between the DB write and the enqueue. Both leave a photo with intact bytes and no tile, permanently: on 2026-08-31 there were 248 such assets and the oldest dated to the NFS migration. Four steps per run — `scan` (postgres image, psql: visible assets older than 24h with no `thumbnail` row) → `classify` (immich-server image, mounts library+upload read-only; Immich's own libvips decoder for images — `@immich/native-core` `decodeImage` since v4.0.0, which removed sharp — and ffprobe for videos, i.e. the same decoders thumbnail generation uses; an Immich bump that moves the decoder fails this step and fires `ImmichThumbnailReconcileStale`) → `repair` (per-asset `regenerate-thumbnail`, batched 50, routed to the owner's API key) → `push` (Pushgateway). Two design notes worth keeping: the 24h age window replaces a queue-depth check, so in-flight work is never duplicated and a legitimate whole-library sweep (~7h on 2026-08-31) finishes well inside it; and classification *decodes* rather than inferring from file shape, because a file wrongly called repairable is retried nightly forever and turns the alert into noise (`DSCF3872.jpg` exists, is 1.9 MB, is not zero-filled and ends in a valid `ffd9` marker, and libvips still rejects it). Cheap checks run first so destroyed files are never read past 64 KiB — of 110 candidates only 13 needed a full decode. It uses per-asset `regenerate-thumbnail` rather than the built-in "Missing" queue command because that command's scope also matches "no fullsize derivative AND web-unsupported format": with `image.fullsize.enabled` true and only 2,571 of 60,195 HEIC/RAW assets holding one, "Missing" means 57,629 assets and ~63 GB of new derivatives against 38 GB free on the thumbs volume.

Immich smart-search monitoring is ONE task since 2026-08-16: `search-probe` (`stacks/immich/files/search-probe.sh`), in the Loop of the `immich-postgresql` pod since 2026-12-30 and before that the `immich-search-probe` CronJob, whose name the Pushgateway job keeps (every 4 hours since 2026-12-27, `*/9` since 2026-11-03, `*/5` before; the CLIP keep-alive that forced the short interval moved to the `clip-keepalive` sidecar of `immich-machine-learning`), which absorbed the former `clip-index-prewarm` and `clip-keepalive` jobs (three separate `*/5` jobs firing on the same tick cost 864 pod creations/day for one namespace; merging them changed no cadence and no latency). It re-prewarms on every run to keep the vector working set hot during runtime (the `postStart` prewarm only fires at pod start; `pg_prewarm.autoprewarm` only reloads at startup, so it otherwise decays under job buffer-pressure — 6 re-warms a day is ample against a decay measured in days). It warms four relations in a deliberate order — `clip_index`, the `smart_search` TOAST, `smart_search`, the `face_search` TOAST — so that under buffer pressure `face_search` is what loses rather than the smart-search read path. **`pg_prewarm` does not follow a table into its TOAST**, which is why the TOAST relations are addressed explicitly via `reltoastrelid` (the `pg_toast_NNNNN` name is OID-derived and does not survive a dump/restore). Before 2026-09-06 only `clip_index` and the 13MB `smart_search` stub were warmed, leaving ~706MB of re-rank vectors cold, the `clip-keepalive` sidecar of `immich-machine-learning` pings the CLIP textual encoder every 300 s so the ML model stays resident (a `warmup` container of the CronJob until 2026-12-27), and the probe itself (measures a random-vector ANN latency + `pg_buffercache` residency, then pushes `immich_smart_search_db_seconds` / `immich_smart_search_probe_wall_seconds` / `immich_clip_index_cached_pct` / `immich_smart_search_toast_cached_pct` / `immich_smart_search_probe_success` / `immich_smart_search_probe_last_run_timestamp` to the Pushgateway). **`immich_smart_search_db_seconds` is what Postgres says the query took** (since 2026-09-04, bead code-9hb8) and is the series `ImmichSmartSearchSlow` reads; it used to carry the wall clock of the `psql` process, so the alert judged psql startup, DNS and connect against a 1 s threshold named after query time. The wall clock is still exported, as `immich_smart_search_probe_wall_seconds`, with no alert on it (`docs/post-mortems/2026-09-03-immich-smart-search-probe-measures-wall-clock.md`). Also surfaced by cluster-health check #46 (`check_immich_search`). The **Postgres** index is kept warm by this task and the **ML model** by the sidecar.

The email monitoring system uses the `email-roundtrip` task of the mailserver pod's Loop (hourly at :53 since 2026-12-27; the `email-roundtrip-monitor` CronJob until 2026-12-30) that:
1. Sends a test email via Brevo HTTP API to `smoke-test@viktorbarzin.me`
2. Email lands in the `spam@` catch-all mailbox via MX delivery
3. Verifies delivery via IMAP (searches by UUID marker in subject)
4. Deletes the test email immediately
5. Pushes metrics (`email_roundtrip_success`, `email_roundtrip_duration_seconds`, `email_roundtrip_last_success_timestamp`) to Prometheus Pushgateway
6. Pushes status to Uptime Kuma E2E Push monitor

Uptime Kuma monitors: TCP SMTP (port 25) on `176.12.22.76` (external), IMAP (port 993) on `10.0.20.202`, and Dovecot exporter metrics on port 9166.

#### Dawarich Sidekiq Alerts

Sidekiq is what turns raw location points into tracks, stats and digests. When it stops, the map keeps accepting writes and quietly stops updating, which is the shape of the April failure that nobody noticed for weeks. It had no telemetry until 2026-09-04 (bead `code-1q5`).

- **DawarichSidekiqDown**: `up{job="dawarich-sidekiq-metrics"} == 0 or absent(...)` for 15m. The exporter thread runs inside the Sidekiq server process, so a failed scrape means that process is not serving. Remediation: `kubectl -n dawarich get pods`, then `kubectl -n dawarich logs deploy/dawarich -c dawarich-sidekiq`. That container has the 4Gi limit the hourly stats job has outgrown before.
- **DawarichSidekiqQueueLatencyHigh**: `max by (queue) (sidekiq_queue_latency) > 1800` for 15m — the oldest job in a queue has been waiting over 30 minutes. A large import does this legitimately. If nothing is importing, check whether `reverse_geocoding` is throttled to one worker (`config/initializers/sidekiq.rb` limits it when Photon points at komoot.io).
- **DawarichSidekiqDeadGrowing**: `delta(sidekiq_jobs_dead_count[1h]) > 10` for 15m. The dead set already held 667 jobs when this was written and Sidekiq keeps them for 180 days, which puts the accumulated background rate near four a day, so an absolute threshold says nothing and the rule watches growth instead.
- **DawarichSidekiqFailureRateHigh**: over a fifth of executed jobs raised in 15m, across at least five jobs. The volume floor exists so one failure in a quiet hour cannot fire.

Two things about this target are worth knowing before changing it.

Dawarich 1.7.11 dropped the `prometheus_exporter` gem for yabeda, so there is no client/server split and no sidecar: `PROMETHEUS_EXPORTER_ENABLED=true` makes the Sidekiq server process start its own WEBrick exporter on 9394, and the web container mounts `/metrics` on the Rails router, merging its own `rails_`/`puma_`/`activerecord_` series with whatever it fetches from `SIDEKIQ_METRICS_URL`. The bead's original plan called for a third container running a binary that is no longer in the image.

The scrape targets 9394 rather than the web container's aggregated `/metrics` on 3000, for two reasons measured on the live pod. The web route sits behind Rails host authorization (`config.hosts` from `APPLICATION_HOSTS`), so a pod-SD scrape addressed to the pod IP gets a 403 and Prometheus cannot override the Host header. And `lib/dawarich/aggregating_metrics.rb` swallows a failed fetch of the Sidekiq endpoint, logs a warning and answers 200 with local metrics only, so a dead worker would look like missing series rather than a failed scrape. Scraping the worker directly makes `up` mean what `DawarichSidekiqDown` needs it to mean.

Both endpoints check HTTP basic auth, and `dawarich-sidekiq-metrics` is the only job in `extraScrapeConfigs` that uses `basic_auth`. The credentials come from Vault `secret/dawarich` (keys `metrics_username`, `metrics_password`) through `stacks/monitoring/main.tf`, the same pair the pod reads from its `dawarich-secrets` ExternalSecret, so the two sides cannot drift. Leaving them unset is not "auth off": `Dawarich::MetricsBasicAuth` compares the request credentials against the variables after `.to_s`, so with both nil an empty username and empty password authenticate.

#### Stray Workload Alerts (retired)

The `stray-workload-detect` CronJob and its three alerts (`StrayWorkloadDetected`, `StrayWorkloadInventoryBroken`, `StrayWorkloadDetectorStale`) were removed on 2026-12-06 (ADR-0046). The job compared the workloads that Terraform state declares with the live cluster, and it read every Tier-1 state through the shared `tf_state_reader` login. ADR-0046 encrypts state and keeps it to admins, CI and the agent apply role, so that login and the job went together. The code is in git history before that date.

#### Security Alerts (Wave 1 — planned, beads `code-8ywc`)

Routed via **Loki ruler → Alertmanager → the `slack-security` receiver, which posts to `#alerts`** (it keeps its `[SECURITY/<sev>]` title styling so security-lane alerts stand out there). Same handling path as infra alerts; severity labels carried in the alert (critical/warning/info). The dedicated `#security` channel was abandoned 2026-06-25 — the shared `alertmanager_slack_api_url` webhook's Slack app isn't a member of it (a `#security` override 404s), so everything consolidated to `#alerts`. Detection sources: K8s API audit log (`job=kube-audit`), Vault audit log (`job=vault-audit`), PVE sshd journald (`job=sshd-pve`), Calico flow logs (`job=calico-flow`, W1.6 only).

| # | Source | Event | Severity |
|---|---|---|---|
| K2 | kube-audit | SA token used from outside cluster | critical |
| K3 | kube-audit | Secret read in vault/sealed-secrets/external-secrets by non-allowlisted SA | critical |
| K4 | kube-audit | Exec into vault/kube-system/dbaas/cnpg-system pod by non-allowlisted user | warning |
| K5 | kube-audit | Mass delete (>5 Pod/Secret/CM in 60s) | critical |
| K6 | kube-audit | Audit policy itself modified | critical |
| K7 | kube-audit | New `*,*` ClusterRole created | warning |
| K8 | kube-audit | Anonymous binding granted | critical |
| K9 | kube-audit | `me@viktorbarzin.me` request from non-allowlist sourceIP | critical |
| V1 | vault-audit | Root token created | critical |
| V2 | vault-audit | Audit device disabled/modified | critical |
| V3 | vault-audit | Seal status changed | critical |
| V4 | vault-audit | Policy written/modified (allowlist Terraform actor) | warning |
| V5 | vault-audit | Auth failure spike >10/min | warning |
| V6 | vault-audit | Token with policies different from parent created | critical |
| V7 | vault-audit | Viktor's entity_id from non-allowlist remote_addr (requires `x_forwarded_for_authorized_addrs`) | critical |
| S1 | sshd-pve | sshd auth success from non-allowlist IP | critical |

K1 (cluster-admin grant) intentionally skipped — see security.md.

Allowlist source-IP CIDRs (used by K2, K9, V7, S1): `10.0.20.0/22`, `192.168.1.0/24`, K8s pod CIDR, K8s service CIDR, Headscale tailnet. Policy: no public-IP access; all admin paths transit LAN or Headscale.

IOPS impact estimated ~1-2 GB/day additional disk writes after custom audit-policy tuning. Retention: 90d for security streams.

##### Authentik walling-off guard — `AuthentikWallingOffPublicPath`

Detects the inverse of the K-series alerts: a service that **must work WITHOUT Authentik SSO** getting accidentally walled off. Services on `ingress_factory auth = "required"` put Authentik forward-auth on `/`, which 302-bounces native-client / public / webhook / WebSocket / SPA-XHR paths. We carve those out with path-scoped `auth = "none"` ingresses; a TF revert, a bad deploy, or `ingress_factory`'s fail-closed `auth` default flipping back to `"required"` can silently clobber a carve-out.

- **Mechanism**: `blackbox-exporter` (monitoring ns) probes a representative GET-able URL per carve-out with `no_follow_redirects: true`. The `http_no_authentik_redirect` module FAILS the probe (`fail_if_header_matches` on the `Location` header, regex `authentik\.viktorbarzin\.me|/outpost\.goauthentik\.io|/application/o/authorize`) iff the response redirects to Authentik. `valid_status_codes` enumerates all expected non-Authentik responses **including 301/302** (so a legitimate redirect, e.g. a short-link 302, or a 404 carve-out like meshcentral `/agent.ashx`, stays green). Scrape job: `blackbox-authentik-walloff` (10m: a carve-out regresses on a deploy, so minutes do not matter, and each probe is a real request to an app).
- **Alert**: `last_over_time(probe_failed_due_to_regex{job="blackbox-authentik-walloff"}[15m]) == 1` for 20m, so two failed probes in a row (the 15m window bridges the 10m scrape gap that the default 5m lookback would not) → `severity=warning`, `lane=security` → posts to **`#alerts`** via the `slack-security` receiver, which keeps its `[SECURITY]` styling (Slack-only, no paging; the dedicated `#security` channel was abandoned 2026-06-25 — the shared webhook's app isn't a member of it). `probe_failed_due_to_regex` (not bare `probe_success==0`) is the signal: it isolates the Authentik-redirect from unrelated 5xx/DNS/TLS failures already covered by reachability alerts. Inhibited by `TraefikDown` and `AuthentikDown` (symptom, not regression, during those outages).
- **Target list + how to add one**: `local.authentik_walloff_targets` in `stacks/monitoring/modules/monitoring/authentik_walloff_probe.tf` — a map of `service → URL`. To guard a NEW carve-out, add ONE line. Verify it does NOT already 302 to Authentik first: `curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' '<url>'`. The map key becomes the `service` label on the metric + alert.

#### East-west flow observability (Goldmane edge-aggregator) — `AggregatorDown` / `DigestFailing` (ADR-0014)

Health for the durable "who-talks-to-whom" trail (Calico Goldmane → `goldmane-edge-aggregator` → CNPG `goldmane_edges` → daily `#alerts` digest; full trail in security.md + [runbooks/goldmane-flow-trail.md](../runbooks/goldmane-flow-trail.md)). The aggregator pod exposes **no `/metrics`**, so health is inferred from kube-state-metrics. Alert group `Network Observability (Goldmane)` in `alert_rules/network-observability-goldmane.yaml`; both route the default `slack-warning` receiver → **`#alerts`**.

| Alert | Expr (abridged) | For | Severity |
|---|---|---|---|
| `AggregatorDown` | `kube_deployment_status_replicas_available{namespace="goldmane-edge-aggregator",deployment="goldmane-edge-aggregator"} < 1` (+ Prometheus-restart guard) | 15m | warning |
| `DigestFailing` | `kube_job_status_failed{namespace="goldmane-edge-aggregator",job_name=~"goldmane-edges-digest.*"} > 0` within 24h | 30m | warning |

The same trail has a Grafana view since 2026-09-01: dashboard **East-West Traffic** (`dashboards/east-west-traffic.json`, *Networking* folder) over datasource **Goldmane Edges** (`goldmane_edges_datasource.tf`, uid `goldmane-edges-pg`, credential = the aggregator's own Vault-rotated `static-creds/pg-goldmane-edges` mirrored into `monitoring`). It is filterable by namespace / workload / destination port / action and carries an *Unusual connections* panel (first-seen edge, a workload on a port it never used, a namespace's first internet egress). **It depends on the widened `edge` schema** (`migrations/0002_widen_edge.sql` in the aggregator repo) and its panels error until that migration lands; the datasource works either way. Every panel reads `src_workload` / `dst_workload` / `dst_service` and compares endpoint types in **lowercase** (`workload`, `host`, `networkset`, `network`, `unknown` — the aggregator's constants, not Goldmane's `EndpointType` enum spelling), and filters on `NOT pre_widening` so rows predating the widening are left to the `homelab edges` CLI rather than plotted as zeroes. See [runbooks/goldmane-flow-trail.md](../runbooks/goldmane-flow-trail.md) for the full column contract and the limits (no time series, no protocol, burn-in after the migration).

The two layers are **complementary**: `AggregatorDown` ⇒ no new edges land in the DB; `DigestFailing` ⇒ edges still land but nobody is told. (`< 1` requires the metric series to exist — a fully-deleted Deployment is instead caught by cluster-health check #48 below as "deployment missing".) A freshness probe (#61b) was deliberately skipped — `AggregatorDown` is the agreed floor. **Cluster-health check #48** (`check_goldmane_aggregator` in `scripts/cluster_healthcheck.sh`) reads the Deployment's `Available` condition independently (human / `--quiet` / `--json`; JSON key `goldmane_aggregator`).

#### Terminal-lobby transport — `TerminalUpgradesCollapsed`

Detects "the terminal stops attaching for everyone" from a signal that already
exists: ttyd logs one `WS   /ws - <ip>, clients: N` line per **successful**
WebSocket upgrade, and devvm's journal ships it to Loki. Counting that line
counts terminals that actually attached, rather than page loads or TCP
connections. Group `Terminal Lobby` in `loki.tf`; runbook
[runbooks/terminal-lobby-upgrades.md](../runbooks/terminal-lobby-upgrades.md).

| Alert | Expr (abridged) | For | Severity |
|---|---|---|---|
| `TerminalUpgradesCollapsed` | `(sum(count_over_time({job="devvm-journal",unit="ttyd.service"} \|= "WS   /ws" [24h])) or vector(0)) < 5` | 2h | warning |

Added 2026-08-28, after terminal mode failed to connect from any touch device
for three days (25–28 Aug) while the collapse sat visible in this stream the
whole time. Cause was a temporal-dead-zone `ReferenceError` in `term.html` that
rejected the page's whole async IIFE before the `/token` fetch and
`new WebSocket(...)`; a fine pointer skipped the offending block, so desktop
was unaffected. Fixed by terminal-lobby `89b0ed7`.

**The threshold is measured, not guessed.** Evaluating the expression at each
day's 23:59Z gives 227 (22 Aug), 259, 73, 57, 1 (26 Aug), 11 — so `< 50` fires
on the two dead days, stays quiet on the healthy baseline, and leaves roughly
4x headroom for a genuinely quiet day. A 24h window rather than an hourly rate
because terminals are driven by a person and an hourly threshold would
false-fire every night.

**Re-measured 2026-12-10, threshold `< 50` → `< 5`.** Since the per-user T3
hosts went live (2026-11-01) most work left the ttyd terminal, and attaches
fell from a mean of ~230/day in October to ~75/day in November and December
(quietest healthy day 10, on 29 Nov). `< 50` fired on healthy days with ttyd up
and no client boot exceptions. `< 5` still fires on a total outage and on
26 Aug (1), with 2x headroom under the quietest healthy day; it no longer
catches 27 Aug (11), and a day with no terminal use at all can fire it.

**It catches dead, not degraded.** 25 Aug sat at 57 because desktop was still
connecting normally, so the alert would have fired on 26 Aug — two days earlier
than the fault was actually found, but not on day one. Catching the partial
case needs a baseline-ratio recording rule plus a trailing comparison; worth
building if a partial regression recurs.

**`or vector(0)` is load-bearing on any `<` threshold over `count_over_time`,
and this is the first such rule here** — the other 41 rules in `loki.tf` are all
`> N`, where an empty result correctly means "nothing happened". For an
absence-detection rule the same emptiness is a blind spot: `sum()` returns *no
series* when nothing matches, so a bare `... < 50` yields an empty result and
the alert stays silent at exactly zero, the case it most needs to catch.
Verified live 2026-08-28 against a filter matching no lines. The same guard also
makes the rule cover the journal ceasing to ship at all, which reads as
"terminals are dead" — acceptable at warning severity, since both want a look.

#### agent-api trace — `AgentApiTraceSilent`

`agent-api` is Terminal Lobby's machine-facing interface, reached by external
callers (Muse first) through `terminal-api.viktorbarzin.me`
([runbook](../runbooks/terminal-api.md)) and driving real Claude Code sessions
on the devvm. Design:
[plans/2026-09-14-muse-agent-broker-design.md](../plans/2026-09-14-muse-agent-broker-design.md),
with the transport as revised in
[plans/2026-10-02-muse-homelab-integration-design.md](../plans/2026-10-02-muse-homelab-integration-design.md)
(the earlier tailnet path was retired on 2026-10-02).

**The trace is the compensating control.** The design carries no human approval
gate, and the worker runs as `wizard` with that account's access, so the record
of what was asked for is what makes the arrangement reviewable. Every request
`agent-api` serves is appended as one JSON object per line to
`/var/log/agent-api/trace.jsonl`.

**Shipping.** A file source in `scripts/devvm-alloy.alloy` tails that path as
`{job="agent-api-trace"}`, giving cluster-wide search, Loki's 26 weeks and a copy
that survives the devvm being rebuilt. `playbooks/devvm.yml` creates the
directory, deploys the shipper config and bounds the local copy at 30 daily
rotations (`/etc/logrotate.d/agent-api`, `copytruncate` because `agent-api`
holds the descriptor open and has no reopen signal).

**What reaches Loki is a metadata projection, not the line.** The trace schema
carries `request.text` verbatim and `tool_calls[].input` verbatim — whatever the
caller typed, which for this caller includes shell commands and their arguments.
Loki runs `auth_enabled: false` and its `.lan` ingress is `auth = "none"` gated
only by source IP (`192.168.1.0/24` + `10.0.0.0/8`, so every pod in the cluster
and every host on the home LANs), with 30-day retention. Shipping the line as
written would move the verbatim record from one file on one box to a store any
unauthenticated client on those ranges can read.

So the pipeline rebuilds the line from an enumerated keep-set — `ts`,
`trace_id`, `task_id`, `conversation_id`, `actor`, `verb`, `response.status`,
`duration_ms`, the tool *names*, the route's HTTP status as `http_status`, and
for delegations `event`, `delegation_id` and the accepted `reason` — and ships
that. The delegation fields were added 2026-10-02 for
`AgentApiDelegationUndelivered`. agent-api writes `event` and the top-level
`reason` only for a change it accepted, so `reason` is the delegation creator's
own words; the request body is not read, because a refused request carries
whatever the caller sent. A delegation's task, WhatsApp text and result stay out. The projection is an
allowlist, which fails safe: a field added to the trace later is absent from
Loki until someone adds it to the pipeline, rather than silently published. It
is deliberately not a regex hunt for secret-shaped substrings, because a
redaction that misses is worse than none — the metrics then look like coverage.

The cost, stated rather than hidden: **the verbatim content no longer survives a
devvm rebuild**, only the last 30 rotations of the local file do. Replay was
always meant to read the file (see the design's Trace section) and cluster-wide
search by identifier, actor and verb still works, so what is lost is durability
of the content, not any stated use. Reversing it is a deliberate decision about
where the verbatim audit record should live.

Labels are `job`, `host` and the shipper's automatic `filename`, and nothing else.
`trace_id`, `task_id` and `conversation_id` are per-request identifiers, so
promoting any of them would mint a Loki stream per request against a tenant that
shares a global 5000-active-stream cap; past that cap Loki 429-rejects new
streams for every shipper on it. The projected fields stay in the line and are
read at query time:

```sh
homelab logs query '{job="agent-api-trace"} | json | trace_id="01JB..."'
homelab logs query '{job="agent-api-trace"} | json | actor="muse"' --since 24h
```

A `json` + `timestamp` pipeline stage takes the event's own `ts` instead of the
moment the shipper read the line, so a replay by `trace_id` comes back in the order
the run happened.

`action_on_failure` is **`skip`, not `fudge`**, and the difference matters.
Neither drops the line. `skip` gives a line the shipper cannot timestamp the read
time, which is approximately right. `fudge` pins it to the *last good event
timestamp + 1ns* — frozen in the past: measured with promtail 3.5.1 `-dry-run`,
four consecutive unparseable lines after a good one at `2026-09-14T11:02:31.442Z`
came out at `.442000001` through `.442000004`, two days behind the clock. That
destroys the ordering the stage exists for, and once those stamps age past
Loki's `reject_old_samples_max_age` (live: `1w`) the distributor 400-rejects the
whole stream. A release that renamed `ts` or wrote epoch milliseconds would do
exactly that.

**A parse failure is not visible in the shipper's journal.** Alloy, like
promtail before it, logs every `json` and `timestamp` stage failure at
`level=debug`, and this shipper runs at `warn`, so stderr stays clean whatever it made of the line —
confirmed by running the same fixtures at both levels. The symptom to look for
is in Loki: an entry whose Loki timestamp is far from its own `ts` field.

| Alert | Expr | For | Severity |
|---|---|---|---|
| `AgentApiTraceSilent` | `((sum(count_over_time({job="agent-api-trace"}[7d])) or vector(0)) < 1) and (sum(count_over_time({job="agent-api-trace"}[7d] offset 7d)) > 0) and (sum(count_over_time({job="agent-api-trace"}[7d] offset 14d)) > 0)` | 2h | warning |
| `AgentApiDelegationUndelivered` | `` sum by (drop_id, reason) (count_over_time({job="agent-api-trace"} \| json \| event="delegation.undelivered" \| http_status="200" \| delegation_id!="" \| label_format drop_id=`{{.delegation_id}}` [10m])) > 0 `` | 0s | warning, `lane = "event"` |

Group `agent-api` in `loki.tf`.

**`AgentApiDelegationUndelivered`** posts once to #alerts for each delegation
whose WhatsApp send failed, with the reason in the summary
([runbooks/delegations.md](../runbooks/delegations.md)). It rides the event
lane: `drop_id` is the delegation id, so each one is its own Alertmanager
group, posted once and never resolved. The verb pattern covers both shapes
agent-api can trace it as (the `/undelivered` route entry and a standalone
`delegation.undelivered` event); if both are written they share id and reason
and fold into one series. `delegation_id!=""` drops refusals such as a 409.

**`AgentApiTraceSilent`.** The two clauses do different jobs.

**Left, the silence test.** `or vector(0)` is load-bearing here for the reason
`TerminalUpgradesCollapsed` above spells out: a bare `sum(count_over_time(...))`
returns no series when nothing matches, so `< 1` yields an empty result and the
rule says nothing at exactly zero. Verified live 2026-09-16 against this
selector, which matches nothing today: the bare form returned no series, the
guarded form returned `{} 0`.

**Right, the enabled gate — two clauses.** `agent-api` is step 3 of the design
and this observability is step 5, so the stream does not exist yet; ungated, the
rule would fire the day it deployed and keep firing until the service shipped.

A single `[28d] > 0` gate does not work, and this is the second attempt. That
form arms on **one** trace line ever written, so the design's own step 4
("verify by driving a real task end to end and reading the trace back") arms it
on day D; if the caller is not yet in regular use the silence clause goes true
at D+7 and the rule then stands at warning until D+28. Twenty-one days of a
standing alert whose own description says "no action" is the noise the gate was
added to prevent, moved seven days later.

Two **prior-week** clauses instead. A single burst occupies exactly one 7-day
window at any evaluation time, so it can never satisfy both `offset 7d` and
`offset 14d` — a one-off smoke test cannot arm this. What does arm it is traffic
in each of the two weeks before the silent one, i.e. the service was in use and
stopped. No `or vector(0)` on either gate clause — they are `> 0` comparisons,
where an empty result already means "no activity".

The trade, stated: this will not report the very first lapse of a service used
for less than two weeks. That is deliberate — for a caller with no track record,
silence and idleness are not distinguishable and the rule should not guess.

**Windows.** Seven days for the silence test rather than 24 hours, because the
caller is one program driven by a person plus its own cron and quiet days are
ordinary; `TerminalUpgradesCollapsed` reaches for 24h one notch in, where the
traffic is every terminal on the box rather than a single caller. The gate
reaches back 21 days in total (a 7-day window at `offset 14d`), inside Loki's
30-day retention with room to spare.

Verified live 2026-09-16 against real Loki in four states: gate closed (today)
returns no series and stays silent; gate open with traffic present returns the
7-day count; gate open with the trace at zero returns `{} 0` and fires; and a
genuine one-off burst stays silent at every step. The third was simulated by
pairing this rule's silence clause with gates on a stream that does have
traffic, since `agent-api` has never written a line. The fourth used
`{job="devvm-journal",unit="session-12689.scope"}`, a real login session whose
every line falls inside the single hour 2026-08-30 18:00Z: evaluated at D+8d,
D+10d, D+12d, D+14d and D+16d the old `[28d]` form fired at all five and this
form was silent at all five.

Regression tests for all of the above, including the projection and the
timestamp handling, are in `scripts/agent_api_trace_observability_test.py`
(`python3 scripts/agent_api_trace_observability_test.py`; it drives the
committed Alloy config through `scripts/alloy_dry_run.py`, which swaps only
`loki.write` for `loki.echo` and the inputs for fixtures).

**Open limit.** The rule cannot tell a broken trace from an unused one. Nothing
readable from the file can; only a heartbeat `agent-api` does not currently write
would, and adding one is a change to that service. The seven-day window is
chosen so the ambiguous case is rare, and the alert description asks the reader
to settle it with one query.

#### Backup Alerts
- **PostgreSQLBackupStale**: >8d since last backup (weekly since 2026-12-28)
- **MySQLBackupStale**: >36h since last backup
- **EtcdBackupStale**: >8d since last backup
- **VaultBackupStale**: >8d since last backup
- **VaultwardenBackupStale**: >24h since the backup task of the vaultwarden Loop last pushed `backup_last_success_timestamp{job="vaultwarden-backup"}` (runs every 6h); **VaultwardenBackupNeverSucceeded** fires if that series has been absent for 24h
- **RedisBackupStale**: >8d since last backup
- **ClickHouseBackupStale** / **DoltBackupStale**: >36h since the last verified backup (`backup_last_success_timestamp` from Pushgateway, pushed only after the job's restore check passes); `...NeverRun` fires if the series has been absent for 48h
- **PostgresBackupPushStale**: >8d (both dumps weekly since 2026-12-28) since `postgresql-backup` (which absorbed the per-db job on 2026-11-03) or `immich-postgresql-backup` last pushed `backup_last_success_timestamp` (one alert per job, warning); **PostgresBackupNeverPushed** fires if one of the two series has been absent for 48h
- **PrometheusBackupStale**: >32d since last backup
- **VaultwardenSQLiteCorrupt**: the newest backup copy failed `PRAGMA integrity_check` (`vaultwarden_sqlite_integrity_ok == 0`); **VaultwardenIntegrityCheckStale**: no check for 13h (one per backup, every 6h)

### Vault Paths

No direct Vault integration required for the monitoring stack (platform stack cannot depend on Vault due to circular dependency).

## Decisions & Rationale

### Why Prometheus over alternatives (InfluxDB, Graphite)?
- Native Kubernetes integration via ServiceMonitor CRDs
- Pull-based model reduces application complexity (no push agents)
- Powerful query language (PromQL) for alerting and visualization
- Industry standard for cloud-native monitoring

### Why Grafana over Prometheus UI?
- Superior visualization capabilities
- OIDC authentication via Authentik for secure access
- Multi-data-source support (Prometheus + Loki)
- Rich dashboard ecosystem

### Why Loki for logs?
- Designed for Kubernetes log aggregation
- Cost-effective (indexes metadata, not full log content)
- Tight Grafana integration
- LogQL query language similar to PromQL

### Why Uptime Kuma?
- Simple HTTP/TCP/Ping monitoring
- Optional public status pages (unused here — status.viktorbarzin.me is gatus on mx2, ADR-0020)
- Lightweight compared to full APM solutions
- Complements Prometheus for black-box monitoring

### Why alert inhibition?
- Prevents alert fatigue during cascading failures
- Root cause focus (fix the node, not 50 pods)
- Reduces on-call noise

### Why exclude completed CronJob pods?
- CronJobs naturally transition to Completed state
- "Pod not ready" is expected and not actionable
- Prevents false positive alerts

### Why hold database majors?
- Version upgrades require migration planning
- Breaking schema changes need coordination
- Manual upgrade testing prevents production issues

## Troubleshooting

### Alert is firing but I don't see the issue

Check inhibition rules in Alertmanager. The alert may be suppressed due to a higher-level failure (e.g., node down suppressing pod alerts).

### Grafana dashboards show no data

1. Check Prometheus targets: `kubectl port-forward -n monitoring svc/prometheus 9090:9090` → `http://localhost:9090/targets`
2. Verify ServiceMonitor is created: `kubectl get servicemonitor -A`
3. Check Prometheus logs for scrape errors: `kubectl logs -n monitoring deployment/prometheus`

### Loki logs not appearing

1. Verify pod logs are going to stdout/stderr (not files)
2. Check Loki is scraping pod logs: `kubectl logs -n monitoring deployment/loki`
3. Ensure Grafana data source is configured correctly

### Backup alert firing but backup exists

1. Check backup timestamp in Prometheus: `backup_last_success_timestamp_seconds{job="my-backup"}`
2. Verify backup job completed successfully: `kubectl logs -n backups cronjob/my-backup`
3. Ensure backup job updates the Prometheus metric via pushgateway or ServiceMonitor

### GPU metrics not showing

1. Verify dcgm-exporter is running: `kubectl get pods -n nvidia -l app=nvidia-dcgm-exporter`
2. Check GPU node has NVIDIA drivers installed
3. Verify dcgm-exporter has access to GPU: `kubectl logs -n nvidia ds/nvidia-dcgm-exporter`

### Uptime Kuma monitor shows down but service is healthy

1. Check network policies aren't blocking Uptime Kuma's pod
2. Verify service endpoint is reachable from Uptime Kuma namespace
3. Check Uptime Kuma logs: `kubectl logs -n monitoring deployment/uptime-kuma`

## Related

- [Secrets Management](./secrets.md) - OIDC authentication for Grafana via Authentik
- [Backup & DR](./backup-dr.md) - Backup monitoring alerts
- [Platform Stack](../../stacks/platform/README.md) - Monitoring stack deployment
- [Vault Architecture](./vault.md) - No direct dependency but related to cluster observability
