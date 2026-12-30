# Network IDS runbook

Operating the network IDS pipeline. Design and as-built:
`docs/architecture/network-security-monitoring.md`. Suricata tuning on the
firewall: `docs/runbooks/opnsense.md`, "Suricata tuning".

## Query

```sh
homelab netsec schema                     # tables, retention, examples
homelab netsec sql "SELECT count(), max(ts) FROM netsec.flows WHERE ts > now() - INTERVAL 1 HOUR"
homelab netsec sql "SELECT event_type, count() FROM netsec.eve WHERE ts > now() - INTERVAL 30 MINUTE GROUP BY event_type"
```

Traffic between VLAN 10 and 20 is seen on both inspected interfaces and logged
twice with one `community_id`. Collapse the copies in any count:

```sql
SELECT dns_rrname, count() FROM (
  SELECT * FROM netsec.eve
  WHERE event_type = 'dns' AND ts > now() - INTERVAL 1 DAY
  LIMIT 1 BY community_id, event_type, dns_rrname
) GROUP BY dns_rrname ORDER BY count() DESC LIMIT 20
```

Viktor only (`/etc/netsec/reader.env`). Admin access for schema changes:

```sh
kubectl exec -n claude-sessions deploy/clickhouse -- sh -c 'clickhouse-client --password "$CLICKHOUSE_PASSWORD" --query "..."'
```

Schema changes are applied by hand as the default user and copied into
`stacks/claude-sessions/files/schema.sql` in the same commit (the same rule
as the `claude` tables).

## Is data flowing?

1. Rows: `homelab netsec sql "SELECT count(), max(ts), max(received) FROM netsec.flows WHERE received > now() - INTERVAL 10 MINUTE"`.
   About 100 flows a second is normal (2026-11-10).
2. Vector: `kubectl logs -n netsec deploy/netsec-vector`; sink errors show as
   ClickHouse HTTP status codes. `vector_component_errors_total{namespace="netsec"}`
   in Prometheus.
3. goflow2 sidecar: `kubectl logs -n monitoring deploy/goflow2 -c vector`.
   goflow2 itself: `kubectl logs -n monitoring deploy/goflow2 -c goflow2`
   (not in Loki, see the architecture doc).
4. NetFlow arriving at all: `homelab metrics query 'sum(rate(goflow2_flow_process_nf_flowset_records_total[10m]))'`.

After goflow2 restarts it decodes nothing until OPNsense resends its NetFlow
templates (`template error` in its log); on 2026-11-10 rows resumed within
about five minutes.

The sidecar's sink address needs the `http://` scheme. Without it Vector 0.61
starts, fails its healthcheck with `client error (Connect)` and delivers
nothing, although the TCP port answers.

## Is Suricata metadata flowing? (netsec.eve)

1. Test: `curl -s -A BlackSun http://example.com/ -o /dev/null` from the devvm, then
   `homelab netsec sql "SELECT ts, in_iface, signature FROM netsec.eve WHERE signature_id = 2008983 ORDER BY ts DESC LIMIT 1"`
   (`ET USER_AGENTS Suspicious User Agent (BlackSun)`; plain HTTP, so Suricata
   sees the header). The older `dig icanhazip.com` test used an `emerging-info`
   rule, and that category is off since 2026-11-11.
2. On OPNsense (root shell is csh, so `ssh root@10.0.10.1 sh -s <<EOF`):
   `ls -la /var/log/suricata/eve-meta.json` grows; `sockstat -4 -c | grep 5140`
   shows syslog-ng connected to 10.0.20.211.
3. Suricata running: `pgrep -fl suricata`; a refused config shows as `<Error>`
   in `/var/log/suricata/latest.log`.
4. After an OPNsense upgrade the `netsec_eve` area may refuse to install with
   "OPNsense's Suricata outputs changed": render the template's outputs again,
   restate them in `playbooks/files/opnsense/suricata-netsec-outputs.yaml`
   (keep `eve-meta.json` last), diff `suricata --dump-config` output for
   `outputs.0` to `outputs.3` before and after, then update the fingerprint in
   `netsec_eve.yml`.

## Alerts

