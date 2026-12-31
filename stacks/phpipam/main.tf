variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "mysql_host" { type = string }

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "phpipam" {
  metadata {
    name = "phpipam"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "phpipam-secrets"
      namespace = "phpipam"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "phpipam-secrets"
      }
      data = [{
        secretKey = "db_password"
        remoteRef = {
          key      = "static-creds/mysql-phpipam"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.phpipam]
}

resource "kubernetes_manifest" "external_secret_pfsense_ssh" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "phpipam-pfsense-ssh"
      namespace = "phpipam"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "phpipam-pfsense-ssh"
      }
      data = [
        {
          secretKey = "ssh_key"
          remoteRef = {
            key      = "viktor"
            property = "phpipam_pfsense_ssh_key"
          }
        },
        # The Sofia Flint's read-only key: the router pins it to the one
        # command in files/sofia_flint_dump.sh (ADR-0032, 2026-12-15 amendment).
        {
          secretKey = "flint_ssh_key"
          remoteRef = {
            key      = "viktor"
            property = "phpipam_flint_ssh_key"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.phpipam]
}

resource "kubernetes_manifest" "external_secret_admin" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "phpipam-admin-password"
      namespace = "phpipam"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "phpipam-admin-password"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "viktor"
          property = "phpipam_admin_password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.phpipam]
}

# Credentials of the phpipam-import CronJob (ADR-0046): ESO copies them from
# Vault, so the stack holds only the key names. Each secretKey is the env var
# name; the CronJob loads them with env_from.
resource "kubernetes_manifest" "external_secret_import" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "phpipam-import-secrets"
      namespace = "phpipam"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "phpipam-import-secrets"
        template = {
          engineVersion = "v2"
          data = {
            TECH_USER         = "{{ .technitium_username }}"
            TECH_PASS         = "{{ .technitium_password }}"
            TECH_API_TOKEN    = "{{ .technitium_api_token }}"
            HEADSCALE_API_KEY = "{{ .phpipam_headscale_api_key }}"
            PVE_TOKEN_ID      = "{{ .proxmox_pm_api_token_id }}"
            PVE_TOKEN_SECRET  = "{{ .proxmox_pm_api_token_secret }}"
            # Home Assistant long-lived tokens (Sofia and London), the same
            # ones `homelab ha token` reads.
            HA_SOFIA_TOKEN  = "{{ .skill_secrets | fromJson | dig \"home_assistant_sofia_token\" \"\" }}"
            HA_LONDON_TOKEN = "{{ .skill_secrets | fromJson | dig \"home_assistant_token\" \"\" }}"
            # The device registry's names (stacks/wifi GET /api/registry/names).
            REGISTRY_TOKEN = "{{ .registry_token_phpipam }}"
            # The code the import sets on phpIPAM's read-only API app wifi.
            WIFI_API_CODE = "{{ .wifi_api_code }}"
          }
        }
      }
      data = [
        { secretKey = "technitium_username", remoteRef = { key = "platform", property = "technitium_username" } },
        { secretKey = "technitium_password", remoteRef = { key = "platform", property = "technitium_password" } },
        # Permanent API token; it survives an admin password rotation.
        { secretKey = "technitium_api_token", remoteRef = { key = "platform", property = "technitium_api_token" } },
        # Read-only Headscale API key (GET /api/v1/node), minted 2026-10-13.
        { secretKey = "phpipam_headscale_api_key", remoteRef = { key = "platform", property = "phpipam_headscale_api_key" } },
        # terraform-prov@pve: VM.Audit and VM.GuestAgent.Audit.
        { secretKey = "proxmox_pm_api_token_id", remoteRef = { key = "viktor", property = "proxmox_pm_api_token_id" } },
        { secretKey = "proxmox_pm_api_token_secret", remoteRef = { key = "viktor", property = "proxmox_pm_api_token_secret" } },
        { secretKey = "skill_secrets", remoteRef = { key = "openclaw", property = "skill_secrets" } },
        # Accepted only on /api/registry/names (wifi specs/001-device-registry).
        { secretKey = "registry_token_phpipam", remoteRef = { key = "wifi", property = "registry_token_phpipam" } },
        # module.wifi_api_code below.
        { secretKey = "wifi_api_code", remoteRef = { key = "generated/phpipam/api-wifi", property = "app_code" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.phpipam, module.wifi_api_code]
}

# The app code of phpIPAM's read-only API app wifi (ADR-0046): the device
# registry (stacks/wifi, PHPIPAM_API_CODE) reads the subnets and their
# custom_registry_kind with it. phpipam-import writes it into the api table on
# every run (ensure_api_apps), so this path is the only copy that matters.
# phpIPAM's app_code is varchar(32). Rotating: bump wo_version; the next import
# run sets the new code, and the registry's next read uses it once ESO and
# Reloader have restarted it.
module "wifi_api_code" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/phpipam/api-wifi"
  keys       = { app_code = { length = 32 } }
  wo_version = 1
}

