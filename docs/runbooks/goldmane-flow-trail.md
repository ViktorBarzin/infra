# Goldmane Flow Trail — east-west "who-talks-to-whom" observability

> As-built runbook for the Calico Goldmane + Whisker flow plane and the
> `goldmane-edge-aggregator` durable audit trail. Design + rationale:
> [ADR-0014](../adr/0014-service-identity-and-east-west-observability.md).
> Glossary: `CONTEXT.md` → **Service identity**, **Goldmane / Whisker**.
> Implements infra issues #57 (Whisker ingress), #58 (aggregator), #61
> (monitoring), #62 (egress allowlist queries), #63 (these docs). The service
> dependency graph built on top of the trail is
> [ADR-0065](../adr/0065-service-dependency-graph-from-drift-detection.md),
> spec `specs/009-service-graph/spec.md`; see "Service dependency graph" below.

## What the trail is

Three layers turn raw east-west traffic into a queryable, durable record of
which Service talks to which. **Service identity = the workload's namespace**
(primary), refined by a `service-identity` label in the few multi-Service
namespaces (`monitoring`, `kube-system`, `dbaas`) — see ADR-0014.

| Layer | Component | Lifetime | Where it lives |
|---|---|---|---|
| **Live map** | Calico **Goldmane** + **Whisker** | ~60-min in-memory ring buffer (lost on Goldmane restart) | `calico-system`; Whisker UI at `whisker.viktorbarzin.me` |
| **Durable trail** | `goldmane-edge-aggregator` (`aggregate` mode) | persistent | CNPG Postgres DB `goldmane_edges`, table `edge` |
| **Notification** | `goldmane-edges-digest` CronJob (`digest` mode) | daily | Slack `#alerts` |
| **Dependency graph** | the same aggregator's HTTP server on `:8080` (ADR-0065) | refreshed by CI | tables `config_edge`, `stack_namespace`, `graph_meta` in `goldmane_edges`; `GET /v1/graph` |

**Goldmane** aggregates identity-stamped flows (namespace / pod / workload /
labels + allow-deny + policy-trace) streamed from Felix (the existing
`calico-node` DaemonSet) over gRPC into a ~60-minute in-memory ring buffer —
**nothing is written to etcd or the K8s API** (the etcd-cost constraint that
drove the whole design). **Whisker** is its live web UI. Because the ring
buffer is *not* a trail (a Goldmane restart loses the window), the
`goldmane-edge-aggregator` consumes Goldmane's gRPC `Flows.Stream` API over
mTLS and upserts the unique **edge set** into Postgres; a daily CronJob posts
first-seen edges to Slack.

The edge set aggregates per **workload**, not per pod: a pod name churns on every
restart, and Whisker already serves live per-pod drill-down, so a per-pod trail
would grow without bound while answering nothing extra a day later. One row per
source workload, destination workload, destination service, port and action.

## Where the data lives

### Whisker UI — live, ~60 min
- `https://whisker.viktorbarzin.me` (Authentik-gated — Whisker ships no own
  login; `auth = "required"`). Shows the live flow stream + a service graph for
  roughly the last hour. Use it for "what is talking right now"; it is **not**
  history.
- In-cluster: `Service goldmane:7443` (gRPC/mTLS), `Service whisker:8443` (HTTPS since Calico 3.33; Traefik uses our `whisker-ui` Service on 8443)
  (HTTP), both in `calico-system`.
- **DNS fix + self-heal:** whisker's egress to the kube-dns ClusterIP is allowed
  by `whisker-allow-dns-clusterip` (`stacks/calico`) — without it the UI goes
  empty after any gRPC-stream break (see Troubleshooting → "Whisker UI empty").
  The `whisker-watchdog` CronJob (hourly at :23 since 2026-11-03, was every 10 min) is a backstop that restarts
  whisker if its backend ever wedges for another reason.

