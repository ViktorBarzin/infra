# Implementation Plan: Maintenance window

**Branch**: `wizard/maintenance-default-move` | **Date**: 2026-12-22 (amends the plan of 2026-12-21; Island tiers removed on 2026-12-27, ADR-0066) | **Spec**: [spec.md](./spec.md)

## Summary

The first build (2026-12-21) made `check`, `start`, `end`, `abort`, `purge`, the gate, the Island and the 12 h alert for two apps on an allow list. This amendment turns the allow list into an exclude list. `check` and `start` now compute the moved set: every Deployment outside the excluded and platform namespaces that passes **move.rules**, workers included. Each **Twin** gets its namespace's restart-group class from Kyverno, and the scheduler packs the Precision at `start`. Island tiers were removed on 2026-12-27 (ADR-0066). The **Island** gains an empty Redis, a port 6432 forwarder for Authentik's database, an Authentik server **Twin**, and three new jobs for `island-proxy`: forward auth, path routing and sibling Service names. The gate gets simpler: while a window is open it refuses every stack and every deploy, so it no longer reads the list.

## Technical Context

**Language/Version**: Go 1.26 in `cli/`, with `k8s.io/api` and `k8s.io/apimachinery` v0.35 types and `sigs.k8s.io/yaml`, over the `kubectl` binary and the `vault` CLI; Python 3 stdlib for the gate; HCL (OpenTofu via Terragrunt)

**Primary Dependencies**: kubectl and the caller's kubeconfig, the vault CLI and the caller's token, the Cloudflare API (global key from `secret/platform`), HA London's REST API, Prometheus for database sizes, and the live CNPG, Garage, Redis, Authentik, cloudflared and Caddy images

**Storage**: Vault `secret/maintenance` (`active`, `started_at`, `state`, which now holds the moved set and hostPorts); Workers KV namespace `maintenance-marker`, key `active`; `/var/lib/state/island` and `/var/lib/state/local-path` on the Precision's State volume

**Testing**: `cd cli && go test ./...`; `python3 -m pytest -q scripts/maintenance_gate_test.py scripts/test_tg_lock_timeout.py`; `python3 scripts/first_party_deploy_test.py`. Outside systems are fakes in `*_fakes_test.go`; new fixtures in `cli/testdata/maintenance/` cover a worker without a Service, a sibling over HTTP, a forward-auth host, a host with two Deployments, an asyncpg URL, split database values and an email sender value. The live proof is `check` against the cluster (outcome.check-set), then the drill.

**Constraints**:

- `check` changes nothing and prints no Secret value (check.read-only).
- Each step reads live state first and is skipped when done (start.resumable).
- The gate reads only the Vault marker and fails closed. It makes no Cloudflare call (gate.window-wide).
- A failed restore leaves the app on its **Twin** and keeps Island data (end.failure-keeps-twin, purge.explicit).
- Secret values never go to a public resolver (twin.scan).
- Each outside call is counted, made once, and the run stops at the first 401, 403 or 429. Database sizes come from one Prometheus query per `check`, not from Postgres.

## Design decisions

