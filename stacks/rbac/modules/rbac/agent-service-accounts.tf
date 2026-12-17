# Headless kubectl for a namespace owner's agent.
#
# A devvm user's own kubeconfig signs in through Authentik in a browser, which an
# agent session cannot do, so every kubectl call from their agent hangs. For a
# user listed here, this makes a ServiceAccount `<user>-agent` in their namespace
# with the same rights as their own namespace-owner sign-in: the cluster read role
# above (oidc-namespace-owner-readonly) and admin in that namespace. The devvm
# provisioner (scripts/t3-provision-users.sh install_sa_kubeconfig) finds the SA
# and installs its token as the user's default kubectl context, keeping their own
# sign-in as `oidc@homelab`. The audit log shows the SA, not the person.
#
# ivanpetrov: Viktor, 2026-12-17, so Ivan's agent can see what runs where when it
# plans the shop's infra.
locals {
  agent_sa_users = {
    ivanpetrov = "ivanpetrov" # user => their namespace
  }
}

resource "kubernetes_service_account" "agent" {
  for_each = local.agent_sa_users

  metadata {
    name      = "${each.key}-agent"
    namespace = each.value
  }
}

# Long-lived token the provisioner reads. Same pattern as dashboard-sa.tf.
resource "kubernetes_secret" "agent_token" {
  for_each = local.agent_sa_users

  metadata {
    name      = "${each.key}-agent-token"
    namespace = each.value
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account.agent[each.key].metadata[0].name
    }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

resource "kubernetes_cluster_role_binding" "agent_readonly" {
  for_each = local.agent_sa_users

  metadata {
    name = "${each.key}-agent-readonly"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.namespace_owner_readonly.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.agent[each.key].metadata[0].name
    namespace = each.value
  }
}

resource "kubernetes_role_binding" "agent_admin" {
  for_each = local.agent_sa_users

  metadata {
    name      = "${each.key}-agent-admin"
    namespace = each.value
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "admin"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.agent[each.key].metadata[0].name
    namespace = each.value
  }
}
