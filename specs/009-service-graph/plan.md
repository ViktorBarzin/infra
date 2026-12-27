# Implementation Plan: Service dependency graph

**Branch**: `wizard/service-graph` | **Date**: 2026-12-27 | **Spec**: [spec.md](spec.md) | **Decision record**: ADR-0065

## Summary

CI turns plan and state JSON into Declared Edges and reads the cluster for Live Edges. It sends both to the Goldmane edge aggregator, which stores them beside the Observed Edges and serves the merged graph as one JSON document. Three readers use that document: `homelab edges --dependents`, a PreToolUse hook for Claude Code and Codex, and the alert-fixer prompt. Edge drift goes into the nightly drift report as drift of the owning stack.

## Technical context

| | |
|---|---|
| Extractor | Python 3 standard library only, `scripts/service-graph/` in infra. It runs in the `infra-ci` image (Alpine, python3, kubectl, jq, no Postgres client) |
| Aggregator | Go, own repo `~/code/goldmane-edge-aggregator`. It adds an HTTP server, a migration and an ingest handler. Built by GitHub Actions, deployed by Woodpecker `kubectl set image` (ADR-0002) |
| CLI | Go, `cli/` in infra. `--dependents` reads the graph endpoint over HTTP, not psql |
| Hook | Python 3 standard library, `scripts/workstation/agent-hooks/blast-radius.py`. Installed by `playbooks/devvm.yml` like the other hooks |
| Prompt | Python, `claude-agent-service/app/alert_fixer/prompt.py` |
| Storage | `goldmane_edges` database on the shared CNPG cluster: new tables `config_edge` and `stack_namespace` |
| Tests | pytest for the extractor, hook and prompt; `go test` for the aggregator and CLI. Each acceptance scenario's test names its spec ID |
| Scale | About 206 stacks, about 300 namespaces, a few thousand edges. The JSON document stays under 1 MB |

## Constitution check

| Principle | How the plan meets it |
|---|---|
| I. Declared state | Service, ingress, ExternalSecret and the CI steps are Terraform and pipeline code. The ingest token lives in Vault |
| II. Public repo | The token value stays in Vault at `secret/goldmane-edge-aggregator`, property `ingest_token`. The graph holds no credentials, only namespaces, resource addresses and the NFS server address, which `config.tfvars` already publishes |
| III. Docs move | `docs/architecture/goldmane-edges.md` (or the existing Goldmane doc), `docs/runbooks/goldmane-flow-trail.md`, `docs/architecture/ci-cd.md`, `docs/agents/homelab-cli.md`, the three agent definitions and the service catalogue change in the same commits |
| IV. Test first | Every code unit below starts with a failing test |
| V. Budget outside calls | No outside API. The hook makes one request to an internal host per mutating command, with a 2 s limit |

## Design

### Data (`data-model`)

```
config_edge(src text, dst text, kind text check (kind in ('declared','live')),
            via text,          -- 'nfs' | 'vault' | 'database' | 'authentik'
            provenance text,   -- resource address, or kind/namespace/name
            stack text null,   -- declared only: the stack it came from
            written_at timestamptz,
            primary key (src, dst, kind, via, provenance))
stack_namespace(stack text, namespace text, written_at timestamptz, primary key (stack, namespace))
graph_meta(key text primary key, value text)   -- declared_at, live_at
```

Observed Edges stay in `edge` and are read as `src_ns -> dst_ns` where `action = 'allow'` and neither end is `-`. Goldmane writes `-` for an end outside any namespace (a node, `pub`, `pvt`).

### Ingest contract (`graph.ingest`)

`PUT /v1/config-edges` with `Authorization: Bearer <ingest_token>`:

```json
{"scope": {"stacks": ["monitoring"], "live": true},
 "declared": [{"src":"monitoring","dst":"dbaas","via":"database","provenance":"stacks/monitoring: module.monitoring.kubernetes_manifest.grafana_pg_db_creds","stack":"monitoring"}],
 "live": [{"src":"monitoring","dst":"dbaas","via":"database","provenance":"ExternalSecret/monitoring/grafana-pg-db-creds"}],
 "stack_namespaces": {"monitoring": ["monitoring"]}}
```

The full fixture and the field table are in `contracts/ingest.example.json` and `contracts/README.md`. Declared provenance is `stacks/<stack>: <address>`, with the plan JSON `address` verbatim, including module path and `for_each` keys. Live provenance is `<Kind>/<namespace>/<name>`; for NFS both sides name the PVC, because the PV has no namespace. Timestamps are RFC 3339 UTC with `Z` and whole seconds. Edges with `src == dst` are dropped by the extractor.

