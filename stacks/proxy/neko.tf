# Two things the broker's neko browser pods rely on.

# 1. The shared neko setup (modules/kubernetes/neko_web): the phone layer, the
#    input helper, the no-cache middleware, and the neko settings and GPU
#    pipeline the broker passes to every browser. The names stay the ones the
#    broker and existing browser Ingresses already use.
module "neko_web" {
  source          = "../../modules/kubernetes/neko_web"
  namespace       = local.namespace
  config_map_name = "proxy-neko-client"
  middleware_name = "browser-no-cache"
  title           = "Proxy"
  user            = "proxy"
  host_token      = true
  labels          = local.labels
}

moved {
  from = kubernetes_config_map_v1.neko_client
  to   = module.neko_web.kubernetes_config_map_v1.client
}

moved {
  from = kubectl_manifest.browser_no_cache
  to   = module.neko_web.kubectl_manifest.no_cache
}

# 2. Keep the neko image cached on the GPU node. Browsers run only there, and
#    the image is 1.9 GB. Kubelet deletes an image no container has used for
#    imageMaximumGCAge (7 days, playbooks/k8s-node-tuning.yml), so after a quiet
#    week the next launch pulled it again: 8m22s on 2026-12-24, while the page
#    said "starting". A container that sleeps on the same image keeps it in use.
#    It requests no GPU and no gpumem slot.
resource "kubernetes_daemon_set_v1" "neko_image_keeper" {
  metadata {
    name      = "proxy-neko-image-keeper"
    namespace = local.namespace
    labels    = merge(local.labels, { app = "proxy-neko-image-keeper" })
  }
  spec {
    selector {
      match_labels = { app = "proxy-neko-image-keeper" }
    }
    template {
      metadata {
        labels = { app = "proxy-neko-image-keeper" }
      }
      spec {
        priority_class_name = local.rg.class
        node_selector       = { "nvidia.com/gpu.present" = "true" }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        termination_grace_period_seconds = 1
        security_context {
          run_as_user     = 1000
          run_as_group    = 1000
          run_as_non_root = true
          seccomp_profile { type = "RuntimeDefault" }
        }
        container {
          name              = "keep"
          image             = local.neko_image
          image_pull_policy = "IfNotPresent"
          command           = ["sleep", "infinity"]
          # No GPU for a sleeper, whatever a future image sets by default.
          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "void"
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }
          resources {
            requests = { cpu = "1m", memory = "4Mi" }
            limits   = { memory = "16Mi" }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                       # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }
}
