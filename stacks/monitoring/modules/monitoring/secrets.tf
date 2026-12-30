# Secrets of the monitoring stack as references (ADR-0046). The values live in
# Vault; these ExternalSecrets copy them into the namespace, so neither the
# state nor a Helm release holds a value. Each remoteRef names the Vault path
# (under secret/) and the key the stack read before.

locals {
  external_secrets = {
    # Slack webhook of the alert-digest, dns-digest and proxy-visit-digest
    # CronJobs: the one the Alertmanager receivers post with.
    alert_digest = {
      name = "alert-digest"
      data = {
        SLACK_WEBHOOK_URL = { key = "platform", property = "alertmanager_slack_api_url" }
      }
    }
    # dns-digest's read-only ClickHouse login (netsec_alerts: SELECT on
    # netsec.eve and netsec.technitium, stacks/claude-sessions/files/users.xml).
    dns_digest_clickhouse = {
      name = "dns-digest-clickhouse"
      data = {
        CH_PASSWORD = { key = "claude-sessions", property = "netsec_alerts_password" }
      }
    }
    # The cluster-puller PAT of the Forgejo registry integrity probe.
    forgejo_probe_credentials = {
      name = "forgejo-probe-credentials"
      data = {
        REG_PASS = { key = "viktor", property = "forgejo_pull_token" }
      }
      template_data = { REG_USER = "cluster-puller" }
    }
    # Credential files of the Prometheus scrape jobs. prometheus-server mounts
    # this Secret at /etc/secrets/haos (the name predates the other keys) and
    # the scrape configs read each key as a file, so the rendered ConfigMap,
    # which every power-user can read, holds no credential (infra#80).
    haos_scrape_token = {
      name = "haos-scrape-token"
      data = {
        token                     = { key = "platform", property = "haos_api_token" }
        tuya_api_key              = { key = "platform", property = "tiny_tuya_service_secret" }
        dawarich_metrics_username = { key = "dawarich", property = "metrics_username" }
        dawarich_metrics_password = { key = "dawarich", property = "metrics_password" }
      }
    }
    # pve-exporter's config file.
    pve_exporter_config = {
      name = "pve-exporter-config"
      data = {
        pve_password = { key = "platform", property = "pve_password" }
      }
      merge = false
      template_data = {
        "pve.yml" = <<-EOF
          default:
              user: "root@pam"
              password: {{ .pve_password }}
              verify_ssl: false
              timeout: 30
        EOF
      }
    }
    # redfish-exporter's config file (idrac.tf). It was a ConfigMap; the
    # Reloader annotation restarts the exporter when it changes, because a
    # subPath mount does not update.
    redfish_exporter_config = {
      name = "redfish-exporter-config"
      data = {
        idrac_password = { key = "platform", property = "monitoring_idrac_password" }
      }
      merge         = false
      annotations   = { "reloader.stakater.com/match" = "true" }
      template_data = { "config.yml" = local.redfish_config_template }
    }
    # Grafana's admin login, for the chart's admin.existingSecret.
    grafana_admin = {
      name = "grafana-admin"
      data = {
        admin-password = { key = "platform", property = "grafana_admin_password" }
      }
      template_data = { admin-user = "admin" }
    }
    # Credentials of the Home Assistant webhook contact points in
    # grafana_alerting.yaml, read by Grafana as $GRAFANA_HA_WEBHOOK_* through
    # envFromSecrets. The token is a Home Assistant long-lived access token.
    grafana_alerting = {
      name = "grafana-alerting-secrets"
      data = {
        GRAFANA_HA_WEBHOOK_TOKEN    = { key = "platform", property = "grafana_ha_webhook_token" }
        GRAFANA_HA_WEBHOOK_PASSWORD = { key = "platform", property = "grafana_ha_webhook_password" }
      }
    }
    # GitGuardian personal access token of the gitguardian Loop task
    # (gitguardian.tf): incidents:read and incidents:write.
    gitguardian = {
      name = "gitguardian"
      data = {
        GITGUARDIAN_TOKEN = { key = "gitguardian", property = "api_token" }
      }
    }
    # Alertmanager's credential files (alertmanager.extraSecretMounts).
    alertmanager_secrets = {
      name = "alertmanager-secrets"
      data = {
        smtp_auth_password = { key = "platform", property = "alertmanager_account_password" }
        slack_api_url      = { key = "platform", property = "alertmanager_slack_api_url" }
      }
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
      name      = each.value.name
      namespace = kubernetes_namespace.monitoring.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = each.value.name
        creationPolicy = "Owner"
        template = merge(
          {
            type          = "Opaque"
            engineVersion = "v2"
            # Merge keeps the data keys next to the template keys; Replace
            # writes the template keys only.
            mergePolicy = try(each.value.merge, true) ? "Merge" : "Replace"
          },
          length(try(each.value.annotations, {})) == 0 ? {} : { metadata = { annotations = each.value.annotations } },
          length(try(each.value.template_data, {})) == 0 ? {} : { data = each.value.template_data },
        )
      }
      data = [
        for k, ref in each.value.data : {
          secretKey = k
          remoteRef = { key = ref.key, property = ref.property }
        }
      ]
    }
  }
}

# Moved to the ExternalSecrets above on 2026-12-07 (ADR-0046). ESO adopted each
# Secret with the same data, so nothing restarted. haos-scrape-token: see
# prometheus.tf.
removed {
  from = kubernetes_secret.alert_digest
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.forgejo_probe_credentials
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.pve_exporter_config
  lifecycle {
    destroy = false
  }
}
