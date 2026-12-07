# Secret values for this stack come from Vault through ESO (ADR-0046), so the
# stack state holds only their names.

locals {
  # name => { Secret key = [Vault path under secret/, property] }
  external_secrets = {
    # Emergency basicAuth for auth-proxy while Authentik is down.
    "auth-proxy-htpasswd" = {
      htpasswd = ["platform", "auth_fallback_htpasswd"]
    }
    # LAPI key of the in-process crowdsec-bouncer plugin. stacks/crowdsec seeds
    # the same Vault field into LAPI as BOUNCER_KEY_traefik.
    "crowdsec-bouncer" = {
      lapiKey = ["platform", "traefik_bouncer_key"]
    }
    # x402 wallet (Base mainnet) and the Alertmanager Slack webhook that
    # receives payment events. Both live in secret/viktor.
    "x402-gateway" = {
      WALLET_ADDRESS     = ["viktor", "x402_wallet_address"]
      NOTIFY_WEBHOOK_URL = ["viktor", "alertmanager_slack_api_url"]
    }
  }
}

resource "kubernetes_manifest" "external_secret" {
  for_each = local.external_secrets

  field_manager {
    force_conflicts = true
  }
  # The crowdsec Middleware and the Deployments read these Secrets: the apply
  # waits until ESO has written them.
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = each.key
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = each.key
        creationPolicy = "Owner"
        template       = { type = "Opaque" }
      }
      data = [for k, ref in each.value : {
        secretKey = k
        remoteRef = { key = ref[0], property = ref[1] }
      }]
    }
  }
}
