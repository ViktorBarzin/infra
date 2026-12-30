# Calico CNI
#
# Calico has underpinned this cluster's pod networking since 2024-07-30, installed
# as raw kubectl manifests (tigera-operator Deployment + CRDs + Installation CR).
# Bringing the full stack under Terraform is high-blast — the operator and its
# Deployment must never flap during node pressure or during any apply, because
# new pod scheduling breaks within ~seconds of a CNI outage.
#
# This stack (created 2026-04-18 Wave 5b) adopts the three namespaces only:
# calico-system, calico-apiserver, tigera-operator. The `tigera-operator`
# Deployment, the 20+ CRDs it manages, and the `Installation` CR itself are
# intentionally *not* adopted yet — they require a low-traffic window and a
# careful ignore_changes set to cover operator-generated defaults on the
# Installation CR. Follow-up tracked in beads code-3ad.
#
# The namespaces are safe to adopt (no networking impact — they're just label
# containers) and give TF an audit trail entry for the labels/tier Kyverno
# cares about.

# The one place this stack's restart group is chosen: calico-system and
# tigera-operator are both 1-critical. calico-system is excluded from Kyverno,
# so its classes come only from here.
locals {
  rg = local.restart_groups.critical
}

resource "kubernetes_namespace" "calico_system" {
  metadata {
    name = "calico-system"
    labels = merge({
      name = "calico-system"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode label on every namespace.
    # pod-security.kubernetes.io/* labels are applied by the tigera-operator
    # reconciler on calico-system + calico-apiserver for PSA 'privileged'.
    ignore_changes = [
      metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"],
      metadata[0].labels["pod-security.kubernetes.io/enforce"],
      metadata[0].labels["pod-security.kubernetes.io/enforce-version"],
      # tigera-operator v1.44 (Calico 3.33) labels the namespace it manages.
      metadata[0].labels["app.kubernetes.io/component"],
      metadata[0].labels["app.kubernetes.io/instance"],
      metadata[0].labels["app.kubernetes.io/managed-by"],
      metadata[0].labels["app.kubernetes.io/name"],
      metadata[0].labels["app.kubernetes.io/part-of"],
      metadata[0].labels["k8s-app"],
    ]
  }
}

# calico-apiserver namespace: no longer declared. From tigera-operator v1.42
# (Calico 3.32) the API server runs in calico-system and the operator deletes
# the calico-apiserver namespace, so declaring it made every apply recreate an
# empty namespace that the operator then removed again.
removed {
  from = kubernetes_namespace.calico_apiserver
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_namespace" "tigera_operator" {
  metadata {
    name = "tigera-operator"
    labels = merge({
      name = "tigera-operator"
      # Cluster networking's operator. Without a tier label Kyverno injects no
      # priority class, so the operator ran preemptible (found 2026-10-02).
      tier = local.tiers.core
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Wave 1 W1.6 (beads code-8ywc): observation phase via Calico GlobalNetworkPolicy
# `action: Log`. This is the supported primitive on Calico OSS v3.26 — the
# Calico-Enterprise FelixConfiguration.flowLogsFileEnabled approach is NOT
# accepted by the OSS CRD (verified 2026-05-19: "strict decoding error").
#
# How it works:
#   - GNP selects pods by namespaceSelector
#   - egress rule action=Log writes an iptables NFLOG entry that lands in the
#     kernel log / journald with prefix "calico-packet:" on each node
#   - Alloy DaemonSet already ships node-journal to Loki (job=node-journal)
#   - LogQL query: {job="node-journal"} |= "calico-packet" surfaces egress flows
#   - After ~1 week of observation, build the empirical per-namespace egress
#     allowlist; then flip the same GNP to [Allow specific dests, Deny rest]
#
# Started with `recruiter-responder` as the pilot on 2026-05-19; expanded
# 2026-05-19 to all tier 3+4 namespaces (per locked plan — tier 3-edge has
# 17 ns, tier 4-aux has 65 ns, all use Calico's WorkloadEndpoint policy
# path). Tier 0/1/2 stay out of observation in wave 1 (cluster infra +
# GPU workloads, deferred per the plan).
#
# `apply_only = true` on the kubectl_manifest means renaming the TF resource
# does NOT destroy the old GNP via TF — we kubectl delete the legacy pilot
# GNP after this applies to clean it up. (Tracked manually.)
resource "kubectl_manifest" "wave1_egress_observe_tier34" {
  yaml_body = yamlencode({
    apiVersion = "projectcalico.org/v3"
    kind       = "GlobalNetworkPolicy"
    metadata = {
      name = "wave1-egress-observe-tier34"
      annotations = {
        "security.viktorbarzin.me/wave"    = "1"
        "security.viktorbarzin.me/purpose" = "observe-then-enforce egress for tier 3-edge + 4-aux"
      }
    }
    spec = {
      order             = 2000
      selector          = "all()"
      namespaceSelector = "tier in {\"3-edge\", \"4-aux\"}"
      types             = ["Egress"]
      egress = [
        # The Log rule that used to come first was removed on 2026-11-03. The
        # observation it served finished with the 2026-09-04 snapshot
        # (docs/architecture/wave1-egress-observation-2026-09-04.md), and it
        # was still logging ~125k lines/h: rsyslog wrote each one twice
        # (syslog + kern.log) on every node root disk, all on the Proxmox
        # host's IOPS-bound sdc, and Loki took ~26 MB/h of it.
        #
        # The Allow stays, unchanged. Kubernetes egress NetworkPolicies in
        # tier 3-edge/4-aux namespaces rely on falling through to it (see
        # docs/agents/known-issues.md); deleting this policy would start
        # enforcing policies that have never been enforced.
        { action = "Allow" },
      ]
    }
  })
  apply_only = true
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z

# ---------------------------------------------------------------------------
# tigera-operator under Terraform via the official Helm chart (chart vX.Y.Z ==
# Calico vX.Y.Z). Manages ONLY the operator: installation.enabled=false keeps
# the live Installation CR operator-managed, so Helm NEVER touches the data
# plane (calico-node). Adopted in place at the running 3.26.1 (existing operator
# Deployment/SA/ClusterRole/ClusterRoleBinding pre-stamped with Helm ownership
# metadata 2026-06-19 — a transient migration step), then upgraded by bumping
# `version` one minor at a time: 3.26 -> 3.28 -> 3.30 (restores a SUPPORTED k8s
# 1.34 pairing) -> 3.31 -> 3.32 (supports k8s 1.36) -> 3.33 (supports k8s 1.37).
# CRDs: `helm upgrade` never touches the chart's crds/ dir (and from 3.32 the
# chart ships no CRDs at all), but the operator runs with -manage-crds=true
# (chart default manageCRDs), so the new operator applies its own Calico and
# operator.tigera.io CRDs on start. Upstream still recommends applying the new
# CRDs first (server-side, --force-conflicts); each hop's commit lists the
# command. Apply MANUALLY + supervised (watch calico-node roll,
# maxUnavailable:1); gate each hop on tigerastatus + calico-node 6/6 + new-pod
# networking (scripts/verify/run calico).
resource "helm_release" "tigera_operator" {
  name             = "calico"
  namespace        = kubernetes_namespace.tigera_operator.metadata[0].name
  create_namespace = false
  repository       = "https://docs.tigera.io/calico/charts"
  chart            = "tigera-operator"
  # Next hop: wait for a release that carries projectcalico/calico#14002
  # (v3.33.2 or v3.34.0; Viktor, 2026-12-29, no workaround, no backport).
  # Until then calico-kube-controllers' 10 s health check creates the tiers
  # default, kube-admin and kube-baseline without a get first: 0.29 rejected
  # creates/s (409), each one an etcd write. v3.33.1 still has it. After the
  # upgrade, apiserver_request_total{resource="tiers",verb="POST",code="409"}
  # should drop to about 0 (docs/agents/known-issues.md).
  version         = "v3.33.0"
  atomic          = true
  cleanup_on_fail = true

  values = [yamlencode({
    installation = { enabled = false }
    apiServer    = { enabled = false }
    # Goldmane (flow aggregator) + Whisker (observability UI), new in Calico
    # 3.30, are kept disabled IN HELM on purpose: on a helm UPGRADE their CRs
    # render before their crds/ (which helm skips on upgrade) -> "ensure CRDs
    # are installed first". We instead enable them via the operator CRs applied
    # directly below (kubectl_manifest) now that the CRDs exist — see ADR-0014.
    goldmane = { enabled = false }
    whisker  = { enabled = false }
    # The operator pod's class, from the namespace's restart group, so a pod
    # made at boot while Kyverno is down still carries it.
    priorityClassName = local.rg.class
    # Memory limit 1Gi. The operator's STARTUP spike (re-listing resources to
    # build informer caches) is what sizes it:
    #   2026-06-23: idle ~38Mi, the spike passed 256Mi and OOM-crashlooped,
    #     so the limit went to 512Mi.
    #   2026-11-10: idle 274-305Mi, the spike reached 459-470Mi. Pinned that
    #     close to 512Mi the kernel kept evicting and re-reading the operator's
    #     file pages (450 major faults/s, ~103 MB/s of disk reads for 10 min).
    #     The pod had landed on k8s-master during a kured drain of k8s-node3
    #     (it tolerates every taint), so the reads hit etcd's own disk:
    #     EtcdWalFsyncSlow fired at p99 0.98s and the operator lost its lease.
    # 1Gi leaves about 2x the spike. The request stays 512Mi, above steady
    # state. The data plane (calico-node) is unaffected by an operator restart.
    #
    # Requests explicit since 2026-10-02: with only a limit the pod had no CPU
    # request, so once this namespace got its tier ResourceQuota (which demands
    # requests) the operator could not be recreated until the tier LimitRange
    # appeared ~25 minutes later. Memory request = the old implicit value.
    resources = {
      requests = { cpu = "50m", memory = "512Mi" }
      limits   = { memory = "1Gi" }
    }
    # The operator tolerates every taint (chart default), so without this it
    # could land on an Opportunistic worker (ADR-0045). When that node goes
    # offline, the pod tolerates the unreachable taint too and stays bound to
    # it, and nothing reconciles Calico until the node returns.
    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "node-role.viktorbarzin.me/opportunistic"
              operator = "DoesNotExist"
            }]
          }]
        }
      }
    }
  })]

  # Leader election: renew the operator-lock Lease every 15s, not every 2s.
  # With client-go's defaults (lease 15s, renew deadline 10s, retry 2s) the
  # operator rewrote its Lease 0.5 times a second, one of the five 2s leases
  # that made up most of etcd's ~7.5 writes/s on 2026-12-10. The values are the
  # ones the controller-manager and scheduler ran from 2026-09 until their
  # leader election was turned off (60 > 45 > 15 * 1.2), and the 45s renew
  # deadline also rides out an etcd fsync stall that used to cost the lease.
  # Cost: after an operator crash the new pod waits up to 60s for the lease;
  # the data plane (calico-node) does not depend on the operator being up.
  # The chart has no value for extra operator args, so a post-renderer appends
  # them; it fails the apply if the chart's args block ever changes shape.
  postrender = {
    binary_path = "${path.module}/files/operator-args-postrender.sh"
    args = [
      "-leader-election-lease-duration=60s",
      "-leader-election-renew-deadline=45s",
      "-leader-election-retry-period=15s",
    ]
  }
}

