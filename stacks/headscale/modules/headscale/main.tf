
variable "tls_secret_name" {}
variable "tier" { type = string }
# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "headscale_acl" {}
variable "nfs_server" { type = string }
variable "base_policy_json" {
  type        = string
  description = "acl.hujson as canonical JSON. Written to Vault secret/headscale base_policy, where the device registry (stacks/wifi) reads it."
}

locals {
  # One pin for both images, so the policy-seed init container's CLI never
  # opens the database with a different headscale than the server: a bypass
  # CLI runs the schema migrations of its own version.
  # renovate: datasource=docker depName=headscale/headscale
  headscale_version = "v0.29.9"

  # The policy-seed init container's script. In database mode an empty
  # database means NO policy, and headscale then allows all traffic. So
  # before the server starts, this loads the base policy (acl.yaml from the
  # ConfigMap headscale-acl) when the database holds none, and does nothing
  # when it holds one: the device registry (stacks/wifi) owns the live
  # policy from then on. Any other error from `policy get` (a corrupt or
  # unreadable database) stops the pod, so the server never starts without
  # a policy. The bypass CLI must not run next to a server on the same
  # database; strategy Recreate below guarantees that.
  policy_seed_script = <<-EOT
    set -u
    out=$(headscale policy get --bypass-grpc-and-access-database-directly --force 2>&1) && { echo "policy stored; nothing to seed"; exit 0; }
    case "$out" in
      *"acl policy not found"*)
        echo "no stored policy; loading the base policy"
        exec headscale policy set --bypass-grpc-and-access-database-directly --force -f /etc/headscale/acl.yaml
        ;;
    esac
    echo "$out" >&2
    exit 1
  EOT
}

