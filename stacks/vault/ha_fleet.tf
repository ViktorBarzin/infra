# The HA fleet manager (stacks/ha-fleet-manager, docs/architecture/ha-fleet.md):
# one Vault role for the web app and one for the worker.
#
# The web app shows each Site's HA admin login and Installer login (Show
# logins), and its backup key and store login. stacks/ha-fleet copies only
# those, with the hostname, to secret/ha-fleet-login/<slug>, so this role
# reads that prefix. It never reads secret/ha-fleet-backups, which holds the
# master every store password comes from. It also
# reads each Site's Recovery keys, which `homelab fleet` writes to
# secret/ha-fleet/_recovery/<slug>, for the Box page's reveal. Nothing else:
# no tunnel token, no deploy key, no write.
resource "vault_policy" "ha_fleet_web" {
  name   = "ha-fleet-web"
  policy = <<-EOT
    path "secret/data/ha-fleet-login/*" {
      capabilities = ["read"]
    }
    path "secret/data/ha-fleet/_recovery/*" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "ha_fleet_web" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "ha-fleet-web"
  bound_service_account_names      = ["ha-fleet-web"]
  bound_service_account_namespaces = ["ha-fleet"]
  token_policies                   = [vault_policy.ha_fleet_web.name]
  # The app logs in again a minute before the lease ends.
  token_ttl     = 3600
  token_max_ttl = 3600
}

# The worker runs `homelab fleet ...`, which reads and writes the fleet's
# Vault records and applies stacks/ha-fleet with `homelab tf apply`. This is
# what that needs, and no more:
#   - secret/ha-fleet/* read and write: the site list (_sites), the fleet
#     default domain (_domain), the fleet's Cloudflare token (_cf_seed), the keys the CLI reads (_boot, _provisioner,
#     _admins, _ops), the stack's Forgejo token (_forgejo, ha-fleet-bot), the per-site secrets the stack writes and, on a
#     removal, purges (delete_all_versions, so metadata delete too), and the
#     Recovery keys the CLI makes and, on a removal, destroys
#     (_recovery/<slug>; the glob covers the subpath).
#   - secret/ha-fleet-login/* the same: the stack writes the web app's copy.
#   - secret/ha-fleet-backups read (stacks/ha-fleet-backups writes it): the
#     stack derives each Site's store password from master, and the CLI puts
#     url in the bundle and in `homelab fleet reset`. The web role never
#     reads it. "ha-fleet/*" does not match this path.
#   - database/static-creds/pg-terraform-state: scripts/tg's login to the
#     Tier-1 state backend.
#   - transit datakey and decrypt on tofu-state: scripts/tofu-transit-key, the
#     Tier-1 state encryption (ADR-0046).
#   - secret/maintenance read: scripts/tg asks scripts/maintenance-gate.py
#     before every state verb, and the gate refuses a token that cannot read
#     the maintenance marker (spec 005 gate.window-wide).
# stacks/ha-fleet is a Tier-1 stack, so scripts/tg takes no secret/locks/*
# lock for it, and its terragrunt.hcl drops the root's Global API key
# provider, so the role needs no secret/platform.
# Metadata needs create and update too: the Vault provider writes a secret's
# metadata (delete_all_versions) whenever stacks/ha-fleet updates it, so a
# Rotation or a Move of an existing Site fails with 403 without them.
resource "vault_policy" "ha_fleet_ops" {
  name   = "ha-fleet-ops"
  policy = <<-EOT
    path "secret/data/ha-fleet/*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/ha-fleet/*" {
      capabilities = ["create", "read", "update", "list", "delete"]
    }
    path "secret/data/ha-fleet-login/*" {
      capabilities = ["create", "read", "update", "delete"]
    }
    path "secret/metadata/ha-fleet-login/*" {
      capabilities = ["create", "read", "update", "list", "delete"]
    }
    path "secret/data/ha-fleet-backups" {
      capabilities = ["read"]
    }
    path "secret/metadata/ha-fleet-backups" {
      capabilities = ["read"]
    }
    path "database/static-creds/pg-terraform-state" {
      capabilities = ["read"]
    }
    path "transit/datakey/plaintext/tofu-state" {
      capabilities = ["update"]
    }
    path "transit/decrypt/tofu-state" {
      capabilities = ["update"]
    }
    path "secret/data/maintenance" {
      capabilities = ["read"]
    }
  EOT
}

resource "vault_kubernetes_auth_backend_role" "ha_fleet_ops" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "ha-fleet-ops"
  bound_service_account_names      = ["ha-fleet-ops"]
  bound_service_account_namespaces = ["ha-fleet-ops"]
  token_policies                   = [vault_policy.ha_fleet_ops.name]
  # The worker logs in once per CLI run and revokes the token when the run
  # ends. A run stops after 30 minutes, so an hour is enough.
  token_ttl     = 3600
  token_max_ttl = 3600
}