### CNPG `goldmane_edges` — durable
- Postgres DB `goldmane_edges` on the CNPG cluster
  (`pg-cluster-rw.dbaas.svc.cluster.local:5432`). One table:

  ```
  edge(src_ns text, src_workload text, src_type text,
       dst_ns text, dst_workload text, dst_type text,
       dst_service_ns text, dst_service text, dst_port bigint,
       action text,
       first_seen timestamptz, last_seen timestamptz, flow_count bigint,
       PRIMARY KEY (src_ns, src_workload, src_type,
                    dst_ns, dst_workload, dst_type,
                    dst_service_ns, dst_service, dst_port, action))
  ```

  **Widened 2026-09-01** (design
  `docs/plans/2026-09-01-service-identity-and-request-attribution-design.md`,
  step 2). Before that the table was `(src_ns, dst_ns, action)` alone, so it could
  answer "did these two namespaces talk" and nothing more. Every field added was
  already on Goldmane's wire and was being dropped at the adapter boundary.

  - `action` ∈ `allow` / `deny` / `pass` / `unspecified` (normalised Goldmane
    action).
  - `src_type` / `dst_type` ∈ `workload` (a pod) / `host` (a node) / `networkset`
    / `network` (an address Calico does not know: `pub` or `pvt`) / `unknown`.
    This is what makes a node-to-internet flow distinguishable rather than merely
    unlabelled.
  - `src_workload` / `dst_workload` are the stable workload, so one workload
    stays one row across redeploys, CronJob runs and pool pods. Exact rules:
    `edge.ResolveWorkload` / `edge.NormalizeWorkload` in the service repo.
    - Goldmane's pod-set name with the generated part removed:
      `traefik-7cbc567497-*` → `traefik`, `fixer-tick-29804008-*` → `fixer-tick`.
      A bare pod has no pod-set name and arrives under its full pod name, so the
      same rules remove the ids its creator appended: `chrome-worker-042a1115` →
      `chrome-worker`, `rails-dolt-backup-cd081ca-2019-*` → `rails-dolt-backup`,
      `helper-pod-delete-pvc-<uuid>` → `helper-pod-delete-pvc`.
    - A pod started by `scripts/verify/run` is named by its labels
      (`app.kubernetes.io/managed-by=verify`, `verify/stack=<stack>`), because
      its five-character run id cannot be told from a word by the name alone:
      `verify-homepage-5ta31-*` and `verify-dbaas-p3wif-pg-dblist` →
      `verify-homepage`, `verify-dbaas`. Goldmane's labels are read for this and
      not stored.
    - StatefulSet ordinals (`pg-cluster-1`) and node names (`k8s-node1`) are kept
      as-is.
  - `dst_service_ns` / `dst_service` name the Kubernetes Service the flow was
    addressed to, when it used one.
  - A field that does not apply to an endpoint is stored as `-` — Goldmane's own
    sentinel, which it also puts on the wire. An unknown port is `0`.
  - **Dropped, and counted by reason** (the aggregate log line carries both):
    flows where **both ends are workloads in the same namespace**
    (`intra-namespace`), and flows where an end carries no type, no name and no
    namespace (`non-workload`). **Node, network-set and internet flows are kept.**
    The test is on endpoint type, not on string equality of the two namespaces:
    a non-workload end arrives with `-` as its namespace, so equality also matched
    (and deleted) any flow carrying one at **both** ends.

    **Measured 2026-09-01, that deleted class is currently empty.** Across 2,168
    flows in Goldmane's live buffer, none had `-` at both ends: no Calico
    HostEndpoint resources are defined (`kubectl get hostendpoints` → none), so
    Goldmane never types an end as `host` and every non-workload end is a
    `network` (`pub` / `pvt`). The endpoint-type test is therefore a correctness
    fix guarding a class that appears the moment HostEndpoints are defined, rather
    than a recovery of traffic missing today.

    What the widening does recover immediately is the other half of the same
    problem: **1,116 of those 2,168 flows (51%) touch an external address**, and
    were recorded as a bare namespace pair (`keel → -`) with no port, no workload
    and no endpoint type. Those three now land on every one of them.
  - A **"new edge"** = a row whose `first_seen` falls inside the digest window.
  - **Per-workload identity for bare and verify pods, 2026-11-10** (service
    commit `1fbb3b0`). Before it, every verify run and every chrome worker was
    stored under its own pod name, so the digest listed 147-504 new edges a day
    (about 37 messages in 14 days in `#alerts`, mostly verify and chrome-worker
    pods). On start the aggregator merges such rows into their workload's row
    (earliest `first_seen`, latest `last_seen`, summed `flow_count`), so a
    workload on record for weeks does not read as new. The name-rule part re-runs
    on every start, which also folds in rows an outgoing pod writes during a
    rolling update; the verify part rebuilds stack names from history, runs once,
    and is recorded in table `edge_migration` (id `0003_verify_runner_workload`).
    On the live deploy it merged 10,109 rows into 769, leaving 5,736. Replaying
    the previous 14 days under the new identity gives 1-161 new edges a day,
    median 33; the first digest after the deploy covered 113. A baseline verify
    of `homepage` run after the deploy landed on the existing `verify-homepage`
    rows (first seen 2026-10-10) and added none.
  - Role `goldmane_edges_read` (Vault static role `pg-goldmane-edges-read`,
    Tuesday 10:21, created in `stacks/dbaas` `pg_goldmane_edges_read`) has
    SELECT on every table in schema `public`, including tables the owner
    creates later (default privileges). Infra (`stacks/infra-map`) reads Flows
    with it through the ExternalSecret `infra-map-goldmane-creds`.
  - Role `goldmane_edges` (Vault-rotated, 7-day) owns the DB. The `edge` table is
    created — and a pre-widening one upgraded in place — idempotently by the
    aggregator at startup (canonical DDL also in the repo at
    `migrations/0001_edge.sql` + `migrations/0002_widen_edge.sql` +
    `migrations/0003_edge_migration.sql`).
  - **Expect one unusually large digest the day the widening deploys.** The
    identity tuple is wider, so the first observation of a namespace pair after
    the upgrade inserts a new row; a "new edge" is one whose `first_seen` is in
    the window, so the whole re-observed graph reports once. The 710 pre-widening
    rows are kept and read NULL in the added columns, which is what the generated
    `pre_widening` flag reports (verified against a copy of the live table: 710
    rows and 388,404,965 flows intact).

### Grafana — the *East-West Traffic* dashboard

- `https://grafana.viktorbarzin.me/d/east-west-traffic`, folder **Networking**.
  Source: `dashboards/east-west-traffic.json` in
  `stacks/monitoring/modules/monitoring/`.
