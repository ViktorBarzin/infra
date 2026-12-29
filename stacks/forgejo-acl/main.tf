# Who may write where on Forgejo, kept in Terraform (enforced-identity plan,
# docs/plans/2026-11-15-enforced-identity-design.md). Before this, the push
# list and the collaborators of viktor/infra were set by hand in the web UI.
#
# viktor/infra is special: CI applies every push to master with cluster-admin
# rights, so a write there is admin. Viktor, emo (since 2026-12-14, Viktor's
# call: he lands infra changes without asking) and the two bots push to
# master. Everyone else reads it and sends a pull request from a fork, which
# Woodpecker runs only after Viktor approves it (require_approval = forks).
# A person on the push list also needs `infra_push: true` in
# scripts/workstation/roster.yaml, so their clone pushes here, not to a fork.

variable "forgejo_people" {
  type        = map(string)
  description = "Forgejo username -> Authentik username (config.tfvars)."
}

ephemeral "vault_kv_secret_v2" "ci_global" {
  mount = "secret"
  name  = "ci/global"
}

# Set by terragrunt.hcl: the in-cluster Service when the plan runs in a pod
# (CI, drift detection, agents), the public host from the devvm.
variable "forgejo_api_host" {
  type    = string
  default = "https://forgejo.viktorbarzin.me"
}

provider "forgejo" {
  host      = var.forgejo_api_host
  api_token = ephemeral.vault_kv_secret_v2.ci_global.data["forgejo_repo_token"]
}

data "forgejo_repository" "infra" {
  owner = "viktor"
  name  = "infra"
}

locals {
  # The bots that push to viktor/infra master: infra-agent lands agent fixes,
  # renovate-bot lands dependency bumps.
  # emo (ebarzin) lands his own infra changes, and merges his own pull
  # requests. From 2026-11-15 to 2026-12-14 he sent them from ebarzin/infra
  # for Viktor to merge.
  infra_pushers = ["ebarzin", "infra-agent", "renovate-bot", "viktor"]
  infra_collaborators = {
    "infra-agent"  = "write"
    "renovate-bot" = "write"
    "ebarzin"      = "write"
  }
}

resource "forgejo_collaborator" "infra" {
  for_each      = local.infra_collaborators
  repository_id = data.forgejo_repository.infra.id
  user          = each.key
  permission    = each.value
}

resource "forgejo_branch_protection" "infra_master" {
  branch_name   = "master"
  repository_id = data.forgejo_repository.infra.id

  enable_push              = true
  enable_push_whitelist    = true
  push_whitelist_usernames = local.infra_pushers

  enable_merge_whitelist    = true
  merge_whitelist_usernames = ["ebarzin", "renovate-bot", "viktor"]
}

# viktor/infra-map is private. Infra reads its sites/ directory at runtime
# through the Forgejo API (stacks/infra-map, repo README "Site data") as
# infra-map-reader: a restricted account, so this Read grant is the only repo
# it can see. Its one read:repository token is Vault secret/infra-map
# forgejo_read_token. The account was made with the in-pod CLI
# (docs/runbooks/cloud.md, "Forgejo bot accounts", has the commands).
data "forgejo_repository" "infra_map" {
  owner = "viktor"
  name  = "infra-map"
}

resource "forgejo_collaborator" "infra_map_reader" {
  repository_id = data.forgejo_repository.infra_map.id
  user          = "infra-map-reader"
  permission    = "read"
}

# The Error bridge and the fixer's error playbook (docs/plans/
# 2026-12-03-error-bridge-and-user-reports.md). The bridge files GlitchTip
# Errors as issues in each app's own repo; the fixer works them.
#
# - error-bot files the issues. Its token is write:issue + read:repository
#   (Vault secret/error-bridge), so the Write grant lets it label issues but
#   not push. It also files outage issues in viktor/infra.
# - error-fixer pushes the fixes. It is a Write collaborator of the app repos
#   only, never of viktor/infra, and its token (secret/error-fixer) is held only
#   by the restricted claude-agent pod, because Error text can carry input
#   from users.
# - infra-agent is the fixer's own account: it reads the issue, takes the run
#   lock label and comments. tv already has it, granted by hand.
# Both bot accounts are restricted and were made with the in-pod CLI
# (docs/runbooks/cloud.md, "Forgejo bot accounts").
locals {
  error_bridge_repos = toset([
    "tv", "tripit", "health", "tasks", "vpn-portal", "priority-pass",
    "offline-reader", "nextcloud-todos", "trip-reel", "cloud",
  ])
  error_bridge_grants = merge(
    { for r in local.error_bridge_repos : "${r}/error-bot" => { repo = r, user = "error-bot" } },
    { for r in local.error_bridge_repos : "${r}/error-fixer" => { repo = r, user = "error-fixer" } },
    { for r in setsubtract(local.error_bridge_repos, ["tv"]) : "${r}/infra-agent" => { repo = r, user = "infra-agent" } },
  )
  # The fixer's webhook, on every repo it works. infra (#40) and tv (#41) were
  # made by hand on 2026-08-25 and are adopted by the import blocks below.
  fixer_webhook_repos = setunion(local.error_bridge_repos, ["infra"])
}