| Alert | Meaning | First step |
|---|---|---|
| `NetsecVectorDown` | the netsec Vector pod is not scraped for 10 minutes | `kubectl get pods -n netsec`, then its logs |
| `NetsecSinkErrors` | a ClickHouse write failed | Vector logs; a 401/516 is the `netsec_writer` password (Vault `secret/claude-sessions` vs the pod's `netsec-secrets`), a quota error means a runaway source: find it with `SELECT toStartOfFiveMinutes(ts), count() FROM netsec.eve` (then by `src_ip`, `dest_ip`, `dns_rrname`) and the same on the other tables. While the quota is used up every sink is refused until the hour ends, and Vector holds what it can in memory |
| `NetsecFlowsStale` | no row written to `flows` for 30 minutes | the four checks above, in order |
| `NetsecEveStale` | no row written to `eve` for 30 minutes | "Is Suricata metadata flowing?" above |
| `NetsecHaproxyStale` | no mail connection written to `haproxy` for an hour | `ssh root@10.0.10.1 'tail -n 2 /var/log/haproxy/latest.log'` shows JSON lines; then `syslog-ng-ctl stats \| grep netsec_vector_haproxy` and the Vector logs |
| `NetsecTechnitiumStale` | the `netsec-technitium` Loop task in the `netsec-agh` pod (every 6 hours) copied no newer Technitium lookup for 13 hours; Postgres keeps one day, so fix it within about 11 hours | "Technitium query log" below |
| `NetsecAghStale` | Deployment `netsec-agh` stored no newer AdGuard Home lookup for 20 minutes while AGH is on, or finished no run for 15 | "AdGuard Home query log" below |
| `NetsecAghEntriesLost` | AdGuard Home's in-memory ring had already dropped lookups `netsec-agh` had not read | "AdGuard Home query log" below |
| `NetsecLondonStale` | no London flows, apps or DNS row written for 30 minutes while the tunnel is up | "London DPI" below |
| `SuricataCaptureDrops` | Suricata missed more than 1% of the packets it should inspect over an hour (blind spots, not dropped traffic) | `docs/runbooks/opnsense.md`, "Suricata tuning", capture section |
| `NetsecHomeHostMalware` | a malware or C2 alert involving one of our hosts (`alerts` container of `netsec-agh`) | "A home host hit a malware rule" below |
| `NetsecAlertsStale` | the `alerts` container of `netsec-agh` finished no run for 45 minutes | `kubectl -n netsec logs deploy/netsec-agh -c alerts`; the ClickHouse wait below; the `netsec_alerts` password in `netsec-secrets` |
| `CameraVlanBlockedTraffic` | the VLAN 30 camera started traffic the firewall blocked | "Camera VLAN blocked traffic" below |
| `CrowdSecOpnsenseAgentSilent` | OPNsense's agent sent nothing to LAPI for 15 minutes | `ssh root@10.0.10.1 'service crowdsec status'`, `/var/log/crowdsec/crowdsec.log` |
| `CrowdSecBanMirrorNotPulling` | the ban mirror for the Sofia Flint pulled nothing for 15 minutes | `kubectl logs -n crowdsec deploy/crowdsec-ban-mirror` |
| `FlintSofiaBanListStale` | the Flint has not loaded the ban list for 10 minutes | `ssh root@192.168.1.1 'logread -e sofia-bans; ipset list -t sofia_ban4'`; `docs/architecture/networking.md`, "IPv6 on the perimeter firewall" |
| `FlintSofiaC2ListStale` | the Flint has not loaded the CrowdSec C2 list for 10 minutes | `ssh root@192.168.1.1 'logread -e sofia-bans; ipset list -t sofia_c2'`; then `CrowdSecC2MirrorNotPulling` |
| `FlintSofiaFeodoListStale` | the Flint has not loaded Feodo Tracker's list for 3 hours | `ssh root@192.168.1.1 'logread -e sofia-bans; ipset list -t sofia_feodo'` |
| `CrowdSecC2MirrorNotPulling` | the C2 blocklist mirror pulled nothing for 15 minutes, so the Flint's C2 sets go stale | `kubectl logs -n crowdsec deploy/crowdsec-c2-mirror` |
| `SuricataCaptureMetricsMissing` | the cron `netsec-suricata-metrics` on OPNsense stopped writing Suricata's capture counters, so `SuricataCaptureDrops` cannot fire | `ssh root@10.0.10.1 /usr/local/bin/netsec-suricata-metrics`, then `cat /var/tmp/node_exporter/netsec_suricata.prom` |

## AdGuard Home query log

`netsec-agh` (`stacks/netsec/files/agh_pull.py`) logs one line every 5 minutes:
`enabled=1 pages=1 fetched=N inserted=M limit=L`.

```sh
kubectl -n netsec logs deploy/netsec-agh --tail=20
homelab netsec sql "SELECT max(ts), count() FROM netsec.technitium WHERE instance = 'agh' AND ts > now() - INTERVAL 1 HOUR"
ssh root@192.168.1.1 'uci get adguardhome.config.enabled; pgrep AdGuardHome'
```

- `Permission denied (publickey)`: the router lost the `netsec-agh@k8s` line
  in `/etc/dropbear/authorized_keys`; `homelab router apply sofia`
  (`scripts/sofia-flint/provision.sh`) pins it again. Its public half is Vault
  `secret/netsec#agh_flint_ssh_pub`; the line runs only
  `stacks/netsec/files/sofia_agh_querylog.sh` with `command="..."`,
  `no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty`.
- `enabled=0`: AGH is off on the Flint, so the household is not using it;
  the collector stores nothing and `NetsecAghStale` stays quiet.
- `empty answer from AGH`: `sofia-agh-querylog` failed on the router: AGH
  is not answering on `127.0.0.1:3000`, or the helper is missing (CI's router
  provision reinstalls it within the hour).
- `gap: the ring starts at ...`: AGH restarted, or its ring
  (`querylog.size_memory`, 5000 lookups, about an hour, in
  `scripts/sofia-flint/sofia-agh.yaml`) holds less than the minutes the
  collector missed. Raise `size_memory` there.
- Test the router side by hand (prints `enabled=1` and one page):
  `printf 'limit=2\n' | ssh root@192.168.1.1 "$(cat stacks/netsec/files/sofia_agh_querylog.sh)"`

## Technitium query log

`netsec.technitium` is copied from Postgres `technitium.dns_logs` by the
`netsec-technitium` task, a Loop (`docs/agents/loops.md`) in the `loop`
container of the `netsec-agh` pod, every 6 hours (`stacks/netsec/files/technitium_pull.{sh,sql}`; every 15 minutes until 2026-12-27). A run copies 500,000 rows a round and goes on while a round comes back full, up to 16 rounds (8 M rows), so a flood day like 2026-12-16 (6.6 M rows) is copied in one or two runs, inside the one day Postgres keeps.
It and `netsec-alerts` wait up to about 4 minutes for ClickHouse before they
fail, so a ClickHouse restart (one Recreate replica, about 2 minutes down)
does not fail the run.

```sh
kubectl -n netsec logs deploy/netsec-agh -c loop | grep 'LOOP_TASK=netsec-technitium '
kubectl -n netsec exec deploy/netsec-agh -c loop -- /bin/bash /scripts/technitium_pull.sh   # run it now
homelab netsec sql "SELECT max(ts), max(dlid) FROM netsec.technitium"
```

- A failed run with `password authentication failed`: the Vault static role
  `pg-technitium` rotated and ExternalSecret `netsec-technitium-pg` has not
  refreshed yet (15 minutes); it heals on its own.
- No new rows in Postgres either: Technitium's query logging stopped
  (`docs/architecture/dns.md`, "Query Logging").
- An empty `netsec.technitium` (lost volume): the job refuses to run. Restore
  `netsec` from the ClickHouse backup first (`docs/runbooks/restore-claude-sessions.md`):
  Postgres keeps only 14 days (ADR-0062), so it cannot give back anything
  older. Then backfill the rest once as the admin in 2,000,000-dlid chunks, not
  through the job, because a big copy as `netsec_writer` would use up the
  hourly quota Vector shares:

```sh
P=$(kubectl get pods -n claude-sessions -o name | grep clickhouse)
pull() { { kubectl get secret -n netsec netsec-technitium-pg -o jsonpath='{.data.password}' | base64 -d; echo
           cat stacks/netsec/files/technitium_pull.sql; } |
         kubectl exec -i -n claude-sessions $P -- bash -c "read -r pw; clickhouse-client --param_pw=\"\$pw\" --param_lo=$1 --param_hi=$2 --multiquery"; }
# lo from: homelab k8s db technitium -- "SELECT min(dlid) - 1 FROM dns_logs"
lo=<min-1>; while [ $lo -lt <max dlid> ]; do pull $lo $((lo + 2000000)); lo=$((lo + 2000000)); done
```

Each 2,000,000-dlid chunk took about 14 s on 2026-11-11. Do not kill a
running copy: the raw insert and the rollup drift apart, and both tables then
need a TRUNCATE and a fresh backfill.

### Rows the copy missed

Each run re-checks only the 20,000 dlids below the newest copied one. A row
that commits later than that is skipped for good. This happened to one row in
the 90 days to 2026-12-26: a tertiary row during the 2026-12-16 PTR flood,
when Postgres took 2.2M rows in an hour. Postgres keeps a row only for its
retention window (ADR-0062), so find and fill gaps inside that window.

List the Postgres rows that are not in ClickHouse, per day, one
2,000,000-dlid range at a time (3 to 50 s each on 2026-12-26). The last range
also lists the newest rows, which the next run copies. Use `P` and the `pull`
function from the block above, in the repository root:

```sh
missing() { { kubectl get secret -n netsec netsec-technitium-pg -o jsonpath='{.data.password}' | base64 -d; echo
              echo "SELECT toDate(timestamp) AS d, count(), min(dlid), max(dlid)
                    FROM postgresql('pg-cluster-rw.dbaas.svc.cluster.local:5432', 'technitium', 'dns_logs', 'technitium', {pw:String})
                    WHERE dlid > $1 AND dlid <= $2 AND timestamp < now() - INTERVAL 1 MINUTE
                      AND dlid NOT IN (SELECT dlid FROM netsec.technitium WHERE dlid > $1 AND dlid <= $2)
                    GROUP BY d ORDER BY d FORMAT TSV"; } |
            kubectl exec -i -n claude-sessions $P -- bash -c "read -r pw; clickhouse-client --param_pw=\"\$pw\" --multiquery"; }
lo=<min-1>; while [ $lo -lt <max dlid> ]; do missing $lo $((lo + 2000000)); lo=$((lo + 2000000)); done
# Each line is: day, rows missing, lowest and highest missing dlid. Fill each line's range:
pull <lowest-1> <highest>
```

`pull` skips the dlids already present, so running it again inserts nothing.
Then compare per-day counts. Leave out today, which the copy has not reached
yet, and the oldest day, which Postgres has partly deleted:

```sh
homelab k8s db technitium -- "SELECT (timestamp AT TIME ZONE 'UTC')::date, count(*) FROM dns_logs GROUP BY 1 ORDER BY 1"
homelab netsec sql "SELECT toDate(ts) d, count() FROM netsec.technitium WHERE instance != 'agh' AND ts >= '<oldest Postgres day>' GROUP BY d ORDER BY d"
```

## London DPI

The London Flint posts its netifyd connections, per-app bytes and dnsmasq
lookups to `netsec.london_*` (`docs/architecture/london-site.md`, "DPI").
Rows are keyed by MAC; device names live in the wifi app:
`homelab k8s db wifi -- "SELECT mac, name FROM device_names"`.

```sh
# Is it flowing? Each kind writes many rows a minute.
homelab netsec sql "SELECT 'flows', count(), max(ts) FROM netsec.london_flows WHERE ts > now() - INTERVAL 10 MINUTE UNION ALL SELECT 'apps', count(), max(ts) FROM netsec.london_apps WHERE ts > now() - INTERVAL 10 MINUTE UNION ALL SELECT 'dns', count(), max(ts) FROM netsec.london_dns WHERE ts > now() - INTERVAL 10 MINUTE"
# Which servers each device talked to today (SNI, else HTTP host, else resolved name)
homelab netsec sql "SELECT mac, server, sum(n) AS n FROM netsec.london_flows_hourly WHERE hour > now() - INTERVAL 1 DAY GROUP BY mac, server ORDER BY n DESC LIMIT 50"
# Bytes per device today
homelab netsec sql "SELECT mac, formatReadableSize(sum(download)) AS down, formatReadableSize(sum(upload)) AS up FROM netsec.london_apps_hourly WHERE hour > now() - INTERVAL 1 DAY GROUP BY mac ORDER BY sum(download) DESC"
# DNS lookups per device: an address gets the MAC netifyd saw on it
homelab netsec sql "WITH m AS (SELECT ip, any(mac) AS device FROM (SELECT ip, mac FROM netsec.london_apps WHERE ts > now() - INTERVAL 1 DAY UNION ALL SELECT ip, mac FROM netsec.london_flows WHERE ts > now() - INTERVAL 1 DAY) WHERE mac NOT IN ('', '00:00:00:00:00:00') GROUP BY ip) SELECT m.device AS device, d.name AS name, count() AS n FROM netsec.london_dns AS d LEFT JOIN m ON m.ip = d.client_ip WHERE d.kind = 'query' AND d.ts > now() - INTERVAL 1 DAY GROUP BY device, name ORDER BY n DESC LIMIT 50"
# Names AdGuard blocked
homelab netsec sql "SELECT name, count() AS n FROM netsec.london_dns WHERE kind IN ('reply', 'cached') AND answer IN ('0.0.0.0', '::') AND ts > now() - INTERVAL 1 DAY GROUP BY name ORDER BY n DESC LIMIT 50"
```

An address the DNS join leaves empty made lookups but no connection netifyd
classified in the window; `{job="london-neigh"}` in Loki maps it to a MAC.
Connections that come in from Sofia through the tunnel (MAC
`00:00:00:00:00:00`, `iface` `wgclient1`) are dropped on the router since
2026-12-05; rows before that date still hold them.

No rows (`NetsecLondonStale`):

1. On the router: `ssh root@10.3.2.6 'ubus call service list "{\"name\":\"london-netify\"}"'`
   shows three running instances, and `netstat -lnt | grep 178` shows netifyd
   listening on 1780 and 1781. If 1781 is missing, a firmware upgrade or the
   GL UI reset netifyd's config: run `scripts/london-flint/provision.sh`.
2. `ssh root@10.3.2.6 'logread -e london-netify'`: `posts ... fail` means the
   router cannot reach `10.0.20.211:5141` (the curl exit code is in the line;
   7 is refused, 28 a timeout).
3. Vector: `kubectl logs -n netsec deploy/netsec-vector`, and
   `vector_component_received_events_total{component_id="london"}` by
   `http_path` in Prometheus.

GL stops netifyd when QoS, flow statistics and content protection are all off
in its UI; London DPI then stops too.

## Vector config tests

```sh
cd stacks/netsec/files
mkdir -p /tmp/netsec-secrets && echo -n test > /tmp/netsec-secrets/netsec_writer_password
docker run --rm -v "$PWD/vector.yaml:/etc/vector/vector.yaml:ro" -v /tmp/netsec-secrets:/etc/vector/secrets:ro \
  docker.io/timberio/vector:0.63.0-debian test /etc/vector/vector.yaml
```

The secret directory must exist, or `vector test` fails before it runs.

## goflow2 byte counts read 0

If `flows.bytes` is 0 for every row, check that goflow2 still runs with
`-mapping /etc/goflow2/mapping.yaml` and that its JSON lines carry
`in_bytes`. Without the mapping, OPNsense's OUT_BYTES=0 overwrites IN_BYTES
(architecture doc, "Byte counts").

## Alerts into bans (phase 3)

Suricata's stock `eve.json` feeds OPNsense's CrowdSec agent (machine
`opnsense-edge`). Its bans are enforced since 2026-11-11 (see "Turning bans
on" below).

```sh
ssh root@10.0.10.1 'cscli simulation status'          # global simulation: disabled
ssh root@10.0.10.1 'grep performed /var/log/crowdsec/crowdsec.log | tail'
# On the LAPI: alerts and would-be decisions from the firewall
L=$(kubectl get pods -n crowdsec -l type=lapi -o name | head -1)
kubectl exec -n crowdsec $L -- cscli alerts list --since 24h -o raw
kubectl exec -n crowdsec $L -- cscli decisions list --all -o raw   # last column but one: simulated
```

An alert whose source is in the `trusted-infra` allowlist (our ranges and
what we depend on, `stacks/crowdsec` `lapi_allowlist`) never reaches the
alerts list: the firewall agent has no parser whitelist of its own, so the
LAPI allowlist is what keeps our hosts from being banned. Sites with a dynamic
public IP are names in `lapi_allowlist_dns`; check the current address is on
the list:

```sh
kubectl exec -n crowdsec $L -- cscli allowlists inspect trusted-infra | grep -i ddns
```

### Reviewing the would-be bans (phase 6)

Two weeks after phase 3 landed (2026-11-10, so from 2026-11-24), with Viktor:

```sh
kubectl exec -n crowdsec $L -- cscli decisions list --all -o raw \
  | awk -F, 'NR > 1 && $10 == "true" {print $4}' | sort | uniq -c | sort -rn   # by scenario
kubectl exec -n crowdsec $L -- cscli decisions list --all -o raw \
  | awk -F, 'NR > 1 && $10 == "true" {print $3, $4, $6, $7}' | sort | uniq -c | sort -rn | head -50
```

Simulated decisions expire like real ones (4h bans, 24h C2 blocks), so also
read the alerts list, which keeps 7 days (`flush.max_age`). For each address
that would have been banned, decide: a real attacker (keep), something we use
(add it to `lapi_allowlist`), or a noisy signature (turn it off in
`opn_ids_disabled_sids`, `playbooks/tasks/opnsense/suricata.yml`).

### Turning bans on

Done 2026-11-11 for the OPNsense agent and the journals agent (`stacks/crowdsec/modules/crowdsec/journals.tf`). To go back to watch-only, reverse step 1 (and set `simulation: true` in journals.tf).

**Reply guard.** IP-reputation signatures (ET DROP Dshield, Spamhaus, CINS, COMPROMISED) fire on every packet from a listed address, including replies to connections our hosts opened, such as the tv app's stream sources. `viktor/suricata-replies` (s02-enrich on OPNsense) whitelists alerts whose EVE `direction` is `to_client`, except abuse.ch ones, so only traffic the outside address started can lead to a ban. Check it with `cscli explain -f <one eve line>.json --type suricata-evelogs` on OPNsense: a reply ends in "ignored by whitelist".


1. Edit `playbooks/files/opnsense/crowdsec/simulation.yaml` to
   `simulation: false` and the assert in `playbooks/tasks/opnsense/crowdsec.yml`
   to `global simulation: disabled`.
2. `ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml -e opnsense_allow_production=true --tags crowdsec --check --diff`, then without `--check`.
3. Watch `cscli decisions list` on the LAPI, the Flint's ban set
   (`ssh root@192.168.1.1 'ipset list -t sofia_ban4'`) and its C2 set
   (`ssh root@192.168.1.1 'ipset list sofia_c2'`).

To keep one scenario simulated after that, add it under `exclusions:` in the
same file (with `simulation: false`, exclusions are the simulated ones).

### C2 blocks

One hit of an abuse.ch rule (Feodo Tracker, SSL Blacklist) involving one of
our hosts makes a 24h decision of type `c2-block` on the C2 address. Only
`crowdsec-c2-mirror` (LB `10.0.20.212:41412`, source range the Sofia Flint
`192.168.1.1` only) serves that type. The Flint loads it every 60 s into
`sofia_c2` and `sofia_c2_6` and rejects every forwarded connection to it,
logged, together with Feodo Tracker's list (`sofia_feodo`). That covers the
household, VLAN 10 and 20, the tailnet exit node and the WireGuard sites. Until
2026-12-15 OPNsense blocked the list for VLAN 10 and 20 only, in alias
`crowdsec_c2`.

```sh
ssh root@192.168.1.1 'ipset list sofia_c2; ipset list sofia_c2_6'   # what is blocked now
ssh root@192.168.1.1 'curl -s http://10.0.20.212:41412/security/blocklist'
ssh root@192.168.1.1 'logread | grep sofia-c2:'                     # blocked connections
kubectl exec -n crowdsec $L -- cscli decisions delete --id <id>   # unblock one
```

With no decisions the mirror answers `404 no decisions available`; the Flint
reads that as an empty list. A blocked connection from a VLAN shows on the
Flint with the real host's address: since ADR-0049 (2026-12-16) OPNsense NATs
nothing toward the Flint. Tailnet exit-node traffic shows as OPNsense's own
address, because tailscaled forwards it in user space.

### A home host hit a malware rule

`NetsecHomeHostMalware` names the host and the signature. Look at what else
the host did:

```sh
homelab netsec sql "SELECT ts, event_type, src_ip, dest_ip, signature, dns_rrname, tls_sni, http_hostname FROM netsec.eve WHERE (src_ip = toIPv6('<host>') OR dest_ip = toIPv6('<host>')) AND ts > now() - INTERVAL 1 HOUR ORDER BY ts DESC LIMIT 100"
homelab netsec sql "SELECT dst_ip, sum(bytes) FROM netsec.flows WHERE src_ip = toIPv6('<host>') AND ts > now() - INTERVAL 1 HOUR GROUP BY dst_addr ORDER BY 2 DESC LIMIT 20"
```

A k8s node's address means a pod on that node (Calico NAT) until phase 4 adds
pod DNS. A node to www.cloudflare.com:443 is xray REALITY passing a scan
through to its fallback `dest`, so the query leaves it out. A REALITY scan
that comes in through the Valchedrym relay shows Valchedrym's A1 address as
the inbound source. The query and its test: `stacks/netsec/files/alerts.sql`,
`sh stacks/netsec/files/alerts_test.sh` (read-only against the live
ClickHouse with fixed rows).

### Camera VLAN blocked traffic

`CameraVlanBlockedTraffic` fires when OPNsense's default deny drops traffic
the VLAN 30 camera started. Its late RTSP and HTTP replies to Frigate and
ha-sofia (source port 554 or 80) are excluded: they are blocked after every
filter reload, 64 in the 6 hours measured on 2026-11-10.

```
{job="syslog", host="opnsense", app="filterlog"} |= ",vtnet3,match,block,in,"
```

### Testing the whole path without touching a real C2

Append fake alerts using TEST-NET addresses to the files the agent and the
netsec pipeline read (OPNsense shell is csh, so run through `sh -s`):

```sh
ssh root@10.0.10.1 sh -s <<'EOS'
ts=$(date +%Y-%m-%dT%H:%M:%S.000000%z)
printf '%s\n' "{\"timestamp\":\"$ts\",\"flow_id\":1,\"in_iface\":\"vtnet2\",\"event_type\":\"alert\",\"src_ip\":\"10.0.20.104\",\"src_port\":51515,\"dest_ip\":\"192.0.2.1\",\"dest_port\":8080,\"proto\":\"TCP\",\"alert\":{\"signature_id\":99000001,\"rev\":1,\"signature\":\"Feodo Tracker: TEST\",\"category\":\"A Network Trojan was detected\",\"severity\":1}}" \
  | tee -a /var/log/suricata/eve.json >> /var/log/suricata/eve-meta.json
EOS
```

Expect within a minute: `Ip 192.0.2.1 performed 'viktor/abusech-c2-destination'`
in the agent log, a simulated `c2-block` decision on the LAPI, and
`NetsecHomeHostMalware` for 10.0.20.104 in Slack; within 10 minutes the
grouped CrowdSec Slack message (the C2 profile still notifies; ban profiles
stopped on 2026-11-11). Run 2026-11-10: all four seen, nothing reached
pf.

## Server journals and pod DNS (phase 4)

### Is the journals agent reading?

```sh
kubectl -n crowdsec logs deploy/crowdsec-journals | tail
kubectl -n crowdsec exec deploy/crowdsec-journals -- cscli metrics show acquisition parsers
homelab metrics query 'cs_lokisource_hits_total{pod=~"crowdsec-journals.*"}'
homelab metrics query 'cs_node_hits_ok_total{pod=~"crowdsec-journals.*", name="crowdsecurity/sshd-logs"}'
```

If the agent cannot log in to the LAPI, the machine `journals` is not
registered yet: the `crowdsec-reconciler` Deployment registers it every 5
minutes, or start a run now by deleting its pod:
`kubectl -n crowdsec delete pod -l app=crowdsec-reconciler`.

Its bans are enforced since 2026-11-11, together with the OPNsense agent's.

### Which pod looked up a name?

```sh
homelab netsec sql "SELECT ts, toUnixTimestamp(ts) unix, replaceOne(toString(client_ip), '::ffff:', '') ip, qtype, qname, rcode FROM netsec.dns_queries WHERE qname = 'icanhazip.com' ORDER BY ts DESC LIMIT 20"
# then name the pod that held that IP at that moment (unix seconds after @):
homelab metrics query 'kube_pod_info{pod_ip="10.10.108.9"} @ 1794334286'
```

IPv4 clients are stored IPv4-mapped (`::ffff:10.10.108.9`); the query above
strips the prefix. Use the instant query at the row's time, not a window: pod
IPs are reused within minutes, and on 2026-11-10 a 10-minute window returned
both the test pod and an earlier `netsec-alerts` CronJob pod for one address.
Rows cover names outside the cluster only. A pod IP that resolves to a
`node-local-dns` or host-network pod means the query came from the node itself.

### No rows in netsec.dns_queries (`NetsecDnsStale`)

1. node-local-dns still logs: `kubectl -n kube-system logs ds/node-local-dns | grep -c netsec-dns`.
   No lines: the `log` line is gone from the Corefile (`stacks/nodelocal-dns`).
2. Alloy sends: `kubectl -n monitoring logs ds/alloy | grep -i -E 'otlphttp|netsec'` for export errors.
3. Vector receives: `vector_component_received_events_total{namespace="netsec", component_id="otlp"}`.

## Tetragon (phase 4b)

Which program in which pod connected to an address:

```sh
homelab netsec sql "SELECT ts, node, namespace, pod, binary, arguments, parent_binary, dst_port
  FROM netsec.tetragon WHERE event_type = 'connect' AND dst_ip = toIPv6('203.0.113.7')
  ORDER BY ts DESC LIMIT 50"
```

Shells started in application pods (the case Tetragon is for: a web app spawning `sh`):

```sh
homelab netsec sql "SELECT ts, namespace, pod, parent_binary, binary, arguments
  FROM netsec.tetragon WHERE event_type = 'exec' AND ts > now() - INTERVAL 1 DAY
  AND match(binary, '/(ba|da|a)?sh$') AND NOT match(parent_binary, '/(ba|da|a)?sh$|/containerd-shim|/runc')
  ORDER BY ts DESC LIMIT 100"
```

The process tree of one event: `payload.exec_id` and `payload.parent_exec_id` link rows.

Volume by namespace (find what to quiet):

```sh
homelab netsec sql "SELECT event_type, namespace, count() n FROM netsec.tetragon
  WHERE ts > now() - INTERVAL 1 HOUR GROUP BY event_type, namespace ORDER BY n DESC LIMIT 30"
```

Quieting a noisy platform namespace: add it to `local.exec_quiet_namespaces` in
`stacks/tetragon/main.tf` (exec only; its connects stay). Never add an
enforcement action to the policy: the stack is watch-only by decision.

### No rows in netsec.tetragon (`NetsecTetragonStale`)

1. Agents ready: `kubectl -n tetragon get ds tetragon` (also `TetragonNotReady`).
2. Events exported: `rate(tetragon_events_exported_total[10m])` per pod, or the
   file itself: `kubectl -n tetragon exec ds/tetragon -c tetragon -- tail -n 3 /run/tetragon-export/tetragon.log`.
   Compare with Vector's `vector_component_received_events_total{namespace="netsec", component_id="tetragon_ch"}`:
   the two rates match when Alloy keeps up. Empty: check `kubectl -n tetragon get tracingpolicies` and the agent log
   (`-c tetragon`).
3. Alloy sends: `kubectl -n monitoring logs ds/alloy | grep -i -E 'otlphttp|netsec'`.
4. Vector writes: `vector_component_sent_events_total{namespace="netsec", component_id="tetragon_ch"}`.

## Decryption (phase 5, removed)

Squid on OPNsense decrypted HTTP and HTTPS for the machines in alias
`opted_in` from 2026-11-10. Nobody was ever opted in. Squid, its redirects,
the alias, the QUIC reject rules and the interception CAs were removed on
2026-12-15; the playbook's `squid` area keeps them absent. The empty
`netsec.proxy` and `netsec.proxy_hourly` tables and their Vector route were
removed the same day.
