# =============================================================================
# Ingress-readiness audit
# =============================================================================
# Names the Deployments and StatefulSets behind a Traefik route (Ingress or
# IngressRoute) that have no HTTP readiness probe. Per-app health is the
# readiness probe plus PodStuckNotReady, so an ingress-backed app without an
# HTTP probe has no app-layer check. Alert: IngressBackendWithoutHttpReadiness
# (alert_rules/k8s-health.yaml). Script and exemptions:
# ingress_readiness_audit.py; tests: ingress_readiness_audit_test.py.
#
# Why a script and not Kyverno or kube-state-metrics: kube-state-metrics
# exports no probe fields and no Service selectors, so PromQL cannot tell
# which workload backs an ingress. Kyverno's policy reports and background
# scans are switched off for etcd load (stacks/kyverno, 2026-06 and
# 2026-09), and its metrics carry no resource name. The Kyverno policy
# require-http-readiness-probe (stacks/kyverno) warns at admission; this
# audit is the standing check that names each workload.
#
# Runs every 6 hours as task ingress-readiness-audit of the Loop in the
# Pushgateway's pod (pushgateway_loop.tf).
# =============================================================================

# Read-only lists of what the audit joins: routes, Services and workloads.
resource "kubernetes_cluster_role" "ingress_readiness_audit" {
  metadata {
    name = "ingress-readiness-audit"
  }
  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingresses"]
    verbs      = ["list"]
  }
  rule {
    api_groups = ["traefik.io"]
    resources  = ["ingressroutes"]
    verbs      = ["list"]
  }
  rule {
    api_groups = [""]
    resources  = ["services"]
    verbs      = ["list"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "statefulsets"]
    verbs      = ["list"]
  }
}

resource "kubernetes_cluster_role_binding" "ingress_readiness_audit" {
  metadata {
    name = "ingress-readiness-audit"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.ingress_readiness_audit.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = local.pushgateway_service_account
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
}

resource "kubernetes_config_map" "ingress_readiness_audit_script" {
  metadata {
    name      = "ingress-readiness-audit-script"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "ingress_readiness_audit.py" = file("${path.module}/ingress_readiness_audit.py")
  }
}