- Datasource **Goldmane Edges** (uid `goldmane-edges-pg`), provisioned by
  `stacks/monitoring/modules/monitoring/goldmane_edges_datasource.tf`. It reads
  the `goldmane_edges` DB as the `goldmane_edges` role, using the same
  Vault-rotated static credential the aggregator uses
  (`static-creds/pg-goldmane-edges`), mirrored into `monitoring` by an
  ExternalSecret and injected via Grafana's `envFromSecrets` +
  `$__env{GOLDMANE_EDGES_PG_PASSWORD}`. Reloader restarts Grafana on each
  7-day rotation.
- **The dashboard needs the widened `edge` schema; its panels error until that
  migration runs.** They read `src_workload`, `src_type`, `dst_workload`,
  `dst_type`, `dst_service`, `dst_port` and the generated `pre_widening` flag,
  all added by `migrations/0002_widen_edge.sql`. The datasource works either way.
  The full column contract is the header comment of
  `goldmane_edges_datasource.tf`.
- **Endpoint types are stored lowercase** — `workload`, `host`, `networkset`,
  `network`, `unknown` — because the aggregator normalises Goldmane's
  `EndpointType` enum onto its own constants (`internal/edge/edge.go`). A query
  comparing against the enum spelling (`WorkloadEndpoint`, `Network`) matches
  nothing and fails silently: a `dst_type = 'Network'` filter reads 0, and a
  `src_type <> 'WorkloadEndpoint'` filter matches every row. Likewise the unset
  sentinel is `-`, never the empty string, so blank a service with
  `NULLIF(dst_service, '-')`.
- **Rows written before the widening are excluded, not deleted.** They are NULL
  in all seven added columns, so every panel filters on `NOT pre_widening` (the
  contract `0002_widen_edge.sql` states). Read off the live table on 2026-09-01,
  that is all 710 rows in it, carrying 389,663,018 accumulated flows back to
  2026-06-24 — so the panels start empty on the day the migration lands and fill
  as each edge is re-observed under the wider identity. Leaving the rows in would
  dominate every total indefinitely, because a wider identity means they are
  never updated again. `homelab edges` neither filters nor aggregates them (its
  query is a bare `SELECT` of the namespace-pair columns), so after the migration
  it lists a legacy row beside each widened row for the same pair; reading
  pre-widening history means asking for it, with `WHERE src_type IS NULL`.
- Panels: all traffic as a filterable table (namespace / workload / destination
  port / action template variables, matching either end of the edge), a
  namespace-to-namespace sankey, busiest ports and workloads, denied edges, the
  host-and-internet class, and **Unusual connections** — a first-seen edge, a
  workload using a destination port it has never used, or a namespace reaching
  the internet for the first time, over its own window variable rather than the
  time picker.
- Honest limits, stated on the dashboard itself: the table keeps first/last-seen
  plus a cumulative `flow_count`, so **there is no time series and no rate**;
  the time picker filters on `last_seen`. No protocol is stored, so a port
  cannot separate TCP from UDP. And immediately after the widening migration
  every row looks new for one window, because the rows are re-keyed — the
  unusual panel needs a burn-in period before its findings are meaningful.

### Slack `#alerts` — daily digest

> **Channel note (2026-06-25):** posts to **`#alerts`**. The dedicated `#security` channel was abandoned — the shared `alertmanager_slack_api_url` incoming webhook's Slack app is not a member of it, so a channel override there returns HTTP `404 channel_not_found`. Everything now posts to `#alerts` (this digest plus alertmanager's `slack-security` receiver, which keeps its `[SECURITY]` styling so security-lane alerts still stand out there).

- CronJob `goldmane-edges-digest` (08:00 Europe/London) posts edges first seen
  in the last 24h. Quiet when there are none. Reuses the existing alert-digest
  Slack incoming webhook (Vault `secret/viktor` → `alertmanager_slack_api_url`)
  — no new webhook was created.

## How to enable / disable

### Goldmane + Whisker (the flow plane)
Operator CRs in **`stacks/calico/main.tf`** — NOT the Helm `goldmane`/`whisker`
flags (those stay `false`; the operator's own `installation`/`apiServer` are
operator-managed via the `goldmanes`/`whiskers.operator.tigera.io` CRDs):

- `kubectl_manifest.goldmane` (kind `Goldmane`) — creating it makes the operator
  re-render `calico-node` with the `FELIX_FLOWLOGSGOLDMANESERVER` env (the
  operator auto-wires Felix — **do NOT patch FelixConfiguration**), triggering a
  supervised `calico-node` DaemonSet roll. Yields `Deployment` + `Service
  goldmane:7443`.
- `kubectl_manifest.whisker` (kind `Whisker`, `depends_on` goldmane;
  `notifications = Disabled`). Yields `Deployment` + `Service whisker:8443` (8081 before Calico 3.33).

**To disable:** delete those two CRs and re-apply `stacks/calico`. Reversible
toggle (Goldmane is tech-preview in OSS Calico 3.30 — the main standing risk per
ADR-0014).

### Whisker public ingress (infra #57)
Also in `stacks/calico/main.tf`:
- `module "ingress_whisker"` (`ingress_factory`, `auth = "required"`,
  `dns_type = "proxied"`) → `whisker.viktorbarzin.me`.
