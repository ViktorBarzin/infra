# Read-only cluster access for agent eval runs (viktor/agent-evals).
#
# The eval runs Claude Code and Pi unattended against the live cluster, 90 runs
# at a time. They run as wizard, so the runner points KUBECONFIG at this
# ServiceAccount's token instead of the admin kubeconfig. Rights: the built-in
# `view` role cluster-wide (reads every namespaced resource, pod logs included;
# no secrets, no exec, no port-forward) plus oidc-namespace-owner-readonly for
# nodes and storage classes. No writes anywhere. Viktor, 2026-12-24.
resource "kubernetes_service_account" "agent_eval" {
  metadata {
    name      = "agent-eval"
    namespace = "default"
  }
}

resource "kubernetes_secret" "agent_eval_token" {
  metadata {
    name      = "agent-eval-token"
    namespace = "default"
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account.agent_eval.metadata[0].name
    }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

resource "kubernetes_cluster_role_binding" "agent_eval_view" {
  metadata {
    name = "agent-eval-view"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "view"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.agent_eval.metadata[0].name
    namespace = "default"
  }
}

resource "kubernetes_cluster_role_binding" "agent_eval_cluster_read" {
  metadata {
    name = "agent-eval-cluster-read"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.namespace_owner_readonly.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.agent_eval.metadata[0].name
    namespace = "default"
  }
}
