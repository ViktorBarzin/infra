# Network security monitoring

As-built record of the network IDS pipeline. Plan and decisions:
`docs/plans/2026-11-10-network-ids.md` (approved 2026-11-10). Operations:
`docs/runbooks/network-ids.md`. Suricata on the firewall: `docs/runbooks/opnsense.md`.

## Status

| Phase | What | State |
|---|---|---|
| 0 | Suricata tuning on OPNsense (VLAN 10 and 20 only, own-traffic signatures off) | live 2026-11-10 |
| 0b | Suricata capture fix: 32 MB capture buffer, stream bypass after 1 MB, 13 ET Open categories off (63,816 to 43,082 active rules), `SuricataCaptureDrops` alert | live 2026-11-11 |
| 1 | `netsec` database, its own Vector, NetFlow into ClickHouse, `homelab netsec sql` | live 2026-11-10 |
| 2 | Suricata alert, dns, tls and http events into `netsec.eve` | live 2026-11-10 |
| 3 | Suricata alerts into CrowdSec decisions, outbound C2 blocks, `netsec-alerts`, camera VLAN alert | live 2026-11-10, bans enforced since 2026-11-11 |
| 4 | Server sshd journals into CrowdSec, pod DNS queries into `netsec.dns_queries` | live 2026-11-10, bans enforced since 2026-11-11 |
| 4b | Tetragon process starts and outbound connects into `netsec.tetragon`, watch-only | live 2026-11-10 |
| 5 | Squid decryption for machines in alias `opted_in`, JSON log into `netsec.proxy` | live 2026-11-10 to 2026-12-15, nobody opted in; removed |
| 7 | Every table kept 365 days; Suricata `ssh` events into `netsec.eve`; mail-port connections with the real client address into `netsec.haproxy` | live 2026-11-11 |
| 8 | London: the Flint's DPI (netifyd connections with app, SNI and JA4; per-app bytes) and dnsmasq lookups into `netsec.london_*` | live 2026-12-04 |

## Phase 1: store and shipper

```mermaid
flowchart TD
  OPN["OPNsense NetFlow v9<br/>lan + opt1"] -->|UDP NodePort 32055| GF["goflow2<br/>monitoring ns"]
  GF -->|FIFO /run/goflow2/flows| SC["Vector sidecar<br/>same pod"]
  SC -->|vector protocol :6000| VEC["netsec-vector<br/>netsec ns"]
  VEC -->|HTTP, netsec_writer| CH[("ClickHouse netsec<br/>claude-sessions server")]
  CH -->|HTTPS, netsec_reader| SQL["homelab netsec sql"]
```

**Store.** Database `netsec` on the claude-sessions ClickHouse
(`stacks/claude-sessions`, encrypted SAS PVC). Schema in
`stacks/claude-sessions/files/schema.sql`, after the `claude` tables.

| Table | Rows | Kept | Fed by |
|---|---|---|---|
| `flows` | one NetFlow record | 365 days | goflow2 (phase 1) |
| `eve` | one Suricata EVE event (alert, dns, tls, http, ssh); typed columns plus the whole event in `payload` | 365 days | OPNsense (phase 2, ssh phase 7) |
| `dns_queries` | one pod DNS lookup | 365 days | node-local-dns `log`, via Alloy OTLP (phase 4) |
| `tetragon` | one process start or outbound connect | 365 days | phase 4b |
| `haproxy` | one connection to a mail port (25, 465, 587, 993) through HAProxy on OPNsense | 365 days | phase 7 |
| `technitium` | one Sofia DNS lookup with blocked or not: Technitium's (VLAN 10 and 20, pods via CoreDNS, names AdGuard Home forwards) and, as `instance = 'agh'`, AdGuard Home's on the Flint (the home LAN, since 2026-12-26), whose `reason` column holds AGH's filtering reason and rule | 365 days | Loop task `netsec-technitium` (in the `netsec-agh` pod) from Postgres `technitium.dns_logs` (phase 7); Deployment `netsec-agh` from AGH's in-memory query log |
| `*_hourly` (10 tables, plus 3 `london_*_hourly`) | one row per hour and key: `flows_hourly`, `eve_{alert,dns,tls,http,ssh}_hourly`, `haproxy_hourly`, `dns_queries_hourly`, `tetragon_hourly`, `technitium_hourly` | forever | materialized views on the raw tables (phase 7) |

Addresses are `IPv6` columns; IPv4 is stored mapped (`::ffff:10.0.20.101`).
Tables are partitioned by day, so TTL drops whole parts.

**Retention and size.** Viktor set every table to 365 days on 2026-11-11, replacing
the plan's 14 and 30 days. Measured that day from `system.parts`: `eve` about
112 MB a day compressed, `flows` 46, `tetragon` 32, `dns_queries` 11, so about
200 MB a day and about 75 GB for a year at that traffic. The PVC starts at
20 Gi and pvc-autoresizer grows it by 50% when under 10% is free, up to its
200 Gi `storage_limit` (`stacks/claude-sessions/main.tf`); the SAS thin pool
had 470 GB free. TTLs were changed live with `ALTER TABLE ... MODIFY TTL`
and copied into `schema.sql`.

