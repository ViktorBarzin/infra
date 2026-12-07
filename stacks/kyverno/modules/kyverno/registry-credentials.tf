
# =============================================================================
# Private Docker Registry Credentials — Auto-sync to all namespaces
# =============================================================================
# Source secret in kyverno namespace, cloned by ClusterPolicy into every NS.
# Pods use imagePullSecrets: [{name: registry-credentials}] to pull from
# registry.viktorbarzin.me (or 10.0.20.10:5050 internally). ESO renders the
# source Secret from Vault secret/viktor forgejo_pull_token, so the token stays
# out of state (ADR-0046).

# Which namespaces get a copy: local.generate_skip_system_namespaces in
# generate-conditions.tf.

resource "kubernetes_manifest" "registry_credentials" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "registry-credentials"
      namespace = kubernetes_namespace.kyverno.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "registry-credentials"
        # No ownerReference: deleting the ExternalSecret keeps the clone source.
        creationPolicy = "CreateOrMerge"
        template = {
          type = "kubernetes.io/dockerconfigjson"
          data = {
            ".dockerconfigjson" = "{\"auths\":{\"forgejo.viktorbarzin.me\":{\"auth\":\"{{ printf \"cluster-puller:%s\" .token | b64enc }}\"}}}"
          }
        }
      }
      data = [{
        secretKey = "token"
        remoteRef = { key = "viktor", property = "forgejo_pull_token" }
      }]
    }
  }
}

# Grant Kyverno controllers permission to manage Secrets (needed for generate clone rules)
resource "kubernetes_cluster_role" "kyverno_secret_manager" {
  metadata {
    name = "kyverno:secret-manager"
    labels = {
      "app.kubernetes.io/instance" = "kyverno"
    }
  }
  rule {
    api_groups = [""]
    resources  = ["secrets"]
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
  }
}

resource "kubernetes_cluster_role_binding" "kyverno_admission_secret_manager" {
  metadata {
    name = "kyverno:admission-controller:secret-manager"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.kyverno_secret_manager.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "kyverno-admission-controller"
    namespace = "kyverno"
  }
}

resource "kubernetes_cluster_role_binding" "kyverno_background_secret_manager" {
  metadata {
    name = "kyverno:background-controller:secret-manager"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.kyverno_secret_manager.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "kyverno-background-controller"
    namespace = "kyverno"
  }
}

resource "kubectl_manifest" "sync_registry_credentials" {
  yaml_body = templatefile("${path.module}/policies/generate-clone-secret.yaml", { name = "sync-registry-credentials", secret = "registry-credentials", condition = local.generate_skip_system_namespaces })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [
    helm_release.kyverno,
    kubernetes_manifest.registry_credentials,
    kubernetes_cluster_role_binding.kyverno_admission_secret_manager,
    kubernetes_cluster_role_binding.kyverno_background_secret_manager,
  ]
}
