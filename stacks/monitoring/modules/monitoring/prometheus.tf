

resource "kubernetes_persistent_volume_claim" "prometheus_server_pvc" {
  metadata {
    name      = "prometheus-data-proxmox"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    annotations = {
      # threshold = free-space % below which autoresizer expands.
      # 10% means "expand when 90% used" (the conventional knob).
      # WAS 90% — that's "expand when 10% used", which would
      # autoresize this volume from 200Gi → 500Gi in 6 cycles.
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "10%"
      "resize.topolvm.io/storage_limit" = "500Gi"
    }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm"
    resources {
      requests = {
        storage = "200Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this ignore_changes, every TF apply
    # tries to revert the live size back to 200Gi, hits the
    # K8s shrink-forbidden rule, and forces a destroy+recreate that
    # leaves the PVC stuck in Terminating until the pod releases it.
    # (Root cause of the prometheus-data-proxmox + technitium-primary-config-encrypted
    # Terminating-but-in-use incident on 2026-05-10.)
    ignore_changes = [spec[0].resources[0].requests]
  }
}

module "nfs_prometheus_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "monitoring-prometheus-backup-host"
  namespace          = kubernetes_namespace.monitoring.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/prometheus-backup"
  storage_class_name = "nfs-pve"
}

resource "helm_release" "prometheus" {
  namespace        = kubernetes_namespace.monitoring.metadata[0].name
  create_namespace = true
  name             = "prometheus"

  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus"
  # version    = "15.0.2"
  version = "31.0.2"

  # wait=false: do NOT block the apply on the slow Recreate + WAL-replay roll.
  # Blocking held an ~15-min in-flight `helm upgrade` that Woodpecker's
  # cancel-on-new-push SIGKILLed mid-flight, wedging the release in
  # `pending-upgrade` (#6073 — recurred 4x on 2026-07-26) and taking the later
  # stacks in the same CI run down with it (immich never applied). With
  # wait=false helm writes the manifests and returns in ~1-2s; the pod still
  # rolls async (expected ~1-2min prometheus blip, memory #8956) and a failed
  # roll is caught by PrometheusDown + cluster_healthcheck #18, not by a blocked
  # apply. The helm-unstick CronJob (helm_unstick.tf) mops up any residual wedge.
  wait    = false
  timeout = 900 # ceiling for the (now non-blocking) rollout
  # force_update disabled 2026-04-23: caused Helm to try replacing the bound
  # pushgateway PVC (added in rev 188, see commit e51c104), which is immutable.
  # Re-enable temporarily only when a StatefulSet volumeClaimTemplate change needs --force.
  force_update = false
  # atomic stays off on purpose: Helm turns wait on whenever atomic is set,
  # which would bring back the blocking upgrade that wait=false above avoids.
  # cleanup_on_fail only removes resources a failed upgrade created.
  cleanup_on_fail = true

  # Keep at most 10 release records (Helm's own CLI default). Every alert-rule
  # edit is a values change and so a new revision, and with no cap this release
  # had grown to 105 records by 2026-09-23, most of the namespace's 160. The
  # helm-unstick CronJob lists every release record here and its kubectl peak
  # grows about 1 MiB per record, which OOM-killed it twice (96Mi, then 256Mi).
  # Helm prunes on the next upgrade and never deletes the deployed revision,
  # which is the fallback helm-unstick needs. grafana, alloy and loki carry the
  # same cap for the same reason.
  max_history = 10

  # The Vault-derived secrets are NOT passed into templatefile(). They come
  # from data "vault_kv_secret_v2", which vault provider v5 marks deprecated,
  # so each value carries sensitive + deprecation marks. Terraform 1.15 checks
  # that templatefile() returns the same result at plan and apply, hashing the
  # marks too, and that check failed intermittently with "function returned an
  # inconsistent result" -- the monitoring apply broke from ~2026-11-02 (infra
  # #172; grafana.tf hit the same on 2026-10-17). The template carries literal
  # @@NAME@@ placeholders instead and replace() fills them after rendering;
  # replace() is not consistency-checked. set_sensitive cannot be used for
  # the tuya and dawarich values because they sit inside extraScrapeConfigs
  # strings.
  values = [
    replace(replace(replace(
      templatefile("${path.module}/prometheus_chart_values.tpl", {
        authentik_walloff_targets         = local.authentik_walloff_targets
        authentik_walloff_options_targets = local.authentik_walloff_options_targets
        pages_public_targets              = local.pages_public_targets
      }),
      "@@TUYA_API_KEY@@", var.tiny_tuya_service_secret),
      "@@DAWARICH_METRICS_USERNAME@@", var.dawarich_metrics_username),
    "@@DAWARICH_METRICS_PASSWORD@@", var.dawarich_metrics_password)
  ]

  # The helm provider prints the release's deployed values (the metadata
  # attribute) in plain text in every plan that changes this release, and CI
  # logs are public. It cloaks only set_sensitive paths there, so the
  # Alertmanager SMTP password and Slack webhook go in here, not in values.
  # A set_sensitive path must contain no escaped dot: the provider splits it
  # on every "." when it cloaks, and an escaped key stays in plain text.
  set_sensitive = [
    { name = "alertmanager.config.global.smtp_auth_password", value = var.alertmanager_account_password, type = "string" },
    { name = "alertmanager.config.global.slack_api_url", value = var.alertmanager_slack_api_url, type = "string" },
  ]

  # The haos scrape job now reads its credential from this Secret's mount, so
  # the Secret has to exist before the pod is rescheduled onto the new values.
  depends_on = [
    kubernetes_secret.haos_scrape_token,
    kubernetes_cluster_role_binding.prometheus_server_nodes_proxy,
  ]
}

# Chart 29 dropped `nodes/proxy` from the prometheus-server ClusterRole (25.x
# had it). Our kubernetes-nodes and kubernetes-nodes-cadvisor jobs reach each
# kubelet through the API server's node proxy
# (/api/v1/nodes/<node>/proxy/metrics and .../metrics/cadvisor), and that path
# needs `get` on nodes/proxy. Without this grant those 12 targets return 403,
# which removes container_* and kubelet_volume_stats_* (pvc-autoresizer reads
# the latter). Declared here, not in the chart, because the chart exposes no
# extra-rules value. The binding exists before the chart narrows its own role,
# via depends_on above.
resource "kubernetes_cluster_role" "prometheus_server_nodes_proxy" {
  metadata {
    name = "prometheus-server-nodes-proxy"
  }
  rule {
    api_groups = [""]
    resources  = ["nodes/proxy"]
    verbs      = ["get"]
  }
}

resource "kubernetes_cluster_role_binding" "prometheus_server_nodes_proxy" {
  metadata {
    name = "prometheus-server-nodes-proxy"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.prometheus_server_nodes_proxy.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "prometheus-server"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
}

# prometheus-server carried a Keel opt-out (keel.sh/policy: never) in the chart
# values until the Keel cutover, batch B12 on 2026-10-10. See the note on
# `server:` in prometheus_chart_values.tpl.

# Local-only Prometheus query-API ingress for ha-sofia REST sensors (added
# 2026-06-05). ha-sofia (external HAOS) reads R730 iDRAC SNMP metrics
# (r730_idrac_coolingDeviceReading, etc.) by querying Prometheus directly via
# this host instead of hitting the slow on-demand Redfish exporter. Distinct
# host (prometheus-query.viktorbarzin.lan) + resource name to avoid colliding
# with the chart-created `prometheus-server` ingress (prometheus.viktorbarzin.me).
# Path-scoped to /api/v1/query so ONLY the read-only instant-query endpoint is
# reachable on the LAN — not the UI, admin, or federation endpoints.
module "prometheus-query-ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # auth = "none": ha-sofia REST sensor queries the Prometheus HTTP API
  # programmatically (no browser, no SSO cookie); the allow_local_access_only
  # IP allowlist (LAN subnets) is the gate. Authentik OIDC would 302 every call.
  auth                    = "none"
  namespace               = kubernetes_namespace.monitoring.metadata[0].name
  name                    = "prometheus-query"
  service_name            = "prometheus-server"
  root_domain             = "viktorbarzin.lan"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  port                    = 80
  ingress_path            = ["/api/v1/query"]
  extra_annotations = {
    "gethomepage.dev/description" = "Prometheus query API"
    "gethomepage.dev/icon"        = "prometheus.png"
  }
}

# OTLP metric ingest for Claude Code's native telemetry
# (docs/adr/0025-claude-session-telemetry.md). Claude sessions on the devvm
# export claude_code.* metrics over OTLP/HTTP to
# /api/v1/otlp/v1/metrics, enabled by the otlp-write-receiver feature flag in
# prometheus_chart_values.tpl.
#
# A SEPARATE ingress rather than another path on prometheus-query: that one is
# documented as read-only and named for it, and this one accepts writes.
#
# The host is .me, not .lan, for a TLS reason rather than a routing one. The
# wildcard certificate covers *.viktorbarzin.me only, so a .lan host fails
# hostname verification — which the existing LAN clients work around with
# insecure_skip_verify. Claude's exporter is inside the Claude process, and the
# only way to relax verification there is NODE_TLS_REJECT_UNAUTHORIZED, which
# would also stop verifying its calls to the Anthropic API. A hostname the
# certificate already covers avoids the problem instead of suppressing it.
module "prometheus-otlp-ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # auth = "none": an OTLP exporter is not a browser and holds no SSO cookie;
  # Authentik would 302 every push. The LAN allowlist is the gate, exactly as
  # for prometheus-query above.
  auth                    = "none"
  namespace               = kubernetes_namespace.monitoring.metadata[0].name
  name                    = "prometheus-otlp"
  service_name            = "prometheus-server"
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  port                    = 80
  ingress_path            = ["/api/v1/otlp"]
  # A .me host defaults to dns_type = "none", which since the wildcard
  # consolidation (ADR-0021) is NOT private — every recordless name resolves
  # through the tunnel and reaches Traefik. "internal" publishes the internal
  # Traefik LB address instead, so the name resolves anywhere but only routes
  # from the LAN/VPN. The IP allowlist above is the actual gate; this keeps a
  # write endpoint off the public path entirely.
  dns_type = "internal"
  # Internal-only, so no Uptime Kuma external monitor — one would probe from
  # outside and be permanently red.
  external_monitor = false
  # Telemetry arrives in bursts at each export interval, from every active
  # session at once. The default rate limit is sized for browsers.
  skip_default_rate_limit = true
  extra_annotations = {
    "gethomepage.dev/description" = "Prometheus OTLP metric ingest for Claude Code telemetry (LAN only)"
    "gethomepage.dev/icon"        = "prometheus.png"
  }
}

# The Home Assistant scrape credential, kept OUT of the rendered Prometheus
# ConfigMap.
#
# It used to be interpolated straight into prometheus_chart_values.tpl as
# `bearer_token: "<jwt>"`, which lands verbatim in configmap
# monitoring/prometheus-server. ClusterRole oidc-power-user-readonly grants
# get/list/watch on configmaps cluster-wide and has no `secrets` rule at all,
# so every power-user could read Viktor's full-access HA token — walking
# straight through the least-privilege carve-out stacks/openclaw/ha_tokens.tf
# exists to provide. Prometheus reads it from this Secret via
# `bearer_token_file` instead (infra#80, 2026-09-02).
resource "kubernetes_secret" "haos_scrape_token" {
  metadata {
    name      = "haos-scrape-token"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    token = var.haos_api_token
  }
  type = "Opaque"
}
