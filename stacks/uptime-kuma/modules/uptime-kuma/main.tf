variable "tls_secret_name" {}
variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}
variable "nfs_server" { type = string }
variable "cloudflare_proxied_names" { type = list(string) }

locals {
  # Services that don't respond to standard HTTP health checks
  non_http_services = toset(["xray-vless", "xray-ws", "xray-grpc"])

  external_monitor_targets = [
    for name in var.cloudflare_proxied_names : {
      name     = name
      hostname = name == "viktorbarzin.me" ? "viktorbarzin.me" : "${name}.viktorbarzin.me"
      url      = name == "viktorbarzin.me" ? "https://viktorbarzin.me" : "https://${name}.viktorbarzin.me"
    }
    if !contains(local.non_http_services, name)
  ]
}

resource "kubernetes_namespace" "uptime-kuma" {
  metadata {
    name = "uptime-kuma"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
    # labels = {
    #   "istio-injection" : "enabled"
    # }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# MySQL password for the uptimekuma user, rotated by the Vault static role
# mysql-uptimekuma (stacks/vault, Tuesday 10:12 UTC, dual password). Uptime Kuma
# reads UPTIME_KUMA_DB_* at start and rewrites data/db-config.json from them
# (server/setup-database.js at 2.5.9), so the data dir holds nothing that has to
# persist. Reloader restarts the pod when the Secret changes.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "uptime-kuma-db-creds"
      namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "uptime-kuma-db-creds"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/mysql-uptimekuma"
          property = "password"
        }
      }]
    }
  }
}

