# Research: People and their Grants

Facts were read from the repo on 2026-12-29 (file references are to that master) and from the Authentik Terraform provider docs for 2026.8.x.

## R1. Who reads the two registries today

- **Decision**: every reader below moves to Authentik in this area; nothing keeps a copy.
- **Facts**:
  - `scripts/workstation/roster.yaml` is parsed by `roster_engine.py` (`validate`, `derive`, `deprovision`, `membership`), `t3-provision-users.sh` through the engine, `playbooks/devvm.yml` (`devvm_t3_data_users`, `devvm_skills_users`, `devvm_claude_users`, the nftables `t3_port` rule, the agentmd `authentik_user` env), `stacks/t3code/main.tf:57`, `stacks/vault/main.tf:2163` (keys only), `.woodpecker/t3-membership-sync.yml` and `cli/cmd_deals.go:102`.
  - Vault `secret/platform` `k8s_users` is read through `modules/vault/kv_field` by `stacks/vault`, `stacks/rbac` (which also publishes the `k8s-portal/k8s-user-roles` ConfigMap), `stacks/authentik/rights-groups.tf` (which pushes it into the `kubernetes-*` groups), `stacks/external-secrets` and `stacks/cloudflared` (`domains`). `.woodpecker/provision-user.yml` writes it.
  - Hand mirrors of the same facts: `stacks/authentik/forward-auth-apps.json` (each T3 host's users), `stacks/cloudflared/modules/cloudflared/worker.tf` (`worker_bypass_paths` per T3 host), `stacks/agent-pool/main.tf` (`local.clients`), `stacks/forgejo-acl` (`infra_push`), terminal-lobby `TL_T3_DEFAULT_USERS`.

## R2. How Terraform reads Persons

- **Decision**: `data "authentik_users"` with `groups_by_name = [<Property group>]`, then `jsondecode(u.attributes).homelab`.
- **Rationale**: provider 2026.8.0 (pinned in `stacks/authentik/.terraform.lock.hcl`) has this data source; it returns each user's `attributes` as a JSON string. No stack uses it yet.
- **Alternatives**: `data "authentik_groups"` `users_obj` also carries attributes, but filters by group fields, not membership; an external script calling the API was rejected because the provider already does it with the existing token.

## R3. One group per Property, tiers as groups

- **Decision**: the T3 workstation is `T3 Users` (exists). The k8s tier is membership of `kubernetes-admins`, `kubernetes-power-users` or `kubernetes-namespace-owners`, and a namespace is membership of `kubernetes-namespace-owner-<ns>`; these groups exist today as targets of `rights-groups.tf` and become the source. Cloud is Cloud's own list (its onboarding adds `Cloud Users`). App groups are the existing app groups.
- **Rationale**: group = Grant (ADR-0067); the groups already exist and the edge gates already check them, so `rights-groups.tf` only drops its member lists.
- **Settings left for attributes**: `os_user`, `k8s_user`, `full_name`, `forgejo`, `github`, and under `t3`: `code_layout`, `repos`, `agents_repo`, `dotfiles`, `extra_groups`, `infra_push`, `t3_port`, `t3_host`, `t3_guests`, `t3_serve`, `t3_default`, `parked`, `claude_auth`, `agent_pool`, `session_viewer`; under `k8s`: `domains`, `quota`.

## R4. One reader for the scripts

- **Decision**: a read-only `homelab person export --json` prints every Person with their Grants in the shape `roster_engine.py` loads today. The provisioner, the playbook (through a `pipe` lookup) and any script call it; the engine stays pure and keeps its tests.
- **Rationale**: one parser, one place that enforces `provision.no-empty-read` (non-zero exit on any API error or on zero `T3 Users`).
- **Alternative**: each consumer calls the API itself; rejected, it would repeat the empty-read guard four times.

## R5. Credentials

- **Decision**:
  - `grant` and `revoke` (admins) read `secret/authentik#tf_api_token` from Vault with the admin's own token, as `homelab tf` does.
  - The provisioner's unattended runs have no Vault token, so the playbook installs a read-only Authentik token at `/etc/homelab/authentik-read.token` (root, 0600), from a read-only Authentik service account made in `stacks/authentik` (view_user, view_group only; recipe used for f1-stream on 2026-10-10).
  - The Cloud Grant calls Cloud's `POST /api/v1/users` with an Operator Access Token kept in Vault at `secret/viktor#cloud_operator_token`; a device sign-in carries User scope only, so `cloud users add` refuses it.
- **Open for the build**: the Operator Access Token is made once in the Cloud console by Viktor's session (the build does it through `homelab browser as` and stores it).

## R6. Settings that leave this repo

- **Decision**: terminal-lobby reads the T3 default from `dispatch.json` (`t3_default` per instance), which the provisioner already writes, instead of `TL_T3_DEFAULT_USERS`. That is a terminal-lobby change.
- **Rationale**: removes the last hand list outside infra.

## R7. Migration

- **Decision**: three steps, each verifiable.
  1. A one-off `homelab person import` writes today's roster rows and `k8s_users` entries into Authentik attributes and groups, then `homelab person export` must reproduce both registries exactly (diff is empty).
  2. Each reader switches to Authentik; every stack's plan after the switch must show no changes, and the provisioner's dry run must match the current one.
  3. `roster.yaml`, `k8s_users`, `.woodpecker/t3-membership-sync.yml` and `.woodpecker/provision-user.yml` are deleted.
- **Rationale**: an empty plan diff is the proof that nothing changed for any Person.

## R8. Public repo (constitution II)

- Persons' settings leave the public repo for Authentik, so the move also removes facts about people other than Viktor from git. The spec names Anca only for its acceptance check, with no contact data.
