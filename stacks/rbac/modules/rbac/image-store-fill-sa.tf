# Read-only cluster access for image-store-fill on the Proxmox host
# (scripts/image-store-fill, playbooks/pve-host.yml tag image-store). The host
# is the only writer of the shared image store; it watches the kubelets'
# image events, lists the pods on the CRI-O workers, and pauses while a cold
# start runs. The playbook reads this token from the cluster and writes it to
# /etc/image-store/kube.json (root, 0600). No writes anywhere.
resource "kubernetes_service_account" "image_store_fill" {
  metadata {
    name      = "image-store-fill"
    namespace = "default"
  }
}

resource "kubernetes_secret" "image_store_fill_token" {
  metadata {
    name      = "image-store-fill-token"
    namespace = "default"
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account.image_store_fill.metadata[0].name
    }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

resource "kubernetes_cluster_role" "image_store_fill" {
  metadata {
    name = "image-store-fill"
  }
  rule {
    api_groups = [""]
    resources  = ["pods", "nodes", "namespaces", "events"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding" "image_store_fill" {
  metadata {
    name = "image-store-fill"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.image_store_fill.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.image_store_fill.metadata[0].name
    namespace = "default"
  }
}

# The Cold-start controller's state (stacks/cold-start-controller), and
# nothing else in that namespace.
resource "kubernetes_role" "image_store_fill_cold_start" {
  metadata {
    name      = "image-store-fill"
    namespace = "cold-start-controller"
  }
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["cold-start-state"]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding" "image_store_fill_cold_start" {
  metadata {
    name      = "image-store-fill"
    namespace = "cold-start-controller"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.image_store_fill_cold_start.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.image_store_fill.metadata[0].name
    namespace = "default"
  }
}
