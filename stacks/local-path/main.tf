# local-path-provisioner
#
# Rancher's local-path provisioner — backs PVCs with node-local
# /opt/local-path-provisioner directories. Currently serves as the default
# StorageClass. Deployed via raw kubectl apply 55d ago; adopted into TF
# (Wave 5c) on 2026-04-18.
#
# Upstream: https://github.com/rancher/local-path-provisioner
# Version pinned to rancher/local-path-provisioner:v0.0.31

locals {
  rg = local.restart_groups.critical # the one place the group is chosen
}

resource "kubernetes_namespace" "local_path_storage" {
  metadata {
    name = "local-path-storage"
    labels = merge({
      # Storage provisioner. Without a tier label Kyverno injects no priority
      # class, so it ran preemptible (found 2026-10-02).
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_service_account" "local_path_provisioner" {
  metadata {
    name      = "local-path-provisioner-service-account"
    namespace = kubernetes_namespace.local_path_storage.metadata[0].name
  }
  automount_service_account_token = false
}

resource "kubernetes_cluster_role" "local_path_provisioner" {
  metadata {
    name = "local-path-provisioner-role"
  }
  rule {
    api_groups = [""]
    resources  = ["nodes", "persistentvolumeclaims", "configmaps", "pods", "pods/log"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["persistentvolumes"]
    verbs      = ["get", "list", "watch", "create", "patch", "update", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["events"]
    verbs      = ["create", "patch"]
  }
  rule {
    api_groups = ["storage.k8s.io"]
    resources  = ["storageclasses"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding" "local_path_provisioner" {
  metadata {
    name = "local-path-provisioner-bind"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.local_path_provisioner.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.local_path_provisioner.metadata[0].name
    namespace = kubernetes_namespace.local_path_storage.metadata[0].name
  }
}

locals {
  # The helper pod creates and deletes each volume directory. Pinned, so its
  # pull policy is IfNotPresent (Kyverno set-image-pull-policy): an untagged
  # busybox was pulled Always, once per volume create and once per delete.
  # A literal here so Renovate (renovate.json5 shape A) keeps it current.
  helper_image = "busybox:1.38@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
}

resource "kubernetes_config_map" "local_path_config" {
  metadata {
    name      = "local-path-config"
    namespace = kubernetes_namespace.local_path_storage.metadata[0].name
  }
  data = {
    "config.json" = jsonencode({
      nodePathMap = [
        # Twin volume copies for a Maintenance window live on the encrypted
        # State volume of dell-worker, not on its plain root disk (ADR-0053).
        {
          node  = "dell-worker"
          paths = ["/var/lib/state/local-path"]
        },
        {
          node  = "DEFAULT_PATH_FOR_NON_LISTED_NODES"
          paths = ["/opt/local-path-provisioner"]
        },
      ]
    })
    "helperPod.yaml" = <<-EOT
      apiVersion: v1
      kind: Pod
      metadata:
        name: helper-pod
      spec:
        priorityClassName: system-node-critical
        tolerations:
          - key: node.kubernetes.io/disk-pressure
            operator: Exists
            effect: NoSchedule
          # dell-worker carries this taint. The helper pod must run there to
          # create and delete Twin volume directories (ADR-0053).
          - key: node-role.viktorbarzin.me/opportunistic
            operator: Exists
            effect: NoSchedule
        containers:
        - name: helper-pod
          image: ${local.helper_image}
          imagePullPolicy: IfNotPresent
          # Explicit, so a helper pod is admitted under the namespace's tier
          # ResourceQuota even when no LimitRange supplies defaults (see the
          # provisioner container below for the 2026-10-02 outage).
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 64Mi
    EOT
    "setup"          = <<-EOT
      #!/bin/sh
      set -eu
      mkdir -m 0777 -p "$VOL_DIR"
    EOT
    "teardown"       = <<-EOT
      #!/bin/sh
      set -eu
      rm -rf "$VOL_DIR"
    EOT
  }
}

resource "kubernetes_storage_class_v1" "local_path" {
  metadata {
    name = "local-path"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }
  storage_provisioner    = "rancher.io/local-path"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = false
}

resource "kubernetes_deployment" "local_path_provisioner" {
  metadata {
    name      = "local-path-provisioner"
    namespace = kubernetes_namespace.local_path_storage.metadata[0].name
    labels = {
      tier = "default"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "local-path-provisioner"
      }
    }
    template {
      metadata {
        labels = {
          app = "local-path-provisioner"
        }
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = kubernetes_service_account.local_path_provisioner.metadata[0].name
        # TRUE: the provisioner talks to the API server (it watches PVCs and
        # creates helper pods) with this token. This read `false` from the
        # 2026-04-18 Terraform adoption but never reached the live template
        # until the template was next re-sent on 2026-10-02, when every new pod
        # crashed with "unable to get client config: stat /.kube/config".
        automount_service_account_token = true
        enable_service_links            = false
        container {
          name              = "local-path-provisioner"
          image             = "rancher/local-path-provisioner:v0.0.38"
          image_pull_policy = "IfNotPresent"
          command = [
            "local-path-provisioner",
            "--debug",
            "start",
            "--config",
            "/etc/config/config.json",
          ]
          env {
            name = "POD_NAMESPACE"
            value_from {
              field_ref {
                field_path = "metadata.namespace"
              }
            }
          }
          env {
            name  = "CONFIG_MOUNT_PATH"
            value = "/etc/config/"
          }
          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/config/"
          }
          # Explicit since 2026-10-02. The container had none and borrowed
          # defaults from a LimitRange; when this namespace got its tier label,
          # the tier ResourceQuota arrived ~25 minutes before the tier
          # LimitRange, every replacement pod was rejected ("must specify
          # limits"), and local-path provisioning (CI workspaces included) was
          # down until it was restarted. Uses ~13 MiB.
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }
        volume {
          name = "config-volume"
          config_map {
            name = kubernetes_config_map.local_path_config.metadata[0].name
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
    ]
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
