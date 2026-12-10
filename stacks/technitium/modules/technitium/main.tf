variable "tls_secret_name" {}
variable "tier" { type = string }
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }

resource "kubernetes_namespace" "technitium" {
  metadata {
    name = "technitium"
    labels = {
      tier = var.tier
    }
    # stale cache error when trying to resolve
    # labels = {
    #   "istio-injection" : "enabled"
    # }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Traefik Service ClusterIP for the CoreDNS viktorbarzin.me block below.
# Pods cannot use the Traefik LB IP (.203, externalTrafficPolicy=Local — only
# nodes with a local Traefik endpoint answer), so in-cluster answers must
# target the ClusterIP. Read from the live Service so a recreate can never
# leave a stale literal (same pattern as the woodpecker-server hostAlias fix).
data "kubernetes_service" "traefik" {
  metadata {
    name      = "traefik"
    namespace = "traefik"
  }
}

# CoreDNS Corefile - manages cluster DNS resolution
# The viktorbarzin.lan block forwards to Technitium via ClusterIP (stable, LB-independent).
# A template regex in the viktorbarzin.lan block short-circuits junk queries
# caused by ndots:5 search domain expansion (e.g. www.cloudflare.com.viktorbarzin.lan,
# redis.redis.svc.cluster.local.viktorbarzin.lan) by returning NXDOMAIN for any
# query with 2+ labels before .viktorbarzin.lan. Legitimate single-label queries
# (e.g. idrac.viktorbarzin.lan) fall through to Technitium.
#
# The 1.168.192.in-addr.arpa block gives pods reverse DNS for the physical LAN.
# Technitium is authoritative for that zone, but nothing was asking it: the .:53
# block sends in-addr.arpa to 10.0.20.1 first, pfSense answers an authoritative
# NXDOMAIN, and that ends the lookup — the later upstreams never get a turn. So
# every in-cluster reverse lookup of a LAN host failed while the forward lookup
# worked fine.
#
# What that broke: postfix's reject_unknown_client_hostname needs
# forward-confirmed reverse DNS for the connecting client, so the Proxmox host at
# 192.168.1.127 was refused with "450 4.7.25 cannot find your hostname" 100-217
# times a day and its daily reports never arrived. Found 2026-08-21 while tracing
# a different mail fault; measured over the full 30d of Loki retention.
#
# Scoped to 192.168.1.0/24 deliberately. The cluster/VM range
# (20.0.10.in-addr.arpa) has to keep being answered by the kubernetes plugin in
# the .:53 block, which synthesises names like
# 10-0-20-105.node-local-dns.kube-system.svc.cluster.local that do
# forward-confirm — that is how mail from pods passes the same postfix check.
# Technitium holds no PTR for those node IPs, so pointing that zone here would
# refuse mail from every pod in the cluster.
resource "kubernetes_config_map" "coredns" {
  metadata {
    name      = "coredns"
    namespace = "kube-system"
  }

  data = {
    Corefile = <<-EOF
      .:53 {
        #log
          errors
          health {
              lameduck 5s
          }
          ready
          # pg-cluster-rw is the -rw Service of the PG16 CNPG cluster, and ~40
          # consumers have that name in their DSNs. Answer it with the
          # postgresql.dbaas Service instead, which selects the primary of
          # whichever cluster stacks/dbaas var.pg_active_cluster names. That keeps
          # the PG16 -> PG18 cutover (and its rollback) to one variable.
          # Runbook: docs/runbooks/pg-cluster-major-upgrade.md (2026-10-15).
          # "answer auto" rewrites the answer back to the name the client asked for.
          # (The block form with "answer name exact" is rejected by CoreDNS 1.13.)
          rewrite stop name exact pg-cluster-rw.dbaas.svc.cluster.local postgresql.dbaas.svc.cluster.local answer auto
          kubernetes cluster.local in-addr.arpa ip6.arpa {
              pods insecure
              fallthrough in-addr.arpa ip6.arpa
              ttl 30
          }
          prometheus :9153
          forward . 10.0.20.1 8.8.8.8 1.1.1.1 {
              policy sequential
              health_check 5s
              max_fails 2
          }
          cache {
            success 10000 300 6
            denial 10000 300 60
            serve_stale 86400s
          }
          loop
          reload
          loadbalance
      }
      # Dedicated zone for *.viktorbarzin.me as seen by PODS. Pods are
      # ordinary internal clients: same split-horizon answers as every
      # node/VM/laptop (ingress hosts CNAME -> apex -> live Traefik LB;
      # mail -> 10.0.20.1; vlmcs -> 10.0.20.202). Forwards to the SAME
      # Technitium ClusterIP the viktorbarzin.lan block below uses.
      # Verified 2026-06-10 on k8s 1.34: pods DO reach the ETP=Local LB IP
      # (kube-proxy short-circuits in-cluster traffic to LB IPs via the
      # cluster path) — re-verify after major k8s upgrades; the canary is
      # the uptime-kuma [External] monitor fleet going red.
      # forgejo stays pinned to Traefik's ClusterIP (hosts plugin) so CI
      # pushes survive a Technitium outage; the kubernetes plugin isn't in
      # this block so a Service-name rewrite cannot resolve here.
      # History: until 2026-06-10 (evening) this block forwarded to public
      # 8.8.8.8/1.1.1.1, which sent pods to the WAN IP and the broken
      # TP-Link NAT loopback — 27 non-proxied [External] monitors dark
      # (beads code-yh33 — in-cluster *.viktorbarzin.me hairpin).
      viktorbarzin.me:53 {
        errors
        hosts {
          ${data.kubernetes_service.traefik.spec.0.cluster_ip} forgejo.viktorbarzin.me
          fallthrough
        }
        forward . 10.96.0.53 {
            policy sequential
            health_check 5s
            max_fails 2
        }
        cache {
          success 10000 300 6
          denial 10000 300 60
          serve_stale 86400s
        }
        reload
      }
      viktorbarzin.lan:53 {
        #log
        errors
        template ANY ANY viktorbarzin.lan {
          match ".*\..*\.viktorbarzin\.lan\.$"
          rcode NXDOMAIN
          fallthrough
        }
        forward . 10.96.0.53 {
          health_check 5s
          max_fails 2
        }
        cache {
          success 10000 300 6
          denial 10000 300 60
          serve_stale 86400s
        }
      }
      1.168.192.in-addr.arpa:53 {
        errors
        forward . 10.96.0.53 {
          health_check 5s
          max_fails 2
        }
        cache {
          success 10000 300 6
          denial 10000 300 60
          serve_stale 86400s
        }
      }
    EOF
  }
}

resource "kubernetes_persistent_volume_claim" "primary_config_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "technitium-primary-config-encrypted"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold" = "10%"
      "resize.topolvm.io/increase"  = "100%"
      # Raised 5Gi -> 10Gi on 2026-08-05: the volume had already autoresized to
      # its old 5Gi ceiling, so when /etc/dns/logs/ filled there was no headroom
      # left and the primary crashlooped for 27.6h. Headroom is a backstop only —
      # the real guards are the corrected pg-technitium ExternalSecret above and
      # maxLogFileDays in the password-sync CronJob.
      "resize.topolvm.io/storage_limit" = "10Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
  lifecycle {
    # Autoresizer expands; PVCs can't shrink. Without this, TF apply
    # plans destroy+recreate which leaves the PVC in Terminating while
    # the technitium primary pod still uses it. See incident on
    # 2026-05-10 (both prometheus-data-proxmox + this PVC).
    ignore_changes = [spec[0].resources[0].requests]
  }
}

# NO node pin here, deliberately. The primary was hand-pinned to k8s-node1 with
# spec.template.spec.nodeName for a long time to preserve the original client IP
# for query analysis. That pin was never in Terraform — it was live drift, and
# it was not what preserved the client IP.
#
# What preserves it is externalTrafficPolicy: Local on the technitium-dns
# LoadBalancer (below): kube-proxy does not SNAT on that path, so the DNS server
# sees the real source address. That holds on whichever node the pod runs, which
# is why the secondary and tertiary see real client IPs too. Verified 2026-08-16
# with the primary moved to k8s-node3: the query log still records 192.168.1.x
# LAN clients and 10.0.10.10, not node addresses.
#
# The pin also had a cost worth remembering: setting nodeName BYPASSES THE
# SCHEDULER ENTIRELY, so the pod ignored the nvidia.com/gpu=true:NoSchedule taint
# that reserves k8s-node1 for GPU work — a NoSchedule taint is a scheduler
# predicate, and the kubelet does not enforce it. The primary therefore sat on
# the GPU node holding ~1 GiB, preemptable by any gpu-workload pod (1.2M priority
# vs this pod's tier-0-core 1.0M). Re-adding a pin here would reintroduce both.
resource "kubernetes_deployment" "technitium" {
  # resource "kubernetes_daemonset" "technitium" {
  metadata {
    name      = "technitium"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      app  = "technitium"
      tier = var.tier
    }
  }
  spec {
    strategy {
      type = "Recreate"
    }
    # replicas = 1
    selector {
      match_labels = {
        app = "technitium"
      }
    }
    template {
      metadata {
        labels = {
          app          = "technitium"
          "dns-server" = "true"
        }
      }
      spec {
        affinity {
          # Spread DNS pods across nodes for HA
          pod_anti_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "dns-server"
                  operator = "In"
                  values   = ["true"]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }
        container {
          image = "technitium/dns-server:15.6.2"
          name  = "technitium"
          resources {
            # Request 1Gi -> 640Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 549Mi,
            # p95 513Mi. Limit stays 1Gi.
            requests = {
              cpu    = "100m"
              memory = "640Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
          port {
            container_port = 5380
          }
          port {
            container_port = 53
          }
          port {
            container_port = 80
          }
          liveness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
          readiness_probe {
            tcp_socket {
              port = 53
            }
            initial_delay_seconds = 5
            period_seconds        = 5
          }
          volume_mount {
            mount_path = "/etc/dns"
            name       = "nfs-config"
          }
          volume_mount {
            mount_path = "/etc/tls/"
            name       = "tls-cert"
          }
        }
        volume {
          name = "nfs-config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.primary_config_encrypted.metadata[0].name
          }
        }
        volume {
          name = "tls-cert"
          secret {
            secret_name = var.tls_secret_name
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
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

resource "kubernetes_service" "technitium-web" {
  metadata {
    name      = "technitium-web"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium"
    }
    # annotations = {
    #   "metallb.universe.tf/allow-shared-ip" : "shared"
    # }
  }

  spec {
    # type                    = "LoadBalancer"
    # external_traffic_policy = "Cluster"
    selector = {
      app = "technitium"
    }
    port {
      name     = "technitium-dns"
      port     = "5380"
      protocol = "TCP"
    }
    port {
      name     = "technitium-doh"
      port     = "80"
      protocol = "TCP"
    }
  }
}

resource "kubernetes_service" "technitium-dns" {
  metadata {
    name      = "technitium-dns"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      "app" = "technitium"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = "10.0.20.201"
    }
  }

  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type = "LoadBalancer"
    port {
      name     = "dns-udp"
      port     = 53
      protocol = "UDP"
    }
    port {
      name     = "dns-tcp"
      port     = 53
      protocol = "TCP"
    }
    external_traffic_policy = "Local"
    selector = {
      "dns-server" = "true"
    }
  }
}

# Fixed ClusterIP for CoreDNS forwarding — bypasses MetalLB entirely.
# IP 10.96.0.53 is pinned so it survives Service recreation.
resource "kubernetes_service" "technitium_dns_internal" {
  metadata {
    name      = "technitium-dns-internal"
    namespace = kubernetes_namespace.technitium.metadata[0].name
    labels = {
      app = "technitium"
    }
  }
  spec {
    type       = "ClusterIP"
    cluster_ip = "10.96.0.53"
    selector = {
      "dns-server" = "true"
    }
    port {
      name     = "dns-udp"
      port     = 53
      protocol = "UDP"
    }
    port {
      name     = "dns-tcp"
      port     = 53
      protocol = "TCP"
    }
  }
}

module "ingress" {
  source          = "../../../../modules/kubernetes/ingress_factory"
  auth            = "required"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.technitium.metadata[0].name
  name            = "technitium"
  tls_secret_name = var.tls_secret_name
  port            = 5380
  service_name    = "technitium-web"
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/description" = "Internal DNS Server and Recursive Resolver"
    "gethomepage.dev/group"       = "Infrastructure"
    "gethomepage.dev/icon" : "technitium.png"
    "gethomepage.dev/name"        = "Technitium"
    "gethomepage.dev/widget.type" = "technitium"
    "gethomepage.dev/widget.url"  = "http://technitium-web.technitium.svc.cluster.local:5380"
    # Homepage fills the token from its env (stacks/homepage,
    # homepage-widget-secrets), so this state holds no credential.
    "gethomepage.dev/widget.key" = "{{HOMEPAGE_VAR_TECHNITIUM_TOKEN}}"

    "gethomepage.dev/widget.range"  = "LastWeek"
    "gethomepage.dev/widget.fields" = "[\"totalQueries\", \"totalCached\", \"totalBlocked\", \"totalRecursive\"]"
    "gethomepage.dev/pod-selector"  = ""
  }
}

# DoH ingress removed — dns.viktorbarzin.me was externally unreachable and unused.
# DNS is served on UDP/TCP port 53 via the LoadBalancer service (10.0.20.201).
# module "ingress-doh" {
#   source          = "../../../../modules/kubernetes/ingress_factory"
#   namespace       = kubernetes_namespace.technitium.metadata[0].name
#   name            = "technitium-doh"
#   tls_secret_name = var.tls_secret_name
#   host            = "dns"
#   service_name    = "technitium-web"
# }

# Idempotent create of the `technitium` PostgreSQL database that the "Query Logs
# (Postgres)" app + the Grafana `technitium-postgres` datasource both target.
# The ROLE is created and rotated by Vault (static role `pg-technitium`), but the
# DATABASE was never created — so query logging had been silently dead since at
# least 2026-07-04, and the app's Npgsql connection (no `Database=` in the
# connectionString, so it defaults to the username) had nothing to connect to.
# The role has rolcreatedb=false, hence the root-credential bootstrap here.
# Mirrors stacks/goldmane-edge-aggregator db_init.
resource "kubernetes_job" "pg_db_init" {
  metadata {
    name      = "technitium-pg-db-init"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    backoff_limit = 4
    template {
      metadata {}
      spec {
        container {
          name  = "db-init"
          image = "postgres:19.0-alpine"
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.pg_root.manifest.spec.target.name
                key  = "PGPASSWORD"
              }
            }
          }
          command = [
            "sh", "-c",
            <<-EOT
              set -e
              # -d postgres: psql defaults the database name to the username, and
              # the root user has no root-named database, so be explicit.
              # PGPASSWORD comes from the Secret technitium-pg-root.
              psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_database WHERE datname='technitium'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE DATABASE technitium OWNER technitium"
              psql -h ${var.postgresql_host} -U root -d postgres -c "GRANT ALL PRIVILEGES ON DATABASE technitium TO technitium"
              echo "technitium database init complete"
            EOT
          ]
        }
        restart_policy = "OnFailure"
      }
    }
  }
  wait_for_completion = false
  depends_on          = [kubernetes_namespace.technitium]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno mutates the pod dns_config (ndots) on
    # admission. A Job's pod template is immutable, so Terraform can't update
    # that in place — it would REPLACE the Job and re-run it on every apply.
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

# The CNPG root credential for pg_db_init. NOTE the key name: in
# `secret/platform`, `dbaas_root_password` is the MySQL root password and only
# `dbaas_postgresql_root_password` authenticates to Postgres (as user `root`,
# not `postgres`). Other stacks read a `dbaas_root_password` that IS the PG one
# because they read their own Vault path — don't copy the name across paths.
resource "kubernetes_manifest" "pg_root" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "technitium-pg-root"
      namespace = kubernetes_namespace.technitium.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "technitium-pg-root"
        creationPolicy = "Owner"
      }
      data = [{
        secretKey = "PGPASSWORD"
        remoteRef = {
          key      = "platform"
          property = "dbaas_postgresql_root_password"
        }
      }]
    }
  }
}

