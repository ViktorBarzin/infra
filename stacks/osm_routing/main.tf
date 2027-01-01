variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }


locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "osm-routing" {
  metadata {
    name = "osm-routing"
    labels = merge({
      "istio-injection" : "disabled"
      tier                               = local.tiers.aux
      "resource-governance/custom-quota" = "true"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_resource_quota_v1" "osm_routing" {
  metadata {
    name      = "tier-quota"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu" = "4"
      # Raised 6Gi -> 12Gi and 16Gi -> 20Gi when OTP came back (2026-11-29).
      # Worst case, both refresh jobs and both rolling restarts at once:
      # requests 2x640Mi + 640Mi surge (osrm) + 2x2560Mi (otp + surge)
      # + 3Gi (otp-refresh) + 2Gi (osrm-refresh) = 11.9Gi; limits
      # 3x1Gi + 2x3Gi + 4Gi + 4Gi = 17Gi.
      "requests.memory" = "12Gi"
      "limits.memory"   = "20Gi"
      pods              = "20"
      # NO "limits.cpu" — deliberately. A quota that includes limits.cpu makes
      # every pod in the namespace REQUIRED to set a CPU limit, but the
      # cluster-wide `strip-cpu-limits` ClusterPolicy removes limits.cpu from
      # every container at admission (CFS throttling hurts bursty workloads).
      # The two contradict, and the result is that NO pod can be created here at
      # all: the API server rejects with "must specify limits.cpu", the
      # job-controller retries forever, and no pod ever exists to show logs.
      # Found 2026-08-04 while reviving OSRM. The generated tier-4-aux template
      # (generate-resourcequota-by-tier) correctly omits it — this stack's
      # hand-written quota had drifted from it.
    }
  }
}

module "nfs_osrm_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "osm-routing-osrm-data-host"
  namespace          = kubernetes_namespace.osm-routing.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/osm-routing/osrm"
  storage_class_name = "nfs-pve"
}

module "nfs_otp_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "osm-routing-otp-data-host"
  namespace          = kubernetes_namespace.osm-routing.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/osm-routing/otp"
  storage_class_name = "nfs-pve"
}