# ---------------------------------------------------------------------------
# Goldmane + Whisker (Calico 3.30 OSS flow observability) — ADR-0014.
#
# Enabled via the operator CRs directly (NOT the Helm goldmane/whisker flags,
# which stay false above): the goldmanes/whiskers.operator.tigera.io CRDs are
# already installed (operator adopted them 2026-06-19), so we sidestep the
# helm-upgrade "CRs render before crds/" ordering issue by applying the CRs
# ourselves — the running operator reconciles them. Same kubectl_manifest
# pattern as the wave1 GNP above (no plan-time CRD requirement).
#
# Creating the Goldmane CR makes the operator re-render calico-node with the
# FELIX_FLOWLOGSGOLDMANESERVER env (operator auto-wires Felix — do NOT patch
# FelixConfiguration) => a supervised calico-node DaemonSet roll. Goldmane:
# Deployment + Service goldmane:7443 (gRPC/mTLS) in calico-system. Whisker:
# Deployment + Service whisker:8443 (HTTPS since Calico 3.33) in calico-system; its backend dials
# goldmane, so Goldmane must exist first (depends_on). notifications=Disabled
# so the UI does not call the external Tigera notifications endpoint.
#
# NOTE: durable Loki persistence is NOT these CRs. The Goldmane emitter is
# Calico Cloud/Enterprise-gated (no OSS knob to aim it at Loki), so the trail
# is a separate consumer of goldmane's gRPC Flows API (ADR-0014 / issue #58).
# Whisker alone is a ~60-min in-memory live view. Reversible: delete to disable.
#
# Priority class (2026-10-20): calico-system is excluded from Kyverno's
# inject-priority-class-from-restart-group, and the operator renders these
# Deployments without a class, so goldmane, whisker and both calico-apiserver
# pods ran at priority 0 and could be preempted by any other pod. The
# operator's per-component override sets it to critical.
resource "kubectl_manifest" "goldmane" {
  depends_on = [helm_release.tigera_operator]
  yaml_body = yamlencode({
    apiVersion = "operator.tigera.io/v1"
    kind       = "Goldmane"
    metadata   = { name = "default" }
    spec = {
      goldmaneDeployment = {
        spec = { template = { spec = { priorityClassName = local.rg.class } } }
      }
    }
  })
}