# ExternalSecret for the Technitium PostgreSQL query-log password (Vault
# auto-rotation, weekly on Tuesday). MUST track the `pg-technitium` static role: the only
# consumer is the technitium-password-sync CronJob below, which injects this
# value into the "Query Logs (Postgres)" app's connectionString. It previously
# read `static-creds/mysql-technitium` (a leftover from when query logging went
# to MySQL) — the MySQL role's password can never authenticate to Postgres, so
# every query-log flush threw Npgsql 28P01 and the exception traces filled
# /etc/dns/logs/ until the 5Gi config PVC was full, which crashed the primary at
# startup (LogManager runs before :53 binds). 27.6h DNS-primary outage on
# 2026-08-04. The MySQL/SQLite query-log plugins are deliberately uninstalled,
# so nothing needs the mysql-technitium credential here.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "technitium-db-creds"
      namespace = kubernetes_namespace.technitium.metadata[0].name
      # The Tuesday db-rotation-watcher (stacks/vault) runs this CronJob as soon
      # as the Secret holds the new password, instead of waiting up to 6h for
      # its own schedule. Rotation used to leave query logging failing 28P01
      # for up to 232 minutes a week.
      annotations = {
        "rotation.viktorbarzin.me/after-sync-cronjobs" = "technitium-password-sync"
      }
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "technitium-db-creds"
      }
      data = [{
        secretKey = "db_password"
        remoteRef = {
          key      = "static-creds/pg-technitium"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.technitium]
}

# The same pg-technitium password for Grafana's datasource below, as a Secret
# in `monitoring` that Grafana loads through envFromSecrets
# (stacks/monitoring/modules/monitoring/grafana_chart_values.yaml). Reloader
# restarts Grafana when it rotates. The datasource used to embed the password
# read at apply time, so it broke after every weekly rotation until the next
# apply of this stack.
resource "kubernetes_manifest" "grafana_technitium_pg_creds" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grafana-technitium-pg-creds"
      namespace = "monitoring"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "grafana-technitium-pg-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            TECHNITIUM_PG_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-technitium"
          property = "password"
        }
      }]
    }
  }
}

