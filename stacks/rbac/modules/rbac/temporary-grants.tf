# Temporary write access for emo, one day (Viktor, 2026-12-11, infra#287).
#
# emo needs to run a one-off image-to-3D Job on the GPU node: create a Job,
# copy his photos in and the meshes out, and scale llama-swap to 0 and back
# for the run. His tier (power-user) is cluster read-only, so Viktor granted
# write access for one day.
#
# Subject: the group kubernetes-power-users. emo is its only member (Vault
# secret/platform k8s_users, checked 2026-12-11), and agents run under the
# person's own OIDC identity while agent_oidc_enabled is false, so this
# covers emo and his agent and nobody else. Re-check membership before
# reusing this pattern.
#
# Role: the built-in `edit` ClusterRole, cluster-wide. It writes every
# namespaced workload object, including exec, cp and scale, and cannot change
# RBAC, so the grant cannot extend itself.
#
# Expiry: count drops to 0 on any plan after emo_write_until, and a scheduled
# task removes this file and applies the stack at that time.

locals {
  emo_write_until = "2026-12-12T09:45:00Z"
}

resource "kubernetes_cluster_role_binding" "emo_temporary_write" {
  count = timecmp(plantimestamp(), local.emo_write_until) < 0 ? 1 : 0

  metadata {
    name = "temporary-write-kubernetes-power-users"
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
      "viktorbarzin.me/expires"      = replace(local.emo_write_until, ":", "-")
    }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "edit"
  }

  subject {
    kind      = "Group"
    name      = "kubernetes-power-users"
    api_group = "rbac.authorization.k8s.io"
  }
}
