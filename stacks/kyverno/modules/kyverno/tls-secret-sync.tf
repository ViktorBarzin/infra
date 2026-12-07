
# =============================================================================
# TLS Certificate — Auto-sync to all namespaces
# =============================================================================
# Source wildcard cert (*.viktorbarzin.me) in kyverno namespace, cloned by
# ClusterPolicy into every NS except kube-* and Cloud Project namespaces
# (generate-conditions.tf).
#
# The source Secret comes from Vault secret/tls (keys fullchain and privkey),
# which .woodpecker/renew-tls.yml writes after each renewal. Before ADR-0046
# this stack file()d secrets/privkey.pem into a kubernetes_secret, so the key
# sat in its state. CreateOrMerge sets no ownerReference: deleting this
# ExternalSecret keeps the Secret, so Kyverno's clones never lose their source.

resource "kubernetes_manifest" "tls_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tls-secret"
      namespace = kubernetes_namespace.kyverno.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "tls-secret"
        creationPolicy = "CreateOrMerge"
        template = {
          type = "kubernetes.io/tls"
        }
      }
      data = [
        {
          secretKey = "tls.crt"
          remoteRef = { key = "tls", property = "fullchain" }
        },
        {
          secretKey = "tls.key"
          remoteRef = { key = "tls", property = "privkey" }
        },
      ]
    }
  }
}

# The Secret was a kubernetes_secret here until ADR-0046. Forget it without
# deleting it; the ExternalSecret above now writes its data.
removed {
  from = kubernetes_secret.tls_secret
  lifecycle {
    destroy = false
  }
}

resource "kubectl_manifest" "sync_tls_secret" {
  yaml_body = templatefile("${path.module}/policies/generate-clone-secret.yaml", { name = "sync-tls-secret", secret = "tls-secret", condition = local.generate_skip_system_namespaces })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [
    helm_release.kyverno,
    kubernetes_manifest.tls_secret,
    kubernetes_cluster_role_binding.kyverno_admission_secret_manager,
    kubernetes_cluster_role_binding.kyverno_background_secret_manager,
  ]
}