- `kubernetes_network_policy_v1.whisker_allow_traefik` — **required alongside the
  ingress**: the operator's own `whisker` NetworkPolicy (owned by the Whisker CR)
  is `policyTypes: [Ingress]` with no rules = default-deny ingress to the pod.
  This additive NP ORs in an allow for `namespaceSelector
  kubernetes.io/metadata.name=traefik` on TCP 8443 (8081 before Calico 3.33). Since Calico 3.33 the operator's `calico-system` tier decides first, so the allow that matters is the Calico policy `calico-system.allow-traefik-whisker` in that tier (stacks/calico). Without it Traefik times out.

### The aggregator + digest (the durable trail) — `stacks/goldmane-edge-aggregator`
A Tier-1 stack (PG state) mirroring the claude-memory pattern. `scripts/tg
apply` from `stacks/goldmane-edge-aggregator/`. It provisions: the namespace,
the mTLS client material, the Postgres DB-init Job, the `DATABASE_URL`
ExternalSecret (Vault static role `pg-goldmane-edges`), the Slack ExternalSecret,
the ingest-token ExternalSecret (`goldmane-edges-ingest-token`, from Vault
`secret/goldmane-edge-aggregator` property `ingest_token`), the `aggregate`
Deployment with its HTTP port 8080, the ClusterIP Service
`goldmane-edge-aggregator:8080`, the internal ingress
`service-graph.viktorbarzin.me`, and the `digest` CronJob. **To disable the trail
without touching the flow plane:** scale `deployment/goldmane-edge-aggregator` to
0 (transient) or remove the stack (permanent) — Goldmane/Whisker keep running.

The pod's `INGEST_TOKEN` is an optional Secret reference: with no
`ingest_token` in Vault the pod still starts, the flow trail works, and every
ingest gets 401. To turn ingest on, write the token once:
`vault kv patch secret/goldmane-edge-aggregator ingest_token="$(openssl rand -hex 32)"`.
ESO syncs it within 1h, and Reloader restarts the pod.

Image: `ghcr.io/viktorbarzin/goldmane-edge-aggregator` (PRIVATE) — the
`goldmane-edge-aggregator` namespace must be in the `ghcr-credentials` Kyverno
allowlist (`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`,
`local.ghcr_private_namespaces`) or pulls 401. Code repo:
`~/code/goldmane-edge-aggregator` (see its `README.md` + `DEPLOY.md`).

## mTLS cert — the REUSE decision (cert-reuse gotcha)

The aggregator dials `goldmane:7443` over **mutual TLS**. Goldmane requires the
client cert to chain to the **Tigera CA**, but it does **NOT authorize by client
identity** — any Tigera-CA-signed cert is accepted.