**`eve` parts stay Compact below 128 MiB.** A Wide part stores each JSON path
of `payload` in files of its own, about 2,000 files for EVE's ~120 paths,
while a Compact part has 6-9. With ClickHouse's default
`min_bytes_for_wide_part` of 10 MiB every merge of the day's newest parts
wrote a new Wide part, and `eve` made most of the files this ClickHouse
created. `eve` has `min_bytes_for_wide_part = 134217728` (128 MiB
uncompressed, about 3 hours of EVE), so only the day's large parts are Wide.
A merge that takes in a Wide part writes a Wide part whatever its size
(26.11, tested), so a day that already holds Wide parts keeps writing them;
a new day's partition starts Compact.
Reading one path from a Compact part takes more small reads, which matters
only for scans over many days; the `*_hourly` rollups answer those.

**Rollups, kept forever.** Viktor wants traffic patterns available
indefinitely (2026-11-11). Full rows stay 365 days; ten `*_hourly`
SummingMergeTree tables with no TTL keep the counts per hour and key (pairs
and service port with flows, bytes and packets; alert signatures; DNS names
per client; SNI, JA4 and TLS version; HTTP host and user agent; SSH software
versions; mail clients; pod DNS; Tetragon binaries and destinations). Built
from that day's data they come to about 3.5 GB a year, 2.6 GB of it
`flows_hourly`, because every scanner is a new pair. A materialized view on
each raw table fills its rollup on insert; the views count rows from
2026-11-11 12:05 UTC (`flows` by arrival time `received` from 12:13, because
NetFlow records arrive up to about 5 minutes after their `ts`), and older rows
were backfilled once with the same SELECT, so nothing is counted twice.
Checked after the backfill: every rollup's counters equal the raw table's.
Rollups are partitioned by day (`toYYYYMMDD(hour)`), like the raw tables.
Until 2026-12-10 they were partitioned by month, and ClickHouse merged each
new part into the month's main part, so it rewrote the whole month about once
a minute (`tetragon_hourly`: about 10 GB a day written for a 5 MB month).
Every view needs `DEFINER = default SQL SECURITY DEFINER`: `netsec_writer`
holds INSERT only, and a view running with its rights makes each raw insert
fail after the raw rows are written. That ran for 21 minutes on 2026-11-11
(11:27-11:48 UTC): the raw tables kept every row, but Vector logged about
159,000 events as dropped. Test a new or changed view with an insert as
`netsec_writer` on scratch tables, then watch `netsec-vector` for errors
right after creating it. Backed up nightly with the `claude` database (below).

**Users.** `netsec_writer` (INSERT on `netsec.*`, quota 4 GB written and
20,000 inserts per hour, about ten times the measured rate) and
`netsec_reader` (SELECT on `netsec.*`, the claude-sessions reader profile:
read-only, 120 s, 2 GB, 100,000 rows). Passwords in Vault
`secret/claude-sessions` (`netsec_writer_password`, `netsec_reader_password`).
The reader credential is on the devvm at `/etc/netsec/reader.env`,
`root:sudo 0640`; Viktor is the only member of `sudo`.

