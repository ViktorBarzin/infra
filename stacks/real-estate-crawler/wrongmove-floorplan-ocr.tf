# wrongmove-floorplan-ocr: RapidOCR for floorplan text, on CPU (bead
# wm-gcy5). The owner chose on 2026-12-08 that this free reader replaces
# Haiku for floorplan totals (realestate-crawler bead wm-5l0f,
# docs/research/2026-12-free-floorplan-readers.md). The worker's rapidocr
# stage and its enrich.rapidocr-backfill job send it the floorplans that
# Tesseract read no total on. Without RAPIDOCR_URL the stage skips and the
# job logs "rapidocr backfill is off".
#
# The service is realestate-crawler web/floorplan-ocr (server.py): RapidOCR
# 3.10.1 with the PP-OCRv6 small models in onnxruntime, which ship in the
# image, so it downloads nothing at start.
#   POST /read     the image bytes as the body; 200 {"width", "height",
#                  "cpuSeconds", "lines": [{"text", "score", "box"}]}
#   GET  /healthz  200 once the models are loaded
# It reads one plan at a time on one onnxruntime thread (OCR_THREADS 1, as
# measured), and the worker sends one plan at a time
# (RAPIDOCR_CONCURRENCY in rapidocr.server.ts).
#
# Sizing, from the research run of 2026-12-08 on 800 plans: 4.5 CPU seconds
# a plan at the median and about 1 GB peak for the process. The backfill of
# about 9,000 plans is about 11 CPU hours on the one core.

locals {
  wrongmove_floorplan_ocr_labels = { app = "wrongmove-floorplan-ocr" }
  wrongmove_floorplan_ocr_port   = 8080
  wrongmove_floorplan_ocr_url    = "http://wrongmove-floorplan-ocr.${module.wrongmove.namespace}.svc.cluster.local:${local.wrongmove_floorplan_ocr_port}"
}

variable "wrongmove_floorplan_ocr_image_tag" {
  type        = string
  default     = "latest"
  description = "Tag of ghcr.io/immovika/wrongmove-floorplan-ocr at creation only. realestate-crawler build-floorplan-ocr.yml pushes :<8-char sha> and :latest, and its deploy step (.woodpecker/deploy-web.sh, COMPONENT=floorplan-ocr) moves the Deployment to the new sha; Terraform ignores the image after creation (CI_SETS_IMAGE)."
}

resource "kubernetes_deployment_v1" "wrongmove_floorplan_ocr" {
  # The first apply may run before the first image build pushes the image;
  # waiting would taint the resource. The pod pulls it once it exists.
  wait_for_rollout = false

  metadata {
    name      = "wrongmove-floorplan-ocr"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_floorplan_ocr_labels
  }

  spec {
    replicas = 1
    selector {
      match_labels = local.wrongmove_floorplan_ocr_labels
    }
    # A second pod during a rollout would hold its memory request twice, and
    # wrongmove-quota keeps about 0.5Gi spare (wrongmove-embed.tf). The
    # stage fails its batch while the pod is away, and
    # enrich.pipeline.resume sends the batch again within 13 hours.
    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = local.wrongmove_floorplan_ocr_labels
      }
      spec {
        # The worker's class, not the namespace's tier-4-aux (200000): on
        # 2026-12-09 the descheduler's LowNodeUtilization, which evicts the
        # lowest priority pods of a node first, evicted this pod from
        # k8s-node1 (realestate-crawler beads wm-ans1, wm-1qhv, wm-oun0).
        # At 400000 a tier-3-edge pod cannot preempt it either; a
        # tier-1-cluster pod, as at 03:15 that night, still can. Set here, so
        # Kyverno's inject-priority-class-from-tier leaves it.
        priority_class_name = kubernetes_priority_class_v1.wrongmove_worker.metadata[0].name
        # ghcr.io/immovika images are private.
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        # The Dockerfile runs as 10001 and writes nothing.
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
        }

        container {
          name  = "ocr"
          image = "ghcr.io/immovika/wrongmove-floorplan-ocr:${var.wrongmove_floorplan_ocr_image_tag}"

          port {
            name           = "http"
            container_port = local.wrongmove_floorplan_ocr_port
          }

          env {
            name  = "PORT"
            value = tostring(local.wrongmove_floorplan_ocr_port)
          }

          # Ordinary reads peak at about 420 MiB working set; the request
          # stays at the bead's 1.2Gi. The limit is sized to the largest
          # image the service accepts, not to ordinary reads. server.py
          # flattened() decodes the whole image with no pixel cap. For an
          # RGBA plan it holds the decoded image, the RGBA copy, the white
          # canvas and the composite at once, about 16 bytes a pixel. Pillow
          # refuses only images above 2 x MAX_IMAGE_PIXELS (178,956,970 px,
          # DecompressionBombError, caught as UnreadableImage), so the worst
          # accepted image needs about 2.9 GB on top of the ~0.4 GB
          # baseline. At 1536Mi one large-dimension, small-byte plan was
          # OOMKilled six times (2026-12-12 15:38/15:55 and 2026-12-13
          # 04:53 UTC on k8s-node5, ContainerOOMKilled): the worker resends
          # the plan when the pod returns, and each time the rapidocr and
          # floorplan_rooms stages failed a whole batch (123 listings).
          # 4Gi covers that worst case; it bursts only on such a plan, and
          # the namespace quota (limits.memory 16Gi) has room. The proper
          # fix is a pixel cap in realestate-crawler web/floorplan-ocr; once
          # it lands this can return to about 1.5Gi. One core: one read at
          # a time on one thread. Kyverno strips CPU limits.
          resources {
            requests = { cpu = "1", memory = "1229Mi" }
            limits   = { memory = "4Gi" }
          }

          # The models load before the server answers.
          startup_probe {
            http_get {
              path = "/healthz"
              port = local.wrongmove_floorplan_ocr_port
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 60
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.wrongmove_floorplan_ocr_port
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
          # The server answers each request on its own thread, and /healthz
          # takes no part of the engine's lock, so a read in progress does
          # not hold the probe. A restart drops the read, so the probe waits
          # 2.5 minutes before it restarts a pod.
          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.wrongmove_floorplan_ocr_port
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 5
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the floorplan-ocr image
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [kubernetes_resource_quota_v1.wrongmove]
}

resource "kubernetes_service_v1" "wrongmove_floorplan_ocr" {
  metadata {
    name      = "wrongmove-floorplan-ocr"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_floorplan_ocr_labels
  }
  spec {
    type     = "ClusterIP"
    selector = local.wrongmove_floorplan_ocr_labels
    port {
      name        = "http"
      port        = local.wrongmove_floorplan_ocr_port
      target_port = local.wrongmove_floorplan_ocr_port
    }
  }
}

# Only the worker calls it. The kubelet's probes come from the node, which
# Calico always admits.
resource "kubernetes_network_policy_v1" "wrongmove_floorplan_ocr" {
  metadata {
    name      = "wrongmove-floorplan-ocr-ingress"
    namespace = module.wrongmove.namespace
  }
  spec {
    pod_selector {
      match_labels = local.wrongmove_floorplan_ocr_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = local.wrongmove_worker_labels
        }
      }
      ports {
        port     = tostring(local.wrongmove_floorplan_ocr_port)
        protocol = "TCP"
      }
    }
  }
}