# Grafana datasource for Technitium DNS query logs in PostgreSQL
resource "kubernetes_config_map" "grafana_technitium_datasource" {
  metadata {
    name      = "grafana-technitium-datasource"
    namespace = "monitoring"
    labels = {
      grafana_datasource = "1"
    }
  }
  data = {
    "technitium-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name     = "Technitium PostgreSQL"
        type     = "postgres"
        access   = "proxy"
        url      = "${var.postgresql_host}:5432"
        database = "technitium"
        user     = "technitium"
        uid      = "technitium-pg"
        jsonData = {
          sslmode         = "disable"
          postgresVersion = 1600
          timescaledb     = false
        }
        secureJsonData = {
          password = "$__env{TECHNITIUM_PG_PASSWORD}"
        }
      }]
    })
  }
  depends_on = [kubernetes_manifest.grafana_technitium_pg_creds]
}

# Grafana dashboard for Technitium DNS query logs
resource "kubernetes_config_map" "grafana_technitium_dashboard" {
  metadata {
    name      = "grafana-technitium-dashboard"
    namespace = "monitoring"
    labels = {
      grafana_dashboard = "1"
    }
    annotations = {
      grafana_folder = "Networking"
    }
  }
  data = {
    "technitium-dns.json" = file("${path.module}/dashboards/technitium-dns.json")
  }
}

