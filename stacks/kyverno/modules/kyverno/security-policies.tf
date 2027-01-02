# =============================================================================
# Pod Security Policies
# =============================================================================
# Kyverno validate policies for pod security standards.
# Wave 1 (locked 2026-05-18, beads code-8ywc): deny-privileged-containers,
# deny-host-namespaces, restrict-sys-admin flipped from Audit → Enforce with
# a shared 32-namespace exclude list. require-trusted-registries followed on
# 2026-05-19 — also Enforce now, with an explicit registry allowlist (the
# `*/*` catch-all was removed so unknown registries fail closed at admission).
# To allow a new image source, add it to trusted_registry_patterns in
# image-conditions.tf.
# failurePolicy stays Ignore (set in each policy file, since the chart-level
# forceFailurePolicyIgnore is off) to prevent admission webhook failures
# from cascading.

# Shared namespace exclude list: 30 critical namespaces first listed for the
# Keel rollout (memory id=1970) + `frigate` (legitimately needs host access for
# camera RTSP). `keel` left the list when Keel was retired (2026-10-11).
locals {
  security_policy_exclude_namespaces = [
    "calico-system", "authentik", "vault", "cnpg-system", "dbaas",
    "monitoring", "traefik", "technitium", "mailserver", "kyverno",
    "metallb-system", "external-secrets", "proxmox-csi", "nfs-csi", "nvidia",
    "kube-system", "cloudflared", "crowdsec", "reverse-proxy", "reloader",
    "descheduler", "vpa", "redis", "sealed-secrets", "headscale",
    "xray", "infra-maintenance", "metrics-server", "tigera-operator", "frigate",
    # Additions discovered during wave 1 enforce flip — these contain workloads
    # that legitimately need privileged / hostNetwork / SYS_ADMIN:
    "kured",            # kured DaemonSet is privileged (manages node reboots)
    "default",          # etcd backup + defrag CronJobs use hostNetwork
    "changedetection",  # uses SYS_ADMIN for chromium sandbox
    "woodpecker",       # CI pipeline pods (wp-*) run privileged docker builds
    "android-emulator", # emulator pod is privileged for /dev/kvm (ADR-0001)
  ]
}

