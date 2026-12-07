# A generated secret that no Stack state holds (ADR-0046).
#
# Each key in var.keys is an ephemeral random_password. The module writes the
# values to the KV v2 path secret/<var.path> through the write-only argument
# data_json_wo, with disable_read, so neither the plan nor the state holds a
# value. An optional ExternalSecret copies the path into a namespace.
#
# Rotating: bump var.wo_version. A new value is written only when the version
# changes; with the same version, an apply writes nothing to Vault.
#
# Migration mode (var.seed): a stack that already has a random_password passes
# its current .result here, with wo_version = 1, and applies once. Vault then
# holds the value the clients use today. A second apply drops the seed and the
# old random_password (removed { lifecycle { destroy = false } }) and keeps the
# version, so the ephemeral source never writes. Without the seed step every
# migrated secret would rotate (challenger finding M1 of the ADR-0046 plan).
#
# One call owns one path: a vault_kv_secret_v2 write replaces every key of the
# path, so never point two calls, or a hand-written secret, at the same path.
# Recipe and adoption of an existing kubernetes_secret: docs/agents/secrets.md,
# "Generated secrets".

terraform {
  required_providers {
    random = {
      source = "hashicorp/random"
      # The ephemeral random_password resource exists since 3.7.0.
      version = ">= 3.7.0"
    }
    vault = {
      source = "hashicorp/vault"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

ephemeral "random_password" "this" {
  for_each         = var.keys
  length           = each.value.length
  special          = each.value.special
  upper            = each.value.upper
  lower            = each.value.lower
  numeric          = each.value.numeric
  override_special = each.value.override_special
}

locals {
  generated = { for k, p in ephemeral.random_password.this : k => p.result }
}

resource "vault_kv_secret_v2" "this" {
  mount = "secret"
  name  = var.path
  # The seed is the migration-mode source; it is only read while
  # wo_version changes, so leaving it set does no harm, but drop it once
  # the stack has applied with it.
  data_json_wo         = var.seed == null ? jsonencode(local.generated) : jsonencode(var.seed)
  data_json_wo_version = var.wo_version
  disable_read         = true

  lifecycle {
    precondition {
      condition     = var.seed == null || try(toset(keys(nonsensitive(var.seed))) == toset(keys(var.keys)), false)
      error_message = "seed must have exactly the keys of var.keys."
    }
  }
}

locals {
  es          = var.external_secret
  target_name = local.es == null ? null : (local.es.adopt ? local.es.name : "${local.es.name}-eso-check")
}

resource "kubernetes_manifest" "external_secret" {
  count = local.es == null ? 0 : 1

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      # Named after its target, so switching from the shadow to the real
      # target replaces the ExternalSecret and garbage-collects the shadow.
      name      = local.target_name
      namespace = local.es.namespace
      annotations = {
        # A changed value makes ESO sync at once, so a rotation reaches the
        # Secret without waiting for the refresh interval.
        "force-sync" = tostring(var.wo_version)
      }
    }
    spec = {
      refreshInterval = local.es.refresh_interval
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.target_name
        # Owner adopts a Secret that has no ownerReference, such as one a
        # kubernetes_secret created; see the adoption recipe.
        creationPolicy = "Owner"
        # Merge: the Secret holds every key of the path, plus template_data
        # when it is set.
        template = merge({
          type          = local.es.type
          engineVersion = "v2"
          mergePolicy   = "Merge"
          metadata = {
            labels      = local.es.labels
            annotations = local.es.annotations
          }
        }, length(local.es.template_data) == 0 ? {} : { data = local.es.template_data })
      }
      dataFrom = [
        { extract = { key = var.path } },
      ]
    }
  }

  depends_on = [vault_kv_secret_v2.this]
}
