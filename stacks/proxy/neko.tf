# Two things the broker's neko browser pods rely on.

# 1. The phone layer for neko's stock web client: trackpad-style touch input
#    and a full-screen picture (files/neko-client/touchpad.js explains the
#    gestures), the Home Screen icons, and input_helper.py, the sidecar that
#    tells the phone whether a tap lands in a text box so its keyboard opens. Each browser pod's neko-client initContainer runs patch-www.sh,
#    which copies the image's /var/www and adds these files to it. A change here
#    reaches a browser the next time it is launched.
resource "kubernetes_config_map_v1" "neko_client" {
  metadata {
    name      = "proxy-neko-client"
    namespace = local.namespace
    labels    = local.labels
  }
  data = {
    "patch-www.sh"    = file("${path.module}/files/neko-client/patch-www.sh")
    "touchpad.js"     = file("${path.module}/files/neko-client/touchpad.js")
    "touchpad.css"    = file("${path.module}/files/neko-client/touchpad.css")
    "input_helper.py" = file("${path.module}/files/neko-client/input_helper.py")
  }
  binary_data = {
    "icon-180.png" = filebase64("${path.module}/files/neko-client/icon-180.png")
    "icon-192.png" = filebase64("${path.module}/files/neko-client/icon-192.png")
    "icon-512.png" = filebase64("${path.module}/files/neko-client/icon-512.png")
  }
}

# neko's static file server sends no Cache-Control, only Last-Modified. With the
# image's April 2026 timestamps, browsers judged a cached index.html fresh for
# weeks, so a phone that had opened the browser before kept the stock client and
# never fetched the phone layer. Every browser Ingress (build_br_ingress in
# broker.py) uses this middleware so the client revalidates each load; the
# unchanged files answer 304. Brave on iOS still reused a cached touchpad.js
# without asking, so patch-www.sh also puts a checksum of the layer's files in
# their URLs.
resource "kubectl_manifest" "browser_no_cache" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata   = { name = "browser-no-cache", namespace = local.namespace }
    spec = {
      headers = { customResponseHeaders = { "Cache-Control" = "no-cache" } }
    }
  })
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
        node_selector = { "nvidia.com/gpu.present" = "true" }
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
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],             # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }
}