resource "kubectl_manifest" "policy_deny_privileged" {
  yaml_body = templatefile("${path.module}/policies/deny-privileged-containers.yaml", { exclude = jsonencode(local.security_policy_exclude_namespaces) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [helm_release.kyverno]
}

# `island` and `cold-start-controller` are excluded from this policy only.
# island-postgres, island-garage, island-proxy and the tunnel connectors use
# hostNetwork on dell-worker during a Maintenance window (ADR-0053). The
# Cold-start controller uses hostNetwork on k8s-master, so it reaches the API
# server and etcd's metrics before the CNI is up (ADR-0068). The privileged,
# sys-admin and registry policies keep the shared list, so these pods stay
# under them.
resource "kubectl_manifest" "policy_deny_host_namespaces" {
  yaml_body = templatefile("${path.module}/policies/deny-host-namespaces.yaml", { exclude = jsonencode(concat(local.security_policy_exclude_namespaces, ["island", "cold-start-controller"])) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [helm_release.kyverno]
}

resource "kubectl_manifest" "policy_restrict_capabilities" {
  yaml_body = templatefile("${path.module}/policies/restrict-sys-admin.yaml", { exclude = jsonencode(local.security_policy_exclude_namespaces) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [helm_release.kyverno]
}

# =============================================================================
# Image Pull Policy Governance
# =============================================================================
# Mutate imagePullPolicy to IfNotPresent for all containers with pinned tags
# (non-:latest). This prevents pods from getting stuck in ImagePullBackOff
# when the pull-through cache at 10.0.20.10 has transient failures.
# For :latest or untagged images, set to Always so stale images don't persist.
# Cloud's Project namespaces are left out (image-conditions.tf,
# pull_policy_namespace_selector): Cloud sets Always on images it holds no
# credential for, and IfNotPresent there would run an image another
# workload left on the node.

resource "kubectl_manifest" "policy_set_image_pull_policy" {
  yaml_body = templatefile("${path.module}/policies/set-image-pull-policy.yaml", { namespace_selector = jsonencode(local.pull_policy_namespace_selector) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [helm_release.kyverno]
}

resource "kubectl_manifest" "policy_require_trusted_registries" {
  yaml_body = templatefile("${path.module}/policies/require-trusted-registries.yaml", { exclude = jsonencode(local.security_policy_exclude_namespaces), prefixes = jsonencode(local.trusted_registry_prefixes) })

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
    precondition {
      condition     = alltrue([for p in local.trusted_registry_patterns : endswith(p, "*") && length(split("*", p)) == 2])
      error_message = "Each trusted_registry_patterns entry must be a prefix with exactly one trailing \"*\"."
    }
  }

  depends_on = [helm_release.kyverno]
}

# =============================================================================
# PolicyException: Trivy Operator node-collector
# =============================================================================
# The Trivy Operator (stacks/trivy-operator) runs one node-collector Job per
# node to read kubelet, etcd and CNI config for the infra assessment and CIS
# checks. Its pod template comes from trivy-kubernetes v0.9.1
# (pkg/jobs/template/node-collector.yaml), pinned by trivy-operator v0.35.0:
#   - hostPID: true                       -> blocked by deny-host-namespaces
#   - read-only hostPath mounts of /var/lib/{etcd,kubelet,kube-scheduler,
#     kube-controller-manager}, /etc/systemd, /lib/systemd, /etc/kubernetes,
#     /etc/cni/net.d                      -> no policy here covers hostPath
#   - runAsUser 0, privileged: false, allowPrivilegeEscalation: false,
#     capabilities drop ALL, readOnlyRootFilesystem
# So it needs exactly one exemption: hostPID. deny-privileged-containers and
# restrict-sys-admin already pass, and the image (ghcr.io/aquasecurity/
# node-collector) is on the trusted list.
#
# The Job is admitted first, so the autogen rule for Jobs needs the same
# exemption as the Pod rule. Scope is the trivy-system namespace and the
# node-collector-<hash> name the operator gives each Job and its Pod. Scan
# jobs (scan-vulnerabilityreport-*) do not match and stay fully enforced.
resource "kubectl_manifest" "policy_exception_trivy_node_collector" {
  yaml_body = file("${path.module}/policies/trivy-node-collector-hostpid.yaml")

  # Kind changed from the kyverno.io ClusterPolicy types: create the CEL
  # policy before deleting the old one, so admission is never uncovered.
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [helm_release.kyverno, kubectl_manifest.policy_deny_host_namespaces]
}

# =============================================================================
# PolicyException: Tetragon agent (network IDS phase 4b, stacks/tetragon)
# =============================================================================
# The Tetragon DaemonSet (chart 1.8.0) loads eBPF programs on every node:
#   - hostNetwork: true                 -> blocked by deny-host-namespaces
#   - SYS_ADMIN (+ SYS_PTRACE, ...)     -> blocked by restrict-sys-admin
#   - init container mount-bpf-fs is privileged (mounts bpffs on the host
#     when the agent itself is not privileged) -> deny-privileged-containers
# Scope is the `tetragon` DaemonSet and the pods it owns, in the tetragon
# namespace only; the operator Deployment and anything else there stay fully
# enforced. Tetragon is watch-only by decision (plan decision 11).
resource "kubectl_manifest" "policy_exception_tetragon_agent" {
  yaml_body = file("${path.module}/policies/tetragon-agent.yaml")

  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.policy_deny_host_namespaces,
    kubectl_manifest.policy_restrict_capabilities,
    kubectl_manifest.policy_deny_privileged,
  ]
}


# =============================================================================
# HTTP readiness probes (monitoring layers: per-app health)
# =============================================================================
# Per-app health is each pod's readiness probe plus PodStuckNotReady, so a
# workload without an HTTP readiness probe has no app-layer check. This policy
# never blocks: it warns at admission (Audit records nothing while policy
# reports are off). The standing check that names ingress-backed workloads
# is the ingress-readiness audit in stacks/monitoring
# (ingress_readiness_audit.tf, alert IngressBackendWithoutHttpReadiness).
# Excluded: cluster system namespaces, whose workloads serve no HTTP app, and
# Cloud's p-* namespaces (a matchCondition in the policy).
locals {
  http_readiness_exclude_namespaces = [
    "kube-system", "calico-system", "tigera-operator", "kyverno",
    "metallb-system", "cnpg-system", "proxmox-csi", "nfs-csi", "nvidia",
    "metrics-server", "descheduler", "vpa", "reloader", "sealed-secrets",
    "external-secrets", "kured", "trivy-system", "default",
  ]
}

resource "kubectl_manifest" "policy_require_http_readiness_probe" {
  yaml_body = templatefile("${path.module}/policies/require-http-readiness-probe.yaml", { exclude = jsonencode(local.http_readiness_exclude_namespaces) })

  depends_on = [helm_release.kyverno]
}
