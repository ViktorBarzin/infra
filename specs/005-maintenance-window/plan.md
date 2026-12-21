# Implementation Plan: Maintenance window

**Branch**: `wizard/planned-maintenance` | **Date**: 2026-12-21 | **Spec**: [spec.md](./spec.md)

## Summary

`maintenance-apps.yaml` names each **Listed app**. `homelab maintenance check` builds each **Twin** from the live Deployment and lists blockers, changing nothing. `start` sets a marker in Vault and Workers KV, wakes the Precision through the HA London plug, builds the **Island** on `dell-worker`, copies each app's data there and starts its Twin, then moves the tunnels to the island connectors. `end` copies the data back, checks it, swaps it in and switches the Precision off. `abort` undoes a started window and `purge` deletes Island data. A stdlib Python gate makes `scripts/tg` and `first-party-deploy` refuse the listed stacks while the marker is set or unreadable. Terraform adds the `island` namespace, its PriorityClass, the Kyverno exclusion and the local-path path; Ansible adds the kubelet eviction override; mx2's gatus raises the 12 h alert.

## Technical Context

**Language/Version**: Go 1.26 in `cli/`, with `k8s.io/api` and `k8s.io/apimachinery` v0.35 types and `sigs.k8s.io/yaml`, over the `kubectl` binary and the `vault` CLI; Python 3 stdlib for the gate; HCL (OpenTofu via Terragrunt); Ansible for `dell-worker`

**Primary Dependencies**: kubectl and the caller's kubeconfig, the vault CLI and the caller's token, the Cloudflare API (global key from `secret/platform`), HA London's REST API, the live CNPG, Garage, cloudflared and Caddy images

**Storage**: Vault `secret/maintenance` (`active`, `started_at`, `state`); Workers KV namespace `maintenance-marker`, key `active`; `/var/lib/state/island` and `/var/lib/state/local-path` on the Precision's State volume

**Testing**: `cd cli && go test ./...`; `python3 -m pytest -q scripts/maintenance_gate_test.py scripts/test_tg_lock_timeout.py`; `python3 scripts/first_party_deploy_test.py`. Outside systems are fakes in `*_fakes_test.go`. The live proof is `check` against the cluster, then the drill.

**Constraints**:

- `check` changes nothing and prints no Secret value (check.read-only).
- Each step reads live state first and is skipped when done (start.resumable).
- The gate fails closed and makes no outside call for an unlisted target (marker.fail-closed).
- A failed restore leaves the app on its Twin and keeps Island data (end.failure-keeps-twin, purge.explicit).
- Secret values never go to a public resolver (twin.scan).
- Each outside call is counted, made once, and the run stops at the first 401, 403 or 429.

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| I. Declared state only | The namespace, PriorityClass, Kyverno exclusion and local-path map are Terraform; the kubelet override is Ansible. Window objects are transient, created and removed by the CLI under the exception ADR-0053 approved, with field manager `homelab-maintenance`. `end` returns every scaled or suspended object to its declared state. |
| II. Public repo | The list holds no secret and no Cloudflare email; the email is read from `config.tfvars`. Tokens come from Vault and existing Secrets at run time. `check` prints Secret names, never values. |
| III. Docs move with the system | `docs/architecture/maintenance-window.md`, `docs/runbooks/maintenance-window.md`, `cli/README.md`, `docs/agents/homelab-cli.md`, the physical-node runbook, the backup-mx runbook, and the storage, security, CI/CD, monitoring and Terraform docs change with the code. |
| IV. Test first | The list parser, Twin generator, scan, step runner, window verbs and the gate got tests before code. Each test names the requirement ID it covers. |
| V. Budget outside calls | The marker costs 2 Cloudflare calls per read; `start` adds 1 write and `end` 1 delete. HA London gets 1 call per plug switch. The gate makes none for an unlisted target. Every caller stops at the first 401, 403 or 429. |

## Stages

