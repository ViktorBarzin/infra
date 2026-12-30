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
# generating the tier quota and the tier LimitRange. The 3-nice-to-have
# restart group gives his pods the nice-to-have class, so they are evicted
# first under node pressure.
#
# GPU jobs (infra#287, Viktor 2026-12-27: "He should be allowed to use the
# gpu"): emo runs GPU Jobs here himself. Kyverno makes a GPU pod declare
# viktorbarzin.me/gpumem (docs/adr/0016-gpu-vram-extended-resource-budget.md)
# and gives it nice-to-have-gpu, which outranks only nice-to-have pods. The
# quota below keeps his pods at those two classes, so they share the card
# without evicting frigate, immich, llama-swap or the tv Transcoder.
# How to run one: docs/agents/contributor-onboarding.md, "GPU jobs".

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "emo" {
  metadata {
    name = "emo"
    labels = merge({
      "istio-injection"                       = "disabled"
      tier                                    = local.tiers.aux
      "resource-governance/custom-quota"      = "true"
      "resource-governance/custom-limitrange" = "true"
    }, local.rg.ns_labels)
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
  # emo's headless kubectl identity: the provisioner installs this SA's token
  # as his default context (stacks/chrome-service/rbac.tf). Without it his
  # agent can only use oidc@homelab, which needs a browser sign-in and hangs
  # in an agent session.
  subject {
    kind      = "ServiceAccount"
    name      = "emo-browser"
    namespace = "chrome-service"
  }
}

# Pods here run only at nice-to-have (Kyverno's class for this namespace's
# restart group) or nice-to-have-gpu (what Kyverno gives a GPU pod here). Any
# other PriorityClass would let a pod here evict the other GPU tenants or the
# node's workloads, so it is refused at admission. A pod with no class also matches, which only happens if Kyverno
# is down. The admin role cannot edit ResourceQuotas, so this holds.
resource "kubernetes_resource_quota_v1" "priority_classes" {
  metadata {
    name      = "priority-classes"
    namespace = kubernetes_namespace.emo.metadata[0].name
  }
  spec {
    hard = {
      pods = "0"
    }
    scope_selector {
      match_expression {
        scope_name = "PriorityClass"
        operator   = "NotIn"
        values     = ["nice-to-have", "nice-to-have-gpu"]
      }
    }
  }
}