resource "kubectl_manifest" "whisker" {
  depends_on = [kubectl_manifest.goldmane]
  yaml_body = yamlencode({
    apiVersion = "operator.tigera.io/v1"
    kind       = "Whisker"
    metadata   = { name = "default" }
    spec = {
      notifications = "Disabled"
      whiskerDeployment = {
        spec = { template = { spec = { priorityClassName = local.rg.class } } }
      }
    }
  })
}

# Dual-stack pod addressing (docs/plans/2026-11-02-cluster-dual-stack.md, phase 3).
# The Installation CR stays operator-owned (Helm installation.enabled=false,
# bead code-3ad); this applies over the existing object and carries only the
# pool list, the IPv6 autodetection and the pod-start wait for Felix
# (linuxPolicySetupTimeoutSeconds), the same way the APIServer CR below is
# adopted for one field. The ipPools list is atomic and the operator deletes
# owned pools missing from it, so the IPv4 entry is the live one copied in full,
# defaulted fields included, and the IPv6 entry spells out the same defaults so
# the drift check stays quiet. ULA prefix: private, never routed outside the
# cluster, so pod outbound stays IPv4 (RFC 6724). IPv6 autodetection takes the
# node's public VLAN 20 address (playbooks/k8s-node-ipv6.yml).
resource "kubectl_manifest" "installation_dual_stack" {
  depends_on = [helm_release.tigera_operator]
  # Destroying this resource deletes the Installation, which removes Calico
  # from every node. To stop managing it, use `terraform state rm`.
  lifecycle {
    prevent_destroy = true
  }
  yaml_body = yamlencode({
    apiVersion = "operator.tigera.io/v1"
    kind       = "Installation"
    metadata   = { name = "default" }
    spec = {
      calicoNetwork = {
        ipPools = [
          {
            name                  = "default-ipv4-ippool"
            cidr                  = "10.10.0.0/16"
            blockSize             = 26
            encapsulation         = "VXLANCrossSubnet"
            natOutgoing           = "Enabled"
            nodeSelector          = "all()"
            allowedUses           = ["Workload", "Tunnel"]
            assignmentMode        = "Automatic"
            disableBGPExport      = false
            disableNewAllocations = false
          },
          {
            name                  = "default-ipv6-ippool"
            cidr                  = "fd62:f088:7d06:100::/56"
            blockSize             = 122
            encapsulation         = "VXLANCrossSubnet"
            natOutgoing           = "Disabled"
            nodeSelector          = "all()"
            allowedUses           = ["Workload", "Tunnel"]
            assignmentMode        = "Automatic"
            disableBGPExport      = false
            disableNewAllocations = false
          },
        ]
        nodeAddressAutodetectionV6 = { cidrs = ["2001:470:5a7f:20::/64"] }
        # The Calico CNI holds a new pod's containers until Felix has programmed
        # the pod's interface (its endpoint status file appears), for at most
        # this many seconds, then starts them anyway. Without the wait the
        # containers start first, and when many CronJob pods start together at
        # :00 or :30, Felix takes up to 20 s to program each one (iptables
        # applies of 1-3 s queue up). The pod's first packets, nearly always
        # its DNS lookup, are dropped and short jobs fail with "Could not
        # resolve host" (netsec CronJobs, 2026-12-08). Measured over 24 h:
        # 5,833 new pods, p50 0.5 s, p99 6.3 s, max 19.8 s.
        linuxPolicySetupTimeoutSeconds = 30
      }
      # No FlexVolume driver: this drops calico-node's flexvol-driver init
      # container. Only Istio's app-layer policy uses it, and no pod here
      # mounts a flexVolume. On the 2026-12-26 cold boot that init container
      # took 2m23s on k8s-node5, and a node keeps its network-unavailable
      # taint until all of calico-node's init containers finish (infra#329).
      flexVolumePath = "None"
      # No Calico CSI driver: this removes the csi-node-driver DaemonSet (one
      # pod per node, about 200 MiB in all). The driver exists only for
      # Dikastes, Calico's app-layer policy sidecar. On 2026-12-28 no pod
      # mounted a csi.tigera.io volume, no FelixConfiguration set
      # policySyncPathPrefix, and the ApplicationLayer CRD was not installed.
      kubeletVolumePluginPath = "None"
      # A CPU request for calico-node. The operator renders the container with
      # no resources, so its cgroup gets the minimum CPU weight, and on a
      # saturated node Felix starves: on 2026-12-29 chess-coach-engine (~6
      # cores on a 1-CPU request) filled k8s-node5, Felix's dataplane loop
      # took up to 2m25s, its health probe timed out and calico-node went
      # not Ready (CalicoNodeNotReady). 250m covers its normal use: over 14
      # days the per-pod p99 was 0.10-0.27 cores and the peak 0.37. No limit
      # (cluster-wide no-CPU-limits rule, docs/agents/resources.md). The
      # memory request, 192Mi, is the median per-pod 14-day p95 working set
      # (171 MiB) rounded up, so the scheduler counts what calico-node uses;
      # no memory limit, an OOM kill here takes the node's networking down.
      # Changing this rolls calico-node, one node at a time.
      calicoNodeDaemonSet = {
        spec = { template = { spec = { containers = [{
          name      = "calico-node"
          resources = { requests = { cpu = "250m", memory = "192Mi" } }
        }] } } }
      }
    }
  })
}

