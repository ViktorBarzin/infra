# Implementation Plan: Maintenance window

**Branch**: `wizard/maintenance-default-move` | **Date**: 2026-12-22 (amends the plan of 2026-12-21) | **Spec**: [spec.md](./spec.md)

## Summary

The first build (2026-12-21) made `check`, `start`, `end`, `abort`, `purge`, the gate, the Island and the 12 h alert for two listed apps. This amendment turns the allow list into an exclude list. `check` and `start` now compute the moved set: every Deployment outside the excluded and platform namespaces that passes **move.rules**, workers included. Each **Twin** gets the PriorityClass of its **Island tier**, and the scheduler packs the Precision at `start`. The **Island** gains an empty Redis, a port 6432 forwarder for Authentik's database, an Authentik server **Twin**, and three new jobs for `island-proxy`: forward auth, path routing and sibling Service names. The gate gets simpler: while a window is open it refuses every stack and every deploy, so it no longer reads the list.

## Technical Context

**Language/Version**: Go 1.26 in `cli/`, with `k8s.io/api` and `k8s.io/apimachinery` v0.35 types and `sigs.k8s.io/yaml`, over the `kubectl` binary and the `vault` CLI; Python 3 stdlib for the gate; HCL (OpenTofu via Terragrunt)

**Primary Dependencies**: kubectl and the caller's kubeconfig, the vault CLI and the caller's token, the Cloudflare API (global key from `secret/platform`), HA London's REST API, Prometheus for database sizes, and the live CNPG, Garage, Redis, Authentik, cloudflared and Caddy images

**Storage**: Vault `secret/maintenance` (`active`, `started_at`, `state`, which now holds the moved set, tiers and hostPorts); Workers KV namespace `maintenance-marker`, key `active`; `/var/lib/state/island` and `/var/lib/state/local-path` on the Precision's State volume

**Testing**: `cd cli && go test ./...`; `python3 -m pytest -q scripts/maintenance_gate_test.py scripts/test_tg_lock_timeout.py`; `python3 scripts/first_party_deploy_test.py`. Outside systems are fakes in `*_fakes_test.go`; new fixtures in `cli/testdata/maintenance/` cover a worker without a Service, a sibling over HTTP, a forward-auth host, a host with two Deployments, an asyncpg URL, split database values and an email sender value. The live proof is `check` against the cluster (outcome.check-set), then the drill.

**Constraints**:

- `check` changes nothing and prints no Secret value (check.read-only).
- Each step reads live state first and is skipped when done (start.resumable).
- The gate fails closed and makes no outside call when the Vault marker reads clear and KV is unreachable only because its namespace is missing (gate.window-wide).
- A failed restore leaves the app on its **Twin** and keeps Island data (end.failure-keeps-twin, purge.explicit).
- Secret values never go to a public resolver (twin.scan).
- Each outside call is counted, made once, and the run stops at the first 401, 403 or 429. Database sizes come from one Prometheus query per `check`, not from Postgres.

## Design decisions

| Topic | Decision | Requirement |
|---|---|---|
| List shape | `exclude:` entries `{namespace, deployment?, reason}`. Platform namespaces are exclude entries with reason `platform`. `absent.shared` and `absent.namespaces.<ns>` hold names: a host, a `<svc>.<ns>` name, or `ns:<namespace>` for every Service of a namespace. `tiers.user_facing` and `tiers.internal` hold exception namespaces. `tunnels.<name>.domains` maps hosts to tunnels. Per-app `stack`, `host_port` and `allow` go away | list.excludes |
| Moved set | Walk every Deployment; drop excluded and platform namespaces and `p-*`; apply **move.rules**; repeat until stable, because a Deployment that stays can make a same-host Deployment stay | move.default, move.rules, move.siblings |
| Database size | One Prometheus query `cnpg_pg_database_size_bytes{cnpg_role="primary"}`; over 1 GiB stays | move.rules |
| Database finder | Match `postgres(ql)?(\+\w+)?://`; also read `*_HOST`/`*_NAME`/`*_USER`/`*_PASSWORD`/`*_PORT` groups that share a prefix, including `AUTHENTIK_POSTGRESQL__*`, and `DATABASE_HOST`/`DATABASE_NAME`; the role password comes from the URL or the matching `*_PASSWORD` value, and from the role's vault-database Secret only when neither has one. This also lets alexa-assistant, ha-fleet and ntfy move with no change to those apps | move.db-detect |
| Scan false positives | Skip values inside `Name <address>` and `user@host` forms, and dotted names whose first label is a JavaScript identifier followed by `(` or `.` | twin.scan |
| Hosts | Read `ingressroutes.traefik.io` `Host(...)` rules as well as Ingress rules | move.hosts |
| Sibling names | Each **Twin** with a Service gets a hostPort per Service port, from 18100 up, in sorted order, kept in the Vault state. Siblings' Service names get `hostAliases` to the node IP. `island-proxy` listens on the node IP on each such Service port over plain HTTP and routes by Host to the hostPort. A non-HTTP Service port called by a sibling makes the caller stay | move.sibling-names, twin.names |
| Tiers | PriorityClasses `maintenance-island` (1500000, existing), `maintenance-user-facing` (1450000), `maintenance-internal` (1400000), all PreemptLowerPriority and above `gpu-workload-first` | tier.classes |
| Placement | `start` creates all **Twins** after the Island services; it waits up to 5 minutes for the scheduler to settle, then lists Pending **Twins** in its output and in the Vault state | tier.placement |
| Copy order | Databases, PVCs and buckets in tier order, then by namespace name | start.db-order |
| Redis | `island-redis`: the live Redis image, `hostNetwork`, port 6379, no persistence. `hostAliases` cover every Service name in namespace `redis` | island.redis-empty |
| Authentik database | `island-postgres` gets a second container, a TCP forwarder from node IP port 6432 to 5432, so `pgbouncer.authentik:6432` works with no value rewritten. `start` creates role `authentik` with the password from the app's Secret | island.services, twin.names |
| Authentik | The `goauthentik-server` **Twin**, 1 replica, highest tier, host `authentik.viktorbarzin.me`. The worker and outposts stay in Sofia. Remove the unused `AUTHENTIK_REDIS__HOST` from `stacks/authentik` | island.services, island.authentik-no-worker |
| Forward auth | For each moved host that Sofia classes forward-auth, the Caddyfile strips `X-Authentik-*`, sends `/outpost.goauthentik.io/*` to the Authentik **Twin**, then `forward_auth` with `uri /outpost.goauthentik.io/auth/caddy` and the documented `copy_headers`, then proxies to the **Twin** | island.forward-auth |
| Path routing | A host with several Deployments gets one `handle` per Ingress path, longest prefix first | island.path-routing |
| Gate | `scripts/maintenance-gate.py` reads only the two markers. Set or unreadable: refuse every state verb and every deploy. It no longer parses the list | gate.window-wide |
| Rename | **Listed app** becomes **Moved app** in CLI output, docs and comments; Go identifiers keep their `mt` prefix | spec terms |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| I. Declared state only | The two new PriorityClasses are Terraform in `stacks/opportunistic-nodes/island.tf`. Window objects stay transient, created and removed by the CLI under the exception ADR-0053 approved. The one app fix, a memory limit for jsoncrack, is Terraform in its stack. |
| II. Public repo | The list holds no secret. Fixtures use fake values and the existing `.gitleaksignore` pattern. `check` prints Secret names, never values. |
| III. Docs move with the system | `docs/architecture/maintenance-window.md`, `docs/runbooks/maintenance-window.md`, `cli/README.md`, `docs/agents/homelab-cli.md`, `AGENTS.md`, `docs/agents/ci-cd.md` (gate now window-wide), ADR-0054 and `GLOSSARY.md` change with the code. |
| IV. Test first | The moved-set walk, tier rule, database finder, scan false positives, IngressRoute hosts, Caddyfile generation, Redis and forwarder pods, and the gate get tests before code. Each test names the requirement ID it covers. |
| V. Budget outside calls | No new outside calls. `check` adds one Prometheus query, which is in-cluster. Marker reads stay at 2 Cloudflare calls. |