| Topic | Decision | Requirement |
|---|---|---|
| List shape | `exclude:` entries `{namespace, deployment?, reason}`. Platform namespaces are exclude entries with reason `platform`. `absent.shared` and `absent.namespaces.<ns>` hold names: a host, a `<svc>.<ns>` name, or `ns:<namespace>` for every Service of a namespace. `tunnels.<name>.domains` maps hosts to tunnels. Per-app `stack`, `host_port` and `allow` go away | list.excludes |
| Moved set | Walk every Deployment; drop excluded and platform namespaces and `p-*`; apply **move.rules**; repeat until stable, because a sibling that stays becomes an **Absent service** and can make a caller stay. A host whose Deployments partly stay still moves; `island-proxy` answers 503 on the staying paths | move.default, move.rules, move.partial-host, move.siblings |
| Switched off | A Deployment Sofia holds at 0 replicas without `sablier.enable=true` stays: a **Twin** would start what Terraform switched off. One that Sablier parks at 0 moves | move.rules |
| Database size | One Prometheus query `cnpg_pg_database_size_bytes{cnpg_role="primary"}`; over 1 GiB stays | move.rules |
| Database finder | Match `postgres(ql)?(\+\w+)?://`; also read `*_HOST`/`*_NAME`/`*_USER`/`*_PASSWORD`/`*_PORT` groups that share a prefix, including `AUTHENTIK_POSTGRESQL__*`, and `DATABASE_HOST`/`DATABASE_NAME`; the role password comes from the URL or the matching `*_PASSWORD` value, and from the role's vault-database Secret only when neither has one. This also lets alexa-assistant, ha-fleet and ntfy move with no change to those apps | move.db-detect |
| Scan false positives | Skip a value that is one email address and the domain of `user@host` and `Name <user@host>`. Skip a dotted word followed by `(`, such as `self.send(`. A two-label `<x>.<ns>` counts only when `<x>` is a Service in namespace `<ns>`, and a name no rule classes is resolved only when it has a public suffix | twin.scan |
| Hosts | Read `ingressroutes.traefik.io` `Host(...)` rules as well as Ingress rules | move.hosts |
| Sibling names | Each **Twin** with a Service gets a hostPort per distinct target port, from 18100 up, apps by name, then by port, kept in the Vault state. Siblings' Service names get `hostAliases` to the node IP. `island-proxy` listens on the node IP on each such Service port over plain HTTP and routes by Host to the hostPort. A listener strips `X-Authentik-*` and answers 403 outside the Calico IPv4 pod pools and the node IP, because the LAN reaches the node IP. It admits the whole pool, as `pg_hba` does, because Calico gives the Precision another block as its pods grow. Port 443 gets no listener. An HTTP port the Precision already uses (SSH, DNS, BGP, the Island pods, the hostNetwork DaemonSets) is a window blocker. A non-HTTP Service port called by a sibling makes the caller stay | move.sibling-names, twin.names |
| Priority | Twins and Island pods set no class. Kyverno gives each pod its namespace's restart-group class; namespace `island` is in group `1-critical` (ADR-0066) | twin.class-from-group, island.services |
| Placement | `start` creates all **Twins** after the Island services; it waits up to 5 minutes for the scheduler to settle, then lists Pending **Twins** in its output and in the Vault state. The local and public gates skip a host whose `/` goes to a Pending **Twin** or to a Deployment that stays | tier.placement |
| Copy order | Databases, PVCs and buckets with the Authentik server first, then by restart group, then by namespace name | start.db-order |
| Redis | `island-redis`: the live Redis image, `hostNetwork`, port 6379, no persistence. It loads Sofia's ACL users file, which holds only password hashes, so an app that logs in as its own user still can. `hostAliases` cover every Service name in namespace `redis` | island.redis-empty |
| Authentik database | `island-postgres` gets a second container, a TCP forwarder from node IP port 6432 to 5432, so `pgbouncer.authentik:6432` works with no value rewritten. `start` creates role `authentik` with the password from the app's Secret | island.services, twin.names |
| Authentik | The `goauthentik-server` **Twin**, 1 replica, first in start order, host `authentik.viktorbarzin.me`. The outposts stay in Sofia. The Sofia worker is recorded and scaled to 0 before the server at `scale-down`, so it writes nothing the copy misses, and `cleanup-app` scales it back after the server. Remove the unused `AUTHENTIK_REDIS__HOST` from `stacks/authentik` | island.services, island.authentik-no-worker |
| Forward auth | For each moved host that Sofia classes forward-auth, the Caddyfile strips `X-Authentik-*`, sends `/outpost.goauthentik.io/*` to the Authentik **Twin**, then `forward_auth` with `uri /outpost.goauthentik.io/auth/caddy` and the documented `copy_headers`, then proxies to the **Twin**. The bot guards (AI bot block, Turnstile gate and its Anubis, x402) are dropped: they keep bots off public sites with no sign-in, and Viktor chose to serve those sites open for a window over keeping them in Sofia. Any other non-Authentik forwardAuth blocks the window | island.forward-auth |
| Basic auth | A route behind a Traefik basicAuth Middleware gets Caddy `basic_auth` with the users of the Middleware's Secret, copied at `start` into Secret `island-proxy-auth`. Caddy checks only bcrypt, so another hash stops `start` at `island-services`. A route behind another guard, such as an IP allow list alone or beside forward auth or basic auth, or a forwardAuth Middleware that is not Authentik (Turnstile, Anubis, x402), is a window blocker; the Authentik public outpost keeps its Deployment in Sofia. The AI bot block, rate limits and header Middlewares are dropped | island.forward-auth, move.rules |
| Sablier | A **Twin** drops `sablier.*` labels. `start` sets `sablier.enable=false` on the Sofia Deployment before it scales it to 0, so Sablier does not wake it while the **Twin** holds the data; `end` and `abort` set it back. Replicas are recorded once, 0 included, so a parked app goes back to 0 | start.resumable, abort.undo |
| Check output | Twin YAML masks every inline env value as `(not printed)`, because a literal can be a token and the output gets pasted into issues | check.read-only |
| Gates in `start` | A moved host passes when `/` answers 100 to 499, because about 40 apps cannot all answer 200 there. A forward-auth host must answer 302 to sign in, also with a forged `X-Authentik-Username`. Authentik's health path and the unlisted probe must answer 200 | start.order, island.forward-auth |
| Path routing | A host with several Deployments gets one `handle` per Ingress path, longest prefix first. A path of a Deployment that stays gets `respond 503` | island.path-routing, move.partial-host |
| Gate | `scripts/maintenance-gate.py` reads only the Vault marker, because Vault is unreachable while the R730 is off and `start` sets Vault first and `end` clears it last. The KV marker is for the outage Worker. Reading KV on every stack would give the ha-fleet worker's Vault role the Cloudflare global key and cost about 300 Cloudflare calls per drift run. Set or unreadable: refuse every state verb and every deploy. A bad token gets a reason that says to log in; a valid token without read on `secret/maintenance` gets one that names the grant. `ha-fleet-ops` gets read on `secret/maintenance`. It no longer parses the list. `scripts/first-party-deploy.sh` calls it before any `kubectl` call, so `.woodpecker/first-party-deploy.yml` is one `deploy` step in `infra-ci` that logs in to Vault; a sealed Vault blocks every first-party deploy | gate.window-wide |
| Rename | **Listed app** becomes **Moved app** in CLI output, docs and comments; Go identifiers keep their `mt` prefix | spec terms |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| I. Declared state only | The two new PriorityClasses are Terraform in `stacks/opportunistic-nodes/island.tf`. Window objects stay transient, created and removed by the CLI under the exception ADR-0053 approved. The one app fix, a memory limit for jsoncrack, is Terraform in its stack. |
| II. Public repo | The list holds no secret. Fixtures use fake values and the existing `.gitleaksignore` pattern. `check` prints Secret names, never values. |
| III. Docs move with the system | `docs/architecture/maintenance-window.md`, `docs/runbooks/maintenance-window.md`, `cli/README.md`, `docs/agents/homelab-cli.md`, `AGENTS.md`, `docs/agents/ci-cd.md` (gate now window-wide), ADR-0055 and `GLOSSARY.md` change with the code. |
| IV. Test first | The moved-set walk, tier rule, database finder, scan false positives, IngressRoute hosts, Caddyfile generation, Redis and forwarder pods, and the gate get tests before code. Each test names the requirement ID it covers. |
| V. Budget outside calls | No new outside calls. `check` adds one Prometheus query, which is in-cluster. The CLI's marker reads stay at 2 Cloudflare calls, and the gate drops its 2. |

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
maintenance-apps.yaml                                 exclude list, absent services, settings
cli/maintenance_contract.go                           shared types, constants
cli/maintenance_list.go                               list parser and checks
cli/maintenance_set.go                                new: the moved-set walk and start order
cli/maintenance_source.go                             live reads, now with IngressRoutes and database sizes
cli/maintenance_twin.go, cli/maintenance_scan.go      Twin generator, scan
cli/maintenance_db.go                                 new: the database finder and Garage key finder
cli/maintenance_island.go                             island pods (Redis, forwarder), Caddyfile
cli/maintenance_adapters.go                           kubectl, Vault, Workers KV, HA, DNS, Prometheus, public HTTP
cli/cmd_maintenance_check.go                          check and its report
cli/maintenance_start.go, maintenance_end.go          start order, Pending report
cli/maintenance_abort.go                              the moved set and Sablier
cli/maintenance_purge.go                              finds <db>_prewindow_<YYYYMMDD>t<HHMMSS> by name, so it builds no Twin
cli/*maintenance*_test.go, cli/testdata/maintenance/  tests and fixtures
scripts/maintenance-gate.py, scripts/maintenance_gate_test.py      window-wide gate
scripts/first-party-deploy.sh, scripts/first_party_deploy_test.py  refuse every target in a window
stacks/opportunistic-nodes/island.tf                  namespace island in restart group 1-critical
stacks/authentik/modules/authentik/main.tf            drop AUTHENTIK_REDIS__HOST
stacks/jsoncrack/                                     memory limit
docs/adr/0055-*.md, GLOSSARY.md, docs/architecture/maintenance-window.md, docs/runbooks/maintenance-window.md
cli/README.md, docs/agents/{homelab-cli,ci-cd,terraform}.md, docs/architecture/ci-cd.md, AGENTS.md
specs/005-maintenance-window/{spec,plan}.md
```
