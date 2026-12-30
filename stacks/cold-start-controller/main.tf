# Cold-start controller (specs/014-cold-start, ADR-0068). After a Cold start
# (every Kubernetes VM restarted: a power cut, a host restart, a Guest
# restart) it holds restart groups 2 and 3 with GoKubeDownscaler's
# annotations, then releases them along the dependency graph at the pace the
# HDD mirror allows. Source: images/cold-start-controller.
#
# Terraform owns the namespace, RBAC, the Deployment and the controller's own
# read-only Proxmox token. It does not own the controller's runtime state:
#   ConfigMaps cold-start-state and cold-start-graph   the controller writes them
#   ConfigMap rehearsal                                `homelab restart rehearse`
#                                                      creates it, the controller
#                                                      deletes it
#   downscaler/* annotations on other namespaces       the root kubernetes provider
#   and workloads                                      ignores them (tf.ignore)
# The hub annotation, cold-start.viktorbarzin.me/hub, is declared by each hub's
# stack; the controller only reports drift (priority.hub, alert.hub-drift).
# Declaring any of these here would make every apply revert a Hold or the state.

locals {
  namespace = "cold-start-controller"
  labels    = { app = "cold-start-controller" }
  # Critical, so it is never held and comes up with the control plane
  # (runtime.placement). The pod keeps system-cluster-critical.
  rg = local.restart_groups.critical

  # Commit that GHA built (.github/workflows/build-cold-start-controller.yml,
  # tag = the full 40-char sha). A pinned tag gets imagePullPolicy
  # IfNotPresent from Kyverno, so the image stays cached on k8s-master across
  # boots and the controller starts before the registry path is up. Bump it
  # after each build of images/cold-start-controller.
  #
  # Landing order: GHA builds only from master, and the precondition on the
  # Deployment fails the plan while this is empty. So land a change to
  # images/cold-start-controller first, wait for its GHA build, then land the
  # sha here in a later commit. Never commit this stack with an empty or
  # unbuilt sha: CI's apply of the stack would fail on the precondition.
  image_sha = "64dcad67d0ed51263f6e3850aad9ae2be5ed0886"
  image     = "ghcr.io/viktorbarzin/cold-start-controller:${local.image_sha}"

  pve_host = "192.168.1.127"
}

resource "kubernetes_namespace_v1" "cold_start_controller" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# -----------------------------------------------------------------------------
# Proxmox: a read-only user and token (detect.proxmox)
# -----------------------------------------------------------------------------
# The controller reads each Kubernetes VM's uptime from
# GET /api2/json/cluster/resources?type=vm. PVEAuditor on /vms gives VM.Audit
# and nothing that changes a VM. With privilege separation off the token has
# exactly the user's ACL, so the ACL goes on the user.
#
# Creating users, ACLs and tokens needs User.Modify, Permissions.Modify and
# Realm.AllocateUser. The only PVE token in Vault with them is
# terraform-prov@pve (secret/viktor, proxmox_pm_api_token_id and
# proxmox_pm_api_token_secret), the one stacks/infra uses. It is read
# ephemerally, so no state or plan holds it (ADR-0046). secret/viktor holds a
# null value, which ephemeral vault_kv_secret_v2 cannot open
# (docs/agents/terraform.md), so this reads the data path.
ephemeral "vault_generic_secret" "viktor" {
  path = "secret/data/viktor"
}

locals {
  viktor = jsondecode(ephemeral.vault_generic_secret.viktor.data_json)
}

# bpg/proxmox, through the override in terragrunt.hcl.
provider "proxmox" {
  endpoint  = "https://${local.pve_host}:8006/"
  api_token = "${local.viktor["proxmox_pm_api_token_id"]}=${local.viktor["proxmox_pm_api_token_secret"]}"
  # PVE's self-signed certificate, as in stacks/k8s-flatcar-workers.
  insecure = true
}

