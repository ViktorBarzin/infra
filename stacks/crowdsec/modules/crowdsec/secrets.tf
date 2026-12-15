# Secret values for this stack come from Vault through ESO (ADR-0046), so the
# stack state holds only their names. Each data entry maps a Secret key to
# [Vault path under secret/, property]. With template_data set, ESO renders
# those keys from the fetched values instead of copying them.

locals {
  external_secrets = {
    # LAPI environment. config.yaml.local and the Slack notification read
    # DB_PASSWORD and SLACK_WEBHOOK_URL as ${VAR}: CrowdSec expands
    # environment variables in both files when it loads them.
    "crowdsec-lapi-env" = {
      data = {
        DB_PASSWORD           = ["platform", "crowdsec_db_password"]
        BOUNCER_KEY_traefik   = ["platform", "traefik_bouncer_key"]
        BOUNCER_KEY_firewall  = ["platform", "firewall_bouncer_key"]
        BOUNCER_KEY_c2mirror  = ["platform", "crowdsec_c2mirror_bouncer_key"]
        BOUNCER_KEY_banmirror = ["platform", "crowdsec_banmirror_bouncer_key"]
        SLACK_WEBHOOK_URL     = ["platform", "alertmanager_slack_api_url"]
      }
    }
    "crowdsec-web" = {
      data = {
        CS_API_KEY          = ["platform", "crowdsec_dash_api_key"]
        CS_MACHINE_ID       = ["platform", "crowdsec_dash_machine_id"]
        CS_MACHINE_PASSWORD = ["platform", "crowdsec_dash_machine_password"]
      }
    }
    "crowdsec-c2-mirror-config" = {
      data          = { lapi_key = ["platform", local.blocklist_mirrors["c2"].vault_key] }
      template_data = { "crowdsec-blocklist-mirror.yaml" = local.blocklist_mirror_yaml_template["c2"] }
      labels        = { "app.kubernetes.io/name" = "crowdsec-c2-mirror", tier = var.tier }
      annotations   = { "reloader.stakater.com/match" = "true" }
    }
    "crowdsec-ban-mirror-config" = {
      data          = { lapi_key = ["platform", local.blocklist_mirrors["ban"].vault_key] }
      template_data = { "crowdsec-blocklist-mirror.yaml" = local.blocklist_mirror_yaml_template["ban"] }
      labels        = { "app.kubernetes.io/name" = "crowdsec-ban-mirror", tier = var.tier }
      annotations   = { "reloader.stakater.com/match" = "true" }
    }
    "crowdsec-firewall-bouncer-config" = {
      data          = { api_key = ["platform", "firewall_bouncer_key"] }
      template_data = { "crowdsec-firewall-bouncer.yaml" = local.firewall_bouncer_yaml_template }
      labels        = { "app.kubernetes.io/name" = "crowdsec-firewall-bouncer", tier = var.tier }
      annotations   = { "reloader.stakater.com/match" = "true" }
    }
  }
}

resource "kubernetes_manifest" "external_secret" {
  for_each = local.external_secrets

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = each.key
      namespace = kubernetes_namespace.crowdsec.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = each.key
        creationPolicy = "Owner"
        template = merge(
          {
            type          = "Opaque"
            engineVersion = "v2"
            metadata = {
              labels      = lookup(each.value, "labels", {})
              annotations = lookup(each.value, "annotations", {})
            }
          },
          contains(keys(each.value), "template_data") ? { data = each.value.template_data } : {},
        )
      }
      data = [for k, ref in each.value.data : {
        secretKey = k
        remoteRef = { key = ref[0], property = ref[1] }
      }]
    }
  }
}
