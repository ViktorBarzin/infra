# projector-logcat: streams the London projector's logcat into Loki.
#
# The Anker Nebula D2325 (projector-london.viktorbarzin.lan) keeps about
# 256 KiB per log buffer and nothing across a reboot. On 2026-12-06 it froze
# with its fans at full speed, and the restart erased every clue. This pod
# keeps one adb connection open and prints logcat to stdout; Alloy ships pod
# stdout to Loki, so the lines are in {namespace="projector-logcat"}.
#
# The adb key is this pod's own (Vault secret/projector-logcat), approved once
# on the projector with "Always allow". If the projector is factory-reset, the
# approval is gone and the pod logs "unauthorized" until someone approves it
# again on the screen.
#
# Script: files/logcat.sh. Image: job-runtime, which carries adb.

locals {
  namespace = "projector-logcat"
  labels = {
    app = "projector-logcat"
  }
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "projector_logcat" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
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
      name      = "projector-logcat-adbkey"
      namespace = kubernetes_namespace.projector_logcat.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "projector-logcat-adbkey"
      }
      data = [
        {
          secretKey = "adbkey"
          remoteRef = { key = "projector-logcat", property = "adbkey" }
        },
        {
          secretKey = "adbkey.pub"
          remoteRef = { key = "projector-logcat", property = "adbkey_pub" }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "script" {
  metadata {
    name      = "projector-logcat"
    namespace = kubernetes_namespace.projector_logcat.metadata[0].name
  }
  data = {
    "logcat.sh" = file("${path.module}/files/logcat.sh")
  }
}

resource "kubernetes_deployment" "projector_logcat" {
  metadata {
    name      = "projector-logcat"
    namespace = kubernetes_namespace.projector_logcat.metadata[0].name
    labels    = local.labels
  }
  spec {
    replicas = 1
    # One adb client at a time: a second pod would print every line twice.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "checksum/script" = sha256(kubernetes_config_map.script.data["logcat.sh"])
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name    = "logcat"
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
          command = ["/bin/sh", "/scripts/logcat.sh"]
          env {
            name  = "HOME"
            value = "/tmp"
          }
          volume_mount {
            name       = "script"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "adbkey"
            mount_path = "/adbkey"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "20m"
              memory = "32Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
        volume {
          name = "script"
          config_map {
            name = kubernetes_config_map.script.metadata[0].name
          }
        }
        volume {
          name = "adbkey"
          secret {
            secret_name = "projector-logcat-adbkey"
          }
        }
      }
    }
  }
  wait_for_rollout = false
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                       # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }
  depends_on = [kubernetes_manifest.external_secret]
}
