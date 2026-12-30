# CrowdSec decisions served as plain-text lists by crowdsecurity/blocklist-mirror,
# CrowdSec's own bouncer for this. The stream API it uses leaves out simulated
# decisions. Each mirror has its own bouncer key, filter, address and callers.
#
# c2 (network IDS plan, decision 4; docs/runbooks/network-ids.md): when one of
# our hosts reaches an abuse.ch botnet C2, the OPNsense agent's scenario
# viktor/abusech-c2-destination raises an alert on the C2 address, and the LAPI
# profile c2_destination_block (values.yaml) turns it into a decision of type
# c2-block. Only this mirror serves that type: Traefik's plugin, the node
# nftables bouncer and ipv6-ban-widen.sh act on type ban only, so a C2 that
# shares a cloud address never gets banned inbound for the whole cluster.
# The Sofia Flint pulls the list every 60 s and rejects forwarded connections
# to it, from the household and the server VLANs alike
# (scripts/sofia-flint/sofia-bans.sh). Until 2026-12-15 OPNsense pulled it
# into the URL-table alias crowdsec_c2 for VLAN 10 and VLAN 20 only.
#
# ban (docs/plans/2026-12-15-sofia-perimeter-firewall.md): the bans for the
# Sofia Flint, the perimeter firewall, which drops them before NAT and its
# port forwards (scripts/sofia-flint/sofia-bans.sh). The imported ASN lists
# (origin cscli-import) stay out: they target crawlers of our web services,
# which Traefik already blocks, and would only cost the router memory.
#
# Each Service keeps the client address (externalTrafficPolicy Local), so the
# mirror also checks the caller itself.

locals {
  blocklist_mirrors = {
    c2 = {
      address          = "10.0.20.212"
      callers          = ["192.168.1.1/32"]
      decision_types   = ["c2-block"]
      scenarios        = ["viktor/abusech-c2-destination"]
      origins          = ["crowdsec"]
      memory_limit     = "64Mi"
      vault_key        = "crowdsec_c2mirror_bouncer_key"
      update_frequency = "10s"
    }
    ban = {
      address          = "10.0.20.216"
      callers          = ["192.168.1.1/32"]
      decision_types   = ["ban"]
      scenarios        = []
      origins          = ["crowdsec", "CAPI", "cscli"]
      memory_limit     = "128Mi"
      vault_key        = "crowdsec_banmirror_bouncer_key"
      update_frequency = "10s"
    }
  }

  # ESO templates (secrets.tf): ESO fills in lapi_key from Vault.
  blocklist_mirror_yaml_template = { for name, m in local.blocklist_mirrors : name => yamlencode({
    config_version = "v1.0"
    crowdsec_config = {
      lapi_key                     = "{{ .lapi_key }}"
      lapi_url                     = "http://crowdsec-service.crowdsec.svc.cluster.local:8080/"
      update_frequency             = m.update_frequency
      include_scenarios_containing = m.scenarios
      exclude_scenarios_containing = []
      only_include_decisions_from  = m.origins
      insecure_skip_verify         = false
      supported_decisions_types    = m.decision_types
    }
    blocklists = [{
      format   = "plain_text"
      endpoint = "/security/blocklist"
      authentication = {
        type        = "ip_based"
        trusted_ips = concat(m.callers, ["127.0.0.1/32"])
      }
    }]
    listen_uri         = "0.0.0.0:41412"
    tls                = { cert_file = "", key_file = "" }
    metrics            = { enabled = true, endpoint = "/metrics" }
    log_media          = "stdout"
    log_level          = "info"
    enable_access_logs = true
  }) }
}

moved {
  from = kubernetes_deployment.c2_mirror
  to   = kubernetes_deployment.blocklist_mirror["c2"]
}

moved {
  from = kubernetes_service.c2_mirror
  to   = kubernetes_service.blocklist_mirror["c2"]
}

resource "kubernetes_deployment" "blocklist_mirror" {
  for_each = local.blocklist_mirrors

  metadata {
    name      = "crowdsec-${each.key}-mirror"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec-${each.key}-mirror"
      tier                     = var.tier
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "crowdsec-${each.key}-mirror"
      }
    }
    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "crowdsec-${each.key}-mirror"
          tier                     = var.tier
        }
        annotations = {
          "secret.reloader.stakater.com/reload" = kubernetes_manifest.external_secret["crowdsec-${each.key}-mirror-config"].manifest.metadata.name
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          name  = "mirror"
          image = "crowdsecurity/blocklist-mirror:v0.0.6"
          port {
            name           = "http"
            container_port = 41412
            protocol       = "TCP"
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/crowdsec/bouncers"
            read_only  = true
          }
          readiness_probe {
            tcp_socket {
              port = 41412
            }
            period_seconds = 10
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = each.value.memory_limit
            }
          }
        }
        volume {
          name = "config"
          secret {
            secret_name = kubernetes_manifest.external_secret["crowdsec-${each.key}-mirror-config"].manifest.metadata.name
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

resource "kubernetes_service" "blocklist_mirror" {
  for_each = local.blocklist_mirrors

  metadata {
    name      = "crowdsec-${each.key}-mirror"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec-${each.key}-mirror"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = each.value.address
    }
  }
  spec {
    type                        = "LoadBalancer"
    external_traffic_policy     = "Local"
    load_balancer_source_ranges = each.value.callers
    selector = {
      "app.kubernetes.io/name" = "crowdsec-${each.key}-mirror"
    }
    port {
      name        = "http"
      port        = 41412
      target_port = 41412
      protocol    = "TCP"
    }
  }
  lifecycle {
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
}