In one transaction, the aggregator deletes the Declared Edges and the stack ownership of each stack in `scope.stacks`, and every Live Edge when `scope.live` is true. Then it inserts the body and sets `declared_at` (when `scope.stacks` is non-empty) and `live_at` (when `scope.live` is true). It answers 204. A missing or wrong token gets 401, and a body that breaks a rule gets 400: a `declared[].stack` outside `scope.stacks`, a stack in scope with no `stack_namespaces` key, a non-empty `live` with `scope.live` false, an unknown `via`, or a declared `src` in `p-*`. 400 and 401 write nothing.

### Graph contract (`graph.endpoint`)

`GET /v1/graph` returns:

```json
{"generated_at": "2026-12-27T12:16:00Z", "declared_at": "2026-12-27T11:03:55Z", "live_at": "2026-12-27T11:03:55Z",
 "edges": [{"src":"forgejo","dst":"dbaas","kinds":["declared","live","observed"],"via":["database"]},
           {"src":"immich","dst":"redis","kinds":["observed"],"via":[]}],
 "stack_namespaces": {"forgejo": ["forgejo"]}}
```

The full fixture is `contracts/graph.example.json`. `generated_at` is when the content last changed: the latest of `declared_at`, `live_at` and the newest `first_seen` among the Observed Edges included. It is not the request time; a per-request time would change the body, and so the `ETag`, on every call, and no `If-None-Match` would ever match. `declared_at` and `live_at` are null before the first ingest of each. Edges are sorted by `src`, then `dst`; `kinds`, `via`, the `stack_namespaces` keys and their values are sorted, so equal content gives equal bytes. `via` is `[]` for an observed-only pair.

The `ETag` is a hash of the body. A matching `If-None-Match` gets 304. The aggregator listens on `:8080`, behind Service `goldmane-edge-aggregator.goldmane-edge-aggregator:8080`. For the devvm there is an `ingress_factory` host `service-graph.viktorbarzin.me` with `dns_type = "internal"`, `traefik-home-lans-only@kubernetescrd` and no auth. Its comment says why: read-only topology, internal LB only.

### Extractor (`scripts/service-graph/extract.py`)

- `declared <stack>=<show.json>...`: reads plan or state JSON and walks `planned_values` (plan) or `values` (state) through every child module.
  - `kubernetes_persistent_volume` with `spec[0].persistent_volume_source[0].csi[0].driver == "nfs.csi.k8s.io"`: the target is `nfs:<...csi[0].volume_attributes.server>`. The PV has no namespace, so the source is the namespace of the `kubernetes_persistent_volume_claim` whose `spec[0].volume_name` is the PV's `metadata[0].name` (`modules/kubernetes/nfs_volume` makes both), and the provenance is that PVC's address. Live: `spec.csi.volumeAttributes.server`, source and provenance from `spec.claimRef`. Two servers exist today: `192.168.1.127` (96 PVs) and `192.168.1.13` (navidrome).
  - `kubernetes_manifest` of kind `ExternalSecret`: the source is `manifest.metadata.namespace`, the store `manifest.spec.secretStoreRef.name`. Store `vault-database` means target `dbaas` via `database`: its keys are `static-creds/pg-<role>` and `static-creds/mysql-<role>`, relative to the `database` mount, and both engines run in `dbaas`. Stores `vault-kv`, `vault-tenant` and `cloud-vault` mean target `vault` via `vault`. Any other store, such as the kubernetes-provider `calico-system` SecretStore, gives no edge.
  - `kubernetes_ingress_v1` whose `traefik.ingress.kubernetes.io/router.middlewares` annotation lists `traefik-authentik-forward-auth@kubernetescrd` or `traefik-authentik-forward-auth-public@kubernetescrd`: target `authentik`.
  - `kubernetes_namespace` / `kubernetes_namespace_v1` gives stack ownership. Sources in `p-*` are dropped (`declared.no-cloud`).
- `live`: one `kubectl get pv,pvc,externalsecrets.external-secrets.io,ingress -A -o json` and the same rules over live objects.
- `drift <declared.json> <live.json>`: live-only and declared-only by `(src, dst, via)`. Each finding gets the owning stack from `stack_namespace`, or `(unowned)`.
- `push`: sends the body to the ingest endpoint with the token from `vault kv get -field=ingest_token secret/goldmane-edge-aggregator`. A failure prints one line and exits 0 (`refresh.never-blocks-ci`).