# Lets the db-rotation-watcher (vault namespace) start technitium-password-sync
# right after a pg-technitium rotation. `create jobs` cannot be narrowed by
# name; reading the CronJob is limited to this one.
resource "kubernetes_role" "db_rotation_watcher" {
  metadata {
    name      = "db-rotation-watcher"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  rule {
    api_groups     = ["batch"]
    resources      = ["cronjobs"]
    resource_names = ["technitium-password-sync"]
    verbs          = ["get"]
  }
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "db_rotation_watcher" {
  metadata {
    name      = "db-rotation-watcher"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.db_rotation_watcher.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "db-rotation-watcher"
    namespace = "vault"
  }
}

# CronJob to sync the Vault-rotated Postgres password into Technitium's app
# config. Runs every 6h, and on Tuesday right after rotation via the
# db-rotation-watcher (annotation on technitium-db-creds above).
resource "kubernetes_cron_job_v1" "technitium_password_sync" {
  metadata {
    name      = "technitium-password-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "0 */6 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            container {
              name  = "sync"
              image = "curlimages/curl:latest"
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "32Mi"
                }
              }
              env {
                name = "DB_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "technitium-db-creds"
                    key  = "db_password"
                  }
                }
              }
              env {
                name = "TECH_USER"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_USER"
                  }
                }
              }
              env {
                name = "TECH_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_PASS"
                  }
                }
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                TOKEN=$$(curl -sf "http://technitium-web:5380/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                if [ -z "$$TOKEN" ]; then echo "Login failed"; exit 1; fi

                # Uninstall MySQL + SQLite query log plugins if present.
                # These must be REMOVED, not just disabled — Technitium re-enables
                # disabled plugins on pod restart, causing 46+ GB/day of writes.
                # Only PostgreSQL query logging should remain.
                APPS=$$(curl -sf "http://technitium-web:5380/api/apps/list?token=$$TOKEN")
                if echo "$$APPS" | grep -q 'Query Logs (MySQL)'; then
                  curl -sf -X POST "http://technitium-web:5380/api/apps/uninstall?token=$$TOKEN&name=Query%20Logs%20(MySQL)"
                  echo "MySQL query log plugin UNINSTALLED"
                else
                  echo "MySQL query log plugin already absent"
                fi
                if echo "$$APPS" | grep -q 'Query Logs (Sqlite)'; then
                  curl -sf -X POST "http://technitium-web:5380/api/apps/uninstall?token=$$TOKEN&name=Query%20Logs%20(Sqlite)"
                  echo "SQLite query log plugin UNINSTALLED"
                else
                  echo "SQLite query log plugin already absent"
                fi

                # Ensure PG plugin is loaded
                if ! echo "$$APPS" | grep -q 'Query Logs (Postgres)'; then
                  echo "WARNING: PG plugin not loaded — reinstall manually via Technitium UI"
                fi

                # Configure PG query logging (updates password from Vault rotation)
                PG_CONFIG="{\"enableLogging\":true,\"maxQueueSize\":1000000,\"maxLogDays\":90,\"maxLogRecords\":0,\"databaseName\":\"technitium\",\"connectionString\":\"Host=${var.postgresql_host}; Port=5432; Username=technitium; Password=$$DB_PASSWORD;\"}"
                curl -sf -X POST "http://technitium-web:5380/api/apps/config/set?token=$$TOKEN" --data-urlencode "name=Query Logs (Postgres)" --data-urlencode "config=$$PG_CONFIG"
                echo "PG logging configured on primary"

                # Secondary and tertiary log to the same dns_logs table (since
                # 2026-11-04) through the store app "Query Logs (PostgreSQL)",
                # which technitium-blocking-sync installs. The primary runs an
                # older side-loaded build named "Query Logs (Postgres)". Retention
                # stays with the primary (maxLogDays=0 here): the store app trims
                # by counting old rows and then deleting that many of the lowest
                # dlids, which deletes rows inside the window when several
                # instances run it at once. The primary's build deletes by
                # timestamp.
                REPLICA_PG_CONFIG="{\"enableLogging\":true,\"maxQueueSize\":1000000,\"maxLogDays\":0,\"maxLogRecords\":0,\"databaseName\":\"technitium\",\"connectionString\":\"Host=${var.postgresql_host}; Port=5432; Username=technitium; Password=$$DB_PASSWORD;\"}"
                for INST in http://technitium-secondary-web:5380 http://technitium-tertiary-web:5380; do
                  P_TOKEN=$$(curl -sf "$$INST/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                  if [ -z "$$P_TOKEN" ]; then echo "WARNING: login failed for $$INST, PG logging not configured"; continue; fi
                  if curl -sf "$$INST/api/apps/list?token=$$P_TOKEN" | grep -q 'Query Logs (PostgreSQL)'; then
                    if curl -sf -X POST "$$INST/api/apps/config/set?token=$$P_TOKEN" --data-urlencode "name=Query Logs (PostgreSQL)" --data-urlencode "config=$$REPLICA_PG_CONFIG" | grep -q '"status":"ok"'; then
                      echo "PG logging configured on $$INST"
                    else
                      echo "WARNING: could not configure PG logging on $$INST"
                    fi
                  else
                    echo "Query Logs (PostgreSQL) not installed on $$INST yet; technitium-blocking-sync installs it"
                  fi
                done

                # Bound the on-disk log. Technitium's LogManager opens the day's
                # log file BEFORE it binds :53, so a full config PVC is a hard
                # startup failure that no restart can clear — that is how the DNS
                # primary stayed down for 27.6h on 2026-08-04. Two knobs:
                #   maxLogFileDays=7 — was the 365-day default, so NOTHING was ever
                #     pruned: 112 daily files / 4.3 GB had accumulated.
                #   logQueries=false — the primary was writing EVERY query to the
                #     daily file (~223 MB/day) on top of the PG query log. That
                #     duplication was the actual volume driver; PG (dns_logs, 90-day
                #     retention) is the query-log system of record. Secondary and
                #     tertiary already had it off. Server events (startup, zone
                #     loads, errors) are governed by enableLogging and are retained.
                for INST in http://technitium-web:5380 http://technitium-secondary-web:5380 http://technitium-tertiary-web:5380; do
                  L_TOKEN=$$TOKEN
                  if [ "$$INST" != "http://technitium-web:5380" ]; then
                    L_TOKEN=$$(curl -sf "$$INST/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                  fi
                  if [ -z "$$L_TOKEN" ]; then echo "Login failed for $$INST, skipping log retention"; continue; fi
                  curl -sf -X POST "$$INST/api/settings/set?token=$$L_TOKEN&maxLogFileDays=7&logQueries=false" >/dev/null \
                    && echo "maxLogFileDays=7 logQueries=false set on $$INST" \
                    || echo "WARNING: could not set log retention on $$INST"
                done

                # Uninstall MySQL/SQLite on secondary and tertiary instances too
                for INST in http://technitium-secondary-web:5380 http://technitium-tertiary-web:5380; do
                  echo "Configuring $$INST"
                  R_TOKEN=$$(curl -sf "$$INST/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                  if [ -z "$$R_TOKEN" ]; then echo "Login failed for $$INST, skipping"; continue; fi
                  R_APPS=$$(curl -sf "$$INST/api/apps/list?token=$$R_TOKEN")
                  echo "$$R_APPS" | grep -q 'Query Logs (MySQL)' && curl -sf -X POST "$$INST/api/apps/uninstall?token=$$R_TOKEN&name=Query%20Logs%20(MySQL)" && echo "MySQL uninstalled on $$INST"
                  echo "$$R_APPS" | grep -q 'Query Logs (Sqlite)' && curl -sf -X POST "$$INST/api/apps/uninstall?token=$$R_TOKEN&name=Query%20Logs%20(Sqlite)" && echo "SQLite uninstalled on $$INST"
                done
                echo "Password sync complete"
              EOT
              ]
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
}

# CronJob to configure Split Horizon AddressTranslation on all Technitium instances.
# Translates 176.12.22.76 (public IP) → 10.0.20.203 (Traefik LB) in DNS responses
# for 192.168.1.x clients, fixing hairpin NAT on the TP-Link router.
# Also configures DNS Rebinding Protection to allow viktorbarzin.me to return private IPs
# (otherwise the translated 10.0.20.203 gets stripped as a rebinding attack).
resource "kubernetes_cron_job_v1" "technitium_split_horizon_sync" {
  metadata {
    name      = "technitium-split-horizon-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "15 */6 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            container {
              name  = "sync"
              image = "curlimages/curl:latest"
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "32Mi"
                }
              }
              env {
                name = "TECH_USER"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_USER"
                  }
                }
              }
              env {
                name = "TECH_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_PASS"
                  }
                }
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                SPLIT_CONFIG='{"networks":{},"enableAddressTranslation":true,"domainGroupMap":{},"networkGroupMap":{"192.168.1.0/24":"sofia-lan"},"groups":[{"name":"sofia-lan","enabled":true,"translateReverseLookups":false,"externalToInternalTranslation":{"176.12.22.76":"10.0.20.203"}}]}'
                REBINDING_CONFIG='{"enableProtection":true,"bypassNetworks":[],"privateNetworks":["10.0.0.0/8","127.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","fc00::/7","fe80::/10"],"privateDomains":["home.arpa","viktorbarzin.me"]}'
                SPLIT_URL="https://download.technitium.com/dns/apps/SplitHorizonApp-v10.zip"
                REBINDING_URL="https://download.technitium.com/dns/apps/DnsRebindingProtectionApp-v4.zip"
                INSTANCES="http://technitium-web:5380 http://technitium-secondary-web:5380 http://technitium-tertiary-web:5380"

                for INST in $$INSTANCES; do
                  echo "=== Configuring $$INST ==="
                  TOKEN=$$(curl -sf "$$INST/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                  if [ -z "$$TOKEN" ]; then echo "Login failed for $$INST, skipping"; continue; fi

                  curl -sf -X POST "$$INST/api/apps/downloadAndInstall?token=$$TOKEN&name=Split%20Horizon&url=$$SPLIT_URL" || true
                  curl -sf -X POST "$$INST/api/apps/downloadAndInstall?token=$$TOKEN&name=DNS%20Rebinding%20Protection&url=$$REBINDING_URL" || true

                  curl -sf -X POST "$$INST/api/apps/config/set?token=$$TOKEN" --data-urlencode "name=Split Horizon" --data-urlencode "config=$$SPLIT_CONFIG"
                  curl -sf -X POST "$$INST/api/apps/config/set?token=$$TOKEN" --data-urlencode "name=DNS Rebinding Protection" --data-urlencode "config=$$REBINDING_CONFIG"

                  echo "Done with $$INST"
                done
                echo "Split Horizon sync complete"
              EOT
              ]
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
}

