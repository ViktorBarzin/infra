# Service graph contracts

Shared fixtures for the aggregator, extractor, CLI, hook and prompt. Every implementer tests against these two files. Terms are in `GLOSSARY.md`, section "Service dependency graph". Requirement IDs are in `../spec.md`.

| File | Request |
|---|---|
| `ingest.example.json` | `PUT /v1/config-edges` body, sent by `extract.py push` (`graph.ingest`) |
| `graph.example.json` | `GET /v1/graph` body, served by the aggregator (`graph.endpoint`) |

The two agree: `graph.example.json` is the graph after `ingest.example.json` lands on top of earlier ingests of the other stacks. Its Live Edges are exactly the ingest's `live` list, and the Declared Edges of `dbaas`, `immich` and `monitoring` are exactly its `declared` list.

## Common rules

- **Edge direction**: `src` depends on `dst`. The Dependents of X are the `src` of every edge whose `dst` is X. An Observed Edge points the way the traffic flows, so `traefik -> immich` means traefik sends requests to immich.
- **Service names** (`service.key`): a namespace, or `<kind>:<address>` for a dependency outside the cluster. The only outside kind today is `nfs`, for example `nfs:192.168.1.127`. A second NFS server exists: `navidrome-music` mounts from `192.168.1.13`.
- **No self-edges**: an edge with `src == dst` is dropped. Example: dbaas's own `pg-restore-test-creds` reads `vault-database`.
- **Timestamps**: RFC 3339 in UTC with a `Z` suffix and whole seconds, such as `2026-12-27T11:03:55Z`. Not `+00:00`, no fractions.
- **`kinds` enum**: `declared`, `live`, `observed`.
- **`via` enum**: `nfs`, `vault`, `database`, `authentik`. Observed Edges have no `via`.

| `via` | Target | Comes from |
|---|---|---|
| `nfs` | `nfs:<server>` | A PVC bound to a PV with CSI driver `nfs.csi.k8s.io`. The server is the PV's `volumeAttributes.server` |
| `database` | `dbaas` | An ExternalSecret whose store is `vault-database`. Its keys are `static-creds/pg-<role>` (46 in the repo) and `static-creds/mysql-<role>` (6); both databases run in `dbaas` |
| `vault` | `vault` | An ExternalSecret whose store is `vault-kv`, `vault-tenant` or `cloud-vault` (Cloud's per-Project store in `p-*`). The `calico-system` SecretStore uses the kubernetes provider and gives no edge |
| `authentik` | `authentik` | An Ingress whose `traefik.ingress.kubernetes.io/router.middlewares` lists `traefik-authentik-forward-auth@kubernetescrd` or `traefik-authentik-forward-auth-public@kubernetescrd` |

## Ingest body

| Field | Type | Meaning |
|---|---|---|
| `scope.stacks` | string[] | Stacks whose Declared Edges and stack ownership this request replaces. A stack is a directory name under `stacks/`, such as `dbaas` or `servarr` |
| `scope.live` | bool | `true` replaces every Live Edge. `false` leaves Live Edges alone, and `live` must then be empty |
| `declared[]` | object[] | Declared Edges of the stacks in scope |
| `declared[].src`, `.dst` | string | Service names. `src` never starts with `p-` (`declared.no-cloud`) |
| `declared[].via` | enum | See above |
| `declared[].provenance` | string | `stacks/<stack>: <address>`, where `<address>` is the plan JSON `address` verbatim, with module path and `for_each` keys. For NFS it is the PVC, which lives in the source namespace |
| `declared[].stack` | string | The stack the plan came from. Must be in `scope.stacks` |
| `live[]` | object[] | Live Edges, read from the cluster in the same run |
| `live[].provenance` | string | `<Kind>/<namespace>/<name>` of the object: `ExternalSecret`, `PersistentVolumeClaim` (from the PV's `claimRef`) or `Ingress` |
| `stack_namespaces` | map string to string[] | Namespaces each stack's Terraform creates. Every stack in `scope.stacks` appears as a key, with `[]` when it creates none |

Response: 204 on success, 400 on a body that breaks a rule above, 401 on a missing or wrong token. 400 and 401 write nothing. The replace runs in one transaction.

## Graph body

| Field | Type | Meaning |
|---|---|---|
| `generated_at` | timestamp | When the graph's content last changed: the latest of `declared_at`, `live_at` and the newest `first_seen` of an included Observed Edge. It is not the request time, so an unchanged graph gives the same body and the same `ETag` |
| `declared_at` | timestamp or null | Time of the last ingest that carried a non-empty `scope.stacks`. Null before the first one |
| `live_at` | timestamp or null | Time of the last ingest with `scope.live: true`. Null before the first one |
| `edges[]` | object[] | One entry per `(src, dst)` pair, merged over all kinds. Sorted by `src`, then `dst` |
| `edges[].kinds` | enum[] | Every kind that has this pair, sorted |
| `edges[].via` | enum[] | The union of `via` over its Declared and Live Edges, sorted. `[]` for an observed-only pair. Each target has one `via` today, so the list holds at most one value |
| `stack_namespaces` | map string to string[] | Stack ownership for every stack ever ingested. Keys and values sorted |

Observed Edges come from the `edge` table: `action = 'allow'`, and both `src_ns` and `dst_ns` are namespaces. Goldmane writes `-` for an end outside any namespace, such as a node, `pub` or `pvt`; those rows are dropped. Provenance and per-edge times stay in the database and the drift report; the graph does not carry them.

`ETag` is a hash of the body bytes. A matching `If-None-Match` gets 304 with no body.

## What the example shows

- **Cycles**: `dbaas -> vault` (declared, live) and `vault -> dbaas` (observed: the Vault database engine). Also `dbaas -> authentik` (the pgadmin and pma ingresses) and `authentik -> dbaas` (observed).
- **One Dependent, several kinds**: `forgejo -> dbaas` is declared, live and observed. `traefik -> authentik` is declared, live and observed.
- **Second hop**: the Dependents of `dbaas` at hop 1 are authentik, forgejo, immich, monitoring, nextcloud, p-fleet-boot and vault. At hop 2 they are redis (through vault) and traefik (through authentik, immich and vault). dbaas itself is excluded.
- **Live only**: `monitoring -> authentik`. The grafana and Prometheus ingresses come from Helm chart values, not from a `kubernetes_ingress_v1` resource, so the plan JSON holds no Declared Edge for them. `p-fleet-boot -> vault` is live only by design (`declared.no-cloud`).
- **Observed only**: `immich -> redis`. Immich reads its Redis user from Vault (`redis/users` through `vault-kv`), so the config edge points at `vault`, not at `redis`.
- **Stack owning two namespaces**: `dbaas` owns `dbaas` and `pg-restore-test`.
