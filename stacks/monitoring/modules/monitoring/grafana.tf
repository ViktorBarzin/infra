

# resource "kubernetes_persistent_volume" "prometheus_grafana_pv" {
#   metadata {
#     name = "grafana-pv"
#   }
#   spec {
#     capacity = {
#       "storage" = "2Gi"
#     }
#     access_modes = ["ReadWriteOnce"]
#     persistent_volume_source {
#       nfs {
#         path   = "/mnt/main/grafana"
#         server = var.nfs_server
#       }
#       # iscsi {
#       #   target_portal = "iscsi.viktorbarzin.lan:3260"
#       #   iqn           = "iqn.2020-12.lan.viktorbarzin:storage:monitoring:grafana"
#       #   lun           = 0
#       #   fs_type       = "ext4"
#       # }
#     }
#   }
# }

# alertmanager-pv (2Gi, nfs-truenas, 192.168.1.127:/srv/nfs/alertmanager) removed
# 2026-09-04. Alertmanager moved to proxmox-lvm-encrypted on 2026-04-14
# [PM-2026-04-14], but this declaration stayed behind, so Terraform recreated the PV
# object on 2026-04-15 and it sat Available with no claimRef for 141 days.
# The backing directory is left on the NFS server, which is what reclaimPolicy Retain
# means here: 12K of pre-migration runtime state, last written 2026-04-14 05:30. It
# holds an nflog notification-dedup record and one silence for QBittorrentMAMRatioLow,
# an alert rule that no longer exists. Nothing reads it. It can go whenever
# /srv/nfs is cleaned up.

# resource "kubernetes_persistent_volume_claim" "grafana_pvc" {
#   metadata {
#     name      = "grafana-pvc"
#    namespace = kubernetes_namespace.monitoring.metadata[0].name
#   }
#   spec {
#     access_modes = ["ReadWriteOnce"]
#     resources {
#       requests = {
#         "storage" = "2Gi"
#       }
#     }
#   }
# }

# Grafana's own database: `grafana` on the shared Postgres, owner role
# `grafana` (CONNECTION LIMIT 8, stacks/dbaas), Vault static role pg-grafana
# rotated on Tuesdays at 10:02. GF_DATABASE_PASSWORD reaches grafana.ini through
# envFromSecrets; Reloader restarts Grafana when ESO writes a new password.
# Grafana ran on the shared MySQL until 2026-12-26 (schema, user and Vault
# role mysql-grafana dropped 2026-12-27);
# it moved as a fresh start, see "What Grafana keeps in code" in
# docs/architecture/monitoring.md.
resource "kubernetes_manifest" "grafana_pg_db_creds" {
  # external-secrets takes server-side-apply ownership of .spec.refreshInterval;
  # force_conflicts lets TF win (values match, so it is stable).
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grafana-pg-db-creds"
      namespace = kubernetes_namespace.monitoring.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "grafana-pg-db-creds"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { GF_DATABASE_PASSWORD = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-grafana", property = "password" } }]
    }
  }
}

# The main Prometheus data source. 23 dashboards and the GPU alert rule refer
# to it by this uid. It lived only in Grafana's database (made by hand long
# ago) until Grafana moved to an empty Postgres database on 2026-12-26.
resource "kubernetes_config_map" "grafana_prometheus_datasource" {
  metadata {
    name      = "grafana-prometheus-datasource"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      grafana_datasource = "1"
    }
  }
  data = {
    "prometheus-datasource.yaml" = yamlencode({
      apiVersion = 1
      datasources = [{
        name      = "Prometheus"
        type      = "prometheus"
        uid       = "PBFA97CFB590B2093"
        access    = "proxy"
        url       = "http://prometheus-server"
        isDefault = false
        editable  = false
      }]
    })
  }
}