# Pod MTU on dell-worker, the first Opportunistic worker (ADR-0045). It
# reaches the cluster from London through the WireGuard tunnel, whose path MTU
# is 1200 bytes. Felix auto-detects the MTU from the host's own interfaces
# (Wi-Fi, 1500), so without this its pods would get 1450 and every large
# packet would be fragmented in the tunnel.
#
# The pod MTU is 1280, not the 1150 the tunnel fits without fragmenting
# (1200 less 50 bytes of VXLAN): every pod in this cluster has an IPv6
# address, and Linux turns IPv6 off on an interface below 1280, so at 1150
# the Calico CNI cannot set up a pod at all ("failed to disable DAD for
# eth0"). Calico's VXLAN device leaves DF unset, so a 1280-byte pod packet
# (1330 with VXLAN) is fragmented at the tunnel and arrives; checked from the
# Dell with 20 pings each at 1200, 1330 and 1430 bytes, no loss.
#
# The Installation's calicoNetwork.mtu is cluster-wide and stays unset here, so
# the cni-config carries mtu 0 and each node takes its pod MTU from the file
# Felix writes, /var/lib/calico/mtu (1430 on the Sofia nodes: 1500 less the
# IPv6 VXLAN header). Felix writes the smallest MTU of the encapsulations in
# use, so both are 1280. A FelixConfiguration named node.<node> is Felix's
# per-node override of the `default` one, and calico-node sets no MTU
# environment variable that would take precedence. This is keyed on the node
# name, not on the opportunistic label, because the MTU belongs to the path
# to London, not to the role. It only changes pods on dell-worker: Sofia pods
# keep 1430, and TCP settles on the smaller MSS that the Dell side announces.
resource "kubectl_manifest" "felix_dell_worker_mtu" {
  depends_on = [helm_release.tigera_operator]
  yaml_body = yamlencode({
    apiVersion = "projectcalico.org/v3"
    kind       = "FelixConfiguration"
    metadata   = { name = "node.dell-worker" }
    spec = {
      vxlanMTU   = 1280
      vxlanMTUV6 = 1280
    }
  })
}

