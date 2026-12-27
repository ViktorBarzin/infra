# Three Cloudflare values the shop's pods need (ADR-0046): the analytics token
# (analytics.tf), the cache purge token (edge-purge.tf) and the shop tunnel's
# token (domain.tf). Cloudflare returns each one to this stack, so the state
# keeps it as a Residual secret (docs/agents/residual-secrets.md). The stack
# writes each to its own path under secret/generated/tatkovagradina/ with
# data_json_wo, and an ExternalSecret copies it into the namespace, the same
# way as stacks/tv/cloudflare-analytics.tf.
#
# Rotate one by tainting its source (cloudflare_api_token.shop_analytics,
# cloudflare_api_token.shop_purge, or random_bytes.com_tunnel_secret for the
# tunnel) and raising its version below in the same apply: an unchanged
# version writes nothing, and the pods keep the old value.

locals {
  provider_secrets = {
    analytics = {
      secret  = local.analytics_secret
      path    = "generated/tatkovagradina/cloudflare-analytics"
      key     = "token"
      version = 1
    }
    edge_purge = {
      secret  = local.edge_purge_secret
      path    = "generated/tatkovagradina/edge-purge"
      key     = "token"
      version = 1
    }
    tunnel = {
      secret  = "tatkovagradina-tunnel"
      path    = "generated/tatkovagradina/tunnel"
      key     = "TUNNEL_TOKEN"
      version = 1
    }
  }
}

resource "vault_kv_secret_v2" "provider_secret" {
  for_each = local.provider_secrets
  mount    = "secret"
  name     = each.value.path
  data_json_wo = jsonencode({
    (each.value.key) = {
      analytics  = cloudflare_api_token.shop_analytics.value
      edge_purge = cloudflare_api_token.shop_purge.value
      tunnel     = data.cloudflare_zero_trust_tunnel_cloudflared_token.com.token
    }[each.key]
  })
  data_json_wo_version = each.value.version
  disable_read         = true
}

resource "kubernetes_manifest" "provider_secret" {
  for_each = local.provider_secrets
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = each.value.secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name     = each.value.secret
        template = { type = "Opaque" }
      }
      data = [
        { secretKey = each.value.key, remoteRef = { key = vault_kv_secret_v2.provider_secret[each.key].name, property = each.value.key } },
      ]
    }
  }
}

# Until 2026-12-27 the stack wrote these Secrets itself; ESO adopted them with
# the same data.
removed {
  from = kubernetes_secret_v1.analytics
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret_v1.edge_purge
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret_v1.com_tunnel_token
  lifecycle {
    destroy = false
  }
}