# --- OSRM Foot ---
resource "kubernetes_deployment" "osrm-foot" {
  metadata {
    name      = "osrm-foot"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app  = "osrm-foot"
      tier = local.tiers.aux
    }
  }
  spec {
    # Re-enabled 2026-08-04, once the graphs actually existed — both NFS PVCs
    # were empty, so these pods had nothing to load even before the OOM. Memory
    # raised from 256Mi (the namespace LimitRange default, and the likely cause
    # of the 2026-03-14 OOM) to 1Gi; observed peak during the graph build was
    # ~1.3GB for extract, and serving MLD needs far less.
    replicas = 1
    # Rolling, not Recreate (changed at the v26 cut-over): the new pod must load
    # its graph and pass readiness before the old one goes, so a bad image or a
    # graph that is not built yet costs no routing. NFS volume, no RWO conflict;
    # the surge pod briefly adds one 640Mi request.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "1"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = {
        app = "osrm-foot"
      }
    }
    template {
      metadata {
        labels = {
          app = "osrm-foot"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name    = "osrm-foot"
          image   = local.osrm_image
          command = ["osrm-routed", "--algorithm", "MLD", "${local.osrm_graph_dir}/foot/greater-london-latest.osrm"]
          port {
            name           = "http"
            container_port = 5000
            protocol       = "TCP"
          }
          volume_mount {
            name       = "osrm-data"
            mount_path = "/data"
          }
          # osrm-routed opens the port only after the graph has loaded, so a
          # pod whose graph is missing or from another osrm version never
          # becomes ready and the rolling update keeps the old pod serving.
          readiness_probe {
            tcp_socket {
              port = 5000
            }
            initial_delay_seconds = 5
            period_seconds        = 5
          }
          # requests 1Gi -> 640Mi on 2026-09-04 (bead code-hn6k). Measured
          # peak working set over 30 days is 391Mi, so the old request reserved
          # ~2.6x what this engine has ever used while the cluster could not
          # drain a node. 640Mi is 1.5x that peak.
          #
          # The LIMIT stays at 1Gi, which is a RAISE in effective burst room:
          # request and limit were equal before, so the process could never go
          # above 1Gi and now still cannot, but it is no longer reserving the
          # whole ceiling. Stateless routing server, holds no state, not on a
          # login path.
          resources {
            requests = {
              cpu    = "50m"
              memory = "640Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
        }
        volume {
          name = "osrm-data"
          persistent_volume_claim {
            claim_name = module.nfs_osrm_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      # The image is not ignored: this stack owns it. While it was ignored
      # (Keel era, before 2026-10), Keel rewrote the serving image to
      # v26.5.0-debug-amd64-debian, which cannot read a graph built by the pinned
      # builder — "File is incompatible with this version of OSRM: prepared with
      # OSRM 6.0.0 but this is v26.5.0". Build and serve MUST use one version.
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "osrm-foot" {
  metadata {
    name      = "osrm-foot"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app = "osrm-foot"
    }
  }
  spec {
    selector = {
      app = "osrm-foot"
    }
    port {
      port        = 5000
      target_port = 5000
    }
  }
}

# --- OSRM Bicycle ---
resource "kubernetes_deployment" "osrm-bicycle" {
  metadata {
    name      = "osrm-bicycle"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app  = "osrm-bicycle"
      tier = local.tiers.aux
    }
  }
  spec {
    # Re-enabled 2026-08-04, once the graphs actually existed — both NFS PVCs
    # were empty, so these pods had nothing to load even before the OOM. Memory
    # raised from 256Mi (the namespace LimitRange default, and the likely cause
    # of the 2026-03-14 OOM) to 1Gi; observed peak during the graph build was
    # ~1.3GB for extract, and serving MLD needs far less.
    replicas = 1
    # Rolling, not Recreate (changed at the v26 cut-over): the new pod must load
    # its graph and pass readiness before the old one goes, so a bad image or a
    # graph that is not built yet costs no routing. NFS volume, no RWO conflict;
    # the surge pod briefly adds one 640Mi request.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "1"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = {
        app = "osrm-bicycle"
      }
    }
    template {
      metadata {
        labels = {
          app = "osrm-bicycle"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name    = "osrm-bicycle"
          image   = local.osrm_image
          command = ["osrm-routed", "--algorithm", "MLD", "${local.osrm_graph_dir}/bicycle/greater-london-latest.osrm"]
          port {
            name           = "http"
            container_port = 5000
            protocol       = "TCP"
          }
          volume_mount {
            name       = "osrm-data"
            mount_path = "/data"
          }
          # osrm-routed opens the port only after the graph has loaded, so a
          # pod whose graph is missing or from another osrm version never
          # becomes ready and the rolling update keeps the old pod serving.
          readiness_probe {
            tcp_socket {
              port = 5000
            }
            initial_delay_seconds = 5
            period_seconds        = 5
          }
          # requests 1Gi -> 640Mi on 2026-09-04 (bead code-hn6k). Measured
          # peak working set over 30 days is 401Mi, so the old request reserved
          # ~2.6x what this engine has ever used while the cluster could not
          # drain a node. 640Mi is 1.5x that peak.
          #
          # The LIMIT stays at 1Gi, which is a RAISE in effective burst room:
          # request and limit were equal before, so the process could never go
          # above 1Gi and now still cannot, but it is no longer reserving the
          # whole ceiling. Stateless routing server, holds no state, not on a
          # login path.
          resources {
            requests = {
              cpu    = "50m"
              memory = "640Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
        }
        volume {
          name = "osrm-data"
          persistent_volume_claim {
            claim_name = module.nfs_osrm_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      # The image is not ignored: this stack owns it. While it was ignored
      # (Keel era, before 2026-10), Keel rewrote the serving image to
      # v26.5.0-debug-amd64-debian, which cannot read a graph built by the pinned
      # builder — "File is incompatible with this version of OSRM: prepared with
      # OSRM 6.0.0 but this is v26.5.0". Build and serve MUST use one version.
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "osrm-bicycle" {
  metadata {
    name      = "osrm-bicycle"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app = "osrm-bicycle"
    }
  }
  spec {
    selector = {
      app = "osrm-bicycle"
    }
    port {
      port        = 5000
      target_port = 5000
    }
  }
}

# --- OTP (OpenTripPlanner) ---
# Transit travel times for wrongmove. Scaled back up on 2026-11-29 (bead
# wm-otp-infra): the market-launch plan computes transit times in bulk, which the
# TfL API, one origin and destination per request, cannot do. The graph comes
# from the otp-refresh CronJob below; design in realestate-crawler
# docs/adr/0008-transit-from-self-hosted-otp.md.
resource "kubernetes_deployment" "otp" {
  metadata {
    name      = "otp"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app  = "otp"
      tier = local.tiers.aux
    }
  }
  # The pod is not ready until a graph for its OTP version exists, and that
  # graph is built only after an apply has created otp-refresh. Waiting for the
  # rollout would time the apply out on the first landing and on every image
  # bump; readiness and verify.sh judge health instead.
  wait_for_rollout = false
  spec {
    replicas = 1
    # Rolling, not Recreate: otp-refresh restarts this deployment after every
    # build, and the old pod keeps answering until the new one has loaded the
    # graph (about a minute). NFS volume, no RWO conflict; the surge pod briefly
    # adds a second 2560Mi request, which the quota above allows for.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_surge       = "1"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = {
        app = "otp"
      }
    }
    template {
      metadata {
        labels = {
          app = "otp"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "otp"
          image = local.otp_image
          # The image's entrypoint always reads /var/opentripplanner. Wait for a
          # graph instead of crash-looping when there is none yet (a fresh
          # volume, or an image bump before otp-refresh has built for it).
          command = ["/bin/sh", "-c", <<-EOT
            until [ -s /var/opentripplanner/graph.obj ]; do
              echo "no graph.obj for OTP ${local.otp_version} yet; run otp-refresh"
              sleep 30
            done
            exec /docker-entrypoint.sh --load --serve
          EOT
          ]
          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }
          volume_mount {
            name       = "otp-data"
            mount_path = "/var/opentripplanner"
            sub_path   = local.otp_version
          }
          env {
            name = "JAVA_TOOL_OPTIONS"
            # Measured on the devvm with the weekday London graph: -Xmx2g peaks
            # at 2.47 GiB RSS and answered 40 of 40 plans at 8 concurrent, p50
            # 1.8 s. -Xmx1500m inside 2Gi failed 8 of 40. The old -Xmx3g in a
            # 2Gi limit could only end in an OOM kill.
            value = "-Xmx2g"
          }
          # OTP opens its HTTP port only after the graph has loaded, so /otp/
          # answers 200 exactly when the pod can plan.
          readiness_probe {
            http_get {
              path = "/otp/"
              port = 8080
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 5
          }
          resources {
            requests = {
              cpu    = "300m"
              memory = "2560Mi"
            }
            limits = {
              memory = "3Gi"
            }
          }
        }
        volume {
          name = "otp-data"
          persistent_volume_claim {
            claim_name = module.nfs_otp_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      # The image is not ignored: this stack owns it, and otp-refresh builds
      # with the same local.otp_image. A graph from one OTP version does not
      # load in another (2.10.0 refuses a 2.6.0 graph: serialization version).
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      # Set by `kubectl rollout restart` in otp-refresh after each build.
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
    ]
  }
}

resource "kubernetes_service" "otp" {
  metadata {
    name      = "otp"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels = {
      app = "otp"
    }
  }
  spec {
    selector = {
      app = "otp"
    }
    port {
      port        = 8080
      target_port = 8080
    }
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z

# =============================================================================
# OSRM graph build + monthly refresh (added 2026-08-04)
# =============================================================================
# Both NFS PVCs were EMPTY (4.0K, untouched since 2026-04-12), so osrm-routed had
# no graph to load — the serving pods could not have worked even at replicas>0.
# These build the Greater London graphs the deployments load, into
# local.osrm_build_graph_dir (/data/<osrm version>/<profile>). Graphs of earlier
# versions stay next to it: v26.4.0 in /data/v26.4.0 (served until 2026-10-15)
# and v6.0.0 in /data/foot and /data/bicycle. Nothing reads them now.
#
# Staging + swap: each profile builds into <profile>.new and is moved into place
# only once complete, so a refresh never corrupts a graph being served. The
# replaced graph moves to <profile>.old.<epoch>; deleting it is best effort,
# since a serving pod on the same node keeps a file of it open over NFS. The build
# is the memory-expensive phase and gets generous limits here; the serving pods
# stay small (see their own resources blocks).
#
# Design: realestate-crawler/docs/plans/2026-08-04-routing-backends-design.md
locals {
  # Build and serve normally use one image. osrm-routed refuses a graph prepared
  # by a different major.minor (util::FingerPrint::IsDataCompatible), so graphs
  # live in a directory named after the osrm version that built them. A version
  # bump therefore points the serving pods at a directory that is empty until
  # osrm-refresh has run with the new image: build first (move only
  # osrm_build_image, run the CronJob once), then move osrm_image to match. The
  # rolling update with a readiness probe keeps the old pod serving if a new one
  # cannot load its graph.
  #
  # From v26.6.5 osrm publishes Debian images with a suffix (-debian); the graph
  # directory is named after the bare version (v26.10.0), not the full tag.
  # v26.10.0 since 2026-10-15; the v26.4.0 graph stays in /data/v26.4.0 so
  # pointing osrm_image back at v26.4.0 restores the previous setup.
  osrm_image           = "ghcr.io/project-osrm/osrm-backend:v26.10.0-debian"
  osrm_build_image     = local.osrm_image
  osrm_graph_dir       = "/data/${regex("v[0-9]+\\.[0-9]+\\.[0-9]+", element(split(":", local.osrm_image), 1))}"
  osrm_build_graph_dir = "/data/${regex("v[0-9]+\\.[0-9]+\\.[0-9]+", element(split(":", local.osrm_build_image), 1))}"

  # Download step, in its own init container: the Debian osrm images ship
  # neither wget nor curl. curl follows Geofabrik's 307 from the -latest URL to
  # the dated file.
  osrm_download_image  = "docker.io/curlimages/curl:8.24.0"
  osrm_download_script = <<-EOT
    set -eu
    cd /data
    echo "downloading Greater London extract"
    rm -f greater-london-latest.osm.pbf.tmp
    # Retry with a wait. The 2026-10-01 run failed all three pod attempts within
    # 83 s on "wget: too many redirections" from Geofabrik (the -latest URL is a
    # 307 to a dated file); the same request worked on 2026-10-12, so this was
    # transient upstream, and the Job's own retries came too fast to outlast it.
    n=1
    until curl -fsSL --max-time 1800 -o greater-london-latest.osm.pbf.tmp \
      https://download.geofabrik.de/europe/united-kingdom/england/greater-london-latest.osm.pbf; do
      if [ "$n" -ge 6 ]; then echo "download failed $n times, giving up"; exit 1; fi
      echo "download attempt $n failed, retrying in 10 minutes"
      n=$((n + 1))
      rm -f greater-london-latest.osm.pbf.tmp
      sleep 600
    done
    mv greater-london-latest.osm.pbf.tmp greater-london-latest.osm.pbf
    ls -la greater-london-latest.osm.pbf
  EOT

  # Shared by every graph build (the monthly CronJob and on-demand Jobs made
  # from it). GRAPH_DIR comes from the container env (local.osrm_build_graph_dir).
  osrm_build_script = <<-EOT
    set -eu
    cd /data
    test -s greater-london-latest.osm.pbf
    mkdir -p "$GRAPH_DIR"
    for profile in foot bicycle; do
      out="$GRAPH_DIR/$profile"
      echo "=== building $profile into $out ==="
      rm -rf "$out.new"
      mkdir -p "$out.new"
      cp greater-london-latest.osm.pbf "$out.new/"
      osrm-extract -p "/opt/$profile.lua" "$out.new/greater-london-latest.osm.pbf"
      osrm-partition "$out.new/greater-london-latest.osrm"
      osrm-customize "$out.new/greater-london-latest.osrm"
      rm -f "$out.new/greater-london-latest.osm.pbf"
      # The swapped-out graph goes to a fresh $out.old.<epoch> and its removal
      # is best effort. osrm-routed keeps one graph file open for as long as it
      # runs, so when this pod shares a node with the serving pod the NFS
      # client turns the unlink into a .nfsXXXX silly-rename that rm cannot
      # remove ("Device or resource busy") until osrm-routed restarts. Under
      # set -e that one rm failed the whole Job after a good build (2027-01-01,
      # both on k8s-node4; 2026-12-01 passed on separate nodes). Leftover
      # .old.* dirs from earlier runs are retried here each month.
      for d in "$out".old*; do
        if [ -e "$d" ]; then rm -rf "$d" || echo "leaving $d (held open)"; fi
      done
      if [ -d "$out" ]; then mv "$out" "$out.old.$(date +%s)"; fi
      mv "$out.new" "$out"
      for d in "$out".old*; do
        if [ -e "$d" ]; then rm -rf "$d" || echo "leaving $d (held open; retried next run)"; fi
      done
      echo "built $profile"
    done
    ls -la "$GRAPH_DIR/foot" "$GRAPH_DIR/bicycle"
  EOT
}

# The ONLY graph-build definition. A one-off Job resource lived here too, but it
# duplicated this script and a Job's spec is immutable once created — a bad first
# attempt could not be corrected by Terraform, it just sat there Failed.
#
# To build or rebuild on demand, instantiate this CronJob:
#   kubectl -n osm-routing create job osrm-bootstrap --from=cronjob/osrm-refresh
#   kubectl -n osm-routing logs -f -l job-name=osrm-bootstrap
#
# Monthly rebuild so the graphs cannot rot the way they just did. OSM geometry
# changes slowly and walking and cycling have no timetables to chase, so monthly
# is ample. Transit timetables do change weekly; otp-refresh below handles them.
# NOTE: osrm-routed loads its graph at startup, so a refreshed graph is only
# picked up when the serving pods restart.
resource "kubernetes_cron_job_v1" "osrm_refresh" {
  metadata {
    name      = "osrm-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels    = { app = "osrm-refresh" }
  }
  spec {
    schedule                      = "0 4 1 * *" # 04:00 UTC on the 1st
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 2
    job_template {
      metadata { labels = { app = "osrm-refresh" } }
      spec {
        backoff_limit = 2
        template {
          metadata { labels = { app = "osrm-refresh" } }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            init_container {
              name    = "download"
              image   = local.osrm_download_image
              command = ["/bin/sh", "-c"]
              args    = [local.osrm_download_script]
              # The curl image runs as uid 100; the NFS directory belongs to
              # root, as the osrm image that downloaded before always ran.
              security_context {
                run_as_user = 0
              }
              volume_mount {
                name       = "osrm-data"
                mount_path = "/data"
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            container {
              name    = "build"
              image   = local.osrm_build_image
              command = ["/bin/sh", "-c"]
              args    = [local.osrm_build_script]
              env {
                name  = "GRAPH_DIR"
                value = local.osrm_build_graph_dir
              }
              volume_mount {
                name       = "osrm-data"
                mount_path = "/data"
              }
              resources {
                requests = {
                  cpu    = "500m"
                  memory = "2Gi"
                }
                limits = {
                  # No cpu limit: strip-cpu-limits removes it cluster-wide anyway.
                  # 4Gi is the per-container ceiling from the tier-defaults LimitRange.
                  memory = "4Gi"
                }
              }
            }
            volume {
              name = "osrm-data"
              persistent_volume_claim {
                claim_name = module.nfs_osrm_data_host.claim_name
              }
            }
          }
        }
      }
    }
  }
}

# =============================================================================
# OTP graph build + weekly refresh (added 2026-11-29, bead wm-otp-infra)
# =============================================================================
# Builds the London transit graph the otp deployment serves, then restarts that
# deployment so it loads the new graph. Measured first on the devvm:
# realestate-crawler docs/research/2026-11-29-otp-london-graph.md.
#
# Inputs, all without an account:
# - BODS London GTFS (DfT, Open Government Licence v3): buses, all 11 tube
#   lines, DLR, Tramlink, cable car, river boats. Overground, Elizabeth line and
#   National Rail are not in it (they need a National Rail Data Portal
#   registration; tracked as bead wm-ffau).
# - Geofabrik Greater London extract (ODbL), for the walk legs.
# - TfL station topology (Open Government Licence), for the transfers between
#   platforms on one level that BODS does not describe: cross-platform
#   interchanges between lines, and the 2 directions or branches of one line
#   (files/gtfs_interchanges.py).
#
# The full feed (19M stop times) does not build in 5 GiB of heap, and the
# tier-defaults LimitRange caps a container at 4Gi. files/gtfs_weekday_filter.py
# keeps the trips whose service runs on the coming Tuesday (4.4M stop times),
# which builds in 3.29 GiB peak RSS with -Xmx2800m. The graph answers for every
# day those services run, so ordinary weekdays until the timetables change.
# Weekend only trips are left out. A Tuesday in a holiday week gives that week's
# reduced service until the next run.
#
# Weekly because timetables change and transitServiceEnd (P4W) stops a graph
# answering four weeks after its build: if this job fails four weeks running,
# OTP returns walk-only plans.
#
# NFS layout (192.168.1.127:/srv/nfs/osm-routing/otp):
#   inputs/         the two downloads
#   build/          scratch for one build, recreated by the next run
#   <otp version>/  the graph the deployment serves (graph.obj)
#
# To build on demand (first landing, or after an image bump):
#   kubectl -n osm-routing create job otp-bootstrap --from=cronjob/otp-refresh
#   kubectl -n osm-routing logs -f -l job-name=otp-bootstrap --all-containers
locals {
  # One image for build and serve: a graph from one OTP version does not load
  # in another. Graphs live in a directory named after the version, so a bump
  # points the deployment at an empty directory. Its pod then waits (not ready)
  # while the old pod keeps serving, until otp-refresh has built for the new
  # version. Bump recipe: change otp_image, apply, run otp-refresh once.
  otp_image   = "opentripplanner/opentripplanner:2.10.0"
  otp_version = regex(":([0-9]+\\.[0-9]+\\.[0-9]+)(@|$)", local.otp_image)[0]

  # Pinned by digest like the kubectl image, so a rebuilt tag cannot change
  # what the filter does between weekly runs without a commit here.
  otp_filter_image  = "docker.io/library/python:3.15-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b"
  otp_restart_image = "bitnami/kubectl:latest@sha256:dcd171e373cc4d94003388f7f63aa95a67ec17aef68cdb65f122ee324d72da3f"

  otp_download_script = <<-EOT
    set -eu
    mkdir -p /data/inputs
    cd /data/inputs
    # Retry only a network error or a 5xx, 10 minutes apart, up to the third
    # argument's attempts (default 6). A 401, 403 or 429 stops the job at
    # once, and so does any other status that is not a success. Geofabrik
    # blocks addresses that download repeatedly, so a refusal must not be
    # retried. The Job itself does not retry (backoff_limit = 0). End each
    # failure with an explicit exit: the TfL download below runs fetch as the
    # condition of an if, where the shell ignores set -e.
    fetch() {
      url=$1
      file=$2
      attempts=$${3:-6}
      n=1
      while :; do
        rm -f "$file.tmp"
        rc=0
        code=$(curl -sSL --max-time 1800 -o "$file.tmp" -w '%%{http_code}' "$url") || rc=$?
        case "$code" in
          2??)
            if [ "$rc" -eq 0 ]; then mv "$file.tmp" "$file"; return 0; fi
            reason="transfer failed after HTTP $code (curl exit $rc)"
            ;;
          401 | 403 | 429)
            rm -f "$file.tmp"
            echo "$url refused the download with HTTP $code; stopping without a retry"
            exit 1
            ;;
          5??) reason="HTTP $code" ;;
          000) reason="network error (curl exit $rc)" ;;
          *)
            rm -f "$file.tmp"
            echo "$url returned HTTP $code; stopping without a retry"
            exit 1
            ;;
        esac
        rm -f "$file.tmp"
        if [ "$n" -ge "$attempts" ]; then echo "download of $url failed $n times, last: $reason; giving up"; exit 1; fi
        echo "download attempt $n of $url failed: $reason; retrying in 10 minutes"
        n=$((n + 1))
        sleep 600
      done
    }
    fetch https://data.bus-data.dft.gov.uk/timetable/download/gtfs-file/london/ bods-london-gtfs.zip
    fetch https://download.geofabrik.de/europe/united-kingdom/england/greater-london-latest.osm.pbf greater-london-latest.osm.pbf
    # TfL's station topology, 190 KB: which platforms of a station are on one
    # level (files/gtfs_interchanges.py). It changes a few times a year,
    # so a failed download keeps last week's copy. It gets 2 attempts, so a
    # TfL outage holds the build back 10 minutes at most. fetch runs in a
    # subshell so its exit ends only this download. With no earlier copy the
    # filter step fails and the served graph stays as it is.
    if ! (fetch https://api.tfl.gov.uk/stationdata/tfl-stationdata-detailed.zip tfl-stationdata.zip 2); then
      if [ -f tfl-stationdata.zip ]; then
        echo "TfL station data download failed; building with the copy from an earlier run"
      else
        echo "TfL station data download failed and no earlier copy exists; the filter step will fail and the served graph stays"
      fi
    fi
    ls -la
  EOT

  # OTP finds its inputs by name in the build directory: a .zip with "gtfs" in
  # its name, a .osm.pbf, and build-config.json. The weekday feed's name has no
  # "gtfs" and it is removed once the interchanges are added, so OTP reads one
  # feed.
  otp_filter_script = <<-EOT
    set -eu
    rm -rf /data/build
    mkdir -p /data/build
    python3 /scripts/gtfs_weekday_filter.py /data/inputs/bods-london-gtfs.zip /data/build/weekday.zip --weekday tuesday
    python3 /scripts/gtfs_interchanges.py /data/build/weekday.zip /data/inputs/tfl-stationdata.zip /data/build/london-gtfs.zip
    rm /data/build/weekday.zip
    cp /data/inputs/greater-london-latest.osm.pbf /data/build/
    cp /scripts/build-config.json /scripts/otp-config.json /data/build/
    ls -la /data/build
  EOT

  # build/ is mounted at /var/opentripplanner, where the image's entrypoint
  # reads and writes. The graph is copied to graph.obj.new beside the served
  # one and renamed over it, so the deployment never sees a half-written file.
  # otp-config.json goes beside it: the serving pod reads it at start, and the
  # restart below starts it after both are in place.
  otp_build_script = <<-EOT
    set -eu
    /docker-entrypoint.sh --build --save
    test -s /var/opentripplanner/graph.obj
    mkdir -p "/data/${local.otp_version}"
    cp /var/opentripplanner/otp-config.json "/data/${local.otp_version}/otp-config.json"
    cp /var/opentripplanner/graph.obj "/data/${local.otp_version}/graph.obj.new"
    mv "/data/${local.otp_version}/graph.obj.new" "/data/${local.otp_version}/graph.obj"
    ls -la "/data/${local.otp_version}"
  EOT

  otp_build_config = jsonencode({
    osmDefaults         = { osmTagMapping = "uk" }
    transitServiceStart = "-P1W"
    transitServiceEnd   = "P4W"
  })

  # The same-level transfers that files/gtfs_interchanges.py adds carry a
  # minimum transfer time, which OTP by default reads as a lower bound on its
  # OSM walk between the platforms. This makes it the transfer's time instead,
  # so a change across the platform takes OTP's 2 min transferSlack. No other
  # transfer in the feed has a minimum time.
  otp_config = jsonencode({
    otpFeatures = { MinimumTransferTimeIsDefinitive = true }
  })
}

resource "kubernetes_config_map" "otp_refresh" {
  metadata {
    name      = "otp-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
  data = {
    # Logic and tests: files/gtfs_weekday_filter{,_test}.py and
    # files/gtfs_interchanges{,_test}.py.
    "gtfs_weekday_filter.py" = file("${path.module}/files/gtfs_weekday_filter.py")
    "gtfs_interchanges.py"   = file("${path.module}/files/gtfs_interchanges.py")
    "build-config.json"      = local.otp_build_config
    "otp-config.json"        = local.otp_config
  }
}

# otp-refresh may restart the otp deployment and read its rollout, nothing else.
resource "kubernetes_service_account" "otp_refresh" {
  metadata {
    name      = "otp-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
}

resource "kubernetes_role" "otp_refresh" {
  metadata {
    name      = "otp-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = [kubernetes_deployment.otp.metadata[0].name]
    verbs          = ["patch"]
  }
  # `kubectl rollout status` lists and watches; resource_names cannot narrow a
  # plain list, and this namespace holds only the three routing deployments.
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "replicasets"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "otp_refresh" {
  metadata {
    name      = "otp-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.otp_refresh.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.otp_refresh.metadata[0].name
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "otp_refresh" {
  metadata {
    name      = "otp-refresh"
    namespace = kubernetes_namespace.osm-routing.metadata[0].name
    labels    = { app = "otp-refresh" }
  }
  spec {
    # 03:00 UTC on Sundays: the filter then picks the Tuesday two days later.
    # Away from osrm-refresh (04:00 on the 1st) except when the 1st is a Sunday,
    # and the quota allows for both at once.
    schedule                      = "0 3 * * 0"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 2
    job_template {
      metadata { labels = { app = "otp-refresh" } }
      spec {
        # No Job-level retry. A rerun starts again from the download, so a
        # failed restart would fetch both inputs from BODS and Geofabrik again
        # and rebuild a graph that is already in place. The download step
        # retries transient failures itself; the next weekly run covers the rest.
        backoff_limit = 0
        template {
          metadata { labels = { app = "otp-refresh" } }
          spec {
            priority_class_name  = local.rg.class
            restart_policy       = "Never"
            service_account_name = kubernetes_service_account.otp_refresh.metadata[0].name
            # Only the restart container talks to the API. The init containers
            # fetch and parse data from the internet, so they get no token;
            # restart mounts one from the sa-token volume below.
            automount_service_account_token = false
            init_container {
              name    = "download"
              image   = local.osrm_download_image
              command = ["/bin/sh", "-c"]
              args    = [local.otp_download_script]
              # The curl image runs as uid 100; the NFS directory belongs to root.
              security_context {
                run_as_user = 0
              }
              volume_mount {
                name       = "otp-data"
                mount_path = "/data"
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
            init_container {
              name    = "filter"
              image   = local.otp_filter_image
              command = ["/bin/sh", "-c"]
              args    = [local.otp_filter_script]
              volume_mount {
                name       = "otp-data"
                mount_path = "/data"
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              # Streams stop_times; 34 MB RSS on the devvm, 80 s. Adding the
              # interchanges copies the feed again: 24 MB RSS, 18 s.
              resources {
                requests = {
                  cpu    = "200m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "512Mi"
                }
              }
            }
            init_container {
              name    = "build"
              image   = local.otp_image
              command = ["/bin/sh", "-c"]
              args    = [local.otp_build_script]
              env {
                name  = "JAVA_TOOL_OPTIONS"
                value = "-Xmx2800m"
              }
              volume_mount {
                name       = "otp-data"
                mount_path = "/var/opentripplanner"
                sub_path   = "build"
              }
              volume_mount {
                name       = "otp-data"
                mount_path = "/data"
              }
              # Measured on the devvm under a 4g docker cap: -Xmx3g peaked at
              # 3.62 GiB RSS, 380 MiB under the limit. -Xmx2800m peaks at 3.29
              # GiB with the live heap at most 2.1 GiB after GC (one full GC,
              # 6m33s), so heap and container each keep about 700 MiB spare.
              # 4Gi is the per-container ceiling from the tier-defaults
              # LimitRange. No cpu limit: strip-cpu-limits removes it anyway.
              resources {
                requests = {
                  cpu    = "1"
                  memory = "3Gi"
                }
                limits = {
                  memory = "4Gi"
                }
              }
            }
            # OTP loads its graph at startup. The rolling update keeps the old
            # pod serving until the new one has loaded the new graph.
            container {
              name    = "restart"
              image   = local.otp_restart_image
              command = ["/bin/sh", "-c"]
              args = [<<-EOT
                set -eu
                kubectl -n osm-routing rollout restart deployment/otp
                kubectl -n osm-routing rollout status deployment/otp --timeout=15m
              EOT
              ]
              volume_mount {
                name       = "sa-token"
                mount_path = "/var/run/secrets/kubernetes.io/serviceaccount"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "otp-data"
              persistent_volume_claim {
                claim_name = module.nfs_otp_data_host.claim_name
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.otp_refresh.metadata[0].name
              }
            }
            # The same three files the automatic mount provides, which is what
            # kubectl's in-cluster config reads.
            volume {
              name = "sa-token"
              projected {
                sources {
                  service_account_token {
                    path               = "token"
                    expiration_seconds = 3600
                  }
                }
                sources {
                  config_map {
                    name = "kube-root-ca.crt"
                    items {
                      key  = "ca.crt"
                      path = "ca.crt"
                    }
                  }
                }
                sources {
                  downward_api {
                    items {
                      path = "namespace"
                      field_ref {
                        field_path = "metadata.namespace"
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