# The APIServer CR "default" was created by hand with an empty spec in 2024
# and was not in Terraform until 2026-10-20, when it was adopted here only to
# carry the priority class above (kubectl_manifest applies over the existing
# object; nothing else in its spec changes).
resource "kubectl_manifest" "apiserver" {
  depends_on = [helm_release.tigera_operator]
  yaml_body = yamlencode({
    apiVersion = "operator.tigera.io/v1"
    kind       = "APIServer"
    metadata   = { name = "default" }
    spec = {
      apiServerDeployment = {
        spec = { template = { spec = { priorityClassName = local.rg.class } } }
      }
    }
  })
}

# Since Calico 3.33 the operator puts calico-system behind its own tier
# (`calico-system`, order 100, end-of-tier Deny) with a `default-deny` policy.
# Its `kube-controller-access` policy admits the metrics port 9094 only from
# Tigera's own Prometheus (namespace tigera-prometheus), so our Prometheus in
# `monitoring` timed out and ScrapeTargetDown fired from 2026-10-12. A
# Kubernetes NetworkPolicy would never be reached (the tier denies first), so
# this allow lives in the same tier, next to the operator's policies rather
# than editing them (the operator reverts edits).
resource "kubectl_manifest" "allow_prometheus_kube_controllers_metrics" {
  yaml_body = yamlencode({
    apiVersion = "projectcalico.org/v3"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "calico-system.allow-prometheus-kube-controllers-metrics"
      namespace = "calico-system"
    }
    spec = {
      tier     = "calico-system"
      order    = 1000
      selector = "k8s-app == 'calico-kube-controllers'"
      types    = ["Ingress"]
      ingress = [{
        action   = "Allow"
        protocol = "TCP"
        source = {
          namespaceSelector = "kubernetes.io/metadata.name == 'monitoring'"
          selector          = "app.kubernetes.io/name == 'prometheus' && app.kubernetes.io/component == 'server'"
        }
        destination = { ports = [9094] }
      }]
    }
  })
}

