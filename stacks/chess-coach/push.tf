# Web push for Chess Coach reminders (spec 002 reminder.*, plan.md
# "Reminders"). The app reads the VAPID keys in env.server.ts vapidSettings():
# the web pod serves only the public key to browsers (main.tf secret_env), and
# the jobs pod signs and sends the pushes with all three (jobs.tf).
#
# ESO copies them from Vault secret/chess-coach (vapid_public_key,
# vapid_private_key, vapid_subject, seeded by hand), so no state holds them
# (ADR-0046).

locals {
  push_secret = "chess-coach-push"
}

resource "kubernetes_manifest" "push" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.push_secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.push_secret
      }
      data = [
        { secretKey = "VAPID_PUBLIC_KEY", remoteRef = { key = "chess-coach", property = "vapid_public_key" } },
        { secretKey = "VAPID_PRIVATE_KEY", remoteRef = { key = "chess-coach", property = "vapid_private_key" } },
        { secretKey = "VAPID_SUBJECT", remoteRef = { key = "chess-coach", property = "vapid_subject" } },
      ]
    }
  }
}
