terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
    kubectl = {
      source = "gavinbunney/kubectl"
    }
  }
}

# One neko setup for every neko browser in the homelab: the proxy's per-user
# browsers (stacks/proxy, pods built by broker.py) and the chrome cluster's
# master browser (stacks/chrome-service). README.md lists what a consumer wires
# into its pod.

variable "namespace" { type = string }

variable "config_map_name" {
  type        = string
  default     = "neko-client"
  description = "Name of the ConfigMap holding the phone layer and the input helper."
}

variable "middleware_name" {
  type        = string
  default     = "neko-no-cache"
  description = "Name of the Traefik Middleware that adds Cache-Control: no-cache."
}

variable "title" {
  type        = string
  description = "Page title and Home Screen name, for example \"Proxy\"."
}

variable "user" {
  type        = string
  default     = "admin"
  description = "neko user name the page signs in as. Any name works with the admin password."
}

variable "host_token" {
  type        = bool
  default     = false
  description = "true when the hostname is <prefix>-<token>.<domain> and the token is neko's admin password."
}

variable "labels" {
  type    = map(string)
  default = {}
}

# The phone layer for neko's stock web client: trackpad-style touch input and a
# full-screen picture (files/touchpad.js explains the gestures), the Home Screen
# icons, and input_helper.py, the sidecar that tells the phone whether a tap
# lands in a text box so its keyboard opens. A pod's neko-client initContainer
# runs patch-www.sh, which copies the image's /var/www and adds these files to
# it. A change here reaches a browser the next time its pod starts.
resource "kubernetes_config_map_v1" "client" {
  metadata {
    name      = var.config_map_name
    namespace = var.namespace
    labels    = var.labels
  }
  data = {
    "layer.env" = join("\n", [
      "NEKO_TITLE='${var.title}'",
      "NEKO_USER='${var.user}'",
      "NEKO_HOST_TOKEN=${var.host_token ? 1 : 0}",
      "",
    ])
    "patch-www.sh"    = file("${path.module}/files/patch-www.sh")
    "touchpad.js"     = file("${path.module}/files/touchpad.js")
    "touchpad.css"    = file("${path.module}/files/touchpad.css")
    "input_helper.py" = file("${path.module}/files/input_helper.py")
  }
  binary_data = {
    "icon-180.png" = filebase64("${path.module}/files/icon-180.png")
    "icon-192.png" = filebase64("${path.module}/files/icon-192.png")
    "icon-512.png" = filebase64("${path.module}/files/icon-512.png")
  }
}

# neko's static file server sends no Cache-Control, only Last-Modified. With the
# image's April 2026 timestamps, browsers judged a cached index.html fresh for
# weeks, so a phone that had opened the browser before kept the stock client and
# never fetched the phone layer. Every neko Ingress uses this middleware so the
# client revalidates each load; the unchanged files answer 304. Brave on iOS
# still reused a cached touchpad.js without asking, so patch-www.sh also puts a
# checksum of the layer's files in their URLs.
resource "kubectl_manifest" "no_cache" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata   = { name = var.middleware_name, namespace = var.namespace }
    spec = {
      headers = { customResponseHeaders = { "Cache-Control" = "no-cache" } }
    }
  })
}

locals {
  port              = 8080
  udpmux            = 59000
  input_helper_port = 8090

  # The video leaves the pointer out (show-pointer=false). neko's client shows
  # it from neko's cursor events as a local cursor on a computer, and the phone
  # layer draws it where the finger put it (touchpad.js), so the pointer never
  # waits for the stream. Element names matter: neko looks up `encoder` and
  # `framerate` to change bitrate and frame rate at runtime.
  pipeline_head = "ximagesrc display-name={display} show-pointer=false use-damage=false"
  pipeline_tail = "! h264parse config-interval=-1 ! video/x-h264,stream-format=byte-stream ! appsink name=appsink"
}

output "config_map_name" {
  value = kubernetes_config_map_v1.client.metadata[0].name
}

# For an Ingress's router.middlewares annotation or ingress_factory's
# extra_middlewares.
output "no_cache_middleware" {
  value = "${var.namespace}-${var.middleware_name}@kubernetescrd"
}

output "port" {
  value = local.port
}

output "udpmux" {
  value = local.udpmux
}

output "input_helper_port" {
  value = local.input_helper_port
}

# neko settings every browser shares. A consumer adds its own screen size,
# passwords, ICE servers and capture pipeline.
output "env" {
  value = {
    NEKO_MEMBER_PROVIDER            = "multiuser"
    NEKO_SESSION_IMPLICIT_HOSTING   = "true"
    NEKO_SESSION_MERCIFUL_RECONNECT = "true"
    NEKO_SERVER_BIND                = "0.0.0.0:${local.port}"
    # Trust Traefik's forwarded headers: neko is always behind an Ingress.
    NEKO_SERVER_PROXY = "true"
    # Full ICE, not ice-lite: neko has to gather the coturn relay candidate.
    NEKO_WEBRTC_ICELITE      = "false"
    NEKO_WEBRTC_UDPMUX       = tostring(local.udpmux)
    NEKO_CAPTURE_VIDEO_CODEC = "h264"
  }
}

output "pipelines" {
  value = {
    # GPU (T4) hardware H.264. nvcudah264enc, not the legacy nvh264enc: the T4
    # driver 595.91.07 rejects every legacy preset (infra#129). 60 fps; a
    # one-frame leaky queue drops a frame rather than queue frames behind a slow
    # encode; a 1 Mbit VBV (about 125 ms at 8 Mbit/s) keeps bursts short on a
    # phone link; one keyframe a second (neko forces one only when a viewer
    # joins, not on loss, so this is also the recovery time).
    nvenc = join(" ", [
      local.pipeline_head,
      "! video/x-raw,framerate=60/1 ! videoconvert",
      "! queue max-size-buffers=1 max-size-bytes=0 max-size-time=0 leaky=downstream",
      "! video/x-raw,format=NV12",
      "! nvcudah264enc name=encoder preset=p4 tune=ultra-low-latency rate-control=cbr",
      "gop-size=60 spatial-aq=true temporal-aq=true bitrate=8000 vbv-buffer-size=1000",
      local.pipeline_tail,
    ])
    # Software x264 for a pod without a GPU slice: about 1.2 cores at 1080p30
    # while someone watches, about 0 idle. 30 fps keeps that cost; the same
    # leaky queue and one keyframe a second as the GPU pipeline.
    x264 = join(" ", [
      local.pipeline_head,
      "! capsfilter caps=video/x-raw,framerate=30/1 name=framerate",
      "! videoconvert",
      "! queue max-size-buffers=1 max-size-bytes=0 max-size-time=0 leaky=downstream",
      "! video/x-raw,format=I420",
      "! x264enc name=encoder threads=4 bitrate=4000 key-int-max=30",
      "byte-stream=true tune=zerolatency speed-preset=veryfast",
      local.pipeline_tail,
    ])
  }
}
