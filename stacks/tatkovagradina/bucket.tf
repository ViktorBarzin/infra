# Garage bucket `tatkovagradina` (stacks/garage local.app_buckets): product and
# review photos and their resized copies, read and written by the app only.
# stacks/garage writes the S3 settings to Vault secret/garage-apps/tatkovagradina
# and admits this namespace to S3 on 3900; it applies before this stack in CI
# (app stacks run in name order). A rotated key reaches the pod within the
# refresh interval, and Reloader restarts it.
locals {
  bucket_secret = "tatkovagradina-bucket"
  bucket_env    = ["S3_ACCESS_KEY_ID", "S3_BUCKET", "S3_ENDPOINT", "S3_REGION", "S3_SECRET_ACCESS_KEY"]
  bucket_secret_env = [
    for name in local.bucket_env : { name = name, secret = local.bucket_secret, key = name }
  ]
}

resource "kubernetes_manifest" "bucket" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.bucket_secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.bucket_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        for name in local.bucket_env : {
          secretKey = name
          remoteRef = { key = "garage-apps/tatkovagradina", property = name }
        }
      ]
    }
  }
}