resource "proxmox_virtual_environment_user" "cold_start" {
  user_id = "cold-start@pve"
  comment = "Cold-start controller: reads VM uptimes (stacks/cold-start-controller, ADR-0068)."
  enabled = true
}

resource "proxmox_acl" "cold_start_vms" {
  user_id   = proxmox_virtual_environment_user.cold_start.user_id
  path      = "/vms"
  role_id   = "PVEAuditor"
  propagate = true
}

resource "proxmox_user_token" "controller" {
  user_id               = proxmox_virtual_environment_user.cold_start.user_id
  token_name            = "controller"
  comment               = "Cold-start controller (stacks/cold-start-controller)."
  privileges_separation = false
}

# value is "cold-start@pve!controller=<uuid>", the full PVEAPIToken string.
# PVE shows it only at creation; the encrypted state keeps it. To rotate:
# homelab tf apply cold-start-controller -replace=proxmox_user_token.controller
resource "kubernetes_secret_v1" "proxmox" {
  metadata {
    name      = "cold-start-proxmox"
    namespace = kubernetes_namespace_v1.cold_start_controller.metadata[0].name
  }
  data = {
    token = proxmox_user_token.controller.value
  }
}

# -----------------------------------------------------------------------------
# RBAC
# -----------------------------------------------------------------------------

resource "kubernetes_service_account_v1" "controller" {
  metadata {
    name      = "cold-start-controller"
    namespace = kubernetes_namespace_v1.cold_start_controller.metadata[0].name
  }
}

