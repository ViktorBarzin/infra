# Implementation Plan: People and their Grants

**Branch**: `wizard/people-spec` | **Date**: 2026-12-29 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/014-people/spec.md`

## Summary

Make Authentik the one place that says which Person has which Property (ADR-0067). A new `homelab person` verb writes and reads it. Every current reader of `scripts/workstation/roster.yaml` and Vault `k8s_users` reads Authentik instead, through Terraform's `data "authentik_users"` in stacks and through `homelab person export` in scripts. Then both registries and their two sync pipelines are deleted. Research: [research.md](research.md).

## Technical Context

**Language/Version**: Go (the `homelab` CLI in `cli/`), Python 3 (`scripts/workstation/roster_engine.py`), Bash (`scripts/t3-provision-users.sh`), OpenTofu HCL, Ansible YAML.

**Primary Dependencies**: Authentik API v3; Authentik Terraform provider 2026.8.0 (`data "authentik_users"`); Cloud REST API v1; Vault.

**Storage**: Authentik user attributes (`homelab` key) and group membership. Nothing new.

**Testing**: `go test ./cli/...` against a recorded Authentik API (no live calls in tests, constitution V); `pytest scripts/workstation/test_roster_engine.py`; `homelab tf plan` per switched stack must show no changes; provisioner `--dry-run` before and after.

**Target Platform**: the devvm (CLI, provisioner, playbook) and the cluster stacks.

**Project Type**: CLI verb plus migration of existing readers.

**Performance Goals**: `show` answers in under 10 s; one `export` per provisioner run.

**Constraints**: provision.no-empty-read; admins only for writes; tier-0 stack `vault` and `rbac` switch with a no-change plan before apply.

**Scale/Scope**: 5 Persons with k8s Grants, 4 with the T3 workstation; 8 stacks, 1 provisioner, 1 playbook, 2 pipelines, 1 terminal-lobby setting.

## Constitution Check

| Principle | Check |
|---|---|
| I. Declared state only | Group existence stays in Terraform; membership and attributes are Authentik data written by the verb, as T3 Users membership is since 2026-08-17. Passes. |
| II. Public repo | Persons' settings move out of git into Authentik. Passes, and improves it. |
| III. Docs move with the system | Tasks update `docs/architecture/multi-tenancy.md`, `docs/runbooks/offboard-user.md`, `docs/agents/contributor-onboarding.md`, `docs/agents/homelab-cli.md`, `cli/README.md`, AGENTS.md's roster mentions. |
| IV. Test first | Go and Python changes get tests first; HCL and playbook changes are checked by no-change plans. |
| V. Budget outside calls | Tests use recorded responses; `show` makes one call per Property. |

## Delivery order

```text
1  homelab person show + export   (read only, ships alone; checks outcome.show-matches-anca against today's registries)
2  homelab person import          (writes today's registries into Authentik; export must equal them)
3  switch readers                 (t3code, authentik, cloudflared, agent-pool, forgejo-acl, vault, rbac, external-secrets; provisioner; playbook; cli/cmd_deals.go) - each with a no-change plan or identical dry run
4  homelab person grant / revoke  (writes; T3 steps include the data move)
5  terminal-lobby reads t3_default from dispatch.json
6  delete roster.yaml, k8s_users, t3-membership-sync.yml, provision-user.yml, import; update docs
```

Each step lands on its own and leaves the homelab working.

## Project Structure

### Documentation (this feature)

```text
specs/014-people/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/homelab-person.md
└── checklists/requirements.md
```

### Source Code (repository root)

```text
cli/
├── cmd_person.go            # show, grant, revoke, export, import
├── person_authentik.go      # Authentik reads and writes, one client
├── person_properties.go     # one step list per Property
└── person_*_test.go         # recorded API fixtures under cli/testdata/person/
scripts/workstation/roster_engine.py   # loads the export instead of YAML; same derive
scripts/t3-provision-users.sh          # calls `homelab person export --json`
playbooks/devvm.yml                    # users from the export; installs the read-only Authentik token
stacks/authentik/                      # read-only service account; rights-groups drops member lists
stacks/{t3code,cloudflared,agent-pool,forgejo-acl,vault,rbac,external-secrets}/  # data "authentik_users"
```

**Structure Decision**: one CLI verb in the existing Go CLI, readers switched in place; no new service.

## Complexity Tracking

None.