resource "kubernetes_namespace" "headscale" {
  metadata {
    name = "headscale"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

module "nfs_data_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "headscale-data-host"
  namespace          = kubernetes_namespace.headscale.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/headscale"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "headscale-data-encrypted"
    namespace = kubernetes_namespace.headscale.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "headscale" {
  metadata {
    name      = "headscale"
    namespace = kubernetes_namespace.headscale.metadata[0].name
    labels = {
      app  = "headscale"
      tier = var.tier
      # scare to try but probably non-http will fail
      # "istio-injection" : "enabled"
    }

    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    # Recreate is load-bearing: the policy-seed init container opens the
    # database with the bypass CLI, which must never run while a headscale
    # server has it open. Recreate stops the old pod before the new one
    # starts, so the seed always runs with headscale stopped.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "headscale"
      }
    }
    template {
      metadata {
        labels = {
          app = "headscale"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        # Loads the base policy into an empty database before the server
        # starts (local.policy_seed_script). The -debug image is the same
        # build with a shell; the main image is distroless.
        init_container {
          name    = "policy-seed"
          image   = "headscale/headscale:${local.headscale_version}-debug"
          command = ["sh", "-c", local.policy_seed_script]
          env {
            name  = "HEADSCALE_POLICY_MODE"
            value = "database"
          }
          resources {
            requests = {
              cpu    = "20m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/headscale"
          }
          volume_mount {
            mount_path = "/mnt"
            name       = "nfs-config"
          }
        }
        container {
          image   = "headscale/headscale:${local.headscale_version}"
          name    = "headscale"
          command = ["headscale", "serve"]

          # The policy lives in the database (policy.mode database), and the
          # device registry (stacks/wifi) is its only writer: it pushes the
          # base policy plus the Device roles through the API. This env var
          # overrides policy.mode: file in the Vault config (secret/platform
          # headscale_config); verified on 0.29.9. With it, policy.path is
          # not read. Docs: docs/runbooks/headscale-policy.md.
          env {
            name  = "HEADSCALE_POLICY_MODE"
            value = "database"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          port {
            container_port = 8080
          }
          port {
            container_port = 9090
          }
          port {
            container_port = 41641
          }
          port {
            container_port = 3479
            protocol       = "UDP"
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/headscale"
          }

          volume_mount {
            mount_path = "/mnt"
            name       = "nfs-config"
          }
        }
        # config.yaml and derp.yaml from the Secret, acl.yaml from the ConfigMap.
        volume {
          name = "config-volume"
          projected {
            sources {
              secret {
                name = kubernetes_manifest.headscale_config.manifest.spec.target.name
                items {
                  key  = "config.yaml"
                  path = "config.yaml"
                }
                items {
                  key  = "derp.yaml"
                  path = "derp.yaml"
                }
              }
            }
            sources {
              config_map {
                name = kubernetes_config_map.headscale_acl.metadata[0].name
                items {
                  key  = "acl.yaml"
                  path = "acl.yaml"
                }
              }
            }
          }
        }

        volume {
          name = "nfs-config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
          }
        }
        # container {
        #   image = "simcu/headscale-ui:0.1.4"
        #   name  = "headscale-ui"
        #   port {
        #     container_port = 80
        #   }
        # }
        container {
          image = "ghcr.io/gurucomputing/headscale-ui:2026.03.17@sha256:015f5ba04bcbd5ee03178540a1dbbfc97b6896d7411032e3bf33c2f3e08f8b6f"
          # image = "ghcr.io/tale/headplane:0.3.2"
          name = "headscale-ui"

          resources {
            requests = {
              cpu    = "25m"
              memory = "128Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          port {
            container_port = 8081
            # container_port = 3000
          }
          env {
            name  = "HTTP_PORT"
            value = "8081"
          }
          # env {
          #   name  = "HTTPS_PORT"
          #   value = "8082"
          # }
          env {
            name  = "HEADSCALE_URL"
            value = "http://localhost:8080"
          }
          dynamic "env" {
            for_each = toset(["COOKIE_SECRET", "ROOT_API_KEY"])
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = kubernetes_manifest.headscale_ui_secrets.manifest.spec.target.name
                  key  = env.value
                }
              }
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
    ignore_changes = [spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}
resource "kubernetes_service" "headscale" {
  metadata {
    name      = "headscale"
    namespace = kubernetes_namespace.headscale.metadata[0].name
    labels = {
      "app" = "headscale"
    }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/port"   = "9090"
    }
    # annotations = {
    #   "metallb.universe.tf/allow-shared-ip" : "shared"
    # }
  }

  spec {
    # type                    = "LoadBalancer"
    # external_traffic_policy = "Cluster"
    selector = {
      app = "headscale"

    }
    port {
      name     = "headscale"
      port     = "8080"
      protocol = "TCP"
    }
    port {
      name        = "headscale-ui"
      port        = "80"
      target_port = 8081
      # target_port = 3000
      protocol = "TCP"
    }
    port {
      name     = "metrics"
      port     = "9090"
      protocol = "TCP"
    }
  }
}

module "ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Headscale is the Tailscale control plane — native Tailscale clients
  # register, exchange keys, and pull DERP maps from headscale.viktorbarzin.me.
  # Forward-auth would break every Tailscale client. Headscale has its own
  # OIDC + preauth-key auth at the app layer; the web admin UI lives on a
  # separate /web ingress that remains auth=required.
  # auth = "app": Headscale control plane — native Tailscale clients register + exchange keys using headscale's own OIDC + preauth-key auth; backend manages authentication.
  auth      = "app"
  dns_type  = "non-proxied"
  namespace = kubernetes_namespace.headscale.metadata[0].name
  name      = "headscale"
  # No Turnstile gate: Tailscale clients open its OIDC/register pages in a browser (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  port            = 8080
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Headscale"
    "gethomepage.dev/description"  = "VPN mesh network"
    "gethomepage.dev/icon"         = "headscale.png"
    "gethomepage.dev/group"        = "Identity & Security"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Dedicated IngressRoute for DERP — bypasses CrowdSec, rate limiting, anti-AI,
# and error pages middlewares that interfere with the Upgrade: DERP protocol.
resource "kubernetes_manifest" "derp_ingress_route" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "headscale-derp"
      namespace = kubernetes_namespace.headscale.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match = "Host(`headscale.viktorbarzin.me`) && PathPrefix(`/derp`)"
        kind  = "Rule"
        services = [{
          name = kubernetes_service.headscale.metadata[0].name
          port = 8080
        }]
        # Minimal middleware — retry + rate-limit. No CrowdSec/anti-AI (DERP is a relay protocol)
        middlewares = [
          {
            name      = "retry"
            namespace = "traefik"
          },
          {
            name      = "rate-limit"
            namespace = "traefik"
          },
        ]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

module "ingress-ui" {
  source    = "../../../../modules/kubernetes/ingress_factory"
  auth      = "required"
  namespace = kubernetes_namespace.headscale.metadata[0].name
  name      = "headscale-ui"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  host             = "headscale"
  service_name     = "headscale"
  port             = 80
  ingress_path     = ["/web"]
  tls_secret_name  = var.tls_secret_name
}

resource "kubernetes_service" "headscale-server" {
  metadata {
    name      = "headscale-server"
    namespace = kubernetes_namespace.headscale.metadata[0].name
    labels = {
      "app" = "headscale"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip" = "shared"
    }
  }

  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Cluster"
    selector = {
      app = "headscale"

    }
    # port {
    #   name     = "headscale-tcp"
    #   port     = "41641"
    #   protocol = "TCP"
    # }
    port {
      name     = "headscale-udp"
      port     = "41641"
      protocol = "UDP"
    }
  }
}

# config.yaml holds the OIDC client secret, so ESO copies it and derp.yaml
# from Vault (secret/platform) into a Secret. Their contents are not visible
# here. One arrangement in them is easy to undo by accident:
#
#   The home DERP region (999) is declared BY HAND in derp.yaml, with
#   automatically_add_embedded_derp_region set to false. DERP itself stays on
#   443 through Traefik, but the region's stunport points at coturn (3478),
#   not at headscale's own embedded STUN (3479). Measured 2026-08-30: the
#   embedded STUN answers nothing on any path — the LB IP, the pod IP from
#   two different nodes including its own, and the public IP via the WAN
#   hairpin all time out — while coturn answers correctly and, because it
#   sits on a dedicated LB IP with ETP=Local, reports the real client
#   address instead of a cluster node IP.
#
# Turning the auto-add flag back on would silently replace the hand-written
# region with one pointing back at 3479 and break NAT traversal again.
#
# Headscale still binds 3479 inside the pod, because it refuses to start
# without stun_listen_addr while the DERP server is enabled. Nothing reaches
# it: the Service above does not expose it, and OPNsense and the Flint have
# no forward for it since 2026-12-16.
resource "kubernetes_manifest" "headscale_config" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "headscale-config"
      namespace = kubernetes_namespace.headscale.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "headscale-config"
        creationPolicy = "Owner"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "config.yaml", remoteRef = { key = "platform", property = "headscale_config" } },
        { secretKey = "derp.yaml", remoteRef = { key = "platform", property = "headscale_derp_map" } },
      ]
    }
  }
}

