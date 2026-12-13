# wrongmove-embed: SigLIP2 image and text embeddings for the worker, on CPU
# (bead wm-44cn). The owner chose this route on 2026-12-06 (realestate-crawler
# docs/research/2026-12-06-room-sizes-and-photo-style.md, section 3): the
# images stage embeds each listing photo it already holds in memory, and an
# interior style filter reads the vectors. It is a copy of immich's
# machine-learning service, so the shared T4 takes no load and immich's own
# copy (stacks/immich) is not touched.
#
# The API is immich's (immich_ml/main.py at v3.4.2). POST /predict takes a
# multipart form: `entries` is JSON that names the model, and either `image`
# (the file) or `text` (a form field) is the input.
#   entries={"clip":{"visual":{"modelName":"ViT-B-16-SigLIP2__webli"}}}  + image=@photo.jpg
#   entries={"clip":{"textual":{"modelName":"ViT-B-16-SigLIP2__webli"}}} + text=a modern kitchen
# The answer is {"clip": "[0.0123, ...]"}: the 768 numbers as a JSON string,
# plus imageHeight and imageWidth for an image. It stores nothing. GET /ping
# answers "pong". The worker reads the address from EMBED_URL.
#
# Sizing, measured on the devvm on 2026-12-07 with onnxruntime on immich's
# ONNX files for this model (main revision: visual 372 MB, textual 1,129 MB)
# and immich's CPU thread settings (inter-op 1, intra-op 2 for an image, 4
# for text), at a load average of 34 on 32 cores: an image took 1.33 CPU
# seconds (median of 12 listing photos, max 1.49; 0.69 s wall), a phrase 1.03
# CPU seconds. The process held 1.85 GB with both encoders loaded and peaked
# at 2.28 GB while loading them. 2,500 new listings a day with 6 photos each
# is 15,000 images, about 5.5 CPU hours a day.

locals {
  wrongmove_embed_labels = { app = "wrongmove-embed" }
  wrongmove_embed_model  = "ViT-B-16-SigLIP2__webli"
  wrongmove_embed_port   = 3003
  wrongmove_embed_url    = "http://wrongmove-embed.${module.wrongmove.namespace}.svc.cluster.local:${local.wrongmove_embed_port}"

  # Held by hand on purpose, and kept out of Renovate (an interpolated image
  # does not match its image pattern). Wrongmove stores the vectors and trains
  # a classifier on them, and a new immich release can move them: v3.3.0's
  # code moved CLIP image embeddings against v3.2.4 to a cosine of 0.983.
  # Move this only together with a fresh embedding of the stored photos.
  # v3.4.2 is the release immich runs (stacks/immich var.immich_version).
  wrongmove_embed_version = "v3.4.2"
}

