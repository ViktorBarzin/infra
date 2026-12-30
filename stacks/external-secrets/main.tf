# The one place this namespace's restart group is chosen.
locals {
  rg = local.restart_groups.critical
}

resource "kubernetes_namespace" "external_secrets" {
  metadata {
    name = "external-secrets"
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Storage migration for chart 3.0.0, which drops v1beta1 from the CRDs (infra#310).
# The 2026-06 0.12->2.x migration rewrote every CR to v1 but left "v1beta1" in each
# CRD's status.storedVersions, and Kubernetes refuses a CRD update that removes a
# version still listed there: the first 3.0.0 apply failed on exactly that.
# This rewrites every object of the four kinds unchanged (so etcd holds them as v1,
# per the upstream 3.0 migration guide), and only then sets storedVersions to ["v1"].
# Idempotent: a CRD whose storedVersions no longer lists v1beta1 is skipped.
resource "terraform_data" "eso_v1beta1_storage_migration" {
  triggers_replace = { version = 1 }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      k() { kubectl --kubeconfig ${var.kube_config_path} "$@"; }
      for kind in externalsecrets secretstores clustersecretstores clusterexternalsecrets; do
        crd="$kind.external-secrets.io"
        if ! k get crd "$crd" -o jsonpath='{.status.storedVersions}' | grep -q v1beta1; then
          echo "$crd: storedVersions has no v1beta1, nothing to migrate"; continue
        fi
        n=$(k get "$crd" -A -o json | jq '.items | length')
        if [ "$n" -gt 0 ]; then
          # A Conflict means something else wrote the object meanwhile, which
          # re-encodes it as v1 too; any other error stops before the prune.
          out=$(k get "$crd" -A -o json | k replace -f - 2>&1) || true
          bad=$(grep -v ' replaced$' <<<"$out" | grep -v -e 'the object has been modified' -e '^Warning:' || true)
          if [ -n "$bad" ]; then echo "$bad" >&2; echo "$crd: rewrite failed, storedVersions left as is" >&2; exit 1; fi
        fi
        k patch crd "$crd" --subresource=status --type=merge -p '{"status":{"storedVersions":["v1"]}}'
        echo "$crd: rewrote $n objects, storedVersions now $(k get crd "$crd" -o jsonpath='{.status.storedVersions}')"
      done
    EOT
  }
}

resource "helm_release" "external_secrets" {
  depends_on = [terraform_data.eso_v1beta1_storage_migration]

  name       = "external-secrets"
  namespace  = kubernetes_namespace.external_secrets.metadata[0].name
  repository = "oci://ghcr.io/external-secrets/charts"
  chart      = "external-secrets"
  # ESO 0.12->2.6 migration (2026-06-21, docs/plans/2026-06-21-eso-0.12-to-2.x-migration-design.md).
  # Stepped one minor at a time on k8s 1.34; rewrite all 104 CRs v1beta1->v1 at 0.16.2 before 0.17.
  # 2.6.0 -> 2.12.0 direct (2026-10-10): no CRD version or conversion changes in 2.7-2.12,
  # CRDs only gained fields, and Deployment args render identically.
  version = "3.0.0"

  # Added for the migration: auto-rollback a failed hop's helm upgrade (ESO had no
  # rollback safety net) and wait for the controller Deployment to be Ready first.
  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = [yamlencode({
    installCRDs = true
    # The pods' class, from the namespace's restart group, so a pod made at
    # boot while Kyverno is down still carries it.
    priorityClassName = local.rg.class
    webhook           = { priorityClassName = local.rg.class }
    certController    = { priorityClassName = local.rg.class }
    # --enable-vault-token-cache (graduated in chart 2.6.0): ESO reuses ONE Vault token
    # (the `eso` k8s-auth role mints a 240h periodic token) instead of login+lookup+revoke
    # on every secret fetch. Cuts the dominant Vault Raft write-churn on the contended PVE
    # sdc HDD: baseline was ~0.22 login/s + ~0.22 revoke-self/s across 92 ExternalSecrets@15m,
    # each cycle a token create+revoke (+lease) written ×3 members. (code-oflt write-reduction)
    extraArgs = {
      "enable-vault-token-cache" = ""
    }
  })]
}

# --- ClusterSecretStore for Vault KV v2 ---

resource "kubernetes_manifest" "css_vault_kv" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ClusterSecretStore"
    metadata   = { name = "vault-kv" }
    spec = {
      # Tenant and Cloud namespaces may not use this store: it reads all of
      # secret/*. They have their own SecretStores (tenant.tf, and Cloud's
      # per-Project store). External Secrets checks these conditions itself,
      # so an ExternalSecret there naming this store is refused.
      conditions = [{
        namespaceSelector = {
          matchExpressions = [
            { key = "kubernetes.io/metadata.name", operator = "NotIn", values = local.tenant_namespaces },
            { key = "cloud.viktorbarzin.me/managed", operator = "DoesNotExist" },
          ]
        }
      }]
      provider = {
        vault = {
          server  = "http://vault-active.vault.svc.cluster.local:8200"
          path    = "secret"
          version = "v2"
          auth = {
            kubernetes = {
              mountPath = "kubernetes"
              role      = "eso"
              serviceAccountRef = {
                name      = "external-secrets"
                namespace = "external-secrets"
              }
            }
          }
        }
      }
    }
  }
  depends_on = [helm_release.external_secrets]
}

# --- ClusterSecretStore for Vault Database Engine ---

resource "kubernetes_manifest" "css_vault_db" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ClusterSecretStore"
    metadata   = { name = "vault-database" }
    spec = {
      # Tenant and Cloud namespaces may not use this store: it reads all of
      # secret/*. They have their own SecretStores (tenant.tf, and Cloud's
      # per-Project store). External Secrets checks these conditions itself,
      # so an ExternalSecret there naming this store is refused.
      conditions = [{
        namespaceSelector = {
          matchExpressions = [
            { key = "kubernetes.io/metadata.name", operator = "NotIn", values = local.tenant_namespaces },
            { key = "cloud.viktorbarzin.me/managed", operator = "DoesNotExist" },
          ]
        }
      }]
      provider = {
        vault = {
          server  = "http://vault-active.vault.svc.cluster.local:8200"
          path    = "database"
          version = "v1"
          auth = {
            kubernetes = {
              mountPath = "kubernetes"
              role      = "eso"
              serviceAccountRef = {
                name      = "external-secrets"
                namespace = "external-secrets"
              }
            }
          }
        }
      }
    }
  }
  depends_on = [helm_release.external_secrets]
}