Rather than copy the Tigera CA **private key** into Terraform state to mint our
own cert (a needless CA-key exposure; the `hashicorp/tls` provider also clashes
with this repo's global generate-providers/lockfile pattern), the stack
**REUSES the operator-minted, Tigera-CA-signed `whisker-backend-key-pair`
Secret** (`calico-system`). An ExternalSecret copies its `tls.crt`/`tls.key`
into the `goldmane-client-tls` Secret in the aggregator namespace, through the
namespace SecretStore `calico-system` (ESO Kubernetes provider, ServiceAccount
`whisker-key-pair-reader`, a Role in `calico-system` that may `get` only that
one Secret). No Terraform state holds the key (ADR-0046). The CA *bundle* that
verifies Goldmane's serving cert (`tigera-ca-bundle` ConfigMap, key
`tigera-ca-bundle.crt`) is likewise copied, that one key only (a ConfigMap
can't be cross-namespace-mounted). Copying the whole map drifted when calico
3.33 added a `ca.crt` key to the source.

> **If the operator rotates `whisker-backend-key-pair`**, ESO copies the new
> pair within the ExternalSecret's 1h refresh, and Reloader restarts the
> aggregator (its `secret.reloader.stakater.com/reload` lists
> `goldmane-client-tls`); no apply is needed. Symptom of a
> stale copy: the `aggregate` pod logs TLS handshake / `Flows.Stream` failures
> and no `last_seen` updates land in the `edge` table. Check
> `kubectl -n goldmane-edge-aggregator get externalsecret goldmane-client-tls`
> and force a sync with `kubectl annotate externalsecret goldmane-client-tls
> force-sync=$(date +%s) --overwrite`. Hardening follow-up
> (noted in the stack): mint an own-identity cert in-namespace if Whisker is ever
> removed (which would delete the reused source Secret).

The Deployment leaves `GOLDMANE_HOST=goldmane.calico-system.svc.cluster.local:7443`
and the default cert/CA paths; the default ServerName (host sans port) is a SAN
on Goldmane's live serving cert, so no `GOLDMANE_SERVER_NAME` /
`GOLDMANE_TLS_INSECURE` override is needed.

## How to query who-talks-to-whom

**Quickest — the `homelab edges` CLI** (the investigation helper; read-only
SELECT against the DB via the dbaas primary pod, no creds/SQL to remember):

```
homelab edges --ns <ns>         # edges touching <ns> (either direction)
homelab edges --peers-of <ns>   # <ns>'s distinct peer namespaces
homelab edges --src <ns>        # <ns>'s egress peers   (--dst <ns> for ingress)
homelab edges --new-since 24h   # edges first seen in the last day (or a date)
homelab edges --denied          # blocked / lateral-movement attempts
homelab edges --json [...]      # machine-readable, for agents/pipelines
homelab edges --help            # full flag list
```

The CLI answers the **namespace-level** question, so it rolls the widened rows
back up (`GROUP BY src_ns, dst_ns, action`, summing `flow_count` and taking
`min(first_seen)`). Its output shape is therefore unchanged by the widening, and
`min(first_seen)` still reports when the namespace pair itself was first seen,
because the pre-widening row carries that history. One semantic shift worth
knowing: `--new-since` filters rows before grouping, so a namespace pair can
surface as new because one of its workloads started using a port it never used —
which is usually what you want to hear about.

For ad-hoc SQL, `psql` into the DB (creds: Vault static role
`static-creds/pg-goldmane-edges`, or exec a CNPG pod). All queries are against
the single `edge` table.

```sql
-- Everything talking to a namespace (inbound), most-active first
SELECT src_ns, action, sum(flow_count) AS flows, min(first_seen), max(last_seen)
FROM edge WHERE dst_ns = '<ns>' GROUP BY src_ns, action ORDER BY flows DESC;

-- Everything a namespace talks TO (outbound), per workload and port
SELECT src_workload, dst_ns, dst_workload, dst_service, dst_port, action,
       flow_count, last_seen
FROM edge WHERE src_ns = '<ns>' ORDER BY last_seen DESC;

-- New edges in the last 24h (what the digest reports)
SELECT src_ns, src_workload, dst_ns, dst_workload, dst_port, action, flow_count, first_seen
FROM edge WHERE first_seen > now() - interval '24 hours'
ORDER BY first_seen DESC;

-- Any DENIED edges (policy is dropping this pair)
SELECT src_ns, src_workload, dst_ns, dst_workload, dst_port, flow_count, last_seen
FROM edge WHERE action = 'deny' ORDER BY last_seen DESC;

-- Full edge set as a graph adjacency list, namespace level
SELECT src_ns, dst_ns, action, sum(flow_count) AS flows
FROM edge GROUP BY src_ns, dst_ns, action ORDER BY src_ns, dst_ns;

-- Which ports a workload uses (the "unusual connection" axis)
SELECT src_ns, src_workload, dst_port, count(*) AS peers, sum(flow_count) AS flows
FROM edge GROUP BY src_ns, src_workload, dst_port ORDER BY flows DESC;

-- Egress to the internet. Recorded before 2026-09-01 too, but only as a bare
-- namespace pair: the port, workload and endpoint type are what the widening added.
SELECT src_ns, src_workload, src_type, dst_workload, dst_port, flow_count, last_seen
FROM edge WHERE dst_type = 'network' AND NOT pre_widening ORDER BY flow_count DESC;

-- Node-level traffic (host endpoints). This is the class the old same-namespace
-- test did delete, and it is empty until Calico HostEndpoints are defined.
SELECT src_workload, dst_workload, dst_type, dst_port, flow_count
FROM edge WHERE src_type = 'host' OR dst_type = 'host' ORDER BY flow_count DESC;
```

Rows written before 2026-09-01 read **NULL** in all seven added columns, not a
sentinel. `0002_widen_edge.sql` made them nullable with no default on purpose:
every sentinel available is also a legitimate live value (`-` is a real unset
service, `unknown` a real endpoint type, `0` a real unrecorded port), so a
sentinel would make a legacy row indistinguishable from an observation. Filter
them with the generated flag, `WHERE NOT pre_widening` — that is the contract
the migration states and the one every East-West Traffic panel uses.

`src_type <> 'unknown'` is not a substitute. It excludes legacy rows only as a
side effect of NULL comparison, and it also drops real observations whose source
type Goldmane never sent, which the aggregator keeps whenever the end carries a
namespace or a name (`edge.identifiable`). Measured on a scratch Postgres 16.15
seeded to the live shape: `NOT pre_widening` keeps 28 rows, `src_type <>
'unknown'` keeps 27, silently losing one.

For the **live** (sub-hour) view with **per-pod** detail, use the Whisker UI. The
`edge` table aggregates pods up to their workload on purpose, so a pod name is
the one thing it cannot answer.

## Deriving the Wave-1 egress allowlist from the edge table (infra #62)

The durable edge set is a faster, identity-stamped data source for the existing
**observe-then-enforce** egress effort (beads `code-8ywc`; snapshot
`docs/architecture/wave1-egress-observation-2026-09-04.md`) than the original
iptables-`LOG` → journald → Loki path (ADR-0014 consequence: "Enforcement gains
a better data source"). It replaces the *internal* (namespace-to-namespace) leg
of the allowlist; **external/public-internet egress is NOT in this table**
(a destination with no namespace is normalised to the sentinel `dst_ns = '-'`,
which records that a namespace egressed off-cluster but never to where — 141
such rows across 139 source namespaces as of 2026-09-04) — for those destinations keep using the Calico flow-log
path described in security.md.

**Per-namespace internal egress allowlist** — the set of in-cluster namespaces a
given source is *observed* talking to with `action='allow'`:

```sql
-- Internal egress allowlist for one namespace (feeds its NetworkPolicy)
SELECT DISTINCT dst_ns
FROM edge
WHERE src_ns = '<ns>' AND action = 'allow'
ORDER BY dst_ns;
```

```sql
-- Full internal egress matrix for all namespaces at once
SELECT src_ns, array_agg(DISTINCT dst_ns ORDER BY dst_ns) AS allowed_dst_ns
FROM edge
WHERE action = 'allow'
GROUP BY src_ns
ORDER BY src_ns;
```

```sql
-- Sanity: namespaces with a DENY edge already (policy is biting; investigate
-- before tightening further)
SELECT DISTINCT src_ns, dst_ns FROM edge WHERE action = 'deny';
```

**How this feeds enforcement (scope):** the derived `dst_ns` set is the
*internal* half of a namespace's egress allowlist — it tells you which
in-cluster namespaces to permit before flipping that namespace to default-deny.
The universal baseline (kube-dns :53, often dbaas :3306/:5432, redis :6379) and
the external destinations still come from the Wave-1 observation snapshot.
**Enforce-flips remain OUT OF SCOPE** here — this is observe-and-derive only;
the phased per-namespace default-deny rollout (starting `recruiter-responder`)
is tracked under `code-8ywc`. Cross-links:
[security.md → NetworkPolicy Default-Deny Egress](../architecture/security.md#networkpolicy-default-deny-egress-wave-1--observe-then-enforce-tier-34),
[wave1-egress-observation-2026-09-04.md](../architecture/wave1-egress-observation-2026-09-04.md),
[ADR-0014](../adr/0014-service-identity-and-east-west-observability.md).

> **Caveat (same as the Wave-1 snapshot):** an edge only exists if it was
> *observed*. A weekly CronJob or a 7-day Vault rotation may not have fired yet —
> collect ≥7 days of edges before treating a namespace's `allow` set as
> complete. The `first_seen` column tells you how long an edge has been known;
> the digest surfaces brand-new ones daily.

## Service dependency graph (ADR-0065)

The trail above records only pod traffic. The dependency graph adds the
dependencies that never show up as traffic between pods, and merges them with
the trail into one document that agents read. Terms are in `GLOSSARY.md`,
section "Service dependency graph".

### The three edge kinds

An edge `src -> dst` means `src` depends on `dst`. The **Dependents** of X are
the `src` of every edge whose `dst` is X. A Service is a namespace; a dependency
outside the cluster is `<kind>:<address>`, such as `nfs:192.168.1.127`.

| Kind | Source | Written by |
|---|---|---|
| `observed` | the `edge` table above, `src_ns -> dst_ns` where `action = 'allow'` and neither end is `-`, with a last flow inside `OBSERVED_WINDOW` (default 30 days, so deleted namespaces drop out), minus sources in `OBSERVED_IGNORE_SOURCES` (traefik, monitoring, uptime-kuma, verify: they reach nearly every Service, so their traffic is not dependency) | the `aggregate` stream, unchanged |
| `declared` | plan or state JSON of each stack (`tofu show -json`), no HCL parsing | CI, through `PUT /v1/config-edges` |
| `live` | the running cluster's PVs, PVCs, ExternalSecrets and Ingresses | CI, through `PUT /v1/config-edges` |

Declared and Live Edges each carry a `via`:

| `via` | Target | Comes from |
|---|---|---|
| `nfs` | `nfs:<server>` | a PVC bound to a PV with CSI driver `nfs.csi.k8s.io` |
| `database` | `dbaas` | an ExternalSecret on store `vault-database` (`static-creds/pg-*`, `static-creds/mysql-*`) |
| `vault` | `vault` | an ExternalSecret on store `vault-kv`, `vault-tenant` or `cloud-vault` |
| `authentik` | `authentik` | an Ingress whose router middlewares list `traefik-authentik-forward-auth@kubernetescrd` or `...-public@kubernetescrd` |

Declared Edges never start in a `p-*` namespace: those objects belong to
Cloud, not to this repo. An app that gets its database password some other
way than an ExternalSecret on `vault-database` has its database dependency as an
Observed Edge only. The extractor is `scripts/service-graph/extract.py`; the
JSON shapes are in `specs/009-service-graph/contracts/`.

### Endpoints

| Endpoint | Who calls it | Notes |
|---|---|---|
| `GET /v1/graph` | `homelab edges --dependents`, the blast-radius hook, alert-fixer | Merged graph, sorted, so equal content gives equal bytes. `ETag` is a hash of the body; a matching `If-None-Match` gets 304. `generated_at` is when the content last changed, not the request time; `declared_at` and `live_at` are null before the first ingest of each |
| `PUT /v1/config-edges` | CI only | `Authorization: Bearer <ingest_token>`. In one transaction it replaces the Declared Edges and stack ownership of each stack in `scope.stacks`, and every Live Edge when `scope.live` is true. 204 on success, 401 for a missing or wrong token, 400 for a body that breaks a contract rule; 400 and 401 write nothing |
| `GET /healthz` | the readiness probe | |

Addresses: in-cluster `http://goldmane-edge-aggregator.goldmane-edge-aggregator:8080`;
from the devvm and the home LANs `https://service-graph.viktorbarzin.me`
(`dns_type = "internal"`, so the A record holds the internal LB IP, plus
`traefik-home-lans-only`). The host has no Authentik: the graph is read-only
topology, holds no credentials, and its readers are a CLI and a hook with no
browser. The only write is token-gated.

```sh
curl -s https://service-graph.viktorbarzin.me/v1/graph | jq '.generated_at, .declared_at, .live_at, (.edges | length)'
homelab edges --dependents dbaas --hops 2
```

### Refresh: CI, never a timer

Infra changes go through CI, so CI is the only refresh trigger
(`refresh.no-poll`). Observed Edges keep streaming as before.

- **Master apply** (`.woodpecker/default.yml`): after the apply loop, for each
  applied stack, `scripts/tg show -json` (state) feeds `extract.py declared`,
  then `extract.py live` reads the cluster, then `extract.py push` sends both
  with those stacks in scope and `live: true`.
- **Nightly drift-detection** (`.woodpecker/drift-detection.yml`): each plan
  is saved with `-out` and shown as JSON for every stack whose plan exited 0
  or 2. After the loop the run extracts declared and live, compares them, and
  pushes with every planned stack in scope. A stack whose plan failed keeps
  its previous Declared Edges.
- A failure in the graph step prints one line and exits 0: it never fails an
  apply or changes a stack's drift verdict (`refresh.never-blocks-ci`). The
  token comes from `vault kv get -field=ingest_token secret/goldmane-edge-aggregator`
  with the `ci` role.

The graph's age is `generated_at`; with no infra change for days it stays old,
which is expected.

### Edge drift in the drift report

The nightly run compares Declared and Live Edges by `(src, dst, via)`. A
live-only edge (for example an ExternalSecret created by hand) or a
declared-only edge goes into the owning stack's section of the drift report,
with its provenance (`<Kind>/<namespace>/<name>` or the resource address), and
counts that stack as drifted. The existing `drift_stack_age_hours` gauge, and
so `DriftUnaddressed`, then alerts on it like Terraform drift. The owning stack
comes from `stack_namespace`; a finding in a namespace no stack owns is
reported under the pseudo-stack `_edges`. Observed Edges never count as drift.

To clear it: declare the object in its stack, or delete the hand-made one.
The next nightly run drops the finding. `scripts/tg plan <stack>` shows
"No changes" for Edge drift, so a clean plan does not mean the alert is stale,
and `_edges` has no plan at all.

### Readers

- **`homelab edges --dependents <service> [--hops 1-3] [--json]`**: one row per
  Dependent with its hop, edge kinds and `via` (`docs/agents/homelab-cli.md`).
- **alert-fixer prompt**: claude-agent-service adds each alerting namespace's
  dependencies and Dependents, one hop each, with the graph's age. On a fetch
  failure it logs and builds the prompt without the section.
- **Blast-radius hook** (`scripts/workstation/agent-hooks/blast-radius.py`,
  PreToolUse on `Bash`, Claude Code and Codex): before `homelab tf` or
  `scripts/tg` `apply|destroy`, `kubectl delete|rollout restart|scale|drain|cordon`,
  `helm install|upgrade|uninstall`, `homelab restart hold|release` and
  `homelab maintenance start|end`, it adds a note naming the target, up to 15
  direct Dependents with their kinds, the count of the rest and of second-hop
  Dependents, and the graph's age. It never blocks. It fetches with
  `If-None-Match` from `$SERVICE_GRAPH_URL` (2 s limit) and keeps the last
  good copy in `$XDG_CACHE_HOME/agent-hooks/service-graph.json`. **It is switched
  off**: its `hooks.json` entry lands only in the commit that records a
  passing blind eval (`docs/benchmarks/service-graph-eval/`, at least 4 of 20
  more correct answers with the graph; `eval.threshold`). The 2026-12-28 run
  scored 4 with the graph and 6 without, and 4 against 4 after the graph fix (`verdict.md`), so only the CLI and the
  prompt section reach agents.

## Monitoring & health (infra #61)

The aggregator pod has **no `/metrics` endpoint** — health is inferred from
kube-state-metrics. Three complementary signals (memory ids 6598, 6599;
see also [monitoring.md → Security Alerts](../architecture/monitoring.md#security-alerts-wave-1--planned-beads-code-8ywc)):

| Signal | What | Where |
|---|---|---|
| **`AggregatorDown`** | `kube_deployment_status_replicas_available{namespace="goldmane-edge-aggregator",deployment="goldmane-edge-aggregator"} < 1` for 15m → warning | Prometheus alert group `Network Observability (Goldmane)` in `stacks/monitoring/modules/monitoring/alert_rules/network-observability-goldmane.yaml`; reaches whoever chose it on notify.viktorbarzin.me |
| **`DigestFailing`** | `kube_job_status_failed{...job_name=~"goldmane-edges-digest.*"} > 0` within 24h, for 30m → warning | same alert group → `#alerts` |
| **cluster-health #48** | `check_goldmane_aggregator` reads the Deployment's `Available` condition (missing or not-Available → FAIL) | `scripts/cluster_healthcheck.sh` (human / `--quiet` / `--json` modes; emits `goldmane_aggregator`) |

The two alert layers are deliberately complementary: `AggregatorDown` →
**no new edges land** in the DB; `DigestFailing` → **edges still land but nobody
is told**. A freshness probe (#61b) was intentionally skipped — `AggregatorDown`
is the agreed floor.

## Troubleshooting

**Whisker UI 502 / unreachable.** The additive
`kubernetes_network_policy_v1.whisker_allow_traefik` is missing or the
operator's default-deny `whisker` NP regenerated — re-apply `stacks/calico`.
To test the gate without DNS, use
`curl -sSI --resolve whisker.viktorbarzin.me:443:10.0.20.203 https://whisker.viktorbarzin.me`
(expect a 302 to Authentik — the gate working).

**Whisker UI empty (but reachable — 302s to Authentik fine).** ROOT CAUSE (the
2026-06-28 incident): the operator's own `whisker` NetworkPolicy is
policyTypes:[Ingress,**Egress**], and its egress allows DNS only to the kube-dns
*pods* (podSelector `k8s-app=kube-dns`). But whisker-backend resolves
`goldmane.calico-system.svc` via the kube-dns **ClusterIP** (10.96.0.10), and
**Calico drops UDP DNS to a ClusterIP under a podSelector-only egress rule**.
Verified: from the whisker pod's netns, ClusterIP DNS = 100% timeout while direct
kube-dns *pod-IP* DNS = OK, and a pod with no egress policy resolves fine.
whisker-backend resolves goldmane ONCE in the brief startup window before the
policy programs, holds its long-lived gRPC stream, and only re-resolves when that
stream breaks (e.g. a node-reboot blip) — at which point the blocked ClusterIP
DNS wedges its Go resolver (`failed to stream flows` / `code = Unavailable: dns
... i/o timeout` forever) and the UI goes blank. The durable **aggregator is a
SEPARATE pod in its own (unrestricted) namespace** and is unaffected.

FIX (applied 2026-06-28): `kubernetes_network_policy_v1.whisker_allow_dns_clusterip`
(`stacks/calico`) — an additive egress NP allowing whisker → the kube-dns
ClusterIP (`10.96.0.10/32`) on 53/UDP+TCP; k8s egress policies are additive so
the operator NP is untouched. Backstop: the `whisker-watchdog` CronJob restarts
the pod if it ever wedges for another reason. Immediate manual heal:
`kubectl -n calico-system delete pod -l k8s-app=whisker`. Diagnose by comparing,
from the whisker pod's netns, `nslookup goldmane.calico-system.svc.cluster.local
10.96.0.10` (the ClusterIP — times out if the NP fix is missing) against the same
query aimed at a kube-dns *pod IP* (always works).

**No new `last_seen` updates / `AggregatorDown` firing.** Check the `aggregate`
pod logs (`kubectl logs -n goldmane-edge-aggregator deploy/goldmane-edge-aggregator`).
Common causes, in order:
1. **Stale mTLS cert** — the operator rotated `whisker-backend-key-pair` and the
   `goldmane-client-tls` ExternalSecret has not synced yet; force a sync (see the
   cert-reuse note above). Symptom: TLS
   handshake / `Flows.Stream` errors.
2. **Stale DB password** — the 7-day Vault rotation bounced the credential but
   the pod kept the old one. The Deployment carries
   `secret.reloader.stakater.com/reload: goldmane-edges-db-creds`; if it's not
   restarting on rotation, verify the Reloader annotation and the ExternalSecret.
3. **Goldmane restarted** — the in-memory window was lost (expected); the stream
   reconnects automatically and resumes upserting. No data loss in the DB
   (only the sub-hour live window in Whisker is gone).

**Digest never posts / `DigestFailing` firing.** Inspect the most recent
`goldmane-edges-digest-*` Job (`kubectl get jobs -n goldmane-edge-aggregator`;
`kubectl logs job/<name>`). The CronJob's `ttl_seconds_after_finished=86400` GCs
pods after a day, so check soon after a failed run. With `SLACK_WEBHOOK_URL`
empty the binary forces a dry-run (no post) — verify the `goldmane-edges-slack`
ExternalSecret resolved. A dry run / smoke test: run the image with `args:
["digest"]` + `DRY_RUN=1` to print the message instead of POSTing.
> Resolved (2026-06-28): the digest posts cleanly to `#alerts`
> (`lastSuccessfulTime` current, `DigestFailing` clear; e.g. the 2026-06-28 08:00
> London run reported "8 new edges in last 24h"). The 2026-06-25 failures were
> the `#security` channel override returning HTTP 404 — the shared
> `alertmanager_slack_api_url` webhook's Slack app isn't a member of `#security`;
> consolidating all Slack output to `#alerts` fixed it.

**No edges at all in the table.** Confirm Goldmane is enabled
(`kubectl get goldmane,whisker -A`) and `calico-node` rolled with the
`FELIX_FLOWLOGSGOLDMANESERVER` env; confirm the `goldmane-edges-db-init` Job
completed; confirm the aggregator pod is `Running` and not `ImagePullBackOff`
(ghcr allowlist).

**Service graph empty or old.** `curl -s https://service-graph.viktorbarzin.me/v1/graph | jq .declared_at,.live_at`.
Null means no ingest has landed: read the graph step in the last `default.yml`
or drift-detection pipeline, which prints one line on failure. A 401 there
means the `ingest_token` in Vault and the pod's `INGEST_TOKEN` differ; the
pod picks up a new token through Reloader. A 403 from the host means the
caller is outside the home LANs.

## Related
- [ADR-0065 — Service dependency graph](../adr/0065-service-dependency-graph-from-drift-detection.md)
- [ADR-0014 — Service identity & east-west observability](../adr/0014-service-identity-and-east-west-observability.md)
- [security.md — NetworkPolicy Default-Deny Egress + east-west flow observability](../architecture/security.md)
- [monitoring.md — east-west flow observability + alerts](../architecture/monitoring.md)
- [wave1-egress-observation-2026-09-04.md](../architecture/wave1-egress-observation-2026-09-04.md)
- `CONTEXT.md` glossary — **Service identity**, **Goldmane / Whisker**
- Code: `~/code/goldmane-edge-aggregator` (`README.md`, `DEPLOY.md`); stacks
  `stacks/goldmane-edge-aggregator`, `stacks/calico`
