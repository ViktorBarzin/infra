
# pve.yml comes from Secret pve-exporter-config, which an ExternalSecret
# renders from Vault (secrets.tf).
resource "kubernetes_deployment" "pve_exporter" {
  metadata {
    name      = "proxmox-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      tier = var.tier
      # ADR-0014 service identity: monitoring is a multi-Service namespace, so
      # the namespace alone can't attribute Goldmane flows. Value = the
      # fronting Service name (kubernetes_service.proxmox-exporter).
      "service-identity" = "proxmox-exporter"
    }
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "proxmox-exporter"
      }
    }

    template {
      metadata {
        labels = {
          app = "proxmox-exporter"
          # ADR-0014: Goldmane/Felix stamps POD labels onto flows, so the
          # disambiguating identity must live on the pod template (not just
          # the Deployment metadata above). Not in selector → no replace.
          "service-identity" = "proxmox-exporter"
        }
      }

      spec {
        priority_class_name = var.restart_group.class
        container {
          name  = "proxmox-exporter"
          image = "prompve/prometheus-pve-exporter:3.12.0"

          port {
            container_port = 9221
          }

          # Request 128Mi against a 30-day working-set peak of 58 MiB (infra
          # audit 2026-12-26); the 256Mi limit stays as headroom.
          resources {
            requests = {
              cpu    = "15m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }

          # Mount the file into the container
          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/prometheus"
            read_only  = true
          }
        }

        volume {
          name = "config-volume"
          secret {
            secret_name = kubernetes_manifest.external_secret["pve_exporter_config"].manifest.spec.target.name
            items {
              key  = "pve.yml"
              path = "pve.yml" # This results in /etc/prometheus/pve.yml
            }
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
    ]
  }
}

resource "kubernetes_service" "proxmox-exporter" {
  metadata {
    name      = "proxmox-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      "app" = "proxmox-exporter"
    }
    annotations = {
      # Use scrape_slow (5m interval, 30s timeout in prometheus values) because
      # the PVE API endpoint regularly takes ~11s with ~1000 k8s-csi LVs on the
      # host, blowing past the default 10s scrape_timeout and flapping the
      # ProxmoxMetricsMissing + ScrapeTargetDown alerts. The slow job is gated
      # by the `prometheus_io_scrape_slow=true` annotation in
      # prometheus_chart_values.tpl and also excludes us from the fast job.
      "prometheus.io/scrape_slow"   = "true"
      "prometheus.io/port"          = 9221
      "prometheus.io/path"          = "/pve"
      "prometheus.io/param_target"  = "192.168.1.127"
      "prometheus.io/param_node"    = "1"
      "prometheus.io/param_cluster" = "1"
    }
  }

  spec {
    selector = {
      "app" = "proxmox-exporter"
    }
    port {
      name        = "http"
      port        = 9221
      target_port = 9221
    }
  }
}

# To monitor the pve node, use the node exporter and the playbook in this repo. from the root run:
# ansible-playbook -i ./playbooks/inventory.ini  ./playbooks/deploy_node_exporter.yaml
# This installs the exporter binary
