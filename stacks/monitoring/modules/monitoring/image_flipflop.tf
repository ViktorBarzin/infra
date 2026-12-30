# =============================================================================
# Image-ownership conflict detector
# =============================================================================
# Finds Deployments whose container image is being rewritten in a loop by two
# owners. Until 2026-10 that was most often Keel versus whatever declares the
# image (a Terraform helm_release, a raw kubernetes_deployment, the authentik
# server). Keel was retired on 2026-10-11 (software-currency cutover); the
# detector stays because the same loop can form between any two owners, for
# example a Renovate-managed Terraform pin and a CI job that runs
# `kubectl set image`, or Terraform and an operator.
#
# History: this was the BACKSTOP half of the 2026-08-16 fix. The preventive
# half was the Kyverno rule `keel-never-when-another-owner` (deleted with the
# Keel annotation policy in 2026-10). The job keys on observed BEHAVIOUR: a
# Deployment that produced >= 3 ReplicaSets in 24h AND put back an image set
# it had already replaced, at least twice (one return is a rollback, such as a
# Renovate bump the rails revert).
#
# Why it needs to exist at all: the fight is silent by construction. Each
# owner logs an ordinary update or reconcile, and neither knows the other
# exists. Every instance so far was found only via
# an unrelated downstream symptom — a flapping alert (prometheus-server, whose
# hourly restarts reset every alert `for:` timer), a dropped VPN tunnel
# (proxy-gw-1), or not at all: authentik/ak-outpost-public sat at deployment
# generation 497, being DOWNGRADED every ~4h, entirely unnoticed.
#
# Verified against live cluster state on 2026-08-16: 1,980 ReplicaSets scanned,
# exactly the three known offenders returned, no false positives. The detector's
# discrimination between a fight and ordinary deploy churn (monotonic upgrades,
# repeated identical images, container reordering, single rollbacks) is covered
# by image_flipflop_detect_test.py — run `python3 image_flipflop_detect_test.py`.
#
# Runs every 6 hours as task image-flipflop-detect of the Loop in the
# Pushgateway's pod (pushgateway_loop.tf); it was a CronJob until 2026-12-30.
# The detection window is 24h, so the period is about how fast a new fight
# surfaces, not about catching it at all.
#
# Memory is MEASURED, not guessed (2026-08-16): listing every ReplicaSet
# cluster-wide is 1,980 objects / ~18 MiB of JSON, and json.load peaks at
# ~75 MiB RSS, so the Loop container's limit keeps 192Mi for it. Under-sizing
# this is not cosmetic: the helm-unstick CronJob (retired 2026-12-28) was
# memcg-OOM-killed on every run at 96Mi and its `|| true` turned that into a
# silent empty result. Re-measure if the cluster's ReplicaSet count grows a
# lot (revisionHistoryLimit x deployment count).
# =============================================================================

# Read-only, and only ReplicaSets: the detector never needs pods, secrets or
# any write verb. It reads cluster-wide because an ownership fight can happen
# in any namespace. Bound to the Pushgateway's own ServiceAccount, because the
# detector runs in that pod's Loop; nothing else in the pod calls the
# Kubernetes API.
resource "kubernetes_cluster_role" "image_flipflop_detect" {
  metadata {
    name = "image-flipflop-detect"
  }
  rule {
    api_groups = ["apps"]
    resources  = ["replicasets"]
    verbs      = ["get", "list"]
  }
}

resource "kubernetes_cluster_role_binding" "image_flipflop_detect" {
  metadata {
    name = "image-flipflop-detect"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.image_flipflop_detect.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = local.pushgateway_service_account
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
}

resource "kubernetes_config_map" "image_flipflop_detect_script" {
  metadata {
    name      = "image-flipflop-detect-script"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "image_flipflop_detect.py" = file("${path.module}/image_flipflop_detect.py")
  }
}