# ---------------------------------------------------------------------------
# Gated public ingress for the Whisker UI (infra #57 / ADR-0014).
#
# whisker.viktorbarzin.me -> whisker-ui:8443 (HTTPS), Authentik-gated (auth="required":
# Whisker ships NO own login — it's an admin observability UI, so Authentik
# forward-auth is the only gate between strangers and the flow view). The
# operator replicated `tls-secret` into calico-system already.
#
# TWO coupled pieces are required because the operator's own `whisker`
# NetworkPolicy (owned by the Whisker CR above) sets policyTypes:[Ingress]
# with NO ingress rules => default-deny on ingress to the whisker pod. The
# additive NP below ORs in a Traefik allow (k8s NetworkPolicies are additive
# across policies selecting the same pod), so we never edit the operator NP.
#
# Port history: Whisker served plain HTTP on 8081 until the Calico 3.33
# upgrade (2026-10-12). Since then the operator's `whisker` Service exposes only
# 8443 and the pod serves HTTPS there with an operator-issued certificate, so
# the ingress pointed at a port that no longer existed and Traefik logged
# "service port not found" from 2026-10-13. The operator owns that Service and
# rewrites it, so Traefik reaches the pod through `whisker-ui` below, a Service
# of our own that carries the HTTPS scheme and the insecure-skip-verify
# transport (the certificate is signed by the operator's private CA).
resource "kubernetes_service" "whisker_ui" {
  metadata {
    name      = "whisker-ui"
    namespace = "calico-system"
    annotations = {
      "traefik.ingress.kubernetes.io/service.serversscheme"    = "https"
      "traefik.ingress.kubernetes.io/service.serverstransport" = "traefik-insecure-skip-verify@kubernetescrd"
    }
  }
  spec {
    selector = { "k8s-app" = "whisker" }
    port {
      name        = "https"
      port        = 8443
      target_port = 8443
      protocol    = "TCP"
    }
  }
}