# Alert rule, contact points, notification policy and template
# (grafana_alerting.yaml). The chart mounts this at
# /etc/grafana/provisioning/alerting (extraConfigmapMounts); Grafana reads it at
# start, and Reloader restarts Grafana when it changes. file(), not
# templatefile(): the content is full of Go-template braces.
resource "kubernetes_config_map" "grafana_alerting" {
  metadata {
    name      = "grafana-alerting"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "alerting.yaml" = file("${path.module}/grafana_alerting.yaml")
  }
}

locals {
  # Grafana's own database, as host:port/name. The two null_resources below
  # carry it as a trigger: a new database starts empty, so both have to run
  # again after a switch.
  grafana_database = "postgres://${var.postgresql_host}:5432/grafana"

  # Grafana logins (Authentik usernames) that hold the org Admin role. Every
  # other login signs up as Viewer (grafana.ini auto_assign_org_role).
  grafana_org_admins = ["vbarzin@gmail.com", "emil.barzin@gmail.com"]
}

locals {
  # Dashboard folder assignments
  dashboard_folders = {
    # Cluster & Kubernetes
    "api_server.json"         = "Cluster"
    "cluster_health.json"     = "Cluster"
    "nodes.json"              = "Cluster"
    "pods.json"               = "Cluster"
    "kube-state-metrics.json" = "Cluster"
    # Networking & DNS. The "Technitium DNS" dashboard ships from
    # stacks/technitium (ConfigMap grafana-technitium-dashboard, same folder).
    "core_dns.json"        = "Networking"
    "nginx_ingress.json"   = "Networking"
    "network_traffic.json" = "Networking"
    # Made in the UI in 2024 and put into code on 2026-12-26 before Grafana
    # started on an empty Postgres database. It sat in General, which the
    # sidecar cannot use (see below), so it moved here.
    "nginx-ingress-nextgen.json" = "Networking"
    # Made in the UI, put into code on 2026-12-26 like the one above.
    "traefik.json" = "Cluster"
    # Goldmane east-west edge trail (ADR-0014). MUST be listed: the fallback
    # folder is "General", which aborts the whole provisioning walk.
    "east-west-traffic.json" = "Networking"

    # Hardware & Host
    "node_exporter_full.json"    = "Hardware"
    "proxmox_node_exporter.json" = "Hardware"
    "idrac.json"                 = "Hardware"
    "ups.json"                   = "Hardware"
    "nvidia.json"                = "Hardware"
    "rpi-sofia.json"             = "Hardware"

    # Home Server: made in the UI, put into code on 2026-12-26 (see above).
    # The folder also holds the "High GPU Temperature" rule in
    # grafana_alerting.yaml.
    "proxmox-via-prometheus.json" = "Home Server"
    "idrac-old-host-stats.json"   = "Home Server"

    # Operations
    "backup_health.json" = "Operations"
    "registry.json"      = "Operations"
    "loki.json"          = "Operations"
    "k8s-audit.json"     = "Operations"

    # Logs
    "cluster-logs.json" = "Logs"

    # Applications
    # Wrongmove (immovika/realestate-crawler); a copy of its web/grafana/
    # dashboard.json, which says which process serves each family.
    "wrongmove.json" = "Applications"
    # Developer tooling. These MUST be listed: the fallback below is "General",
    # which is Grafana's reserved built-in folder — the sidecar cannot create
    # it, so provisioning fails with "A folder with that name already exists"
    # and ABORTS THE WHOLE WALK. A dashboard left on the fallback is therefore
    # not merely misfiled, it is never imported at all. terminal-lobby-usage
    # sat there unseen from 2026-08-03 until 2026-08-15.
    "terminal-lobby-usage.json" = "Applications"
    "claude-usage.json"         = "Applications"
    "agent-pool-limits.json"    = "Applications"
    # tv streaming phases and the Cloudflare cache profile (tv repo,
    # tv/cf_cache.py; stacks/tv/cloudflare-analytics.tf).
    "tv-streaming.json" = "Applications"
    "uk-payslip.json"   = "Finance (Personal)"
    # Anca's payslips (payslip-ingest, Paperless owner 4); see private_folders.
    "anca-payslips.json" = "Finance (Anca)"
    "wealth.json"        = "Finance (Personal)"
    "job-hunter.json"    = "Finance"
    # Viktor's household from wealth (Plans, FIRE results, Sweeps, account
    # values), so owner-only like wealth.json.
    "fire-planner.json"   = "Finance (Personal)"
    "cost-of-living.json" = "Finance"
    # Security (owner-only — see private_folders; proxy users' browsing)
    "proxy_visits.json" = "Security (Personal)"
  }

  # Private folders: folder -> the Grafana logins (Authentik usernames) that may
  # view it besides the admins. Every other Viewer is denied. The null_resource
  # below sets each ACL through the folder permissions API after the dashboard
  # sidecar creates the folder. Server-admin always keeps access.
  #
  # The ACL hides dashboards, not data. Grafana OSS has no data source
  # permissions, so any signed-in user can still query payslips-pg through
  # /api/ds/query. Viktor accepted that on 2026-12-22 ("assume good intent").
  private_folders = {
    "Finance (Personal)"  = []
    "Security (Personal)" = []
    # Anca's own payslip dashboard, shared with her. She reaches Grafana through
    # its users-only entry in stacks/authentik/forward-auth-apps.json.
    "Finance (Anca)" = ["ancaelena98@gmail.com"]
  }
}

