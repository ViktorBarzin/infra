# The lichess opening explorer token for Chess Coach's Repertoire (spec 003,
# plan.md "Infra checklist", explorer.server-token). The jobs pod reads it as
# LICHESS_TOKEN (jobs.tf); the web and engine pods do not get it.
#
# ESO copies it from Vault secret/chess-coach lichess_token, seeded by hand
# once Viktor creates the dedicated lichess account
# (chess-coach@viktorbarzin.me), so no state holds it (ADR-0046).
#
# A separate ExternalSecret from chess-coach-push (push.tf) on purpose: one
# missing property fails a whole ExternalSecret, and lichess_token does not
# exist in Vault yet, so it must not break the VAPID keys. Until the key
# exists this ExternalSecret reports SecretSyncedError and its Secret does not
# exist; the jobs pod still starts (optional = true) and the app reports the
# explorer unavailable.
#
# After seeding lichess_token: Reloader runs without --reload-on-create, so it
# restarts the jobs pod when ESO updates this Secret, not when ESO first
# creates it. Restart once: homelab k8s restart chess-coach-jobs -n
# chess-coach. Later token rotations restart it on their own.

locals {
  lichess_secret = "chess-coach-lichess"
}

resource "kubernetes_manifest" "lichess" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.lichess_secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.lichess_secret
      }
      data = [
        { secretKey = "LICHESS_TOKEN", remoteRef = { key = "chess-coach", property = "lichess_token" } },
      ]
    }
  }
}