resource "kubernetes_deployment" "uptime-kuma" {
  depends_on = [kubernetes_manifest.db_external_secret]
  metadata {
    name      = "uptime-kuma"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
    labels = {
      app  = "uptime-kuma"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search"        = "true"
      "secret.reloader.stakater.com/reload" = "uptime-kuma-db-creds"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "uptime-kuma"
      }
    }
    template {
      metadata {
        labels = {
          app = "uptime-kuma"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          # Exact version pin; Renovate proposes bumps. Under Keel a floating
          # :2 was auto-downgraded to :1 on 2026-05-26: the v1 image opens
          # kuma.db (SQLite) at boot and cannot read the v2 db-config.json,
          # which caused a 4h CrashLoopBackOff while the MariaDB store sat
          # intact. Never move this back to a major-only tag.
          # -slim leaves out the bundled Chromium and MariaDB server (about
          # 122 Chromium CVEs in the full image). Neither is used: the store is
          # the external MariaDB in dbaas, and no monitor is of type
          # "real-browser" (checked 2026-10-19: http, port, ping, postgres,
          # push, redis, mysql). Adding a real-browser monitor needs the full
          # image back, or a remote browser.
          image = "louislam/uptime-kuma:2.5.14-slim"
          name  = "uptime-kuma"

          env {
            name  = "UPTIME_KUMA_DB_TYPE"
            value = "mariadb"
          }
          env {
            name  = "UPTIME_KUMA_DB_HOSTNAME"
            value = "mysql.dbaas.svc.cluster.local"
          }
          env {
            name  = "UPTIME_KUMA_DB_PORT"
            value = "3306"
          }
          env {
            name  = "UPTIME_KUMA_DB_NAME"
            value = "uptimekuma"
          }
          env {
            name  = "UPTIME_KUMA_DB_USERNAME"
            value = "uptimekuma"
          }
          env {
            name = "UPTIME_KUMA_DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = "uptime-kuma-db-creds"
                key  = "password"
              }
            }
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "128Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }

          port {
            container_port = 3001
          }
          # Liveness killed Uptime Kuma after 148 s; it took 140 s to listen while the disk was slow after a cold start (2026-12-30).
          # Up to 10 min (120 x 5 s) to start before liveness takes over.
          startup_probe {
            http_get {
              path = "/"
              port = 3001
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 120
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 3001
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 3001
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
        }
        # emptyDir since 2026-11-09: monitors live in MySQL and db-config.json
        # is rebuilt from env at every start. Upstream does not support NFS for
        # /app/data, and monitoring must not depend on NFS anyway. Freed a
        # proxmox-csi slot (docs/research/2026-11-09-block-volume-db-consolidation.md).
        volume {
          name = "data"
          empty_dir {}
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
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}
resource "kubernetes_service" "uptime-kuma" {
  metadata {
    name      = "uptime-kuma"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
    labels = {
      "app" = "uptime-kuma"
    }
  }

  spec {
    selector = {
      app = "uptime-kuma"
    }
    port {
      port        = "80"
      target_port = "3001"
    }
  }
}
module "ingress" {
  source          = "../../../../modules/kubernetes/ingress_factory"
  auth            = "required"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.uptime-kuma.metadata[0].name
  name            = "uptime"
  tls_secret_name = var.tls_secret_name
  service_name    = "uptime-kuma"
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/description" = "Uptime monitor"
    "gethomepage.dev/group"       = "Core Platform"
    "gethomepage.dev/icon" : "uptime-kuma.png"
    "gethomepage.dev/name"         = "Uptime Kuma"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "uptimekuma"
    "gethomepage.dev/widget.url"   = "http://uptime-kuma.uptime-kuma.svc.cluster.local"
    "gethomepage.dev/widget.slug"  = "infra"
  }
}

# Path-level carve-out for Uptime Kuma's public-by-design endpoints.
# The main ingress above gates the ENTIRE site (path "/") behind Authentik
# forward-auth — which 302-bounces the public status pages, push-monitor
# ingest, status-page API, badges, and static assets to the SSO login. Status
# pages are meant for logged-out viewers and push monitors POST from machines;
# neither can follow the Authentik 302 → OAuth → cookie dance, so all of these
# were broken (302 instead of 200/JSON). This second ingress points the public
# paths at the same uptime-kuma Service with NO Authentik middleware. Traefik
# routes by rule length, so these path-scoped routers out-prioritise the "/"
# catch-all (same mechanism as the meshcentral agent carve-out, commit
# 9a15f3f2). The dashboard ("/", "/dashboard", "/manage-*", "/add", "/edit",
# "/settings", "/setup") stays Authentik-gated via the module above. Uptime
# Kuma is WebSocket-based; the ingress_factory default middleware chain passes
# Upgrade/Connection through unchanged, so the realtime status UI still works.
module "ingress_public" {
  source       = "../../../../modules/kubernetes/ingress_factory"
  namespace    = kubernetes_namespace.uptime-kuma.metadata[0].name
  name         = "uptime-public"
  service_name = "uptime-kuma"
  # auth = "none": Uptime Kuma public status pages + push-monitor/badge endpoints - hit logged-out / by machines, cannot do Authentik SSO
  auth = "none"
  ingress_path = [
    "/status",          # public status pages (/status/<slug>)
    "/api/status-page", # status-page data + heartbeat API
    "/api/push",        # push-monitor ingest (/api/push/<key>)
    "/api/badge",       # status/uptime/ping badges
    "/assets",          # JS/CSS/font bundles for the status page
    "/icon.svg",        # favicon / logo
    "/upload",          # uploaded status-page logos/images
  ]
  full_host        = "uptime.viktorbarzin.me"
  dns_type         = "none" # DNS already owned by the main uptime ingress above.
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false # Status pages + push ingest are machine/anon-hit; bot-block forwardAuth would break them.
  # Turnstile gate (2026-10-16): only browsers asking for an HTML page are
  # checked, so push monitors, badges and the page's own API calls pass, and the
  # gate fails open, so the status page stays reachable if the gate is down.
  turnstile        = true
  homepage_enabled = false # Homepage tile belongs to the main UI ingress.
  external_monitor = false # The main ingress already carries the external monitor.
}

# CronJob for daily SQLite backups # no longer needed as we're using the mysql
# resource "kubernetes_cron_job_v1" "sqlite-backup" {
#   metadata {
#     name      = "backup"
#    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
#   }
#   spec {
#     concurrency_policy        = "Replace"
#     failed_jobs_history_limit = 5
#     schedule                  = "0 0 * * *"
#     # schedule                      = "* * * * *"
#     starting_deadline_seconds     = 10
#     successful_jobs_history_limit = 3
#     job_template {
#       metadata {}
#       spec {
#         active_deadline_seconds    = 600 # should finish in 10 minutes
#         backoff_limit              = 3
#         ttl_seconds_after_finished = 10
#         template {
#           metadata {}
#           spec {
#             container {
#               name  = "backup"
#               image = "alpine/sqlite:latest"
#               command = ["/bin/sh", "-c", <<-EOT
#                 set -e
#                 export now=$(date +"%Y_%m_%d_%H_%M")
#                 echo "Backing up SQLite database to /app/data/backup/backup_$now.sqlite"
#                 sqlite3 /app/data/kuma.db ".backup /app/data/backup/backup_$now.sqlite"
#                 echo "Backup completed. Deleting old backups..."

#                 # Rotate - delete last log file
#                 cd /app/data/backup
#                 find . -name "*.sqlite" -type f -mtime +7 -delete # 7 day retention of backups
#                 echo "Old backups deleted."
#               EOT
#               ]
#               volume_mount {
#                 name       = "data"
#                 mount_path = "/app/data"
#               }
#             }
#             volume {
#               name = "data"
#               nfs {
#                 server = var.nfs_server
#                 path   = "/mnt/main/uptime-kuma"
#               }
#             }
#           }
#         }
#       }
#     }
#   }
# }

# =============================================================================
# External Monitor Sync
# Ensures Uptime Kuma has external HTTPS monitors for every ingress annotated
# with `uptime.viktorbarzin.me/external-monitor=true`. Falls back to a
# Terraform-generated ConfigMap when API discovery is unavailable.
#
# Discovery modes (the script tries them in order):
#   1. K8s API — list ingresses cluster-wide, filter by annotation
#   2. ConfigMap fallback — read /config/targets.json (legacy list from
#      cloudflare_proxied_names)
#
# When it runs: after an apply that changed an Ingress or this job's own
# resources (scripts/tg starts a run, scripts/tg-after-apply), and once a day
# as the safety net for Ingresses no apply touches (Helm charts, Cloud apps)
# and a restored Kuma database. It was hourly until 2026-12-28; Viktor asked
# for infra jobs to run only when something relevant changed.
# =============================================================================

resource "kubernetes_service_account_v1" "external_monitor_sync" {
  metadata {
    name      = "external-monitor-sync"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
}

resource "kubernetes_cluster_role_v1" "external_monitor_sync" {
  metadata {
    name = "external-monitor-sync"
  }
  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingresses"]
    verbs      = ["list", "get"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "external_monitor_sync" {
  metadata {
    name = "external-monitor-sync"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.external_monitor_sync.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.external_monitor_sync.metadata[0].name
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
}

resource "kubernetes_config_map_v1" "external_monitor_targets" {
  metadata {
    name      = "external-monitor-targets"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
  data = {
    "targets.json" = jsonencode(local.external_monitor_targets)
  }
}

resource "kubernetes_cron_job_v1" "external_monitor_sync" {
  metadata {
    name      = "external-monitor-sync"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    schedule                      = "11 4 * * *"
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 300
        template {
          metadata {}
          spec {
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account_v1.external_monitor_sync.metadata[0].name
            container {
              name = "sync"
              # job-runtime (images/job-runtime) has the tools baked in, so the pod does not install them on every run.
              image = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["/bin/sh", "-c", <<-EOT
                python3 << 'PYEOF'
import os, json, ssl, time, urllib.request, urllib.error
from uptime_kuma_api import UptimeKumaApi, MonitorType

UPTIME_KUMA_URL = "http://uptime-kuma.uptime-kuma.svc.cluster.local"
UPTIME_KUMA_PASS = os.environ["UPTIME_KUMA_PASSWORD"]
FALLBACK_FILE = "/config/targets.json"
PREFIX = "[External] "
ANNOTATION_ENABLE = "uptime.viktorbarzin.me/external-monitor"
ANNOTATION_NAME = "uptime.viktorbarzin.me/external-monitor-name"
ANNOTATION_PATH = "uptime.viktorbarzin.me/external-monitor-path"
DEFAULT_PATH = "/"
# 600 s since 2026-12-10, was 300. Every check writes a heartbeat plus three
# stat rows to MySQL; Viktor accepted 10-minute outside detection to halve
# those writes. The update loop below moves existing monitors to it too.
INTERVAL = 600
# Homepages often serve 200/30x/40x even when backends are degraded.
# When an explicit probe path is set we expect a real healthz: tighten codes.
STATUSCODES_LENIENT = ["200-299", "300-399", "400-499"]
STATUSCODES_STRICT = ["200-299"]
# Synthetic client IP for probes of Anubis-fronted hosts. Anubis 500s a request
# with no client IP; this in-cluster probe carries none. TEST-NET-3 (RFC5737)
# is a documentation range Anubis treats as a public client (survives
# XFF_STRIP_PRIVATE), so the probe gets the PoW challenge page (200) not a 500.
ANUBIS_PROBE_IP = "203.0.113.10"
ANUBIS_PROBE_HEADERS = '{"X-Forwarded-For": "203.0.113.10"}'
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
API_SERVER = f"https://{os.environ.get('KUBERNETES_SERVICE_HOST', 'kubernetes.default.svc.cluster.local')}:{os.environ.get('KUBERNETES_SERVICE_PORT', '443')}"


def load_from_api():
    """List ingresses via in-cluster API. Opt-OUT by default:
    every ingress whose host matches *.viktorbarzin.me gets a monitor,
    UNLESS its annotation `uptime.viktorbarzin.me/external-monitor` is `"false"`.
    This covers Helm-managed ingresses (authentik, grafana, vault, forgejo, ntfy)
    that don't go through ingress_factory."""
    with open(f"{SA_DIR}/token") as f:
        token = f.read().strip()
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    url = f"{API_SERVER}/apis/networking.k8s.io/v1/ingresses"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        body = json.loads(resp.read())

    targets = []
    seen = set()
    for ing in body.get("items", []):
        anns = (ing.get("metadata") or {}).get("annotations") or {}
        if anns.get(ANNOTATION_ENABLE, "").lower() == "false":
            continue  # explicit opt-out
        tls = (ing.get("spec") or {}).get("tls") or []
        host = None
        if tls and tls[0].get("hosts"):
            host = tls[0]["hosts"][0]
        else:
            rules = (ing.get("spec") or {}).get("rules") or []
            if rules:
                host = rules[0].get("host")
        if not host or not host.endswith(".viktorbarzin.me"):
            continue  # skip internal-only or non-public hosts
        label = anns.get(ANNOTATION_NAME) or host.split(".")[0]
        monitor_name = f"{PREFIX}{label}"
        if monitor_name in seen:
            continue  # dedupe by final monitor name, not hostname (fixes duplicate creation)
        seen.add(monitor_name)
        path = anns.get(ANNOTATION_PATH, "").strip()
        if path and not path.startswith("/"):
            path = "/" + path
        # Omit trailing slash when no explicit path — matches pre-existing monitor URLs
        # and avoids every sync re-updating unchanged monitors.
        url = f"https://{host}{path}" if path else f"https://{host}"
        statuscodes = STATUSCODES_STRICT if path else STATUSCODES_LENIENT
        # Anubis-fronted ingresses reject a request that carries no client IP
        # with HTTP 500 ("X-Real-Ip header is not set"). This in-cluster probe
        # resolves *.viktorbarzin.me to the internal Traefik LB (split-horizon)
        # and arrives with neither X-Real-Ip nor XFF, so it needs a synthetic
        # XFF (see ANUBIS_PROBE_HEADERS). Detect by the backend service (anubis-*).
        svc_names = [
            ((p.get("backend") or {}).get("service") or {}).get("name", "")
            for r in ((ing.get("spec") or {}).get("rules") or [])
            for p in (((r.get("http") or {}).get("paths")) or [])
        ]
        is_anubis = any(s.startswith("anubis-") for s in svc_names)
        targets.append({"name": label, "url": url, "statuscodes": statuscodes, "anubis": is_anubis})
    return targets


def load_from_configmap():
    """Legacy fallback: read the ConfigMap list."""
    with open(FALLBACK_FILE) as f:
        raw = json.load(f)
    return [{"name": t["name"], "url": t["url"], "statuscodes": STATUSCODES_LENIENT} for t in raw]


try:
    targets = load_from_api()
    source = "k8s-api"
    if not targets:
        print("WARN: k8s-api returned 0 targets; falling back to ConfigMap")
        targets = load_from_configmap()
        source = "configmap"
except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
    print(f"WARN: k8s-api discovery failed ({e!r}); falling back to ConfigMap")
    targets = load_from_configmap()
    source = "configmap"

print(f"Loaded {len(targets)} external monitor targets (source={source})")

api = None
for _login_try in range(1, 6):
    try:
        api = UptimeKumaApi(UPTIME_KUMA_URL, timeout=120, wait_events=0.2)
        api.login("admin", UPTIME_KUMA_PASS)
        break
    except Exception as _login_err:
        # kuma 2.x's single Node event loop intermittently stalls under its
        # ~300 monitors, so the socket.io login handshake times out. Retry a
        # few times across a ~60s window to ride out the stall instead of
        # failing the whole sync job (which fired JobFailed -> Slack noise).
        print(f"WARN: Kuma login attempt {_login_try}/5 failed: {_login_err!r}")
        if api is not None:
            try:
                api.disconnect()
            except Exception:
                pass
            api = None
        if _login_try == 5:
            raise
        time.sleep(15)

monitors = api.get_monitors()
existing_external = {}
for m in monitors:
    if m["name"].startswith(PREFIX):
        existing_external[m["name"]] = m

target_names = set()
targets_by_name = {}
created = 0
for t in targets:
    monitor_name = f"{PREFIX}{t['name']}"
    target_names.add(monitor_name)
    targets_by_name[monitor_name] = t
    if monitor_name not in existing_external:
        print(f"Creating monitor: {monitor_name} -> {t['url']}")
        add_kwargs = dict(
            type=MonitorType.HTTP,
            name=monitor_name,
            url=t["url"],
            interval=INTERVAL,
            maxretries=3,
            accepted_statuscodes=t["statuscodes"],
        )
        if t.get("anubis"):
            add_kwargs["headers"] = ANUBIS_PROBE_HEADERS
        api.add_monitor(**add_kwargs)
        created += 1
        time.sleep(0.3)

# Update monitors whose target URL, accepted status codes or interval drifted
# (e.g., new probe-path annotation added on an existing ingress).
updated = 0
for monitor_name, t in targets_by_name.items():
    existing = existing_external.get(monitor_name)
    if not existing:
        continue
    current_url = existing.get("url")
    current_codes = existing.get("accepted_statuscodes") or []
    # Anubis monitors need the synthetic XFF header. Detect drift by IP presence
    # (not exact-string) so kuma's own header re-formatting doesn't churn.
    header_drift = bool(t.get("anubis")) and ANUBIS_PROBE_IP not in (existing.get("headers") or "")
    current_interval = existing.get("interval")
    if current_url == t["url"] and current_codes == t["statuscodes"] and not header_drift and current_interval == INTERVAL:
        continue
    print(f"Updating monitor {monitor_name}: {current_url} -> {t['url']} (codes {current_codes} -> {t['statuscodes']}, header_drift={header_drift}, interval {current_interval} -> {INTERVAL})")
    edit_kwargs = dict(
        url=t["url"],
        accepted_statuscodes=t["statuscodes"],
        interval=INTERVAL,
    )
    if t.get("anubis"):
        edit_kwargs["headers"] = ANUBIS_PROBE_HEADERS
    api.edit_monitor(existing["id"], **edit_kwargs)
    updated += 1
    time.sleep(0.3)

# Remove monitors for services no longer in the list
deleted = 0
for name, m in existing_external.items():
    if name not in target_names:
        print(f"Deleting orphaned monitor: {name}")
        api.delete_monitor(m["id"])
        deleted += 1
        time.sleep(0.3)

api.disconnect()
unchanged = len(target_names) - created - updated
print(f"Sync complete: {created} created, {updated} updated, {deleted} deleted, {unchanged} unchanged")
PYEOF
              EOT
              ]
              env {
                name = "UPTIME_KUMA_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.admin_password.manifest.spec.target.name
                    key  = "UPTIME_KUMA_PASSWORD"
                  }
                }
              }
              volume_mount {
                name       = "config"
                mount_path = "/config"
                read_only  = true
              }
              resources {
                requests = {
                  memory = "128Mi"
                  cpu    = "10m"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            volume {
              name = "config"
              config_map {
                name = kubernetes_config_map_v1.external_monitor_targets.metadata[0].name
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
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}

# =============================================================================
# Internal Monitor Sync
# Declaratively manages monitors for internal services (databases, non-HTTP
# endpoints) that can't be discovered from ingress annotations. Idempotent:
# looks up monitors by name, creates if missing, patches if drifted.
#
# Two sources, merged each run:
#   1. local.internal_monitors below — the static list, for anything that is
#      not a plain in-cluster HTTP GET (MySQL, Redis, TCP ports, direct IPs).
#   2. Services annotated `uptime.viktorbarzin.me/internal-monitor=true`,
#      discovered from the K8s API and probed at
#      http://<svc>.<ns>.svc.cluster.local:<port><path>. This mirrors how
#      external-monitor-sync reads its annotation off Ingresses, with one
#      deliberate difference: external discovery is opt-OUT (every public
#      ingress should be watched), internal discovery is opt-IN, because most
#      of the cluster's ~200 Services are backends nobody wants a monitor for.
#      Optional companions: `-name` (monitor label), `-path` (probe path,
#      default `/`), `-port` (which service port, default the one named
#      http/web/api, else the first).
#      Discovered monitors are named `[Internal] <label>` so the orphan sweep
#      can delete them when the annotation goes away without ever touching a
#      statically declared monitor.
#
# When it runs: after an apply that changed a Service or this job's own
# resources (the static list is internal_monitor_targets; scripts/tg starts a
# run, scripts/tg-after-apply), and once a day as the safety net for drift no
# apply makes: UI edits, the interval floor below, a restored Kuma database,
# annotated Services that Helm makes. It was hourly until 2026-12-28; Viktor
# asked for infra jobs to run only when something relevant changed.
# - louislam/uptime-kuma has no Terraform provider (only a CLI tool), so a job
#   writes the monitors.
# - The MySQL monitor's password (Vault static role mysql-uptimekuma, Tuesday
#   rotation) needs no run at rotation: MySQL roles rotate with RETAIN CURRENT
#   PASSWORD, so the old password works for a week and the daily run moves the
#   monitor to the new one long before it stops.
#
# Managed monitors (name -> desired spec) are defined in local.internal_monitors
# below. Add new internal-service monitors there.
#
# Interval floor (files/interval_floor.py, 2026-12-10): after its own targets,
# each run moves every other active monitor that checks more often than 600 s
# to 600 s, so a monitor made in the UI does not keep the UI default. Paused
# monitors, push monitors, the [External]/[Internal] monitors and the static
# list below are left alone, and so are the names in local.fast_monitor_names.
# =============================================================================

locals {
  # Hand-made monitors that are deliberately faster than the 600 s floor. To
  # keep one fast, set its interval in the Uptime Kuma UI and add its exact
  # monitor name here (names, not ids: ids change if the monitor is
  # recreated). A renamed monitor drops off this list; the sync then logs a
  # WARN for the old name and raises the monitor to 600 s on its next run.
  fast_monitor_names = [
    "Mail SMTP (port 25 external)",            # 60 s: inbound mail from the internet
    "Mailserver HAProxy SMTP (pfSense :25)",   # 120 s
    "Mailserver HAProxy IMAPS (pfSense :993)", # 120 s
    "IDRAC Redfish Exporter",                  # 120 s
    "SNMP Exporter",                           # 120 s
    "Proxmox Exporter",                        # 120 s
    "Tuya-Bridge",                             # 120 s
    "Novelapp (Gheorghe's App)",               # 120 s: Gheorghe's cold starts
    "Book Search Deep Health",                 # 120 s
  ]
}

locals {
  internal_monitors = [
    {
      # Logs in as the app's own `uptimekuma` user. Its password is the Vault
      # static role mysql-uptimekuma, which rotates every Tuesday, so the sync
      # reads it from the uptime-kuma-db-creds Secret on each run. A copy in
      # Vault KV went stale at the first rotations and left this monitor down.
      name                        = "MySQL Standalone (dbaas)"
      type                        = "mysql"
      database_connection_string  = "mysql://uptimekuma@mysql.dbaas.svc.cluster.local:3306"
      database_password_vault_key = null
      password_env                = "MYSQL_UPTIME_KUMA_PASSWORD"
      hostname                    = null
      port                        = null
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 60
      max_retries                 = 2
    },
    {
      # CNPG primary, probed with a real login + SELECT 1 rather than a TCP
      # check, so a full connection table or an auth failure also shows. Logs
      # in as the no-privilege `uptime_kuma_probe` role created by
      # kubernetes_job.pg_probe_role below. Postgres monitors take the password
      # inside the connection string; the sync replaces `{password}` with the
      # value from password_env, so the ConfigMap never holds it.
      # (software-currency design, Groundwork)
      name                        = "PostgreSQL pg-cluster (dbaas)"
      type                        = "postgres"
      database_connection_string  = "postgres://uptime_kuma_probe:{password}@pg-cluster-rw.dbaas.svc.cluster.local:5432/postgres"
      database_password_vault_key = null
      generated_credential        = "pg_probe"
      hostname                    = null
      port                        = null
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 60
      max_retries                 = 2
    },
    {
      # The shared Redis (one standalone pod behind redis-master). Logs in as
      # the ACL user uptime-kuma (B40 R2, docs/runbooks/redis-acl.md). The
      # sync replaces `{password}` with the value of password_env, which the
      # CronJob reads from the internal-monitor-redis ExternalSecret, so
      # neither the ConfigMap nor this stack's state holds the password.
      name                        = "Redis"
      type                        = "redis"
      database_connection_string  = "redis://uptime-kuma:{password}@redis-master.redis.svc.cluster.local:6379"
      database_password_vault_key = null
      password_env                = "REDIS_UPTIME_KUMA_PASSWORD"
      hostname                    = null
      port                        = null
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 30
      max_retries                 = 3
    },
    {
      # TP-Link home router upstream of pfSense. Complements the
      # `[External] gw` HTTPS monitor: this one checks the router
      # directly on 443, so we can tell a Cloudflare/tunnel outage
      # apart from the router itself being unreachable.
      name                        = "TP-Link Gateway (192.168.1.1)"
      type                        = "port"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = "192.168.1.1"
      port                        = 443
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 30
      max_retries                 = 3
    },
    {
      # Proxmox web UI on the PVE host. Probes the IP directly (NOT a
      # `*.viktorbarzin.lan` name) because in-cluster lookups for those
      # are vulnerable to CoreDNS pod-level cache skew — pre-fix, this
      # monitor would intermittently land on a stale `10.0.10.1`
      # (pfSense gateway, nothing on :8006) and spuriously alert
      # `ExternalAccessDivergence`. Direct-IP HTTPS eliminates that
      # variable. Self-signed cert → ignore_tls=true. The 301→HTTPS
      # redirect from pveproxy lands in the 300-399 band, so we accept
      # 200-499 to cover redirect + auth-prompt responses.
      name                        = "Proxmox UI"
      type                        = "http"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = null
      port                        = null
      url                         = "https://192.168.1.127:8006/"
      accepted_statuscodes        = ["200-299", "300-399", "400-499"]
      ignore_tls                  = true
      interval                    = 300
      retry_interval              = 60
      max_retries                 = 2
    },
    {
      # Direct port probe of the Traefik MetalLB LB IP. Complements the
      # `[External] traefik` HTTPS monitor (full DNS→CF→tunnel path) and the
      # in-cluster `Traefik Dashboard` monitor: this one checks the dedicated
      # LB IP + :443 bind directly, so a MetalLB L2 / Traefik-bind failure is
      # distinguishable from a Cloudflare/tunnel outage. The IP is .203 (the
      # DEDICATED Traefik LB, ETP=Local) — NOT the shared .200, which Traefik
      # moved off on 2026-05-30. Replaces a hand-created monitor that still
      # pointed at the dead .200:443. Keep this IP in sync with the Traefik LB
      # in `docs/architecture/networking.md`.
      name                        = "Traefik LoadBalancer (10.0.20.203)"
      type                        = "port"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = "10.0.20.203"
      port                        = 443
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 30
      max_retries                 = 3
    },
    {
      # Mladost 3 site router (OpenWrt) LuCI on its LAN address. The probe
      # crosses pfSense and the site-to-site WireGuard tunnel, so a down
      # tunnel and a down router both show here.
      name                        = "mladost3-openwrt (192.168.3.1)"
      type                        = "port"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = "192.168.3.1"
      port                        = 80
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 60
      max_retries                 = 3
    },
    {
      # Garage's S3 port, the store behind Cloud Buckets (stacks/garage).
      # A TCP check: S3 answers 403 to an anonymous request, and the admin
      # port is closed to this namespace. The garage NetworkPolicy admits
      # uptime-kuma on 3900 for this monitor.
      name                        = "Garage S3 (garage)"
      type                        = "port"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = "garage.garage.svc.cluster.local"
      port                        = 3900
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      interval                    = 60
      retry_interval              = 60
      max_retries                 = 3
    },
    {
      # Prometheus's dead-man outside Prometheus (2026-12-27). Replaced the
      # monitor-prometheus CronJob (default ns, every 30 min, a Messenger
      # webhook) in Viktor's R730 disk-operations plan. notify = true links
      # Kuma's default notification (today "Uptime Kuma Slack Notifier"),
      # which posts straight to Slack, so a dead Prometheus or Alertmanager
      # still reaches a person. Adopts the hand-made monitor of this name.
      name                        = "Prometheus"
      type                        = "http"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = null
      port                        = null
      url                         = "http://prometheus-server.monitoring.svc.cluster.local/-/healthy"
      accepted_statuscodes        = ["200-299"]
      ignore_tls                  = false
      interval                    = 600
      retry_interval              = 60
      max_retries                 = 2
      notify                      = true
    },
    {
      # Push monitor fed by email-roundtrip-monitor (stacks/mailserver), which
      # runs hourly since 2026-12-27, so it allows 2 h between pushes. The
      # token is the one in that probe's URL; it can only mark this monitor
      # up. Adopts the hand-made monitor of this name.
      name                        = "Email Roundtrip E2E"
      type                        = "push"
      database_connection_string  = null
      database_password_vault_key = null
      hostname                    = null
      port                        = null
      url                         = null
      accepted_statuscodes        = null
      ignore_tls                  = null
      push_token                  = "hLtyRKgeZO"
      interval                    = 7200
      retry_interval              = 60
      max_retries                 = 1
    },
  ]
}

# pg-cluster probe role for the "PostgreSQL pg-cluster (dbaas)" monitor.
#
# A login with no privileges beyond CONNECT on the `postgres` database and a
# connection limit of 3: enough for Kuma's `SELECT 1`, nothing else. The role
# lives here rather than in the dbaas stack so the password never has to cross
# stacks: this stack generates it (module.pg_probe in secrets.tf), creates the
# role, and hands it to the sync. The Job name carries a hash of the password
# version and the SQL, so a change to either is a new Job (Jobs are immutable
# and an unchanged one never re-runs); to rotate, bump local.pg_probe_version
# in secrets.tf.
locals {
  pg_probe_role_sql = <<-SQL
    \set probe uptime_kuma_probe
    SELECT format('%s ROLE %I WITH LOGIN PASSWORD %L CONNECTION LIMIT 3 NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION',
                  CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'probe')
                       THEN 'ALTER' ELSE 'CREATE' END,
                  :'probe', :'probe_password')
    \gexec
    SELECT format('GRANT CONNECT ON DATABASE postgres TO %I', :'probe')
    \gexec
  SQL
}

resource "kubernetes_job" "pg_probe_role" {
  metadata {
    name      = "pg-probe-role-${substr(sha256("v${local.pg_probe_version}${local.pg_probe_role_sql}"), 0, 8)}"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
  spec {
    backoff_limit = 3
    template {
      metadata {}
      spec {
        restart_policy = "Never"
        container {
          name  = "role"
          image = "docker.io/library/postgres:19.0-alpine"
          # psql interpolates the password as a quoted literal (%L); it never
          # appears in the Job spec.
          command = ["sh", "-c",
            "psql -v ON_ERROR_STOP=1 -v probe_password=\"$PROBE_PASSWORD\" -f /sql/role.sql && echo 'probe role ready'"
          ]
          env {
            name  = "PGHOST"
            value = "pg-cluster-rw.dbaas.svc.cluster.local"
          }
          env {
            name  = "PGUSER"
            value = "root"
          }
          env {
            name  = "PGDATABASE"
            value = "postgres"
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["pg_probe_role"].manifest.spec.target.name
                key  = "ROOT_PASSWORD"
              }
            }
          }
          env {
            name = "PROBE_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["pg_probe_role"].manifest.spec.target.name
                key  = "PROBE_PASSWORD"
              }
            }
          }
          volume_mount {
            name       = "sql"
            mount_path = "/sql"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        volume {
          name = "sql"
          secret {
            secret_name = kubernetes_manifest.external_secret["pg_probe_role"].manifest.spec.target.name
            items {
              key  = "role.sql"
              path = "role.sql"
            }
          }
        }
      }
    }
  }
  # An apply while CNPG is unreachable fails here within 2 minutes, naming this
  # Job, instead of leaving a monitor that can never log in.
  wait_for_completion = true
  timeouts {
    create = "2m"
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno injects dns_config (ndots=2).
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
}

# Discovery needs to read Services cluster-wide. Separate SA/role from
# external-monitor-sync so each job holds only the verbs it uses.
resource "kubernetes_service_account_v1" "internal_monitor_sync" {
  metadata {
    name      = "internal-monitor-sync"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
}

resource "kubernetes_cluster_role_v1" "internal_monitor_sync" {
  metadata {
    name = "internal-monitor-sync"
  }
  rule {
    api_groups = [""]
    resources  = ["services"]
    verbs      = ["list", "get"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "internal_monitor_sync" {
  metadata {
    name = "internal-monitor-sync"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.internal_monitor_sync.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.internal_monitor_sync.metadata[0].name
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
}

# The "Redis" monitor's password: the shared Redis ACL user uptime-kuma, its
# own key of Vault secret/redis/users only (docs/runbooks/redis-acl.md). An
# ExternalSecret and not a plan-time data source, because a data source would
# copy every user's password into this stack's state.
resource "kubernetes_manifest" "internal_monitor_redis" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "internal-monitor-redis"
      namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "internal-monitor-redis"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "uptime-kuma"
        }
      }]
    }
  }
}

resource "kubernetes_config_map_v1" "internal_monitor_targets" {
  metadata {
    name      = "internal-monitor-targets"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
  data = {
    "interval_floor.py"  = file("${path.module}/files/interval_floor.py")
    "fast_monitors.json" = jsonencode(local.fast_monitor_names)
    "targets.json" = jsonencode([
      for m in local.internal_monitors : {
        name                       = m.name
        type                       = m.type
        database_connection_string = m.database_connection_string
        hostname                   = m.hostname
        port                       = m.port
        url                        = m.url
        accepted_statuscodes       = m.accepted_statuscodes
        ignore_tls                 = m.ignore_tls
        password_env               = try(m.password_env, null) != null ? m.password_env : m.database_password_vault_key != null || try(m.generated_credential, null) != null ? "DB_PASSWORD_${upper(replace(m.name, "/[^A-Za-z0-9]/", "_"))}" : null
        interval                   = m.interval
        retry_interval             = m.retry_interval
        max_retries                = m.max_retries
        push_token                 = try(m.push_token, null)
        notify                     = try(m.notify, false)
      }
    ])
  }
  # The pg-cluster monitor logs in as a role this Job creates; publishing the
  # target first would leave one sync run reporting it down.
  depends_on = [kubernetes_job.pg_probe_role]
}

resource "kubernetes_cron_job_v1" "internal_monitor_sync" {
  metadata {
    name      = "internal-monitor-sync"
    namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    schedule                      = "41 4 * * *"
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 300
        template {
          metadata {}
          spec {
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account_v1.internal_monitor_sync.metadata[0].name
            container {
              name = "sync"
              # job-runtime (images/job-runtime) has the tools baked in, so the pod does not install them on every run.
              image = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["/bin/sh", "-c", <<-EOT
                python3 << 'PYEOF'
import json, os, ssl, time, urllib.error, urllib.parse, urllib.request
from uptime_kuma_api import UptimeKumaApi, MonitorType

UPTIME_KUMA_URL = "http://uptime-kuma.uptime-kuma.svc.cluster.local"
UPTIME_KUMA_PASS = os.environ["UPTIME_KUMA_PASSWORD"]

# Annotation-discovered monitors carry this prefix. The static ones from
# local.internal_monitors keep their bare names, which is what keeps the orphan
# sweep at the bottom from ever touching them.
PREFIX = "[Internal] "
ANNOTATION_ENABLE = "uptime.viktorbarzin.me/internal-monitor"
ANNOTATION_NAME = "uptime.viktorbarzin.me/internal-monitor-name"
ANNOTATION_PATH = "uptime.viktorbarzin.me/internal-monitor-path"
ANNOTATION_PORT = "uptime.viktorbarzin.me/internal-monitor-port"
# A service root often answers 200/30x/40x while the app behind it is fine, so
# only tighten when the annotation names a real probe path. Same reasoning as
# external-monitor-sync.
STATUSCODES_LENIENT = ["200-299", "300-399", "400-499"]
STATUSCODES_STRICT = ["200-299"]
NAMED_HTTP_PORTS = ("http", "web", "api")
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
API_SERVER = f"https://{os.environ.get('KUBERNETES_SERVICE_HOST', 'kubernetes.default.svc.cluster.local')}:{os.environ.get('KUBERNETES_SERVICE_PORT', '443')}"

with open("/config/targets.json") as f:
    targets = json.load(f)


def discover_services():
    """List Services via the in-cluster API and turn every one annotated
    `uptime.viktorbarzin.me/internal-monitor=true` into an in-cluster HTTP
    probe. Opt-IN, unlike the ingress side: most Services are backends that
    nobody wants a monitor for."""
    with open(f"{SA_DIR}/token") as f:
        token = f.read().strip()
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    req = urllib.request.Request(
        f"{API_SERVER}/api/v1/services",
        headers={"Authorization": f"Bearer {token}"},
    )
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        body = json.loads(resp.read())

    found = []
    for svc in body.get("items", []):
        meta = svc.get("metadata") or {}
        anns = meta.get("annotations") or {}
        if anns.get(ANNOTATION_ENABLE, "").strip().lower() != "true":
            continue
        svc_name, ns = meta.get("name"), meta.get("namespace")
        ports = (svc.get("spec") or {}).get("ports") or []
        want_port = anns.get(ANNOTATION_PORT, "").strip()
        port = None
        if want_port:
            try:
                port = int(want_port)
            except ValueError:
                print(f"WARN: {ns}/{svc_name} has a non-numeric {ANNOTATION_PORT}; ignoring it")
        if port is None:
            named = [p for p in ports if p.get("name") in NAMED_HTTP_PORTS]
            chosen = named or ports
            if chosen:
                port = chosen[0].get("port")
        if port is None:
            print(f"WARN: {ns}/{svc_name} is annotated but exposes no port; skipping")
            continue
        path = anns.get(ANNOTATION_PATH, "").strip()
        if path and not path.startswith("/"):
            path = "/" + path
        # Fully qualified on purpose: the pod runs with ndots=2, so a bare
        # `<svc>.<ns>.svc` would only resolve after two failed search-domain
        # attempts.
        host = f"{svc_name}.{ns}.svc.cluster.local"
        netloc = host if port == 80 else f"{host}:{port}"
        found.append({
            "name": PREFIX + (anns.get(ANNOTATION_NAME) or f"{svc_name}.{ns}"),
            "type": "http",
            "url": f"http://{netloc}{path}",
            "accepted_statuscodes": STATUSCODES_STRICT if path else STATUSCODES_LENIENT,
            "ignore_tls": False,
            "hostname": None,
            "port": None,
            "database_connection_string": None,
            "password_env": None,
            # 600 s like the [External] monitors (2026-12-10, was 300). The
            # drift check below moves existing monitors to it.
            "interval": 600,
            "retry_interval": 60,
            "max_retries": 2,
        })
    return found


try:
    discovered = discover_services()
    discovery_ok = True
except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
    # Keep the static list working on an API blip, and skip the orphan sweep
    # below so a transient failure cannot delete every discovered monitor.
    print(f"WARN: service discovery failed ({e!r}); syncing the static list only")
    discovered, discovery_ok = [], False

static_names = {t["name"] for t in targets}
targets += [d for d in discovered if d["name"] not in static_names]
print(f"{len(static_names)} static + {len(discovered)} discovered target(s)")

api = None
for _login_try in range(1, 6):
    try:
        api = UptimeKumaApi(UPTIME_KUMA_URL, timeout=120, wait_events=0.2)
        api.login("admin", UPTIME_KUMA_PASS)
        break
    except Exception as _login_err:
        # kuma 2.x's single Node event loop intermittently stalls under its
        # ~300 monitors, so the socket.io login handshake times out. Retry a
        # few times across a ~60s window to ride out the stall instead of
        # failing the whole sync job (which fired JobFailed -> Slack noise).
        print(f"WARN: Kuma login attempt {_login_try}/5 failed: {_login_err!r}")
        if api is not None:
            try:
                api.disconnect()
            except Exception:
                pass
            api = None
        if _login_try == 5:
            raise
        time.sleep(15)

existing = {m["name"]: m for m in api.get_monitors()}

# Kuma links its default notifications (today the Slack notifier) only to
# monitors made in its UI. A target with notify=true gets them from here.
default_notification_ids = sorted(int(n["id"]) for n in api.get_notifications() if n.get("isDefault"))
if any(t.get("notify") for t in targets) and not default_notification_ids:
    print("WARN: a target has notify=true but Kuma has no default notification")


def _drift_value(field, value):
    # Kuma returns notificationIDList in no fixed order.
    return sorted(value or []) if field == "notificationIDList" else value


for t in targets:
    name = t["name"]
    mtype = MonitorType(t["type"])
    # MYSQL uses `databaseConnectionString` + `radiusPassword` (UK v2 re-uses
    # radiusPassword for mysql auth — backwards compat). Redis and Postgres
    # take the password inside the connection string. PORT monitors use
    # hostname + port directly. HTTP monitors use url + accepted_statuscodes
    # + ignoreTls (camelCase on the API; stored as `ignore_tls` in DB).
    desired = {
        "type": mtype,
        "name": name,
        "interval": t["interval"],
        "retryInterval": t["retry_interval"],
        "maxretries": t["max_retries"],
    }
    if mtype == MonitorType.PORT:
        desired["hostname"] = t["hostname"]
        desired["port"] = t["port"]
    elif mtype == MonitorType.HTTP:
        desired["url"] = t["url"]
        desired["accepted_statuscodes"] = t["accepted_statuscodes"]
        desired["ignoreTls"] = bool(t["ignore_tls"])
    elif mtype == MonitorType.PUSH:
        # The pusher's URL carries this token, so it must never change.
        desired["pushToken"] = t["push_token"]
    else:
        conn = t["database_connection_string"]
        if t.get("password_env") and "{password}" in conn:
            # Postgres and Redis monitors carry the password inside the
            # connection string; substitute it here so the ConfigMap only has
            # the placeholder. The password is URL-safe (alphanumeric).
            desired["databaseConnectionString"] = conn.replace(
                "{password}", urllib.parse.quote(os.environ[t["password_env"]], safe=""))
        else:
            desired["databaseConnectionString"] = conn
            if t.get("password_env"):
                desired["radiusPassword"] = os.environ[t["password_env"]]
    if t.get("notify"):
        desired["notificationIDList"] = default_notification_ids
    if name not in existing:
        print(f"Creating monitor: {name}")
        api.add_monitor(**desired)
        continue
    m = existing[name]
    drift_fields = ["interval", "retryInterval", "maxretries"]
    if mtype == MonitorType.PORT:
        drift_fields += ["hostname", "port"]
    elif mtype == MonitorType.HTTP:
        drift_fields += ["url", "accepted_statuscodes", "ignoreTls"]
    elif mtype == MonitorType.PUSH:
        drift_fields += ["pushToken"]
    else:
        drift_fields += ["databaseConnectionString"]
        if "radiusPassword" in desired:
            drift_fields += ["radiusPassword"]
    if "notificationIDList" in desired:
        drift_fields += ["notificationIDList"]
    drifted = any(_drift_value(f, m.get(f)) != _drift_value(f, desired.get(f)) for f in drift_fields)
    if drifted:
        print(f"Updating monitor {name} (id={m['id']})")
        edit_kwargs = {f: desired[f] for f in drift_fields if f in desired}
        api.edit_monitor(m["id"], **edit_kwargs)
    else:
        print(f"Monitor {name} (id={m['id']}) already in desired state")
    time.sleep(0.3)

# Drop discovered monitors whose annotation is gone. Only the prefixed ones,
# and only when discovery actually succeeded this run.
deleted = 0
if discovery_ok:
    wanted = {t["name"] for t in targets}
    for name, m in existing.items():
        if name.startswith(PREFIX) and name not in wanted:
            print(f"Deleting orphaned discovered monitor: {name}")
            api.delete_monitor(m["id"])
            deleted += 1
            time.sleep(0.3)

# Interval floor for every other monitor (files/interval_floor.py). A fresh
# list, not `existing`: that dict is keyed by name and would hide a second
# monitor with the same name.
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, "/config")
from interval_floor import apply_interval_floor
with open("/config/fast_monitors.json") as f:
    fast_names = set(json.load(f))
raised = apply_interval_floor(
    api, api.get_monitors(), keep_names=fast_names,
    owned_names={t["name"] for t in targets},
)

api.disconnect()
print(f"Internal monitor sync complete ({len(targets)} target(s), {deleted} deleted, {raised} raised to the interval floor)")
PYEOF
              EOT
              ]
              env_from {
                secret_ref {
                  name = kubernetes_manifest.external_secret["internal_monitor_sync"].manifest.spec.target.name
                }
              }
              env {
                name = "MYSQL_UPTIME_KUMA_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.db_external_secret.manifest.spec.target.name
                    key  = "password"
                  }
                }
              }
              env {
                name = "REDIS_UPTIME_KUMA_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.internal_monitor_redis.manifest.spec.target.name
                    key  = "password"
                  }
                }
              }
              volume_mount {
                name       = "config"
                mount_path = "/config"
                read_only  = true
              }
              resources {
                requests = {
                  memory = "128Mi"
                  cpu    = "10m"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            volume {
              name = "config"
              config_map {
                name = kubernetes_config_map_v1.internal_monitor_targets.metadata[0].name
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
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}