data "forgejo_repository" "error_bridge" {
  for_each = local.error_bridge_repos
  owner    = "viktor"
  name     = each.key
}

resource "forgejo_collaborator" "error_bridge" {
  for_each      = local.error_bridge_grants
  repository_id = data.forgejo_repository.error_bridge[each.value.repo].id
  user          = each.value.user
  permission    = "write"
}

resource "forgejo_collaborator" "infra_error_bot" {
  repository_id = data.forgejo_repository.infra.id
  user          = "error-bot"
  permission    = "write"
}

data "vault_kv_secret_v2" "claude_agent_service" {
  mount = "secret"
  name  = "claude-agent-service"
}

resource "forgejo_repository_webhook" "fixer" {
  for_each      = local.fixer_webhook_repos
  repository_id = each.key == "infra" ? data.forgejo_repository.infra.id : data.forgejo_repository.error_bridge[each.key].id
  type          = "forgejo"
  active        = true
  events        = ["issues", "issue_assign", "issue_label", "issue_milestone", "issue_comment"]
  config = {
    url          = "http://claude-agent-service.claude-agent.svc.cluster.local:8080/hooks/forgejo"
    content_type = "json"
    secret       = data.vault_kv_secret_v2.claude_agent_service.data["fixer_webhook_secret"]
  }
}

import {
  to = forgejo_repository_webhook.fixer["infra"]
  id = "viktor/infra/40"
}

import {
  to = forgejo_repository_webhook.fixer["tv"]
  id = "viktor/tv/41"
}

# stacks/ha-fleet applies as ha-fleet-bot, so the fleet's worker holds no
# token that reaches beyond the ha-fleet org (docs/architecture/ha-fleet.md).
# The account is restricted and was made with the in-pod CLI (docs/runbooks/
# cloud.md, "Forgejo bot accounts"); its one token is Vault secret/ha-fleet/
# _forgejo forgejo_token, scopes write:organization (the org and its repos),
# write:repository (deploy keys) and read:user. As an Owner it can create and
# delete the org's site repos, which a Site's enrollment and removal need.
data "forgejo_team" "ha_fleet_owners" {
  name         = "Owners"
  organization = "ha-fleet"
}

resource "forgejo_team_member" "ha_fleet_bot" {
  team_id = data.forgejo_team.ha_fleet_owners.id
  user    = "ha-fleet-bot"
}

# The boot server's repo lives outside the ha-fleet org, and `homelab fleet
# mirror` gives it a private GitHub copy through a Forgejo push mirror, as it
# does every fleet repo (fleet manager repo specs/002-ha-reset-backups,
# research R15). Forgejo lets only a repo admin read or create push mirrors,
# and the bot, a restricted account, gets 404 on this repo without a grant.
# Admin on this one repo is the narrowest grant that works; moving the repo
# into the org would change Cloud's build source and every clone's address.
data "forgejo_repository" "fleet_boot" {
  owner = "viktor"
  name  = "fleet-boot"
}

resource "forgejo_collaborator" "ha_fleet_bot_fleet_boot" {
  repository_id = data.forgejo_repository.fleet_boot.id
  user          = "ha-fleet-bot"
  permission    = "admin"
}

# ci-route-bot: the Woodpecker user whose token the ci-route service holds
# (stacks/ci-route, docs/architecture/ci-cd.md "ci-route"). Woodpecker lets a
# user start a pipeline only in a repo the user can push to, so Write here,
# and nowhere else, lets ci-route start the gha-runner pipeline and no infra
# pipeline. A restricted account made with the in-pod CLI; its password is in
# Vault secret/ci-route bot_password, used only to sign in to Woodpecker for a
# new token.
data "forgejo_repository" "gha_runner" {
  owner = "viktor"
  name  = "gha-runner"
}

resource "forgejo_collaborator" "gha_runner_ci_route_bot" {
  repository_id = data.forgejo_repository.gha_runner.id
  user          = "ci-route-bot"
  permission    = "write"
}

# renovate-bot moves the digest pin of ghcr.io/viktorbarzin/gha-runner in
# .woodpecker/gha-runner.yml when infra's build pushes a new :latest (the
# renovate-apps job, stacks/renovate/files/config-apps.js, and renovate.json
# in the repo). It lands each bump on master like in every app repo, so it
# needs Write. A push to master starts no pipeline there (event: manual only),
# and renovate-bot already has Write on viktor/infra.
resource "forgejo_collaborator" "gha_runner_renovate_bot" {
  repository_id = data.forgejo_repository.gha_runner.id
  user          = "renovate-bot"
  permission    = "write"
}