# CronJob to apply DNS performance optimizations:
# 1. Set minimum cache TTL to 60s (avoids frequent re-queries for short-TTL domains like headscale's 18s)
# 2. Create emrsn.org stub zone → NXDOMAIN (avoids forwarding 27K+ daily corporate domain queries to Cloudflare)
resource "kubernetes_cron_job_v1" "technitium_dns_optimization" {
  metadata {
    name      = "technitium-dns-optimization"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "30 */6 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            container {
              name  = "sync"
              image = "curlimages/curl:latest"
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "32Mi"
                }
              }
              env {
                name = "TECH_USER"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_USER"
                  }
                }
              }
              env {
                name = "TECH_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_PASS"
                  }
                }
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                TOKEN=$$(curl -sf "http://technitium-web:5380/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                if [ -z "$$TOKEN" ]; then echo "Login failed"; exit 1; fi

                # 1. Ensure minimum cache TTL is 60s (reduces re-queries for short-TTL domains)
                curl -sf -X POST "http://technitium-web:5380/api/settings/set?token=$$TOKEN&cacheMinimumRecordTtl=60"
                echo "Cache minimum TTL set to 60s"

                # 2. Stub zone for emrsn.org corporate domains
                # Returns NXDOMAIN immediately instead of forwarding to Cloudflare upstream
                curl -sf "http://technitium-web:5380/api/zones/create?token=$$TOKEN&domain=emrsn.org&type=Primary" || true
                curl -sf "http://technitium-web:5380/api/zones/options/set?token=$$TOKEN&zone=emrsn.org&zoneTransfer=Allow" || true
                echo "emrsn.org stub zone configured"

                echo "DNS optimization sync complete"
              EOT
              ]
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
}