# PHP2Shell (CVE-2026-109618, CVE-2026-109619) interim mitigation, 2026-10-21.
# Turns off the exploit paths the PHP advisory confirmed. It is not the
# fix: that is an image on PHP 8.5.12 / 8.4.27 / 8.3.36 / 8.2.35 or later, and
# this ConfigMap can go once the pinned image ships one.
resource "kubernetes_config_map" "php2shell_mitigation" {
  metadata {
    name      = "php2shell-mitigation"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  data = {
    "zz-php2shell.ini" = <<-EOT
      session.upload_progress.enabled = 0
    EOT
  }
}

# Sign-in as the Authentik user. The ingress makes everyone sign in to
# Authentik first, and Traefik replaces any X-authentik-username a client sends
# with Authentik's answer. Apache copies it into REMOTE_USER, which phpIPAM's
# "Apache authentication" method reads (phpipam-import sets that method's
# server_var). Only phpIPAM users on that method sign in this way; Admin stays
# a local login, so the break-glass "admin" header never matches a user.
resource "kubernetes_config_map" "authentik_user" {
  metadata {
    name      = "phpipam-authentik-user"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  data = {
    "zz-authentik-user.conf" = <<-EOT
      SetEnvIfNoCase X-authentik-username "^([A-Za-z0-9._@+-]+)$" REMOTE_USER=$1
    EOT
  }
}

resource "kubernetes_deployment" "phpipam_web" {
  metadata {
    name      = "phpipam-web"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
    labels = {
      app  = "phpipam"
      tier = local.tiers.aux
    }
    annotations = {
      # Named, not "auto": the phpipam-topology ConfigMap mounted below is
      # read on every request, so a change to it needs no restart.
      "secret.reloader.stakater.com/reload"    = "phpipam-secrets"
      "configmap.reloader.stakater.com/reload" = "phpipam-authentik-user"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "phpipam"
      }
    }
    template {
      metadata {
        labels = {
          app = "phpipam"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "mysql.dbaas:3306"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "phpipam/phpipam-www:v1.9.3"
          volume_mount {
            name       = "php2shell-mitigation"
            mount_path = "/etc/php83/conf.d/zz-php2shell.ini"
            sub_path   = "zz-php2shell.ini"
            read_only  = true
          }
          volume_mount {
            name       = "authentik-user"
            mount_path = "/etc/apache2/conf.d/zz-authentik-user.conf"
            sub_path   = "zz-authentik-user.conf"
            read_only  = true
          }
          name = "phpipam-web"
          port {
            container_port = 80
          }
          # /index.php?page=login: the login page renders 200 without a session and reads settings from MySQL.
          readiness_probe {
            http_get {
              path = "/index.php?page=login"
              port = 80
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          env {
            name  = "TZ"
            value = "Europe/Sofia"
          }
          env {
            name  = "IPAM_DATABASE_HOST"
            value = var.mysql_host
          }
          env {
            name  = "IPAM_DATABASE_USER"
            value = "phpipam"
          }
          env {
            name = "IPAM_DATABASE_PASS"
            value_from {
              secret_key_ref {
                name = "phpipam-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "IPAM_DATABASE_NAME"
            value = "phpipam"
          }
          env {
            name  = "IPAM_TRUST_X_FORWARDED"
            value = "true"
          }
          # The live topology page pings network devices through this.
          env {
            name  = "BLACKBOX_URL"
            value = "http://blackbox-exporter.monitoring.svc.cluster.local:9115"
          }
          # The live topology page (files/topology/), served at /topology/. Not a
          # subPath mount, so ConfigMap updates reach the pod.
          volume_mount {
            name       = "topology"
            mount_path = "/phpipam/topology"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        volume {
          name = "php2shell-mitigation"
          config_map {
            name = kubernetes_config_map.php2shell_mitigation.metadata[0].name
          }
        }
        volume {
          name = "topology"
          config_map {
            name = kubernetes_config_map.phpipam_topology.metadata[0].name
          }
        }
        volume {
          name = "authentik-user"
          config_map {
            name = kubernetes_config_map.authentik_user.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

# phpipam-cron container removed — discovery now handled by phpipam-pfsense-import CronJob
# which queries Kea DHCP leases + pfSense ARP table directly (no fping needed)

resource "kubernetes_service" "phpipam" {
  metadata {
    name      = "phpipam"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
    labels = {
      app = "phpipam"
    }
  }
  spec {
    selector = {
      app = "phpipam"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.phpipam.metadata[0].name
  name            = "phpipam"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "phpIPAM"
    "gethomepage.dev/description"  = "IP Address Management"
    "gethomepage.dev/icon"         = "phpipam.png"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/pod-selector" = ""
  }
}

# The REST API for machine clients on the LAN and VPN: the agents' phpIPAM MCP
# on the devvm (playbooks/devvm.yml pins PHPIPAM_URL to this host). On the
# main host /api sits behind Authentik, which answers a 302 to its login page
# and broke every MCP call (infra#366). Path /api only, internal DNS, the
# local-only allowlist; Traefik sets X-Forwarded-Proto https, which phpIPAM
# trusts (IPAM_TRUST_X_FORWARDED) for its ssl_code apps. Same pattern as
# stacks/langfuse ingress_ingest.
module "ingress_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": phpIPAM's API gates every request itself: an app in ssl_code mode answers 401 without its code in the token header (apps claude and wifi); allow_local_access_only keeps the host on the LAN and VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.phpipam.metadata[0].name
  name                    = "phpipam-api"
  service_name            = kubernetes_service.phpipam.metadata[0].name
  ingress_path            = ["/api"]
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  # Machine clients only: no AI-crawler filter, no browser-sized rate limit.
  anti_ai_scraping        = false
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# The address inventory (ADR-0032, docs/plans/2026-10-13-phpipam-inventory.md).
# One CronJob reads every Source (site routers and pfSense over the pfSense SSH
# hop, the Sofia Flint directly, the Kubernetes API, Headscale, Technitium),
# reconciles phpIPAM rows, and publishes the names it owns to viktorbarzin.lan.
# Logic and tests live in files/phpipam_import.py; files/fetch_sources.sh
# fetches the raw router data.
# It replaced phpipam-pfsense-import, phpipam-remote-import and phpipam-dns-sync
# on 2026-10-13; the two imports had written nothing since 2026-04-10 because
# their MariaDB client could not log in to MySQL 8.4.
resource "kubernetes_config_map" "phpipam_import" {
  metadata {
    name      = "phpipam-import"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  data = {
    "phpipam_import.py"   = file("${path.module}/files/phpipam_import.py")
    "phpipam_enrich.py"   = file("${path.module}/files/phpipam_enrich.py")
    "fetch_sources.sh"    = file("${path.module}/files/fetch_sources.sh")
    "sofia_flint_dump.sh" = file("${path.module}/files/sofia_flint_dump.sh")
    "devices.yaml"        = file("${path.module}/files/devices.yaml")
  }
}

# Reads node addresses and LoadBalancer addresses; nothing else.
resource "kubernetes_service_account" "phpipam_import" {
  metadata {
    name      = "phpipam-import"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "phpipam_import" {
  metadata {
    name = "phpipam-import"
  }
  rule {
    api_groups = [""]
    resources  = ["nodes", "services"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_cluster_role_binding" "phpipam_import" {
  metadata {
    name = "phpipam-import"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.phpipam_import.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.phpipam_import.metadata[0].name
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
}

# The device registry (stacks/wifi, ADR-0059) starts phpipam-import when what
# it serves changed: a name, a MAC, a sighting or a reservation (wifi
# specs/001-device-registry inventory.import-on-change). Its pod's service
# account copies this CronJob's job template into a new Job, after checking
# that no phpipam-import Job is still running.
resource "kubernetes_role" "phpipam_import_trigger" {
  metadata {
    name      = "phpipam-import-trigger"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  rule {
    api_groups     = ["batch"]
    resources      = ["cronjobs"]
    resource_names = ["phpipam-import"]
    verbs          = ["get"]
  }
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["list", "create"]
  }
}

resource "kubernetes_role_binding" "phpipam_import_trigger" {
  metadata {
    name      = "phpipam-import-trigger"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.phpipam_import_trigger.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "wifi"
    namespace = "wifi"
  }
}

# The live network topology page (files/topology/, design in
# docs/plans/2026-10-13-phpipam-inventory.md). index.html polls data.php every
# 30 s; data.php reads phpIPAM's database and pings each network device through
# the blackbox exporter; topology.js draws the diagram in the browser.
resource "kubernetes_config_map" "phpipam_topology" {
  metadata {
    name      = "phpipam-topology"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  data = {
    for f in ["index.html", "topology.js", "data.php"] : f => file("${path.module}/files/topology/${f}")
  }
}

resource "kubernetes_cron_job_v1" "phpipam_import" {
  metadata {
    name      = "phpipam-import"
    namespace = kubernetes_namespace.phpipam.metadata[0].name
  }
  spec {
    # Daily since 2026-12-28 (was */30 from 2026-10-15, */5 before, ADR-0032).
    # The device registry starts a run within a minute of a change to a name,
    # a MAC, a sighting or a reservation (kubernetes_role.phpipam_import_trigger
    # above), which is what made new names wait. This run covers the sources
    # the registry does not see: Kubernetes, Headscale, the Valchedrym and
    # Mladost 3 routers, OPNsense and the enrichment. Each pod start costs about
    # 40 etcd writes and hundreds of node-disk writes on the R730's HDDs.
    schedule                      = "41 4 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    # Forbid covers only this CronJob's Jobs; the registry's runs wait on the
    # script's MySQL lock (RUN_LOCK in files/phpipam_import.py).
    concurrency_policy = "Forbid"
    job_template {
      metadata {
        # The registry lists Jobs by this label to see whether a run is going,
        # and copies it onto the Jobs it starts.
        labels = {
          app = "phpipam-import"
        }
      }
      spec {
        backoff_limit = 0
        # A normal run takes about 15 s. With Forbid, one hung run (an apk
        # fetch that never returns, as pfsense-import saw on 2026-08-10) would
        # block every run after it; PhpipamImportStale fires if that happens.
        #
        # 900, was 240 until 2026-12-10. The deadline counts from Job start,
        # so it includes the image pull, and job-runtime:latest was pulled
        # Always (digest-pinned since 2026-12-29) on a node whose kubelet
        # serialises pulls behind every other
        # CronJob starting at :00/:30. On 2026-12-10 06:30 the script ran 11 s
        # but the pod waited 3m07s for its pull and finished at 233 s; the
        # 01:00 run and two on 2026-12-06 hit the 240 s line the same way and
        # raised CronJobFailingRepeatedly. 15 minutes ends a hung run, and
        # leaves a run that waits on the lock (up to 600 s) time to finish.
        active_deadline_seconds = 900
        template {
          metadata {
            annotations = {
              "checksum/script" = sha1(join("", [for f in ["phpipam_import.py", "phpipam_enrich.py", "fetch_sources.sh", "sofia_flint_dump.sh", "devices.yaml"] : file("${path.module}/files/${f}")]))
            }
          }
          spec {
            priority_class_name  = local.rg.class
            restart_policy       = "Never"
            service_account_name = kubernetes_service_account.phpipam_import.metadata[0].name
            container {
              name = "import"
              # Tools baked into job-runtime (images/job-runtime): an apk add
              # on every run wrote ~60 MB to the node disk, 288 times a day.
              image = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                mkdir -p /root/.ssh
                cp /ssh/ssh_key /root/.ssh/id_ed25519
                cp /ssh/flint_ssh_key /root/.ssh/id_flint
                chmod 600 /root/.ssh/id_ed25519 /root/.ssh/id_flint
                echo "StrictHostKeyChecking no" > /root/.ssh/config
                sh /app/fetch_sources.sh /tmp/sources
                exec python3 /app/phpipam_import.py
              EOT
              ]
              # TECH_USER, TECH_PASS, TECH_API_TOKEN, HA_SOFIA_TOKEN,
              # HA_LONDON_TOKEN, PVE_TOKEN_ID, PVE_TOKEN_SECRET,
              # HEADSCALE_API_KEY, REGISTRY_TOKEN and WIFI_API_CODE, from
              # the phpipam-import-secrets ExternalSecret.
              env_from {
                secret_ref {
                  name = "phpipam-import-secrets"
                }
              }
              env {
                name  = "SOURCE_DIR"
                value = "/tmp/sources"
              }
              env {
                name  = "TECH_URL"
                value = "http://technitium-web.technitium.svc.cluster.local:5380"
              }
              env {
                name  = "DEVICES_FILE"
                value = "/app/devices.yaml"
              }
              # Through Traefik like every other client; both ingresses forward
              # websockets.
              env {
                name  = "HA_SOFIA_URL"
                value = "https://ha-sofia.viktorbarzin.me"
              }
              env {
                name  = "HA_LONDON_URL"
                value = "https://ha-london.viktorbarzin.me"
              }
              # The Proxmox host, the same target pve_exporter scrapes.
              env {
                name  = "PVE_URL"
                value = "https://192.168.1.127:8006"
              }
              env {
                name  = "HEADSCALE_URL"
                value = "http://headscale.headscale.svc.cluster.local:8080"
              }
              # The device registry: each named device once, at its last-seen
              # site (research R4). The wifi NetworkPolicy admits this
              # namespace on 3000; nginx and Traefik refuse /api/registry/.
              env {
                name  = "REGISTRY_URL"
                value = "http://wifi.wifi.svc.cluster.local:3000"
              }
              env {
                name  = "DB_HOST"
                value = var.mysql_host
              }
              env {
                name  = "DB_USER"
                value = "phpipam"
              }
              env {
                name = "DB_PASS"
                value_from {
                  secret_key_ref {
                    name = "phpipam-secrets"
                    key  = "db_password"
                  }
                }
              }
              env {
                name  = "DB_NAME"
                value = "phpipam"
              }
              volume_mount {
                name       = "ssh-key"
                mount_path = "/ssh"
                read_only  = true
              }
              volume_mount {
                name       = "script"
                mount_path = "/app"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "ssh-key"
              secret {
                secret_name  = "phpipam-pfsense-ssh"
                default_mode = "0400"
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.phpipam_import.metadata[0].name
              }
            }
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

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