resource "kubernetes_config_map" "grafana_dashboards" {
  for_each = fileset("${path.module}/dashboards", "*.json")

  metadata {
    name      = "grafana-dashboard-${replace(trimsuffix(each.value, ".json"), "_", "-")}"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      grafana_dashboard = "1"
    }
    annotations = {
      grafana_folder = lookup(local.dashboard_folders, each.value, "General")
    }
  }
  data = {
    (each.value) = file("${path.module}/dashboards/${each.value}")
  }
}

# Lock down "admin only" folders via Grafana folder permissions API.
# Default org-role inheritance gives Viewer + Editor read access to every
# folder; explicitly setting the folder ACL to {Admin: 4} overrides that
# inheritance so Viewer/Editor (incl. anonymous-Viewer) get no access.
# The Grafana super-admin (`admin` user) always retains access regardless.
resource "null_resource" "grafana_admin_only_folder_acl" {
  for_each = local.private_folders

  # Re-runs when a dashboard in this folder is added, removed or edited. That
  # is when the dashboard sidecar can rebuild the folder and drop its ACL.
  # Grafana keeps folders and ACLs in its database, so a pod restart does not.
  # It also re-runs when Grafana moves to another (empty) database.
  #
  # This used to be `always = timestamp()`, which made every plan of the
  # monitoring stack non-empty, so nightly drift detection counted monitoring
  # as drifting forever (120h when found on 2026-09-27). The technitium
  # readiness gate dropped the same pattern for the same reason (bead
  # code-yizt). What that trade gives up: a permission edited by hand in the
  # UI is no longer put back by the next unrelated monitoring apply.
  triggers = {
    folder   = each.key
    viewers  = join(",", each.value)
    database = local.grafana_database
    dashboards = sha1(join(",", [
      for f in sort(tolist(fileset("${path.module}/dashboards", "*.json"))) :
      "${f}:${filesha1("${path.module}/dashboards/${f}")}"
      if lookup(local.dashboard_folders, f, "General") == each.key
    ]))
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      FOLDER='${each.key}'
      VIEWERS='${join(" ", each.value)}'
      KUBECONFIG_FLAG='--kubeconfig ${var.kube_config_path}'
      # Helm returns before the new pod is up (1 replica with maxUnavailable 1
      # counts as ready at 0), and the old pod may still answer while it
      # terminates. After a database switch that old pod still talks to the
      # old database, so wait for the rollout and use a Ready pod that is not
      # terminating.
      kubectl $KUBECONFIG_FLAG rollout status deployment/grafana -n monitoring --timeout=600s
      POD=$(kubectl $KUBECONFIG_FLAG get pod -n monitoring -l app.kubernetes.io/name=grafana -o json \
        | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)
                  | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
                 | sort_by(.metadata.creationTimestamp) | last | .metadata.name // ""')
      if [ -z "$POD" ]; then
        echo "ERROR: no Ready grafana pod"
        exit 1
      fi
      ADMIN_PW=$(kubectl $KUBECONFIG_FLAG get secret -n monitoring grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)

      # Wait up to 3 min for the dashboard sidecar to materialise the folder;
      # on an empty database it provisions every dashboard first.
      for i in $(seq 1 36); do
        FOLDER_UID=$(kubectl $KUBECONFIG_FLAG exec -n monitoring "$POD" -c grafana -- \
          curl -sf -u "admin:$ADMIN_PW" "http://localhost:3000/api/folders" \
          | jq -r --arg t "$FOLDER" 'first(.[] | select(.title == $t) | .uid) // ""' || true)
        if [ -n "$FOLDER_UID" ]; then break; fi
        sleep 5
      done

      if [ -z "$FOLDER_UID" ]; then
        echo "ERROR: folder '$FOLDER' not found in Grafana after 3 min"
        exit 1
      fi

      gf() {
        kubectl $KUBECONFIG_FLAG exec -i -n monitoring "$POD" -c grafana -- \
          curl -sf -u "admin:$ADMIN_PW" -H "Content-Type: application/json" "$@"
      }

      # ACL: Admin role, plus View for each listed login.
      # permission codes: 1=View, 2=Edit, 4=Admin.
      ITEMS='[{"role":"Admin","permission":4}]'
      for LOGIN in $VIEWERS; do
        # A user first exists when they sign in (auth.proxy auto_sign_up).
        # Create the account now so the ACL can name it; the proxy signs
        # them into it later, matching on login. Its password is never used.
        USER_ID=$(gf "http://localhost:3000/api/users/lookup?loginOrEmail=$LOGIN" </dev/null | jq -r '.id // ""' || true)
        if [ -z "$USER_ID" ]; then
          USER_ID=$(jq -n --arg l "$LOGIN" --arg p "$(head -c 32 /dev/urandom | base64)" \
              '{login:$l, email:$l, name:$l, password:$p}' \
            | gf -X POST --data-binary @- "http://localhost:3000/api/admin/users" | jq -r '.id')
          echo "created Grafana user '$LOGIN' (id=$USER_ID)"
        fi
        ITEMS=$(echo "$ITEMS" | jq -c --argjson id "$USER_ID" '. + [{"userId":$id,"permission":1}]')
      done

      # Retried: the three folders run in parallel, and on an empty database
      # the first permission calls race to create the same managed role. On the
      # 2026-12-26 switch one lost with a 500 (pq 23505 on
      # UQE_role_org_id_name), which left that folder open to every Viewer
      # until a re-apply. A retry finds the role made by the winner.
      BODY=$(jq -n -c --argjson items "$ITEMS" '{items:$items}')
      for i in $(seq 1 12); do
        if OUT=$(echo "$BODY" | kubectl $KUBECONFIG_FLAG exec -i -n monitoring "$POD" -c grafana -- \
            curl -s -w '\n%%{http_code}' -u "admin:$ADMIN_PW" -H "Content-Type: application/json" \
            -X POST --data-binary @- "http://localhost:3000/api/folders/$FOLDER_UID/permissions") \
          && [ "$(echo "$OUT" | tail -n1)" = "200" ]; then
          echo "set ACL on folder '$FOLDER' (uid=$FOLDER_UID): admins + [$VIEWERS]"
          exit 0
        fi
        echo "attempt $i: folder permissions call failed: $OUT"
        sleep 5
      done
      echo "ERROR: could not set the ACL on folder '$FOLDER' (uid=$FOLDER_UID)"
      exit 1
    EOT
  }

  depends_on = [
    helm_release.grafana,
    kubernetes_config_map.grafana_dashboards,
  ]
}

