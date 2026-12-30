# The HA fleet manager (Forgejo viktor/ha-fleet-manager,
# docs/architecture/ha-fleet.md): a web page where Fleet admins enroll, watch
# and update the Home Assistant Boxes, and a worker that runs `homelab fleet`
# for them (worker.tf).
#
# The web app (namespace ha-fleet) writes one Request row per button. It has
# no Kubernetes rights and no Vault write: its Vault role ha-fleet-web
# (stacks/vault ha_fleet.tf) reads secret/ha-fleet-login/* only, for Show
# logins. The worker (namespace ha-fleet-ops) holds the admin keys.
#
# secret/ha-fleet-manager in Vault KV holds better_auth_secret and
# oidc_client_id (seeded by hand on 2026-12-09), and installer_page_token
# (seeded 2026-12-12), the bearer token of /api/installer/sites, which the
# Installer page on the Installer's own web site sends. It sits outside
# secret/ha-fleet/ on purpose: that prefix is the fleet's own, and the worker
# role reads and writes all of it. The `ha_fleet` database and the static role
# pg-ha-fleet come from the dbaas app_databases and vault pg_app_roles maps.

variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Web image tag used when the Deployment is (re)created. The running tag is set by the Woodpecker deploy (kubectl set image)."
}
variable "postgresql_host" { type = string }
variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  vault_addr = "http://vault-active.vault.svc.cluster.local:8200"
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "ha-fleet"
  display_name  = "HA Fleet"
  tier          = local.tiers.aux
  vault_kv_name = "ha-fleet-manager"
  restart_group = local.restart_groups.nice_to_have

  # ADR-0002: built by GitHub Actions in the ha-fleet-manager repo and pushed
  # to a public ghcr package, so pulls are anonymous.
  image     = "ghcr.io/viktorbarzin/ha-fleet-manager"
  image_tag = var.image_tag

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  # The token is mounted only for the Vault login (role ha-fleet-web). No
  # RBAC is bound to this account, so it reaches nothing in the cluster.
  service_account = { name = "ha-fleet-web", automount_token = true }

  extra_env = [
    { name = "FLEET_BOOT_URL", value = "https://fleet-boot.viktorbarzin.me" },
    { name = "VAULT_ADDR", value = local.vault_addr },
    { name = "VAULT_ROLE", value = "ha-fleet-web" },
    # The backup store's address for Show logins. The web role cannot read
    # secret/ha-fleet-backups, which holds the store's master.
    { name = "HA_FLEET_BACKUPS_URL", value = "https://ha-fleet-backups.viktorbarzin.me" },
  ]
  # The boot server's read token: it opens the GET routes only.
  secret_env = [
    { name = "FLEET_READ_TOKEN", secret = "ha-fleet-boot", key = "FLEET_READ_TOKEN" },
  ]
  # The Installer page's token: it opens /api/installer/sites only.
  app_secret_env = { INSTALLER_PAGE_TOKEN = "installer_page_token" }

  # Request mode with nobody to approve: the app has no sign-up, and a new
  # account waits forever. Fleet admins are the members of HA Fleet Admins,
  # which local.fleet_admin_pks sets (Viktor plus secret/ha-fleet/_app_admins); every server function checks that group.
  initial_user_pks = local.fleet_admin_pks
  admin_user_pks   = local.fleet_admin_pks

  ingress = {
    # Reachable from the internet through Cloudflare; the app's own Authentik
    # sign-in is the gate (auth = "app" in the module).
    dns_type             = "proxied"
    homepage_description = "Enroll, watch and update the Home Assistant boxes at client sites"
    homepage_icon        = "mdi-home-assistant"
    homepage_group       = "Smart Home"
  }
}

resource "kubernetes_manifest" "boot_token" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-fleet-boot"
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-fleet-boot"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [{
        secretKey = "FLEET_READ_TOKEN"
        remoteRef = { key = "ha-fleet/_boot", property = "FLEET_READ_TOKEN" }
      }]
    }
  }
}