module "ingress_whisker" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = "calico-system"
  name            = "whisker"
  service_name    = kubernetes_service.whisker_ui.metadata[0].name
  port            = 8443
  auth            = "required"
  tls_secret_name = "tls-secret"
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/name"        = "Whisker"
    "gethomepage.dev/description" = "Calico flow observability (who-talks-to-whom)"
    "gethomepage.dev/icon"        = "mdi-graph-outline"
    "gethomepage.dev/group"       = "Infrastructure"
  }
}

# Since Calico 3.33 the operator puts calico-system behind its own Calico tier
# (`calico-system`, end-of-tier Deny), evaluated before Kubernetes
# NetworkPolicies, and its `calico-system.whisker` policy selects the whisker
# pod with Ingress and no ingress rules. So Traefik's traffic is dropped in
# that tier and the Kubernetes policy below is never reached. This allow sits
# in the same tier, next to the operator's policy (same pattern as the
# Prometheus -> kube-controllers allow above).
resource "kubectl_manifest" "allow_traefik_whisker" {
  yaml_body = yamlencode({
    apiVersion = "projectcalico.org/v3"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "calico-system.allow-traefik-whisker"
      namespace = "calico-system"
    }
    spec = {
      tier     = "calico-system"
      order    = 1000
      selector = "k8s-app == 'whisker'"
      types    = ["Ingress"]
      ingress = [{
        action   = "Allow"
        protocol = "TCP"
        source = {
          namespaceSelector = "kubernetes.io/metadata.name == 'traefik'"
        }
        destination = { ports = [8443] }
      }]
    }
  })
}

# Additive NetworkPolicy: permit Traefik -> whisker:8443. Kept for the case
# where the calico-system tier goes away; today the tier policy above decides. ORs with the
# operator's default-deny `whisker` NP (selecting the same pod) so Traefik
# can reach the UI without touching the operator-owned policy.
resource "kubernetes_network_policy_v1" "whisker_allow_traefik" {
  metadata {
    name      = "whisker-allow-traefik"
    namespace = "calico-system"
  }
  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name" = "whisker"
      }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "traefik"
          }
        }
      }
      ports {
        port     = "8443"
        protocol = "TCP"
      }
    }
  }
}