resource "kubernetes_deployment_v1" "wrongmove_embed" {
  metadata {
    name      = "wrongmove-embed"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_embed_labels
  }

  spec {
    replicas = 1
    selector {
      match_labels = local.wrongmove_embed_labels
    }
    # A second copy during a rollout would hold its memory request twice
    # and its 8Gi cache twice; the worker can wait a few minutes.
    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = local.wrongmove_embed_labels
      }
      spec {
        # The worker's class, not the namespace's tier-4-aux (200000): on
        # 2026-12-09 the descheduler's LowNodeUtilization, which evicts the
        # lowest priority pods of a node first, evicted this pod
        # (realestate-crawler beads wm-1qhv, wm-oun0). Set here, so
        # Kyverno's inject-priority-class-from-tier leaves it.
        priority_class_name = kubernetes_priority_class_v1.wrongmove_worker.metadata[0].name
        # immich's image runs without root when /cache is writable (its
        # Dockerfile puts HF_HOME under /cache for this).
        security_context {
          run_as_non_root = true
          run_as_user     = 1000
          run_as_group    = 1000
          fs_group        = 1000
        }

        container {
          name = "embed"
          # The CPU image: no -cuda suffix and no GPU request.
          image = "ghcr.io/immich-app/immich-machine-learning:${local.wrongmove_embed_version}"

          port {
            name           = "http"
            container_port = local.wrongmove_embed_port
          }

          dynamic "env" {
            for_each = [
              # Both encoders load at start and never unload: the pod exists
              # only for them, and a cold load takes seconds per request.
              { name = "MACHINE_LEARNING_PRELOAD__CLIP__VISUAL", value = local.wrongmove_embed_model },
              { name = "MACHINE_LEARNING_PRELOAD__CLIP__TEXTUAL", value = local.wrongmove_embed_model },
              { name = "MACHINE_LEARNING_MODEL_TTL", value = "0" },
              # At most 2 requests run at once, each on 2 threads (4 for
              # text), so a burst from the worker takes about 4 cores at most.
              # The default is one request thread per node core.
              { name = "MACHINE_LEARNING_REQUEST_THREADS", value = "2" },
              # The first start downloads 1.5 GB from Hugging Face before the
              # worker process answers; gunicorn's default of 300 s would
              # kill a slow download.
              { name = "MACHINE_LEARNING_WORKER_TIMEOUT", value = "900" },
              # The image keeps its models and Hugging Face files under /cache
              # already; matplotlib needs a writable home without root.
              { name = "MPLCONFIGDIR", value = "/cache/matplotlib-config" },
            ]
            content {
              name  = env.value.name
              value = env.value.value
            }
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }

          # Memory from the measured 1.85 GB held and 2.28 GB peak, with room
          # for immich's Python process; 4Gi is the most the tier LimitRange
          # allows a container. CPU
          # covers the nightly images stage after the sweeps; Kyverno strips
          # CPU limits, and REQUEST_THREADS bounds the burst instead.
          resources {
            requests = { cpu = "1", memory = "2Gi" }
            limits   = { memory = "4Gi" }
          }

          # Preloading (and the first start's download) runs before the
          # server answers, so /ping fails until both encoders are in memory.
          startup_probe {
            http_get {
              path = "/ping"
              port = local.wrongmove_embed_port
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 90
          }
          readiness_probe {
            http_get {
              path = "/ping"
              port = local.wrongmove_embed_port
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
          liveness_probe {
            http_get {
              path = "/ping"
              port = local.wrongmove_embed_port
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 5
          }
        }

        # The models come from Hugging Face on each start (immich-app's
        # repository, 1.5 GB). A pod restarts rarely, and a node volume would
        # pin it to one node. Before it answers, immich also writes each
        # encoder's ONNX Runtime optimised copy beside it (cpu/x86_64/batch1/):
        # 1.47 GB for the textual and about 1 GB for the visual. With 3Gi the
        # kubelet evicted the first pods at 3.8 GB on 2026-12-07.
        volume {
          name = "cache"
          empty_dir {
            size_limit = "8Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],             # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [kubernetes_resource_quota_v1.wrongmove]
}

resource "kubernetes_service_v1" "wrongmove_embed" {
  metadata {
    name      = "wrongmove-embed"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_embed_labels
  }
  spec {
    type     = "ClusterIP"
    selector = local.wrongmove_embed_labels
    port {
      name        = "http"
      port        = local.wrongmove_embed_port
      target_port = local.wrongmove_embed_port
    }
  }
}

# Only the worker calls it. The kubelet's probes come from the node, which
# Calico always admits.
resource "kubernetes_network_policy_v1" "wrongmove_embed" {
  metadata {
    name      = "wrongmove-embed-ingress"
    namespace = module.wrongmove.namespace
  }
  spec {
    pod_selector {
      match_labels = local.wrongmove_embed_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = local.wrongmove_worker_labels
        }
      }
      ports {
        port     = tostring(local.wrongmove_embed_port)
        protocol = "TCP"
      }
    }
  }
}

# The namespace's own quota, in place of Kyverno's tier-4-aux one (2 CPU,
# 3Gi requested, 16Gi limits, 20 pods), which the module's namespace opts out
# of (resource-governance/custom-quota in wrongmove.tf). Requests before
# wrongmove-embed: 2 app pods and the worker, 150m and 1Gi, and one more app
# pod (50m, 256Mi) during a rollout. wrongmove-embed adds 1 CPU and 2Gi, so
# 3Gi would refuse the rollout's surge pod. 5Gi leaves room for a scrape
# CronJob pod and kept the steady 3Gi at 60%. wrongmove-floorplan-ocr
# (wrongmove-floorplan-ocr.tf) adds 1 CPU and 1229Mi: steady 2150m and
# 4301Mi (84%), and 4621Mi with the surge pod and a scrape CronJob (64Mi).
# The OpenRent CronJob (512Mi) still fits beside the surge pod, at 5069Mi;
# anything larger needs more quota. Limits: wrongmove-floorplan-ocr's 4Gi
# limit (sized to Pillow's decode cap, see its file) put limits.memory at
# about 11.5Gi of 16Gi on 2026-12-13.
resource "kubernetes_resource_quota_v1" "wrongmove" {
  metadata {
    name      = "wrongmove-quota"
    namespace = module.wrongmove.namespace
  }
  spec {
    hard = {
      "requests.cpu"    = "3"
      "requests.memory" = "5Gi"
      "limits.memory"   = "16Gi"
      pods              = "20"
    }
  }
}