# Org Admin for the logins in local.grafana_org_admins. auth.proxy signs every
# new login up as Viewer and never changes the role of an existing one, so the
# role is set here. Re-runs when the list or Grafana's database changes.
resource "null_resource" "grafana_org_admins" {
  for_each = toset(local.grafana_org_admins)

  triggers = {
    login    = each.key
    database = local.grafana_database
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      LOGIN='${each.key}'
      KUBECONFIG_FLAG='--kubeconfig ${var.kube_config_path}'
      # Helm returns before the new pod is up (1 replica with maxUnavailable 1
      # counts as ready at 0), and the old pod may still answer while it
      # terminates. After a database switch that old pod still talks to the
      # old database, so wait for the rollout and use a Ready pod that is not
      # terminating.
      kubectl $KUBECONFIG_FLAG rollout status deployment/grafana -n monitoring --timeout=600s
      POD=$(kubectl $KUBECONFIG_FLAG get pod -n monitoring -l app.kubernetes.io/name=grafana -o json \
        | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)
                  | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
                 | sort_by(.metadata.creationTimestamp) | last | .metadata.name // ""')
      if [ -z "$POD" ]; then
        echo "ERROR: no Ready grafana pod"
        exit 1
      fi
      ADMIN_PW=$(kubectl $KUBECONFIG_FLAG get secret -n monitoring grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)

      gf() {
        kubectl $KUBECONFIG_FLAG exec -i -n monitoring "$POD" -c grafana -- \
          curl -sf -u "admin:$ADMIN_PW" -H "Content-Type: application/json" "$@"
      }

      # Same as the folder ACL step: create the account if the person has not
      # signed in yet; auth.proxy later signs them into it by login.
      USER_ID=$(gf "http://localhost:3000/api/users/lookup?loginOrEmail=$LOGIN" </dev/null | jq -r '.id // ""' || true)
      if [ -z "$USER_ID" ]; then
        USER_ID=$(jq -n --arg l "$LOGIN" --arg p "$(head -c 32 /dev/urandom | base64)" \
            '{login:$l, email:$l, name:$l, password:$p}' \
          | gf -X POST --data-binary @- "http://localhost:3000/api/admin/users" | jq -r '.id')
        echo "created Grafana user '$LOGIN' (id=$USER_ID)"
      fi

      echo '{"role":"Admin"}' | gf -X PATCH --data-binary @- "http://localhost:3000/api/org/users/$USER_ID" >/dev/null
      echo "set org role Admin for '$LOGIN' (id=$USER_ID)"
    EOT
  }

  depends_on = [helm_release.grafana]
}

resource "helm_release" "grafana" {
  namespace        = kubernetes_namespace.monitoring.metadata[0].name
  create_namespace = true
  name             = "grafana"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 600
  max_history      = 10 # see helm_release.prometheus for why history is capped

  # The chart moved to grafana-community; grafana.github.io stops at 10.5.15 (deprecated).
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "grafana"
  version    = "14.9.0"

  values = [
    templatefile("${path.module}/grafana_chart_values.yaml", { postgresql_host = var.postgresql_host }),
    # ADR-0066: the namespace's class, also when Kyverno is down at pod creation.
    yamlencode({ priorityClassName = var.restart_group.class }),
  ]
  depends_on = [
    kubernetes_manifest.grafana_pg_db_creds,
    kubernetes_manifest.external_secret["grafana_admin"],
    kubernetes_manifest.external_secret["grafana_alerting"],
    kubernetes_config_map.grafana_alerting,
    kubernetes_config_map.grafana_prometheus_datasource,
  ]
}