# Additive egress NetworkPolicy: permit whisker -> the kube-dns ClusterIP for DNS.
#
# ROOT CAUSE of the 2026-06-28 "Whisker UI empty" incident: the operator's own
# `whisker` NetworkPolicy is policyTypes:[Ingress,Egress] and its egress allows
# DNS only to the kube-dns *pods* (podSelector k8s-app=kube-dns). But
# whisker-backend resolves `goldmane...svc` via the kube-dns *ClusterIP*
# (10.96.0.10), and Calico drops UDP DNS to a ClusterIP under a podSelector-only
# egress rule (verified: from whisker's netns, ClusterIP DNS = 100% timeout
# while direct kube-dns pod-IP DNS = OK; a pod with no egress policy resolves
# fine). whisker-backend resolves once in the brief startup window before the
# policy programs, establishes its long-lived gRPC stream, and only re-resolves
# when that stream breaks — at which point the blocked ClusterIP DNS wedges its
# Go resolver and the UI goes empty (the durable aggregator, in its own
# unrestricted namespace, is unaffected). k8s egress policies are additive, so
# this ORs in an allow for the ClusterIP; the operator NP is left untouched.
# (Empirically: adding this ipBlock rule flips ClusterIP DNS from 100% fail to
# 100% ok.) See docs/runbooks/goldmane-flow-trail.md.
resource "kubernetes_network_policy_v1" "whisker_allow_dns_clusterip" {
  metadata {
    name      = "whisker-allow-dns-clusterip"
    namespace = "calico-system"
  }
  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name" = "whisker"
      }
    }
    policy_types = ["Egress"]
    egress {
      # 10.96.0.10 is the kube-dns ClusterIP (cluster invariant — service CIDR
      # 10.96.0.0/12, DNS always .10; the same IP CoreDNS/Technitium configs pin).
      to {
        ip_block {
          cidr = "10.96.0.10/32"
        }
      }
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Whisker self-heal watchdog (ADR-0014; added 2026-06-28 after a live incident).
#
# BACKSTOP. The REAL fix is kubernetes_network_policy_v1.whisker_allow_dns_clusterip
# above (it unblocks the root-cause ClusterIP DNS). This watchdog stays as
# defense-in-depth: whisker-backend has NO operator liveness probe, so if its
# long-lived goldmane gRPC stream ever wedges for any OTHER reason (the Go
# resolver spams `failed to stream flows` / `code = Unavailable` and never
# reconnects -> empty UI, while the durable aggregator in its own namespace is
# unaffected), nothing else would restart it. Whisker is operator-managed
# (Whisker CR) so we can't inject a probe; this is the supported-pattern
# alternative. With the DNS fix in place it should rarely, if ever, fire.
#
# It restarts the pod ONLY when the wedged signature is present AND Goldmane is
# Ready (so a real Goldmane outage doesn't cause restart-thrash). A fresh pod
# reconnects cleanly. See docs/runbooks/goldmane-flow-trail.md.
resource "kubernetes_service_account" "whisker_watchdog" {
  metadata {
    name      = "whisker-watchdog"
    namespace = kubernetes_namespace.calico_system.metadata[0].name
  }
}

# Namespaced Role (least privilege — only calico-system): read pod logs to
# detect the wedge, delete the whisker pod to heal it.
resource "kubernetes_role" "whisker_watchdog" {
  metadata {
    name      = "whisker-watchdog"
    namespace = kubernetes_namespace.calico_system.metadata[0].name
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
}

resource "kubernetes_role_binding" "whisker_watchdog" {
  metadata {
    name      = "whisker-watchdog"
    namespace = kubernetes_namespace.calico_system.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.whisker_watchdog.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.whisker_watchdog.metadata[0].name
    namespace = kubernetes_namespace.calico_system.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "whisker_watchdog" {
  metadata {
    name      = "whisker-watchdog"
    namespace = kubernetes_namespace.calico_system.metadata[0].name
  }
  spec {
    schedule                      = "23 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    concurrency_policy            = "Forbid"
    job_template {
      metadata {
        name = "whisker-watchdog"
      }
      spec {
        template {
          metadata {
            name = "whisker-watchdog"
          }
          spec {
            priority_class_name  = local.rg.class
            service_account_name = kubernetes_service_account.whisker_watchdog.metadata[0].name
            container {
              name  = "watchdog"
              image = "bitnami/kubectl:latest@sha256:dcd171e373cc4d94003388f7f63aa95a67ec17aef68cdb65f122ee324d72da3f"
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                NS=calico-system
                # Don't thrash if Goldmane itself is down — that's not a whisker bug.
                if ! kubectl -n "$NS" get pod -l k8s-app=goldmane \
                     -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True; then
                  echo "goldmane not Ready — skipping (not a whisker problem)"; exit 0
                fi
                ERRS=$(kubectl -n "$NS" logs -l k8s-app=whisker -c whisker-backend --since=11m --tail=500 2>/dev/null \
                  | grep -cE 'failed to stream flows|failed to list filter hints|code = Unavailable|i/o timeout' || true)
                ERRS=$${ERRS:-0}
                if [ "$ERRS" -ge 10 ]; then
                  echo "whisker-backend WEDGED: $ERRS goldmane-connection errors in 11m — restarting whisker pod"
                  kubectl -n "$NS" delete pod -l k8s-app=whisker --ignore-not-found
                else
                  echo "whisker-backend healthy: $ERRS goldmane-connection errors in 11m"
                fi
              EOT
              ]
            }
            restart_policy = "Never"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}