**Backup: every table.** The `claude-sessions` snapshot (`snapshot.sh`, CronJob
`clickhouse-backup`, started by the host's nightly chain at about 00:01 UTC)
saves every `netsec` table, raw tables included, with `claude` and `langfuse`,
to `/srv/nfs/claude-sessions-backup/snap-*`, which reaches the sda mirror and
Synology like the claude backups. From 2026-11-11 to 2026-12-26 the backup
held only the `*_hourly` rollups: Viktor left the raw tables out because at
their steady state (about 75 GB, the 365-day TTL full) they would not fit the
Synology, which then ran 91-98% full. ADR-0062 made `netsec.technitium` the
only DNS history older than 14 days, and ADR-0063 put the raw tables back.
Each snapshot hard-links the parts the night before already holds, so a night
adds only new parts and parts that merges rewrote, and the share holds one copy
of each part kept in the last 35 days. The raw tables were 9.4 GiB on
2026-12-26, 46 days after the first row, and grow toward the 75 GB until the
TTL starts to drop rows. Browsing data is on NFS and the Synology, which plan
decision 7 had ruled out. Restore: `docs/runbooks/restore-claude-sessions.md`,
"Restore langfuse and netsec". Losing the PVC loses only what was written after
the last backup.

**Not in Grafana.** Every Authentik user is a Grafana Viewer, and OSS Grafana
cannot restrict a datasource, so netsec has no Grafana datasource (plan
decision 8).

**Shipper.** `stacks/netsec`: Vector 0.61.0 (`deploy/netsec-vector`), config
and unit tests in `stacks/netsec/files/vector.yaml`. Sources:

- `opnsense`: TCP 5140 on LoadBalancer `10.0.20.211`
  (`svc/netsec-opnsense`, externalTrafficPolicy Local, source ranges
  `10.0.20.1/32` and `10.0.10.1/32`). Fed by syslog-ng on OPNsense (phase 2).
- `shippers`: the vector protocol on `svc/netsec-vector:6000`, for in-cluster
  Vectors. Each sets `netsec_kind`; `flow` routes to `netsec.flows`.

Sinks are memory-buffered (a disk buffer stalled on 0.61.0 in rybbit,
2026-11-09) and flush once every 5 minutes (`batch.timeout_secs: 300`; Viktor
accepted the delay on 2026-12-29). Each flush is one part in a raw table and
one in each rollup, and ClickHouse merges small parts again soon after, so the
flush interval sets most of the PVC's writes: at 10 s it wrote 75-95 GB a day
for under 1 GB inserted, and at 60 s it still created about 15,000 files an
hour on the R730's SAS disk. `max_events` and `max_bytes` sit above the 99th
percentile of 5 minutes of each sink, so batches are cut by time and only a
burst is cut by size. Rows therefore reach ClickHouse up to 5 minutes late,
and a Vector crash loses up to 5 minutes held in memory; a normal shutdown
flushes first. `netsec-alerts` looks back 25 minutes to cover the delay, and
the `Netsec*Stale` alerts look back 30 minutes or more and wait 10 minutes
(`for`), since after a Prometheus restart the 5-minute flushes and 2-minute
scrapes leave a sink's counter flat for up to about 7 minutes. Each sink sends at most 2
requests at a time (`request.concurrency: 2`): with adaptive concurrency a
refused sink kept 6-10 batches in retry, and on 2026-12-16, with the
`netsec_writer` quota used up by a DNS flood, that took the pod past its
512Mi limit. The limit is 1Gi; full buffers plus two requests per sink fit
in about half of it. A NetworkPolicy admits only OPNsense on 5140, the goflow2 pod on
6000 and the monitoring namespace on 9598 (metrics).

**goflow2.** `stacks/monitoring/modules/monitoring/goflow2.tf`. goflow2 writes
JSON lines into a FIFO on a memory emptyDir; a Vector sidecar runs
`cat` on it (exec source, respawned) and forwards to `netsec-vector`. A FIFO
needs no rotation at ~100 flows/s. If the sidecar stops, goflow2's writes
fail and those flows are lost, but goflow2 keeps running; the sidecar drops
rather than blocks when its buffer is full. Its pod logs stay out of Loki
(`alloy.yaml`), because a dead sidecar would make goflow2 log one error per
flow.

**One decode worker.** goflow2's file transport writes each record and its
newline as two writes. With its default two workers they interleaved and
about 0.4% of lines held two records, which the netsec Vector rejected. It
runs with `-listen netflow://:2055?workers=1`.

**Byte counts.** OPNsense's ng_netflow exports IN_BYTES/IN_PKTS and also
OUT_BYTES/OUT_PKTS set to 0. goflow2 v2.2.7 decodes both pairs into
`bytes`/`packets`, the zeros come last, and every record read 0 bytes. A
goflow2 mapping copies fields 1 and 2 into extra fields `in_bytes` and
`in_packets`, which the netsec Vector stores as `bytes` and `packets`.

**Exporter address.** goflow2 is reached through NodePort 32055 with
externalTrafficPolicy Cluster, so `flows.exporter` is the node that forwarded
the packet (10.0.20.100), not OPNsense.

**Measured 2026-11-10** (15:45-15:59 UTC, after the fixes): about 203,000
flow rows an hour, every one with a byte count; about 10 bytes a row
compressed (92 uncompressed), so roughly 50 MB a day and 0.7 GB for the 14
days kept. Memory: netsec-vector 54 MiB, goflow2 18 MiB, its sidecar 38 MiB;
the ClickHouse pod 295 MiB.

**Alerts** (lane `security`, `alert_rules/application-health.yaml`):
`NetsecVectorDown`, `NetsecSinkErrors`, `NetsecFlowsStale` (no row written to
`flows` for 30 minutes), `NetsecEveStale` (the same for `eve`),
`NetsecHaproxyStale` (no mail connection row for an hour),
`NetsecTechnitiumStale` (no new Technitium row copied for 30 minutes),
`NetsecAghStale` (no new AdGuard Home row for 20 minutes while AGH is on, or
no finished `netsec-agh` run for 15), `NetsecAghEntriesLost` (AGH's ring dropped
lookups before they were read; info).

## Phase 2: Suricata metadata

```mermaid
flowchart TD
  SUR["Suricata 8, pcap IDS<br/>vtnet1 + vtnet2"] -->|conf.d/netsec-outputs.yaml| META["/var/log/suricata/eve-meta.json<br/>alert, dns responses, tls, http, ssh"]
  META -->|syslog-ng file tail<br/>netsec-eve.conf| TCP["TCP 10.0.20.211:5140"]
  TCP --> VEC["netsec-vector<br/>source opnsense, remap eve"]
  VEC --> CH[("netsec.eve")]
```

All in `playbooks/tasks/opnsense/netsec_eve.yml` (tag `netsec_eve`), files in
`playbooks/files/opnsense/`:

- `suricata-netsec-outputs.yaml`, installed as
  `/usr/local/etc/suricata/conf.d/netsec-outputs.yaml`. OPNsense's template
  includes `conf.d/*.yaml`, and Suricata replaces a list key an include
  repeats: an include holding only the new output removed eve.json and the
  syslog EVE stream (tested on a scratch copy, 2026-11-10). So the file
  restates the four stock outputs exactly as rendered (diffed against
  `suricata --dump-config`: identical) and adds `eve-meta.json` with
  `community-id` on. The playbook installs it only while the template's
  outputs section has the recorded sha256 and `LogPayload`, `syslog`, `eveLog`
  http/tls are off and `syslog_eve` on; afterwards it asserts that
  `--dump-config` shows all five outputs.
- `eve-meta.json` holds no `anomaly` (Suricata allows one anomaly logger, eve.json
  has it; a second stopped Suricata from starting) and DNS responses only (they
  carry the query).
- `newsyslog-netsec-eve`: 100 MB per file, three kept, SIGHUP to Suricata.
- `syslog-ng-netsec-eve.conf`: its own `file()` source (`flags(no-parse)`, so a
  line is sent unchanged with `template("${MSG}\n")`) and TCP destination, no
  flow-control, fifo of 100,000 lines. When Vector is down the oldest lines are
  dropped and the Alloy and CrowdSec paths never wait. Reading the file avoids
  the 8 KB limit of `syslog(3)`. The playbook syntax-checks the whole syslog-ng
  config after copying and removes the file again if it fails.

Traffic between VLAN 10 and VLAN 20 crosses both inspected interfaces, so it
is logged twice with the same `community_id` (DNS from the devvm to Technitium,
for example). Collapse with `LIMIT 1 BY community_id, event_type` (runbook).

The Device registry's port checks (`wifi` pod, every 6 h, 12 TCP ports per
device seen in the last hour) cross VLAN 20 to the Sofia LAN, so connects from
the `wifi` pod to `192.168.1.0/24` on those ports are expected. They run one
connect at a time so Suricata does not read them as a sweep, and CrowdSec
drops private sources, so an alert on them never becomes a ban.

