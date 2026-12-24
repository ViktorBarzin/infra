# emo's own namespace (Viktor, 2026-12-12).
#
# emo is a power-user: cluster-wide read-only. His agent kept needing Viktor
# to run one-off work, such as a GPU Job (infra#287). Here he is admin, so he
# and his agent run Jobs, Pods, exec, cp and scale without asking. The rest of
# the cluster stays read-only for him.
#
# Owner: the Authentik group kubernetes-namespace-owner-emo
# (stacks/authentik/rights-groups.tf takes emo's email from Vault k8s_users).
# His tier stays power-user; this stack, not k8s_users namespaces, owns the
# namespace, the same pattern as stacks/novelapp.
#
# No limits, by Viktor's choice: both opt-out labels below stop Kyverno from
# generating the tier quota and the tier LimitRange. Tier 4-aux gives his
# pods the lowest priority, so they are evicted first under node pressure.
# A GPU pod should still declare viktorbarzin.me/gpumem
# (docs/adr/0016-gpu-vram-extended-resource-budget.md).

resource "kubernetes_namespace" "emo" {
  metadata {
    name = "emo"
    labels = {
      "istio-injection"                       = "disabled"
      tier                                    = local.tiers.aux
      "resource-governance/custom-quota"      = "true"
      "resource-governance/custom-limitrange" = "true"
      "restart-group"                         = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_role_binding" "emo_owner" {
  metadata {
    name      = "namespace-owner"
    namespace = kubernetes_namespace.emo.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "admin"
  }
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = "kubernetes-namespace-owner-emo"
  }
  # His agent sessions, same rights under the `agent:` prefix.
  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Group"
    name      = "agent:kubernetes-namespace-owner-emo"
  }
}