# The base policy from acl.hujson (see the stack's main.tf). It holds no
# secret, so it stays a ConfigMap. In database mode headscale does not read
# it: the policy-seed init container loads it into an empty database, and it
# is the break-glass copy for a return to file mode. No Reloader annotation:
# a restart does not reload a stored policy. A change reaches the live policy
# through Vault (below) and the registry's next push.
resource "kubernetes_config_map" "headscale_acl" {
  metadata {
    name      = "headscale-acl"
    namespace = kubernetes_namespace.headscale.metadata[0].name
  }

  data = {
    "acl.yaml" = var.headscale_acl
  }
}

# The base policy for the device registry (stacks/wifi), which reads
# secret/headscale base_policy through its ExternalSecret
# headscale-base-policy and pushes base plus Device roles. data_json, not
# write-only: the policy is not a credential, the ConfigMap above already
# holds it in state, and a plan then shows any drift. The undo for a bad
# push loads this value back (docs/runbooks/headscale-policy.md).
resource "vault_kv_secret_v2" "base_policy" {
  mount     = "secret"
  name      = "headscale"
  data_json = jsonencode({ base_policy = var.base_policy_json })
}

# The headscale-ui cookie secret and root API key.
resource "kubernetes_manifest" "headscale_ui_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "headscale-ui"
      namespace = kubernetes_namespace.headscale.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "headscale-ui"
        creationPolicy = "Owner"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "COOKIE_SECRET", remoteRef = { key = "platform", property = "headscale_ui_cookie_secret" } },
        { secretKey = "ROOT_API_KEY", remoteRef = { key = "platform", property = "headscale_ui_api_key" } },
      ]
    }
  }
}

# Backup CronJob — sqlite3 .backup from proxmox-lvm to NFS for cloud sync pickup
# Uses pod_affinity to co-locate with headscale pod (required for RWO PVC access)
resource "kubernetes_cron_job_v1" "headscale_backup" {
  metadata {
    name      = "headscale-backup"
    namespace = kubernetes_namespace.headscale.metadata[0].name
  }
  spec {
    concurrency_policy            = "Replace"
    schedule                      = "0 */6 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "headscale"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            container {
              name  = "backup"
              image = "docker.io/library/alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
                set -euxo pipefail
                apk add --no-cache sqlite
                now=$(date +"%Y_%m_%d_%H_%M")
                mkdir -p /backup
                sqlite3 /data/db.sqlite ".backup /backup/db.sqlite.bak"
                echo "Backup completed at $(date)"
              EOT
              ]
              volume_mount {
                name       = "data"
                mount_path = "/data"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_data_host.claim_name
              }
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Grafana dashboard
resource "kubernetes_config_map" "grafana_headscale_dashboard" {
  metadata {
    name      = "grafana-headscale-dashboard"
    namespace = "monitoring"
    labels = {
      grafana_dashboard = "1"
    }
    annotations = {
      grafana_folder = "Networking"
    }
  }
  data = {
    "headscale.json" = file("${path.module}/dashboards/headscale.json")
  }
}