## Phase 3: alerts into bans

```mermaid
flowchart TD
  EVE["/var/log/suricata/eve.json<br/>alerts only"] --> AG["CrowdSec agent on OPNsense<br/>bans enforced"]
  AG -->|opnsense-edge, 10.0.20.210:8080| LAPI["CrowdSec LAPI<br/>trusted-infra allowlist"]
  LAPI -->|type ban| BOUNCERS["Traefik plugin, node nftables"]
  LAPI -->|type ban| BANMIRROR["crowdsec-ban-mirror<br/>10.0.20.216:41412"]
  BANMIRROR -->|every 60 s| FLINT["Sofia Flint ipsets<br/>dropped in: WAN, HE tunnel"]
  LAPI -->|type c2-block| MIRROR["crowdsec-c2-mirror<br/>10.0.20.212:41412"]
  MIRROR -->|every 60 s| C2SET["Sofia Flint ipsets sofia_c2<br/>reject all forwarded traffic to them"]
  LAPI -->|c2-block only, grouped 10 min| SLACK["Slack #alerts"]
  CH[("netsec.eve")] --> JOB["netsec-alerts container<br/>in netsec-agh, every 15 min"] -->|lane=security| AM["Alertmanager"] --> SLACK
```

- **Agent** (`playbooks/tasks/opnsense/crowdsec.yml`, files in
  `playbooks/files/opnsense/crowdsec/`): the os-crowdsec agent registered as
  machine `opnsense-edge` reads the filter, GUI and audit logs plus Suricata's
  stock `eve.json` (`acquis.d/suricata.yaml`, collection
  `crowdsecurity/suricata`). `simulation.yaml` sets `simulation: false` since
  2026-11-11, so decisions go to the bouncers; the playbook asserts it after
  every run. No scenario bans on UDP.
