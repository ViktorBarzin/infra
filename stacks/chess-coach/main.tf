variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Tag of ghcr.io/viktorbarzin/chess-coach and chess-coach-engine used when the web, jobs or engine Deployment is (re)created. The running tags are set by the app's Woodpecker deploy (kubectl set image)."
}

variable "postgresql_host" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Chess Coach (Forgejo viktor/chess-coach, public): a mobile-first PWA that
# turns any chess.com player's own games into a daily training program.
# Anyone can sign up. Spec and plan in that repo:
# specs/001-games-and-analysis (plan.md, "Infra checklist").
#
# It runs on this infra path and not on Cloud (chess-coach ADR 0001) until
# Cloud ships open sign-up, Worker images and Workers above 1 CPU (viktor/cloud
# issues #6, #7 and #8). Then it moves to Cloud.
#
# Two images from one repo, three Deployments, as Reels:
# - chess-coach (module "app" below): the web app, with the `migrate` init
#   container;
# - chess-coach-jobs (jobs.tf): the same image, pg-boss jobs and crons
#   (chess.com import, Backfill, derive, weekly Focus, monthly lichess puzzle
#   import, reminder pushes);
# - chess-coach-engine (engine.tf): the Python Stockfish worker, which claims
#   engine_job rows from the same database.
#
# Prerequisites:
# - The chess_coach database with connection_limit 20 (stacks/dbaas
#   app_databases) and the Vault static role pg-chess-coach (stacks/vault
#   pg_app_roles, Tuesday 10:11).
# - Vault KV secret/chess-coach, seeded by hand: better_auth_secret and
#   oidc_client_id (= chess-coach), and the reminder VAPID keys
#   vapid_public_key, vapid_private_key and vapid_subject (push.tf), and
#   lichess_token (optional, lichess.tf: the lichess explorer token of the
#   dedicated chess-coach@viktorbarzin.me lichess account). The OIDC
#   client secret is Authentik's, copied by the module to
#   secret/generated/chess-coach/oidc.
# - The chess-coach@viktorbarzin.me alias (stacks/mailserver aliases.txt), the
#   contact address in the app's chess.com User-Agent.
locals {
  # Every Deployment in this stack: web, jobs and engine.
  replicas = 1
}

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.nice_to_have
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "chess-coach"
  display_name  = "Chess Coach"
  host          = "chess.viktorbarzin.me"
  tier          = local.tiers.aux
  restart_group = local.rg
  replicas      = local.replicas

  # Built by GitHub Actions on the public mirror ViktorBarzin/chess-coach and
  # pushed to a public ghcr package, so pulls are anonymous.
  image     = "ghcr.io/viktorbarzin/chess-coach"
  image_tag = var.image_tag

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  # Open sign-up: an account that enrols through Chess Coach joins Chess
  # Coach Users at once (spec 001, signup.open).
  signup_mode = "open"
  # TELEMETRY_WRITE_KEY (telemetry.tf); SENTRY_DSN and SENTRY_BROWSER_DSN come
  # from the module (error_reports). VAPID_PUBLIC_KEY (push.tf): the web pod
  # serves only the public key to browsers; the jobs pod sends the pushes.
  extra_env = local.telemetry_env
  secret_env = concat(local.telemetry_secret_env, [
    { name = "VAPID_PUBLIC_KEY", secret = local.push_secret, key = "VAPID_PUBLIC_KEY" },
  ])
  initial_user_pks = [data.authentik_user.viktor.id]
  admin_user_pks   = [data.authentik_user.viktor.id]

  ingress = {
    homepage_description = "Daily chess training from your own chess.com games"
    homepage_icon        = "mdi-chess-knight"
    homepage_group       = "Media & Entertainment"
  }
}