# ServiceAccount + RBAC for the ingress-dns-sync CronJob to list ingresses cluster-wide.
resource "kubernetes_service_account" "ingress_dns_sync" {
  metadata {
    name      = "ingress-dns-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "ingress_dns_sync" {
  metadata {
    name = "ingress-dns-sync"
  }
  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingresses"]
    verbs      = ["list"]
  }
  # Read the Traefik LoadBalancer Service so the sync can pin the
  # ingress.viktorbarzin.lan anchor to the live Traefik LB IP (see CronJob).
  rule {
    api_groups = [""]
    resources  = ["services"]
    verbs      = ["get", "list"]
  }
  # Read the Valia-sites internal-DNS feed (written by stacks/valia-sites,
  # ADR-0018) so the sync can reconcile off-infra Pages CNAMEs declaratively.
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["valia-sites-dns"]
    verbs          = ["get"]
  }
}

resource "kubernetes_cluster_role_binding" "ingress_dns_sync" {
  metadata {
    name = "ingress-dns-sync"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.ingress_dns_sync.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.ingress_dns_sync.metadata[0].name
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
}

# CronJob to sync K8s Ingress hosts -> Technitium CNAME records.
# Discovers all *.viktorbarzin.me ingress hosts, ensures each has a CNAME
# pointing to viktorbarzin.me in Technitium's authoritative zone.
# *.viktorbarzin.lan ingress hosts are external-dns's job (external_dns.tf),
# and Cloud App hosts are external-dns-cloud's (same file).
# Prevents the desync where Cloudflare has the record but internal DNS doesn't.
resource "kubernetes_cron_job_v1" "technitium_ingress_dns_sync" {
  metadata {
    name      = "technitium-ingress-dns-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  spec {
    schedule                      = "0 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            service_account_name = kubernetes_service_account.ingress_dns_sync.metadata[0].name
            container {
              name  = "sync"
              image = "bitnami/kubectl:latest"
              # 64Mi was too small: `kubectl get ingress -A` alone reaches
              # ~60 MiB anon + ~35 MiB file RSS listing every Ingress, and the
              # memcg OOM-killed kubectl and the sh/grep/sort pipeline around
              # it (KernelOOMKiller on k8s-node1, 2026-12-10 11:00 and once
              # earlier that week; the container restarted and the job then
              # passed). 192Mi leaves headroom as the Ingress count grows.
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "192Mi"
                }
              }
              env {
                name = "TECH_USER"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_USER"
                  }
                }
              }
              env {
                name = "TECH_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.technitium_api.manifest.spec.target.name
                    key  = "TECH_PASS"
                  }
                }
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -e
                ZONE="viktorbarzin.me"
                TECH_API="http://technitium-web:5380"

                TOKEN=$$(curl -sf "$$TECH_API/api/user/login?user=$$TECH_USER&pass=$$TECH_PASS" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
                if [ -z "$$TOKEN" ]; then echo "Login failed"; exit 1; fi

                EXISTING=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$ZONE&listZone=true" | grep -o '"name":"[^"]*\.viktorbarzin\.me"' | sed 's/"name":"//;s/"//' | sort -u)

                # Cloud App Ingresses (label cloud.viktorbarzin.me/managed=true)
                # are external-dns-cloud's (external_dns.tf): it writes their
                # CNAME within seconds and deletes it with the App. A CNAME made
                # here would carry no owner record, so external-dns-cloud could
                # never delete it.
                HOSTS=$$(kubectl get ingress -A -l 'cloud.viktorbarzin.me/managed!=true' -o jsonpath='{range .items[*]}{range .spec.rules[*]}{.host}{"\n"}{end}{end}' | grep "\.$$ZONE$$" | grep -v "^$$ZONE$$" | sort -u)

                CREATED=0
                for HOST in $$HOSTS; do
                  if echo "$$EXISTING" | grep -qx "$$HOST"; then
                    continue
                  fi
                  RESULT=$$(curl -sf "$$TECH_API/api/zones/records/add?token=$$TOKEN&zone=$$ZONE&domain=$$HOST&type=CNAME&cname=$$ZONE&ttl=86400" 2>&1) || true
                  if echo "$$RESULT" | grep -q '"status":"ok"'; then
                    echo "Created CNAME: $$HOST -> $$ZONE"
                    CREATED=$$((CREATED + 1))
                  elif echo "$$RESULT" | grep -q 'already exists'; then
                    echo "Already exists: $$HOST"
                  else
                    echo "Failed: $$HOST -- $$RESULT"
                  fi
                done
                echo "Sync complete. Created $$CREATED new records."

                # Static mail-auth records (SPF / brevo verification / MX /
                # DMARC / DKIM) mirrored from the PUBLIC Cloudflare zone.
                # The internal zone is authoritative for viktorbarzin.me, and
                # since 2026-06-10 the MAILSERVER pods resolve the domain
                # through it (CoreDNS viktorbarzin.me:53 -> Technitium).
                # Without these, rspamd's SPF/DKIM/DMARC checks on inbound
                # @viktorbarzin.me mail (e.g. the Brevo email-roundtrip probe)
                # see SPF=none/DKIM=fail and quarantine it (EmailRoundtrip*
                # alerts, 2026-06-10). Internal zone must be a SUPERSET of the
                # public one for every record type clients consume. Idempotent:
                # checked against the zone dump before adding. If these change
                # in Cloudflare, update here too (slow-moving).
                ZONE_DUMP=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$ZONE&listZone=true")
                add_txt() {
                  NAME="$$1"; MARK="$$2"; VALUE="$$3"
                  if echo "$$ZONE_DUMP" | grep -q "$$MARK"; then echo "mail-auth: $$NAME ($$MARK) present"; return; fi
                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$NAME" --data-urlencode "type=TXT" --data-urlencode "text=$$VALUE" --data-urlencode "ttl=3600") || true
                  echo "$$R" | grep -q '"status":"ok"' && echo "mail-auth: added TXT $$NAME ($$MARK)" || echo "mail-auth: FAILED TXT $$NAME -- $$R"
                }
                add_txt "$$ZONE" "v=spf1" "v=spf1 include:spf.brevo.com ~all"
                add_txt "$$ZONE" "brevo-code" "brevo-code:a6ef1dd91b248559900246eb4e7ceebd"
                add_txt "_dmarc.$$ZONE" "v=DMARC1" "v=DMARC1; p=quarantine; pct=100; fo=1; ri=3600; sp=quarantine; adkim=r; aspf=r; rua=mailto:dmarc@viktorbarzin.me,mailto:adb84997@inbox.ondmarc.com; ruf=mailto:dmarc@viktorbarzin.me,mailto:adb84997@inbox.ondmarc.com,mailto:postmaster@viktorbarzin.me;"
                add_txt "mail._domainkey.$$ZONE" "v=DKIM1" "v=DKIM1; h=sha256; k=rsa; p=MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAs9XHeFBKhUAEJSikXx+P49Q3nEBbnaSpn6h/9TqIhKaZWSVa2uGUGYQieNdon7DEJZ0VFo0Tvm3/UFsy2qF7ZmF+E/+N8EmkcPrMlxgJT281dpk5DxrZ+kbzw/DosfHH71K6vCLB4rSexzxJHaAx0AUddI3bFUJGjMgCXXCMZF+p8YCx+DDGPIXz2FOTtlJlR7aeZ2xXavwE/lBfI3MLnsq7X+GhPjQEax070nndOdZI0S8HpZkVxdGWl1N2Ec6LukYm2RiUkEMMQHSYX7WF3JBc+CGqUyd706Iy/5oeC3UGwZSM2uLkrp8YBjmw/h1rAeyv/ITt6ZXraP/cIMRiVQIDAQAB"
                # mail2026 (RSA-3072) signed on 2026-12-06 only; kept until 2026-12-13.
                # Each DKIM mark is the key tail, because "v=DKIM1" matches every selector.
                add_txt "mail2026._domainkey.$$ZONE" "9pfgsUMBhVVY3zV5AgMBAAE=" "v=DKIM1; h=sha256; k=rsa; p=MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAphZ97d47lV9P6oljkBKqjY2h/2crHqyJfpIqBfRQ7cWt5JOSG0qmAxRcTC01oNxyb+RdlsD4Wxs/RV98ho+grAMJrUUwftiQ1KAfEaA01ett3qYRxpGhSxszJXuvg236IYbxcqhqbGosi691nsHiifbzt9iZKVSKmFptu7x5jnyYyyKa3WwX/jZ9gLgX4fLka5syjfn5eeWvm0UV4J1rYRGrGJGFv94oahSLP6mrnN2yhIVcUkXoylW0Hj3iNwZye0fP4xfKNLBJokXlq0nO9lY28aY+QaqC79/W3uvjpq1GkP+o3nmaJ5gYJQBY+gADQukuvIY11bOB74fPoXzGr2ouwIrL2bOUmNZ/yEs9ZacxznfcMvmJTOiFrxcsm9ZEsT1I7jKahS9p0rfqguuCSWgVYZ+uwQlyiB4oUpOuLNULAstngPmJOo5qhyko/otsSeuhVEtpFMIpzZ4cJpUP6j1x4buvm2jAMj1k/93ppnu4E/qK9pfgsUMBhVVY3zV5AgMBAAE="
                # mail2026b (RSA-3072) signs since 2026-12-06.
                add_txt "mail2026b._domainkey.$$ZONE" "5rbwUs5BdvNwqVmXAgMBAAE=" "v=DKIM1; h=sha256; k=rsa; p=MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAyp4TzEms41NqFSdu7gWYrfQJ45Ackw6k0kUmZ8QhkI/NMJcYplCTsPeD60s+HfejJxxG+ZgRf1IEUm39tfd4S2msVy3xae8xpIfrpYAjKfim1hVAr3ETt6zBG4GSsyIrz2eeXZntQoMBFq8FQRZ7DJeLwOR0toUzY9HEUJsm76obP3J+bkw6/6N+BP91DYw2wQXkh65DJ6feaEe0iWpf13YfvGhFVkEHQtD4THm+KiKtP/gtZDRhYtLE2yH2IFJ7FclkADyBy52e0dJLbGGkzeEHyNjp6glSnNoo/FvVORgVzay7nBWO7NNUt9Pp+4vohh7bZS4XD8F/jA9JLt1+rtiPh4VqKeJ9kfXsD/zrvv7aWggrEYfeqcW5rNrg8Il2FChxdcF6hwSvCialZu4ELWi1Mqj5/wKYwr0qAYNuYZbrjFhnlQVdufgk5G6yqBCtB8pd0zHOASJeom0b/4Q1Z2UwXnP3mxwdHYCphdVR4njIGtcq5rbwUs5BdvNwqVmXAgMBAAE="
                # Brevo DKIM selectors are CNAMEs to Brevo-hosted keys; rspamd
                # resolves them when verifying inbound Brevo-signed mail
                # (R_DKIM_PERMFAIL +4.5 without them — the actual junk-score
                # driver in the 2026-06-10 roundtrip breakage).
                add_cname() {
                  NAME="$$1"; TARGET="$$2"
                  if echo "$$ZONE_DUMP" | grep -q "$$TARGET"; then echo "mail-auth: $$NAME present"; return; fi
                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$NAME" --data-urlencode "type=CNAME" --data-urlencode "cname=$$TARGET" --data-urlencode "ttl=3600") || true
                  echo "$$R" | grep -q '"status":"ok"' && echo "mail-auth: added CNAME $$NAME -> $$TARGET" || echo "mail-auth: FAILED CNAME $$NAME -- $$R"
                }
                add_cname "brevo1._domainkey.$$ZONE" "b1.viktorbarzin-me.dkim.brevo.com"
                add_cname "brevo2._domainkey.$$ZONE" "b2.viktorbarzin-me.dkim.brevo.com"
                if ! echo "$$ZONE_DUMP" | grep -q '"type":"MX"'; then
                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$ZONE" --data-urlencode "type=MX" --data-urlencode "exchange=mail.viktorbarzin.me" --data-urlencode "preference=1" --data-urlencode "ttl=3600") || true
                  echo "$$R" | grep -q '"status":"ok"' && echo "mail-auth: added MX" || echo "mail-auth: FAILED MX -- $$R"
                else
                  echo "mail-auth: MX present"
                fi

                # Offsite mx2 names (ADR-0020): status + mx2 are public
                # grey-cloud A records to the OCI VM (reserved IP) — public-only
                # names, so the superset rule applies: without these, internal
                # clients NXDOMAIN on them, and both the in-cluster
                # StatusPageDown blackbox probe and LAN visitors consume
                # status.viktorbarzin.me. status also lingers as a stale
                # CNAME -> apex (from the retired hetrix-redirect IngressRoute
                # era; the ingress sync above never deletes) which would point
                # internal clients at Traefik's 404 — replace it with the A
                # record, valia-style ensure/update scoped to exactly these
                # two names. The IP is the reserved OCI address: slow-moving;
                # if ever reassigned update here + stacks/backup-mx +
                # stacks/cloudflared together.
                MX2_IP="92.5.132.215"
                for ONAME in status mx2; do
                  OREC=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$ONAME.$$ZONE")
                  OCUR_A=$$(printf '%s' "$$OREC" | grep -o '"ipAddress":"[^"]*"' | head -1 | cut -d'"' -f4)
                  if [ "$$OCUR_A" = "$$MX2_IP" ]; then echo "mx2: $$ONAME.$$ZONE ok"; continue; fi
                  OCUR_C=$$(printf '%s' "$$OREC" | grep -o '"cname":"[^"]*"' | head -1 | cut -d'"' -f4)
                  if [ -n "$$OCUR_C" ]; then
                    curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$ONAME.$$ZONE" --data-urlencode "type=CNAME" --data-urlencode "cname=$$OCUR_C" > /dev/null || true
                    echo "mx2: removed stale CNAME $$ONAME.$$ZONE -> $$OCUR_C"
                  fi
                  if [ -n "$$OCUR_A" ]; then
                    curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$ONAME.$$ZONE" --data-urlencode "type=A" --data-urlencode "ipAddress=$$OCUR_A" > /dev/null || true
                    echo "mx2: removed stale A $$ONAME.$$ZONE -> $$OCUR_A"
                  fi
                  R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$ONAME.$$ZONE" --data-urlencode "type=A" --data-urlencode "ipAddress=$$MX2_IP" --data-urlencode "ttl=3600") || true
                  echo "$$R" | grep -q '"status":"ok"' && echo "mx2: set $$ONAME.$$ZONE -> $$MX2_IP" || echo "mx2: FAILED $$ONAME.$$ZONE -- $$R"
                done

                # Valia sites (ADR-0018) — off-infra Cloudflare Pages sites.
                # The internal zone is authoritative (superset rule above), so
                # these public-only names must exist here or every internal
                # client NXDOMAINs on them. Reconciled DECLARATIVELY from the
                # ConfigMap valia-sites-dns (written by stacks/valia-sites):
                # ensure/update every entry, and DELETE stale records that
                # left the map (site retired/renamed). Deletion is scoped to
                # CNAMEs targeting *.pages.dev — nothing else is ever touched.
                # Targets resolve upstream to CF edge IPs; no hairpin involved.
                VALIA=$$(kubectl get configmap valia-sites-dns -n technitium -o go-template='{{range $$k, $$v := .data}}{{$$k}} {{$$v}}{{"\n"}}{{end}}' 2>/dev/null || true)
                if [ -n "$$VALIA" ]; then
                  printf '%s\n' "$$VALIA" | while read -r VNAME VTARGET; do
                    [ -z "$$VNAME" ] && continue
                    CUR=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=$$ZONE&domain=$$VNAME.$$ZONE" | grep -o '"cname":"[^"]*"' | head -1 | cut -d'"' -f4)
                    if [ "$$CUR" = "$$VTARGET" ]; then
                      echo "valia: $$VNAME.$$ZONE ok"
                      continue
                    fi
                    if [ -n "$$CUR" ]; then
                      curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$VNAME.$$ZONE" --data-urlencode "type=CNAME" --data-urlencode "cname=$$CUR" > /dev/null || true
                    fi
                    R=$$(curl -sf -G "$$TECH_API/api/zones/records/add" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$VNAME.$$ZONE" --data-urlencode "type=CNAME" --data-urlencode "cname=$$VTARGET" --data-urlencode "ttl=3600") || true
                    echo "$$R" | grep -q '"status":"ok"' && echo "valia: set $$VNAME.$$ZONE -> $$VTARGET" || echo "valia: FAILED $$VNAME.$$ZONE -- $$R"
                  done
                  # Deletion pass: zone CNAMEs targeting *.pages.dev that are
                  # no longer in the map. ZONE_DUMP predates this run's adds,
                  # but just-set names are in $VALIA so they're never deleted.
                  printf '%s' "$$ZONE_DUMP" | tr ',' '\n' | awk -F'"' '/"name":/{n=$$4} /"cname":/{print n" "$$4}' | grep '\.pages\.dev *$$' | while read -r RNAME RTARGET; do
                    SHORT=$${RNAME%%.$$ZONE}
                    printf '%s\n' "$$VALIA" | grep -q "^$$SHORT " && continue
                    curl -sf -G "$$TECH_API/api/zones/records/delete" --data-urlencode "token=$$TOKEN" --data-urlencode "zone=$$ZONE" --data-urlencode "domain=$$RNAME" --data-urlencode "type=CNAME" --data-urlencode "cname=$$RTARGET" > /dev/null && echo "valia: removed stale $$RNAME -> $$RTARGET"
                  done
                else
                  echo "valia: CM valia-sites-dns absent/unreadable -- skipping Pages CNAMEs this run"
                fi

                # Pin the .lan ingress anchor A record to the LIVE Traefik LB IP.
                # *.viktorbarzin.lan ingress hosts CNAME to ingress.viktorbarzin.lan,
                # so a Traefik LB IP move that misses the .lan zone silently breaks
                # every internal exporter + HA-sourced sensor (regression 2026-05-30:
                # .200 -> .203 migration updated .me but not .lan). This keeps the
                # anchor self-correcting on future IP moves.
                TRAEFIK_IP=$$(kubectl get svc traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
                if [ -n "$$TRAEFIK_IP" ]; then
                  LAN_CUR=$$(curl -sf "$$TECH_API/api/zones/records/get?token=$$TOKEN&zone=viktorbarzin.lan&domain=ingress.viktorbarzin.lan&listZone=false" | grep -o '"ipAddress":"[^"]*"' | head -1 | cut -d'"' -f4)
                  if [ -z "$$LAN_CUR" ]; then
                    curl -sf "$$TECH_API/api/zones/records/add?token=$$TOKEN&zone=viktorbarzin.lan&domain=ingress.viktorbarzin.lan&type=A&ipAddress=$$TRAEFIK_IP&ttl=300" >/dev/null && echo "Added ingress.viktorbarzin.lan A -> $$TRAEFIK_IP"
                  elif [ "$$LAN_CUR" != "$$TRAEFIK_IP" ]; then
                    curl -sf "$$TECH_API/api/zones/records/update?token=$$TOKEN&zone=viktorbarzin.lan&domain=ingress.viktorbarzin.lan&type=A&ipAddress=$$LAN_CUR&newIpAddress=$$TRAEFIK_IP&ttl=300" >/dev/null && echo "Updated ingress.viktorbarzin.lan A: $$LAN_CUR -> $$TRAEFIK_IP"
                  else
                    echo "ingress.viktorbarzin.lan A already $$TRAEFIK_IP"
                  fi
                else
                  echo "WARN: could not resolve Traefik LB IP; skipping .lan anchor sync"
                fi
              EOT
              ]
            }
            restart_policy = "OnFailure"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}