## Stages

| # | Stage | Done when |
|---|---|---|
| 1 | List format, moved-set walk, database finder, scan fixes, IngressRoute hosts, tiers and the `check` report | `check` against the live cluster moves the 36 approved Deployments with their headless siblings and reports only the Precision as a blocker (outcome.check-set) |
| 2 | Gate made window-wide; `first-party-deploy` refuses every target during a window | gate tests pass; any stack is refused with a fake set marker |
| 3 | Island additions: `island-redis`, the 6432 forwarder, the Authentik **Twin**, Caddy forward auth, path routing and sibling listeners; tier-ordered copy and Pending report in `start`; PriorityClasses in Terraform | Go tests cover each part; `opportunistic-nodes` plans to two added PriorityClasses and applies |
| 4 | jsoncrack memory limit; remove Authentik's unused Redis setting | each stack plans to the intended change and applies; `check` moves jsoncrack, alexa-assistant, ha-fleet and ntfy |
| 5 | Rename to **Moved app** and doc updates | no "Listed app" left outside ADR-0053 and old plans |
| 6 | London visit: plug chosen and named in the list, BIOS WakeOnAc, Ubuntu as the GRUB default, `dell-worker` rejoined | `check` has no blocker; the plug wakes the Precision to Ready |
| 7 | The drill from design section 9, now with Authentik sign-in and one forward-auth host | every pass condition in the runbook holds (outcome.drill); both Authentik copies timed (outcome.signin-down) |
| 8 | The first real window | moved apps stay up while the R730 is off, each down for about a minute at `start` and at `end` (outcome.minute-down) |

## Project Structure

```text
maintenance-apps.yaml                                 exclude list, absent services, tier exceptions, settings
cli/maintenance_contract.go                           shared types, tier classes, constants
cli/maintenance_list.go                               list parser and checks
cli/maintenance_set.go                                new: the moved-set walk and tier rule
cli/maintenance_source.go                             live reads, now with IngressRoutes and database sizes
cli/maintenance_twin.go, cli/maintenance_scan.go      Twin generator, database finder, scan
cli/maintenance_island.go                             island pods (Redis, forwarder), Caddyfile
cli/maintenance_adapters.go                           kubectl, Vault, Workers KV, HA, DNS, Prometheus, public HTTP
cli/cmd_maintenance_check.go                          check and its report
cli/maintenance_start.go, maintenance_end.go          tier order, Pending report
cli/maintenance_abort.go, maintenance_purge.go        unchanged apart from the moved set
cli/*maintenance*_test.go, cli/testdata/maintenance/  tests and fixtures
scripts/maintenance-gate.py, scripts/maintenance_gate_test.py      window-wide gate
scripts/first-party-deploy.sh, scripts/first_party_deploy_test.py  refuse every target in a window
stacks/opportunistic-nodes/island.tf                  two new PriorityClasses
stacks/authentik/modules/authentik/main.tf            drop AUTHENTIK_REDIS__HOST
stacks/jsoncrack/                                     memory limit
docs/adr/0054-*.md, GLOSSARY.md, docs/architecture/maintenance-window.md, docs/runbooks/maintenance-window.md
cli/README.md, docs/agents/{homelab-cli,ci-cd}.md, AGENTS.md
specs/005-maintenance-window/{spec,plan}.md
```