### CI

- `drift-detection.yml`: planning adds `-out=$PLANS/$stack.tfplan`, then `scripts/tg show -json $stack.tfplan > $PLANS/$stack.json`, only for stacks whose plan exit is 0 or 2 (`refresh.nightly`). After the loop: `extract.py declared`, `extract.py live`, `extract.py drift`, then `push` with every planned stack in scope. Then `drift-report.py` reads `$PLANS/edge-drift.json`, adds the findings to each owning stack's section, and counts a stack with Edge drift as drifted. The existing `drift_stack_age_hours`, and so `DriftUnaddressed`, then cover it (`drift.alert`). An `(unowned)` finding is reported under the pseudo-stack `_edges`.
- `default.yml`: after the apply loop, for each applied stack, `scripts/tg show -json > $stack.json` (state), then `declared`, `live` and `push` with those stacks in scope (`refresh.apply`). No drift step here.

### CLI (`cli.dependents`)

`homelab edges --dependents <svc> [--hops 1-3] [--json]` fetches `/v1/graph` and does a breadth-first walk over reversed edges. It prints `SERVICE  HOP  KINDS  VIA`. The walk is a pure function, tested on fixtures. A `homelab how` capability row goes in `cli/capabilities.go` (`docs.how`).

### Hook (`hook.*`)

`blast-radius.py`, PreToolUse, matcher `Bash`, timeout 5, harnesses `{"claude": "hook", "codex": "hook"}`.
1. Parse the command with `shlex`, splitting on `;`, `&&`, `||` and `|`. Match only the verbs in `hook.triggers`; anything else exits 0 silently.
2. Map to Services: a stack through `stack_namespaces`, kubectl through `-n`/`--namespace`, `ns <name>` or `namespace/<name>`. For drain/cordon, `kubectl get pods -A --field-selector spec.nodeName=<node> -o jsonpath` with a 1.5 s limit.
3. Fetch the graph with `If-None-Match` from `$SERVICE_GRAPH_URL` (default `https://service-graph.viktorbarzin.me/v1/graph`), 2 s limit. The cache is `$XDG_CACHE_HOME/agent-hooks/service-graph.json` plus its ETag.
4. Print `{"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": note}}` and never a permission decision. Any exception exits 0 with no output.

**Gating (`hook.gated`)**: the script and its tests ship with the feature, but its `hooks.json` entry is added only in the commit that records a passing eval.

### Prompt (`prompt.*`)

`app/alert_fixer/neighbours.py` fetches `/v1/graph` from the in-cluster Service with a 3 s limit and returns a fenced section per alerting namespace. `build_prompt` puts it before `OUTPUT_CONTRACT`. On failure it logs and returns an empty string.

### Eval (`eval.threshold`)

`docs/benchmarks/service-graph-eval/`:
- `questions.md`: 20 questions taken from `docs/post-mortems/`, each with the answer the post-mortem proves.
- `runs.tsv`
- `verdict.md`

A fresh subagent answers each question twice in a clean context: once with only the repo, once with the hook's note for the question's command added. A separate judge subagent grades both answers against the post-mortem without knowing which run used the graph. The hook ships if the graph run wins by at least 4.

## Work order

Each step ends in a state that can be checked.

1. **Aggregator**, in its own repo: migration and store functions, `GET /v1/graph`, `PUT /v1/config-edges` (tests first). Push, then watch GHA and the Woodpecker deploy.
2. **Infra stack**: port, Service, internal ingress, ingest token ExternalSecret, Vault `ingest_token` value. Apply, then curl `/v1/graph` from the devvm (observed only).
3. **Extractor and tests** on fixture JSON. Run it locally against real `tg show -json` output from 3 stacks and the live cluster, and push once by hand to check the round trip.
4. **CI wiring** in `drift-detection.yml`, `default.yml` and `drift-report.py` (tests). Trigger a manual drift-detection run, then read the graph and the report.
5. **CLI** `--dependents` and the `how` row. Run the built binary against the live graph.
6. **Prompt section** in claude-agent-service (tests), then deploy.
7. **Hook** and its tests, not yet in `hooks.json`.
8. **Eval**. If it passes: add the hooks.json entry, re-render, apply `devvm.yml` with `--check --diff` first, and check a real `kubectl rollout restart --dry-run` shows the note.
9. **Docs, agent definitions, catalogue, ADR status to accepted, spec status.**