- **Allowlist**: the LAPI's `trusted-infra` list (`stacks/crowdsec`
  `lapi_allowlist`, kept by the `crowdsec-reconciler` Deployment) holds our
  address space plus what we depend on: the HE tunnel server, upstream
  resolvers, Cloudflare and GitHub's own ranges. `lapi_allowlist_dns` adds our
  sites with a dynamic public IPv4: the CronJob (every 5 minutes) resolves
  each name, allowlists the current address and deletes any decision on it.
  Each run execs into a Ready LAPI pod and retries for up to 3 minutes inside
  its 240 s deadline: while a LAPI replica starts it re-adds the shared cscli
  machine, and cscli calls in that window fail with "incorrect Username or
  Password" (infra#331). A fault that outlasts the retries fails the job.
  Valchedrym (`valchedrym.ddns.net`) needs it because its router forwards WAN
  :443 to Sofia's xray REALITY, a second VPN entrypoint, with masquerade, so
  scans of Valchedrym reach Suricata with Valchedrym as the source
  ([vpn.md](vpn.md#valchedrym-as-a-second-reality-entrypoint)).
- **C2 blocks**: the local parser `viktor/abusech-c2` re-labels abuse.ch alerts
  (Feodo Tracker, SSL Blacklist) so the alert's source is the C2 address, never
  our host, and the hub's Suricata scenarios skip them. Scenario
  `viktor/abusech-c2-destination` triggers on one hit; the LAPI profile
  `c2_destination_block` turns it into a 24h decision of type `c2-block`. Only
  `crowdsec-c2-mirror` (crowdsecurity/blocklist-mirror, `blocklist_mirrors.tf`) serves
  that type; every other bouncer and `ipv6-ban-widen.sh` take type `ban` only,
  so a C2 on a shared cloud address is never banned inbound. The Sofia Flint
  pulls the list every 60 s into the ipsets `sofia_c2` and `sofia_c2_6` and
  rejects, logged, every forwarded connection to them, from the household and
  the VLANs alike (since 2026-12-15; before, OPNsense's URL-table alias
  `crowdsec_c2` blocked it on `lan` and `opt1` only). The mirror is CrowdSec's
  own and needs no code.
- **Bans at the perimeter** (since 2026-12-15, ADR-0048): a second mirror,
  `crowdsec-ban-mirror`, serves type `ban` from origins `crowdsec`, `CAPI` and
  `cscli` to the Sofia Flint only. The Flint loads it every 60 s into the
  ipsets `sofia_ban4` and `sofia_ban6` and drops them in its raw table, on WAN
  and the HE tunnel. OPNsense's os-crowdsec bouncer, which did this from
  2026-11-10, is off. The Flint also rejects every forwarded connection to Feodo
  Tracker's recommended list, which it fetches hourly (`networking.md`, "IPv6
  on the perimeter firewall").
- **Slack**: only the `c2_destination_block` profile notifies, through the
  LAPI's `slack_alerts` plugin (`group_wait: 10m`, one message per 10 minutes).
  The ban profiles send nothing since 2026-11-11: bans are enforced silently and
  reviewed with `cscli alerts list` and `cscli decisions list` on the LAPI.
- **`netsec-alerts`** (`stacks/netsec`, `files/alerts.sql`, test
  `files/alerts_test.sh`): every 15 minutes, looking back 25 minutes (a loop in the `alerts` container
  of Deployment `netsec-agh` since 2026-12-27, a CronJob before; heartbeat
  `netsec_alerts_last_success_timestamp`, alert `NetsecAlertsStale` after
  45 minutes without a successful run), malware and C2 alerts that involve one
  of our hosts (abuse.ch, `ET MALWARE`, `ET TROJAN`, `ET MOBILE_MALWARE`,
  `ET CNC`, outbound `ET COMPROMISED`) go to Alertmanager as
  `NetsecHomeHostMalware` with `lane=security`. Excluded: a k8s node to
  www.cloudflare.com:443. That is xray REALITY's fallback, which passes every
  unauthenticated connection, a scanner's malware handshakes included,
  verbatim to its `dest`. CrowdSec drops private sources,
  so this is the path that reports an infected host. ClickHouse user
  `netsec_alerts` reads `netsec.eve` only.
- **Camera VLAN**: Loki rule `CameraVlanBlockedTraffic` fires on any
  default-deny block of traffic the VLAN 30 camera starts. Its late RTSP and
  HTTP replies to Frigate and ha-sofia are excluded.
- **Alerts**: `CrowdSecOpnsenseAgentSilent`, `CrowdSecC2MirrorNotPulling`,
  `CrowdSecBanMirrorNotPulling`, `FlintSofiaBanListStale`,
  `FlintSofiaC2ListStale` and `FlintSofiaFeodoListStale` (lane `security`).

## Phase 4: server logs and pod DNS

```mermaid
flowchart TD
  J["sshd journals in Loki<br/>pve, devvm"] --> CJ["crowdsec-journals<br/>one agent, bans enforced"]
  CJ --> LAPI["CrowdSec LAPI"]
  P["pod DNS query"] --> NL["node-local-dns<br/>log, .:53 block only"]
  NL --> AL["Alloy on the node<br/>netsec-dns lines"]
  AL -->|OTLP/HTTP :4318| V["netsec Vector"]
  V --> CH[("netsec.dns_queries")]
```

- **Server journals**: nothing runs on the servers. The sshd journals that
  Proxmox and the devvm ship to Loki are read by one CrowdSec agent Deployment, `crowdsec-journals`
  (`stacks/crowdsec/modules/crowdsec/journals.tf`), registered with the LAPI as
  machine `journals` by the `crowdsec-reconciler` Deployment (password: Vault
  `secret/platform` `crowdsec_journals_agent_password`). It is kept apart from
  the pod-log agent (`crowdsec-agent-logs`) because a Loki outage crashes it. The journal lines in Loki are bare messages, so each LogQL query
  rebuilds `<time> <host> sshd[1]: <message>` with `line_format`, and the stock
  `crowdsecurity/sshd` and `crowdsecurity/linux` parsers apply unchanged.
  Bans are enforced since 2026-11-11 (`simulation: false` in `journals.tf`). Sources: `{job="sshd-pve"}`, `{job="sshd-devvm"}`,
  `{job="systemd-journal", host="rpi-sofia", unit="ssh.service"}`,
  `{job="node-journal", unit="ssh.service"}`. The Windows machine (VM 301) ships no logs and
  is not covered. Scraped by the `crowdsec-agent` job (`type=agent-journals`).
- **Pod DNS**: pods resolve through NodeLocal DNSCache (`stacks/nodelocal-dns`),
  which answers from its own cache and reaches CoreDNS with the node's address,
  so CoreDNS never sees the asking pod; the node-cache build has no `dnstap`
  plugin. Its `.:53` block (names outside the cluster) carries
  `log . "netsec-dns {remote} {type} {name} {rcode}"`. The `log` plugin runs
  before the cache, so cache hits are rows too. Alloy tails only the node-cache
  container a second time (`loki.process.netsec_dns`), sends the marked lines to
  `netsec-vector:4318` over OTLP/HTTP, and the main pod-log pipeline drops them
  from Loki. Vector parses them into `netsec.dns_queries` (pod IP, name, type,
  rcode; the log line has no answers), 30 days. The sink drops rather than
  blocks when full, so a slow ClickHouse never backs up Alloy.
- **Pod names**: `kube_pod_info` in Prometheus keeps pod IP history; the
  runbook has the lookup.
- **Measured 2026-11-10** (first 15 minutes): about 84,000 rows an hour from 52
  client IPs, about 6 bytes a row compressed, so roughly 13 MB a day and 0.4 GB
  at the 30-day TTL. The busiest names are tv app sources. node-local-dns pods
  stayed at 11-34 MiB; no DNS failures from a test pod during the rolling
  restart. The journals agent uses about 35 MiB.
- **Alert**: `NetsecDnsStale` (no `dns_queries` row for 30 minutes, lane
  `security`).

## Phase 4b: Tetragon

```mermaid
flowchart TD
  K["kernel, every node<br/>exec + tcp_connect"] --> T["tetragon agent<br/>export file, filtered"]
  T --> E["/run/tetragon-export/tetragon.log<br/>tmpfs on the node"]
  E --> AL["Alloy on the node"]
  AL -->|OTLP/HTTP :4318| V["netsec Vector"]
  V --> CH[("netsec.tetragon")]
```

- **What**: `stacks/tetragon`, the Cilium Tetragon chart 1.8.0 through
  Terraform, a DaemonSet with host network, `SYS_ADMIN` and related
  capabilities (the chart's defaults; the agent is not privileged, its
  `mount-bpf-fs` init container is). Kyverno admits it through the narrow
  PolicyException `kyverno/tetragon-agent` (`docs/architecture/security.md`). Watch-only: no policy
  carries a `Sigkill`, `Signal`, `Override` or `NotifyEnforcer` action.
- **Events exported** (`exportAllowList`/`exportDenyList` in `main.tf`):
  - `exec`: every process start, except in platform namespaces
    (`local.exec_quiet_namespaces`: kube-system, calico-system, monitoring,
    kyverno, the CSI drivers, netsec, tetragon and similar) and on the host
    itself. Kubernetes probe execs are dropped (`health_check`).
  - `connect`: `tcp_connect` from any process, pods and host alike, to an
    address outside 10/8, 172.16/12, 192.168/16, 100.64/10, link-local, ULA
    and our HE prefixes (TracingPolicy `netsec-external-connect`). The kprobe
    sees the socket in the pod's own network namespace, so the destination is
    the real one; Calico NATs the source later. TCP only: UDP and QUIC are not
    covered.
- **Field and secret hygiene**: pod labels and annotations are excluded from
  the export; arguments matching `--password`, `--token`, `--secret` and
  similar are redacted by Tetragon before export.
- **Path**: the export file is on a tmpfs, `/run/tetragon-export/tetragon.log`
  on each node (`exportDirectory`; 20 MB, 1 backup, so at most 40 MB of RAM,
  charged to the agent container). Alloy mounts the same hostPath and tails
  the live file (`loki.source.file.netsec_tetragon_export`, not the rotated
  ones, which would be read again from the start) and sends it to
  `netsec-vector:4318`; it never goes to Loki. Until 2026-12-10 the file was on
  the node root disk and the chart's `export-stdout` sidecar printed it into
  the pod log as well, ~22 GB/day of node disk writes for the two copies.
  Events Alloy has not sent yet are lost on a node reboot or crash. Vector (`tetragon` transform) writes
  `netsec.tetragon` (ts, node, event_type, namespace, pod, container, binary,
  arguments, parent_binary, dst_ip, dst_port, payload), 30 days. The sink drops
  rather than blocks when full.
- **Rollout**: `local.nodes` in `main.tf`; empty means every node. Started on
  k8s-node1, widened to all six nodes the same evening.
- **Measured 2026-11-10** on k8s-node1 over 18 minutes: agent working set
  162 MiB steady, 275 MiB peak at start, 13m CPU; export sidecar under 1 MiB;
  operator 12-20 MiB. About 66 exec events a minute on that node, most of them
  exec probes and sidecar loops in `vault`, `dbaas` (`pg_isready`) and
  `frigate`; connects to the internet are rare (a few an hour). Vector writes
  about 0.9 KB/s of rows from that node before compression.
- **All six nodes, steady state (2026-11-10 19:32-19:42 UTC, after the
  start-up burst of events for already running processes)**: about 87,500
  events an hour, roughly 2.1 million a day (exec 53,000/h, connect 34,700/h),
  about 27 KB/s of rows into ClickHouse before compression. Busiest exec
  sources are probe and sidecar loops (vault, `pg_isready`, frigate); most
  connects are the tv Edge (Python, to 443 and stream ports) and tuya-bridge.
  Agent working set 138-221 MiB per node, under the 320 MiB request.
  k8s-master shows nothing, as it runs only platform pods. qBittorrent's
  traffic is mostly UDP, which `tcp_connect` does not see. The netsec writer
  quota (4 GB and 20,000 inserts an hour) has ample room.
- **Alerts**: `NetsecTetragonStale` (no row for 30 minutes) and
  `TetragonNotReady` (DaemonSet short of ready pods for 15 minutes), lane
  `security`. Process-event alert rules follow a one-week baseline (plan, open
  question 3).

## Phase 5: decryption for opted-in machines (removed)

From 2026-11-10 to 2026-12-15, Squid on OPNsense decrypted HTTP and HTTPS
for the machines in the host alias `opted_in`: pf redirected their TCP 80
and 443 to Squid's loopback ports, and two reject rules kept them off QUIC.
The alias stayed empty the whole time, so nothing was ever decrypted
outside one test from a network namespace. Squid, the plugin, the 8
redirects, the alias, the QUIC rules, the interception CAs and the log
shipping were removed on 2026-12-15 (`playbooks/tasks/opnsense/squid.yml`
keeps them absent). The `netsec.proxy` table and its hourly rollup, which
never held a row, their Vector route and `homelab netsec`'s `proxy` entry
were removed the same day.

## Phase 7: internet-facing coverage

Everything a client on the internet can reach gets a row with that client's
address. Port forwards (`playbooks/files/opnsense/nat_port_forwards.yml`) land
on VLAN 20, where Suricata and NetFlow see the original source, with one
exception: the mail ports 25, 465, 587 and 993 are forwarded to OPNsense's own
VLAN 20 address, where HAProxy passes them to the mailserver pods with PROXY
v2. Suricata and NetFlow see only the HAProxy-to-node leg, with 10.0.20.1 as
the source.

```mermaid
flowchart TD
  NET["internet client"] -->|WAN :25 :465 :587 :993| HAP["HAProxy on OPNsense<br/>log-format JSON"]
  HAP -->|PROXY v2| MAIL["mailserver pods"]
  HAP -->|syslog| SNG["syslog-ng<br/>netsec-haproxy.conf"]
  SNG -->|TCP 10.0.20.211:5140| VEC["netsec-vector<br/>route haproxy"]
  VEC --> CH[("netsec.haproxy")]
```

- **HAProxy log**: the four mail frontends in `playbooks/files/opnsense/haproxy.yml`
  carry a `log-format` with HAProxy's `json` encoding: marker `netsec_kind`,
  time in ms, client and frontend address and port, frontend, backend, server,
  connect and total time, bytes each way and the termination state. HAProxy 3.2
  writes a space after every colon, so the Vector route matches
  `{"netsec_kind": "haproxy"`. One line per connection, about 2,600 a day.
  The same lines still land in `/var/log/haproxy/`.
- **Shipper**: `syslog-ng-netsec-haproxy.conf`, installed by
  `playbooks/tasks/opnsense/haproxy.yml`, filters `program("haproxy")` lines
  that start with the marker from syslog-ng's `s_all` source and sends them to
  the netsec Vector without flow-control.
- **Suricata ssh**: `eve-meta.json` gains the `ssh` type, so every SSH session
  (Forgejo's 10.0.20.200:22 is open to the internet) records the client and
  server version strings in `payload.ssh`.
- **Technitium query log**: the home LAN (192.168.1.x, behind the home router) and
  hosts on VLAN 20 reach Technitium (10.0.20.201) without crossing OPNsense,
  so Suricata never sees their lookups. `netsec-technitium`, a Loop task
  in the `netsec-agh` pod (`stacks/netsec`, every 6 hours since 2026-12-27, every 15 minutes before;
  it copies 500,000 rows a round, up to 16 rounds, until it reaches the tail)
  has the ClickHouse server read new rows
  of Postgres `technitium.dns_logs` with `postgresql()` and insert them into
  `netsec.technitium`; a materialized view fills `technitium_hourly`.
  `technitium_pull.sql` copies `dlid > newest - 20000` and skips dlids already
  present, so a row that commits late, by fewer than 20,000 dlids, is caught
  and no row is copied twice. A row later than that is missed (one in the 90
  days to 2026-12-26; `docs/runbooks/network-ids.md`, "Rows the copy missed").
  The 90 days Postgres held (14,682,621 rows from 2026-08-13) were backfilled
  once as the admin on 2026-11-11, matching Postgres exactly; ClickHouse holds
  them in 213 MB against 8.1 GB in Postgres. Since ADR-0062 Postgres keeps 14
  days, for Technitium's Grafana dashboard and as the source a missed row can
  be filled from, so lookups older than that are only here. Viktor agreed to
  keep the home LAN's lookups for 365 days and the rollup forever
  (2026-11-11). Alert `NetsecTechnitiumStale`.
- **AdGuard Home query log** (since 2026-12-26): AdGuard Home (AGH) on the
  Sofia Flint answers the home LAN and forwards only `.lan`, `.me` and reverse
  names to Technitium, so Technitium's log lost the household. AGH keeps its
  query log in memory only (`querylog` `file_enabled: false`, a ring of
  `size_memory` entries, emptied when AGH restarts). Deployment `netsec-agh`
  (`stacks/netsec/files/agh_pull.py`, tests `agh_pull_test.py`) opens one SSH
  session to `root@192.168.1.1` every 5 minutes (every minute until
  2026-12-29: each run is one insert, so one part in `technitium` and one in
  `technitium_hourly`, about 120 parts an hour) with the key in Vault
  `secret/netsec#agh_flint_ssh_key`; the router's `authorized_keys` pins that
  key (comment `netsec-agh@k8s`) to `files/sofia_agh_querylog.sh`. That script
  prints whether AGH is on, then answers each request line on stdin (AGH
  query-string parameters, checked against `[0-9A-Za-z=:.&-]`) with one
  `/control/querylog` page from `/usr/bin/sofia-agh-querylog`, the router's own
  reader (`scripts/sofia-flint/sofia-agh-querylog.sh`, which makes and removes
  the GL session token AGH's `--glinet` mode wants). The collector asks for the entries newer than its newest
  stored row less 60 s, pads each page boundary by 30 s (AGH stamps an entry
  with its start time but cuts pages in the order lookups ended), and inserts
  the rows not already stored into `netsec.technitium` as `instance = 'agh'`
  (so they land up to 5 minutes late, like the Vector rows),
  `server = 'flint'`, `dlid = 0`, in Technitium's column vocabulary
  (`response` blocked, cached, recursive or rewritten; `rcode` and `qtype` as
  text). Every query on `technitium` and the `technitium_hourly` rollup covers
  the household with no change. A ClickHouse restart or a collector restart
  loses nothing while AGH's ring holds the missed minutes; a cluster outage
  longer than that is a gap, accepted. Alerts `NetsecAghStale`,
  `NetsecAghEntriesLost`.
- **Inbound coverage, checked 2026-11-11** (one hour of `flows`): 40,963 IPv4
  and 3,748 IPv6 flows from the internet into VLAN 20 with the client's own
  address, site-to-site WireGuard as its 10.3.x addresses, mail through
  `haproxy`. Tailscale clients appear as 10.0.20.1, because OPNsense rewrites
  their source on the way in. Alerts: `NetsecFlowsStale`, `NetsecEveStale`,
  `NetsecHaproxyStale`, `NetsecTechnitiumStale`, `NetsecAghStale`.
- **Not covered**: Suricata `anomaly` events stay in `eve.json` on OPNsense
  only, because Suricata allows one anomaly logger. Inbound IPv4 to ports
  without a forward is dropped by the ISP router before OPNsense. CrowdSec
  alerts and decisions stay in the LAPI database (`cscli`). Traffic that ends
  on OPNsense itself (WireGuard hub, the GUI) is on WAN, which Suricata does
  not inspect; firewall blocks are in Loki (`app="filterlog"`).

## Phase 8: London

London traffic leaves through its own ISP, so none of the Sofia tables see
it. The London Flint's DPI agent netifyd and its dnsmasq fill four tables of
their own. How the router side works, what it can and cannot see, and its
cost: `docs/architecture/london-site.md`, "DPI".

```mermaid
flowchart TD
  FL["London Flint<br/>london-netify: flows, apps, dns"] -->|HTTP POST over the tunnel<br/>10.0.20.211:5141, from 10.3.2.6| SRC["netsec-vector<br/>source london (http_server)"]
  SRC -->|path /london/flows| LF[("london_flows<br/>london_flow_ends")]
  SRC -->|path /london/apps| LA[("london_apps")]
  SRC -->|path /london/dns| LD[("london_dns")]
```

- **Source**: `london` is an `http_server` source on 5141; the path names the
  kind and each body line is one record. Port 5141 is on the same
  LoadBalancer as OPNsense's 5140 (`svc/netsec-opnsense`, ETP Local). The
  London tunnel has no masquerade, so posts arrive from the Flint's tunnel
  address 10.3.2.6; the source ranges and the NetworkPolicy admit it on 5141
  only.
- **Tables** (365 days): `london_flows`, one row per classified connection,
  keyed by the device's MAC; `london_flow_ends`, its totals, joined on
  `digest`; `london_apps`, bytes per device and app each 15 s; `london_dns`,
  one row per dnsmasq query, answer, cache hit or error line, with lines of
  one lookup sharing `serial`, `client_ip` and `client_port`. Rollups kept
  forever and backed up: `london_apps_hourly`, `london_flows_hourly` (per
  device, app and server name: SNI, else HTTP host, else the resolved name)
  and `london_dns_hourly`.
- **Sinks** block when full. The router's POST then times out, and the router
  drops that batch and logs the loss instead of queueing it.
- **Alert**: `NetsecLondonStale`, one of the three kinds writing no row for
  30 minutes while the tunnel is up.
- **Device names** (ADR-0059, `logs.resolve-at-query`): rows keep the MAC
  only. The dictionary `netsec.devices_by_mac` (`mac`, `device`, `owner`)
  reads the Device registry's `GET /api/registry/macs.tsv` (`stacks/wifi`)
  over HTTP every 4 to 6 minutes, and keeps its last good copy when a reload
  fails. It lists the MACs of Known devices that have a name or an owner, so a
  rename or a **Device merge** relabels old rows too. Its URL and bearer
  header come from the named collection `wifi_registry` in
  `stacks/claude-sessions/files/config.xml`, whose header value is read from
  the env var `WIFI_REGISTRY_AUTH`; the ExternalSecret `wifi-registry` fills
  it from Vault `secret/wifi` `registry_token_clickhouse`. The token is in
  neither the public repo nor the DDL. The `wifi` NetworkPolicy admits the
  `claude-sessions` namespace on port 3000. The DDL is in `schema.sql` and is
  applied by hand (`docs/runbooks/site-agent.md`, "ClickHouse dictionary").
  `netsec_reader` and `netsec_alerts` may call it:

  ```sql
  SELECT dictGet('netsec.devices_by_mac', 'device', mac) AS device,
         dictGet('netsec.devices_by_mac', 'owner', mac) AS owner,
         sum(upload + download) AS bytes
  FROM netsec.london_apps
  WHERE ts > now() - INTERVAL 1 DAY
  GROUP BY device, owner ORDER BY bytes DESC
  ```

  An unknown MAC gives empty strings. `london_dns` has no MAC column; its
  `client_ip` maps to a MAC through `london_apps`, which records both.

## Open questions

- Pod traffic reaches the firewall with the node's address (Calico NAT), so
  `flows` attributes it to a node. Phase 4 names the pod behind a DNS lookup;
  an IP reached without a lookup is named by phase 4b (`netsec.tetragon`, `connect` rows).
- The ClickHouse server is shared with the claude-sessions store (4 GiB
  limit). Measure after phase 2 and split if netsec load hurts it.
