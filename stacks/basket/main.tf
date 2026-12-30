variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Tag of ghcr.io/viktorbarzin/basket used when the app or worker Deployment is (re)created. The running tag is set by the app's Woodpecker deploy (kubectl set image)."
}

variable "postgresql_host" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Basket (Forgejo viktor/basket, public): daily grocery Prices from UK and
# Bulgarian Chains, Receipts read by Claude, and the split of a shared shop.
# Invited Shoppers only. Specs in that repo: specs/001-prices (plan.md,
# "Infra changes"), 002-receipts, 003-split, 004-explore; architecture in
# docs/architecture/basket.md here.
#
# The module owns the namespace basket, the web Deployment with its
# `migrate` init container, the Service, the ingress, the NetworkPolicy, the
# ExternalSecrets and the Authentik application and groups. worker.tf adds
# the pg-boss worker with its fetch sidecar and the Bucket's ExternalSecret;
# authentik.tf adds the first agent account.
#
# Prerequisites, all in place on 2026-12-21:
# - Vault KV secret/basket: better_auth_secret, oidc_client_id (= basket)
#   and claude_agent_token, seeded by hand. The OIDC client secret is
#   Authentik's, copied by the module to secret/generated/basket/oidc.
# - The basket database with connection_limit 10 (stacks/dbaas
#   app_databases) and the Vault static role pg-basket (stacks/vault
#   pg_app_roles, Tuesday 10:05).
# - Garage bucket basket, 20 GiB (stacks/garage app_buckets), whose S3
#   settings are in Vault secret/garage-apps/basket.
# - chrome-service admits pods labelled app=basket-worker in namespace basket
#   on 9222 (stacks/chrome-service main.tf).
# - The Basket alert group and the basket_.+ scrape allowlist
#   (stacks/monitoring).

locals {
  # Claude for Product types and Receipts (basket specs/001-prices research
  # R10): claude-agent-service's restricted pod, POST /v1/chat/completions
  # with no_tools, so no new spend. claude_agent_token in secret/basket is a
  # copy of Vault secret/claude-agent-service api_bearer_token, the shared
  # caller token of the restricted pod (stacks/claude-agent-service
  # restricted.tf), as for Wrongmove. After that token rotates, copy it
  # again.
  claude_env = [
    { name = "CLAUDE_AGENT_URL", value = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080" },
  ]
  claude_secret_env = { CLAUDE_AGENT_TOKEN = "claude_agent_token" }

  # The module's basket-secrets Secret, which app_secret_env fills; its keys
  # are the env var names.
  app_secret = "basket-secrets"

  # The Bucket (worker.tf): the web pod stores uploaded Receipt tiles, and
  # the worker the gov ZIPs and leaflet PDFs. bucketSettings in basket
  # src/server/env.server.ts reads these names.
  bucket_secret = "basket-bucket"
  bucket_env    = ["S3_ACCESS_KEY_ID", "S3_BUCKET", "S3_ENDPOINT", "S3_REGION", "S3_SECRET_ACCESS_KEY"]
}

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.nice_to_have
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "basket"
  display_name  = "Basket"
  tier          = local.tiers.aux
  restart_group = local.rg

  # Built by GitHub Actions on the public mirror ViktorBarzin/basket and
  # pushed to a public ghcr package, so pulls are anonymous.
  image     = "ghcr.io/viktorbarzin/basket"
  image_tag = var.image_tag

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  app_secret_env = local.claude_secret_env
  extra_env      = local.claude_env
  secret_env = [
    for name in local.bucket_env : { name = name, secret = local.bucket_secret, key = name }
  ]

  # Invite-only: a new account files an access request, which Viktor
  # approves at /admin/requests. Agents call /api/v1 and /api/mcp with an
  # Authentik JWT of a service account in Basket Agents (basket
  # specs/004-explore; app-stack docs/stack.md, "Sign-in and access").
  signup_mode      = "request"
  agents_group     = "Basket Agents"
  initial_user_pks = [data.authentik_user.viktor.id]
  admin_user_pks   = [data.authentik_user.viktor.id]
  # client_credentials lets a service account in Basket Agents get a JWT with
  # its username and app password (authentik.tf, agent).
  grant_types = ["authorization_code", "client_credentials"]

  ingress = {
    homepage_description = "Grocery prices, receipts and the split"
    homepage_icon        = "mdi-basket"
    homepage_group       = "Finance & Personal"
  }
}