| # | Stage | Done when |
|---|---|---|
| 1 | The list, `homelab maintenance check` and the gate in `scripts/tg` and `first-party-deploy` | `check` against the live cluster builds both Twins and reports only the Precision and the plug as blockers (outcome.check-live); the gate tests pass and a listed stack is refused with a fake set marker |
| 2 | Terraform and Ansible: namespace `island`, PriorityClass `maintenance-island`, the `deny-host-namespaces` exclusion, the local-path `nodePathMap`, the kubelet override, the mx2 gatus endpoint | each stack plans to the intended change and applies; the mx2 box carries the `maintenance` endpoint |
| 3 | `start`, `end`, `abort` and `purge`, built against fakes | the Go tests cover every step's done, run and check paths, a failed restore, a re-run after a stop and abort on both sides of `copy-db` |
| 4 | London visit: plug chosen and named in the list, BIOS WakeOnAc, Ubuntu as the GRUB default, `dell-worker` rejoined | `check` has no blocker; the plug wakes the Precision to Ready |
| 5 | The drill from design section 9 | every pass condition in the runbook holds (outcome.drill) |
| 6 | The first real window | both apps stay up while the R730 is off, each down for about a minute at `start` and at `end` (outcome.minute-down) |

## Project Structure

```text
maintenance-apps.yaml                                 the list
cli/maintenance_contract.go                           shared types, constants, verb registry
cli/maintenance_list.go                               list parser and checks
cli/maintenance_source.go                             live reads for one app
cli/maintenance_twin.go, cli/maintenance_scan.go      Twin generator and the scan
cli/maintenance_island.go                             island pods, Caddyfile, garage.toml, pg_hba.conf
cli/maintenance_adapters.go                           kubectl, Vault and Workers KV marker, HA, DNS, public HTTP
cli/cmd_maintenance_check.go                          check
cli/maintenance_steps.go, cli/maintenance_node.go     step runner, shared window helpers, ssh to the Precision
cli/maintenance_start.go, maintenance_end.go          start, end
cli/maintenance_abort.go, maintenance_purge.go        abort, purge
cli/maintenance_window_cmd.go                         verb wiring, presence claim, preflight
cli/*maintenance*_test.go, cli/maintenance_*fakes_test.go   tests and fakes
cli/testdata/maintenance/                             live-shaped fixtures
cli/homelab.go, cli/go.mod, cli/go.sum, cli/VERSION   registry entry, k8s.io types, v0.74.0
scripts/maintenance-gate.py                           the gate
scripts/maintenance_gate_test.py                      gate tests
scripts/tg, scripts/test_tg_lock_timeout.py           gate call before Terraform verbs
scripts/first-party-deploy.sh, scripts/first_party_deploy_test.py   TARGETS_ONLY mode
.woodpecker/first-party-deploy.yml                    maintenance-gate step
stacks/opportunistic-nodes/island.tf, main.tf         namespace island, PriorityClass maintenance-island
stacks/kyverno/modules/kyverno/security-policies.tf   island in deny-host-namespaces only
stacks/local-path/main.tf                             dell-worker nodePathMap, helper pod toleration
stacks/backup-mx/cloud-init.yaml.tftpl                gatus group maintenance
playbooks/host_vars/dell-worker.yml                   kubelet_node_overrides
playbooks/k8s-node-tuning.yml                         merges kubelet_node_overrides
docs/architecture/maintenance-window.md               as built
docs/runbooks/maintenance-window.md                   operator steps
docs/runbooks/physical-node.md                        Tether pause, eviction override, local-path path
docs/architecture/{london-site,security,storage,ci-cd}.md
docs/agents/{homelab-cli,monitoring,terraform}.md, cli/README.md, AGENTS.md
specs/005-maintenance-window/{spec,plan}.md
```

The Workers KV namespace `maintenance-marker` and the Worker's `MAINTENANCE` binding are in `stacks/cloudflared`, built with spec 004. `docs/runbooks/backup-mx.md` is owned by that work too and documents the gatus endpoint.