resource "kubernetes_cluster_role_v1" "controller" {
  metadata {
    name = "cold-start-controller"
  }
  # Every verb below is a call the controller makes; it runs no informer.
  # The Hold annotation (hold.apply, release.remove), and the hub annotation
  # it compares with the graph (priority.hub); it writes no hub annotation.
  rule {
    api_groups = [""]
    resources  = ["namespaces"]
    verbs      = ["list", "patch"]
  }
  # Node names, matched to the Proxmox VMs, and the opportunistic taint
  # (detect.partial).
  rule {
    api_groups = [""]
    resources  = ["nodes"]
    verbs      = ["list"]
  }
  # Scale to 0 with the downscaler/original-replicas record (hold.apply),
  # readiness (release.deps), Wait-for annotations (graph.wait-for) and the
  # island-twin=true label (rehearsal.window).
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "statefulsets"]
    verbs      = ["list", "patch"]
  }
  # Suspend with the record (hold.apply) and Wait-for annotations.
  rule {
    api_groups = ["batch"]
    resources  = ["cronjobs"]
    verbs      = ["list", "patch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "controller" {
  metadata {
    name = "cold-start-controller"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.controller.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.controller.metadata[0].name
    namespace = kubernetes_service_account_v1.controller.metadata[0].namespace
  }
}

# The API server's start time keys each Cold start (detect.cold-start,
# detect.once). This one static pod only.
resource "kubernetes_role_v1" "apiserver_pod" {
  metadata {
    name      = "cold-start-pods"
    namespace = "kube-system"
  }
  rule {
    api_groups     = [""]
    resources      = ["pods"]
    resource_names = ["kube-apiserver-k8s-master"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "apiserver_pod" {
  metadata {
    name      = "cold-start-pods"
    namespace = "kube-system"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.apiserver_pod.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.controller.metadata[0].name
    namespace = kubernetes_service_account_v1.controller.metadata[0].namespace
  }
}

# cold-start-state, cold-start-graph and the rehearsal trigger, in the
# controller's own namespace (status.state, graph.cache, rehearsal.trigger).
resource "kubernetes_role_v1" "state" {
  metadata {
    name      = "cold-start-state"
    namespace = kubernetes_namespace_v1.cold_start_controller.metadata[0].name
  }
  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["get", "create", "update", "delete"]
  }
}

resource "kubernetes_role_binding_v1" "state" {
  metadata {
    name      = "cold-start-state"
    namespace = kubernetes_namespace_v1.cold_start_controller.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.state.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.controller.metadata[0].name
    namespace = kubernetes_service_account_v1.controller.metadata[0].namespace
  }
}

# -----------------------------------------------------------------------------
# The controller (runtime.placement)
# -----------------------------------------------------------------------------
# On k8s-master with host networking and system-cluster-critical, so it runs
# as soon as the control plane does: no CNI, kube-proxy or Service is needed
# to reach the API server, Proxmox or etcd's metrics on 127.0.0.1:2381.
resource "kubernetes_deployment_v1" "controller" {
  metadata {
    name      = "cold-start-controller"
    namespace = kubernetes_namespace_v1.cold_start_controller.metadata[0].name
    labels    = local.labels
  }
  spec {
    # One replica and no leader election: the state ConfigMap makes every
    # step resume after a restart.
    replicas = 1
    # The metrics port is on the host, so two pods cannot overlap.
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
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9464"
          "prometheus.io/path"   = "/metrics"
          # A replaced token restarts the pod, which reads it from env.
          "checksum/proxmox-token" = sha256(proxmox_user_token.controller.value)
        }
      }
      spec {
        service_account_name = kubernetes_service_account_v1.controller.metadata[0].name
        priority_class_name  = "system-cluster-critical"
        host_network         = true
        dns_policy           = "ClusterFirstWithHostNet"
        node_selector = {
          "kubernetes.io/hostname" = "k8s-master"
        }
        toleration {
          key      = "node-role.kubernetes.io/control-plane"
          operator = "Exists"
          effect   = "NoSchedule"
        }
        security_context {
          run_as_non_root = true
          run_as_user     = 65532 # distroless nonroot
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }
        # The package is private (infra's default); kyverno clones
        # ghcr-credentials here (ghcr-credentials.tf allowlist).
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        container {
          name  = "controller"
          image = local.image

          env {
            # The API server on the host itself, not the ClusterIP 10.96.0.1:
            # no kube-proxy needed during a boot. Its certificate carries
            # IP 10.0.20.100.
            name  = "KUBERNETES_SERVICE_HOST"
            value = "10.0.20.100"
          }
          env {
            name  = "KUBERNETES_SERVICE_PORT"
            value = "6443"
          }
          env {
            name  = "PVE_URL"
            value = "https://${local.pve_host}:8006"
          }
          env {
            name = "PVE_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.proxmox.metadata[0].name
                key  = "token"
              }
            }
          }
          env {
            name  = "ETCD_METRICS_URL"
            value = "http://127.0.0.1:2381/metrics"
          }
          env {
            name  = "HOST_NODE_EXPORTER_URL"
            value = "http://${local.pve_host}:9100/metrics"
          }
          env {
            name  = "SERVICE_GRAPH_URL"
            value = "http://goldmane-edge-aggregator.goldmane-edge-aggregator.svc.cluster.local:8080/v1/graph"
          }
          env {
            name = "NAMESPACE"
            value_from {
              field_ref {
                field_path = "metadata.namespace"
              }
            }
          }
          env {
            name  = "METRICS_ADDR"
            value = ":9464"
          }

          # On the host network the API server sets hostPort to the
          # container port; declaring it keeps the plan at zero.
          port {
            name           = "metrics"
            container_port = 9464
            host_port      = 9464
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          # Ready after the first 10 s tick, so `homelab restart check` and
          # `rehearse` see a controller that runs, not one still in Init.
          readiness_probe {
            http_get {
              path = "/readyz"
              port = 9464
            }
            period_seconds = 10
          }
          # /healthz fails after 5 min without a tick. Generous: during a boot
          # storm the node is slow, and a restart of the controller only
          # delays the Hold.
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 9464
            }
            initial_delay_seconds = 30
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 6
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
    # Fails the plan until local.image_sha names a build, instead of a pod in
    # ImagePullBackOff on k8s-master.
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.image_sha))
      error_message = "Set local.image_sha to the full commit sha of a GHA build of images/cold-start-controller (ghcr.io/viktorbarzin/cold-start-controller:<sha>)."
    }
  }
}
