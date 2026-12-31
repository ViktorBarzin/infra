
# config.yml comes from Secret redfish-exporter-config, which an
# ExternalSecret renders from local.redfish_config_template (secrets.tf). It
# was a ConfigMap, which put the iDRAC password in the state.
resource "kubernetes_deployment" "idrac-redfish" {
  metadata {
    name      = "idrac-redfish-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app  = "idrac-redfish-exporter"
      tier = var.tier
      # ADR-0014 service identity: monitoring is a multi-Service namespace, so
      # the namespace alone can't attribute Goldmane flows. Value = the
      # fronting Service name (kubernetes_service.idrac-redfish-exporter).
      "service-identity" = "idrac-redfish-exporter"
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "idrac-redfish-exporter"
      }
    }
    template {
      metadata {
        labels = {
          app = "idrac-redfish-exporter"
          # ADR-0014: Goldmane/Felix stamps POD labels onto flows, so the
          # disambiguating identity must live on the pod template (not just
          # the Deployment metadata above). Not in selector → no replace.
          "service-identity" = "idrac-redfish-exporter"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          # https://github.com/mrlhansen/idrac_exporter?tab=readme-ov-file
          # Upstream emits idrac_power_supply_input_voltage from the legacy Power
          # resource again since v2.6.0 (commit 46f4ff6), which retires the
          # viktorbarzin/idrac-redfish-exporter:2.4.1-voltage-fix rebuild.
          # Upstream publishes to GHCR since v2.3.0.
          image = "ghcr.io/mrlhansen/idrac_exporter:3.1.0"
          name  = "redfish-exporter"
          port {
            container_port = 9610
          }
          # /health: the exporter's own health endpoint, no login.
          readiness_probe {
            http_get {
              path = "/health"
              port = 9610
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }

          # It had no resources and took the LimitRange default (256Mi, 100m).
          # Request 128Mi against a 30-day working-set peak of 26 MiB (infra
          # audit 2026-12-26); CPU and the 256Mi limit stay as they were.
          resources {
            requests = {
              cpu    = "100m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }

          volume_mount {
            name       = "redfish-exporter-config"
            mount_path = "/etc/prometheus/idrac.yml"
            sub_path   = "config.yml"
          }
        }
        volume {
          name = "redfish-exporter-config"
          secret {
            secret_name = kubernetes_manifest.external_secret["redfish_exporter_config"].manifest.spec.target.name
          }
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "idrac-redfish-exporter" {
  metadata {
    name      = "idrac-redfish-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      "app" = "idrac-redfish-exporter"
    }
    # annotations = {
    #   "prometheus.io/scrape" = "true"
    #   "prometheus.io/path"   = "/metrics"
    #   "prometheus.io/port"   = "9090"
    # }
  }

  spec {
    selector = {
      "app" = "idrac-redfish-exporter"
    }
    port {
      name        = "http"
      port        = "9090"
      target_port = "9610"
    }
  }
}

module "idrac-redfish-exporter-ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Auth disabled: HA Sofia + Prometheus scrape this endpoint
  # programmatically (no browser, no SSO cookie). The
  # allow_local_access_only middleware (192.168.0.0/16 + 10.0.0.0/8)
  # already gates external access, so layering Authentik on top only
  # breaks the REST sensor in HA Sofia (it gets a 302 to authentik.viktorbarzin.me
  # and parses HTML instead of metrics).
  # auth = "none": HA Sofia REST sensors poll programmatically without cookies; Authentik OIDC flow incompatible with automation.
  auth                    = "none"
  namespace               = kubernetes_namespace.monitoring.metadata[0].name
  name                    = "idrac-redfish-exporter"
  root_domain             = "viktorbarzin.lan"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  port                    = 9090
  extra_annotations = {
    "gethomepage.dev/description" = "iDRAC Redfish metrics exporter"
    "gethomepage.dev/icon"        = "dell.png"
  }
}

# The exporter config with the iDRAC password as an ESO template field. The
# redfish-exporter-config ExternalSecret (secrets.tf) renders it.
locals {
  redfish_config_template = <<-EOF
    address: 0.0.0.0
    port: 9610
    hosts:
      ${var.idrac_host}:
        username: ${var.idrac_username}
        password: {{ .idrac_password }}
      default:
        username: ${var.idrac_username}
        password: {{ .idrac_password }}
    metrics:
      # SNMP (snmp-idrac job, dell_idrac module) is the FAST primary source
      # for dynamic + health metrics since 2026-06-05. This Redfish exporter
      # is the slow remnant (10m Prometheus scrape) serving only what SNMP
      # cannot: indicator LED, NIC link-speed Mbps, SSD life %, machine/BIOS
      # info, per-DIMM / per-NIC inventory, PSU input-watts/capacity.
      # NOTE: HA Sofia's sensor.r730_fan_speed reads idrac_sensors_fan_speed
      # from THIS exporter directly, so `sensors` MUST stay enabled.
      # events (SEL empty on this box), processors (cpu count via SNMP),
      # manager, extra -> left disabled (default false) to trim the walk.
      # v3.0.0 (2026-11-10) nests each group as <group>: {enabled: ...};
      # the flat 2.x form makes 3.x exit at start (rails revert 2026-11-07).
      all:
        enabled: false
      system:
        enabled: true
      sensors:
        enabled: true
      power:
        enabled: true
      storage:
        enabled: true
      network:
        enabled: true
      memory:
        enabled: true
  EOF
}
