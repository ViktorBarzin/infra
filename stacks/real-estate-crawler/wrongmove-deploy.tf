# Lets the Wrongmove deploy pipeline set images in namespace wrongmove.
#
# Woodpecker runs repo 7 (immovika/realestate-crawler) as the ServiceAccount
# woodpecker/ci-deploy-realestate-crawler (stacks/woodpecker/repo-accounts.tf),
# whose woodpecker-ci-deployer binding covers only namespace
# realestate-crawler. The new app lives in wrongmove, which this stack
# creates at the cutover, so its binding is here, created with the namespace:
# stacks/woodpecker cannot bind into a namespace that does not exist yet.
#
# The deploy-web step (realestate-crawler .woodpecker/deploy-web.sh) lists
# the Deployments and CronJobs, sets the new tag on every container of the
# app or OpenRent image, and waits for the Deployments to roll out. Until
# this binding exists its reads are Forbidden, which the step logs as
# "wrongmove not deployed yet, skipping". Setting an image changes neither
# replicas nor a CronJob's suspend, and this Role gives no other write.
resource "kubernetes_role" "wrongmove_ci_deploy" {
  metadata {
    name      = "woodpecker-ci-deploy-wrongmove"
    namespace = module.wrongmove.namespace
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "watch", "patch"]
  }
  # kubectl rollout status reads the Deployment's ReplicaSets.
  rule {
    api_groups = ["apps"]
    resources  = ["replicasets"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["batch"]
    resources  = ["cronjobs"]
    verbs      = ["get", "list", "patch"]
  }
}

resource "kubernetes_role_binding" "wrongmove_ci_deploy" {
  metadata {
    name      = "woodpecker-ci-deploy-wrongmove"
    namespace = module.wrongmove.namespace
  }
  subject {
    kind      = "ServiceAccount"
    name      = "ci-deploy-realestate-crawler"
    namespace = "woodpecker"
  }
  role_ref {
    kind      = "Role"
    name      = kubernetes_role.wrongmove_ci_deploy.metadata[0].name
    api_group = "rbac.authorization.k8s.io"
  }
}
