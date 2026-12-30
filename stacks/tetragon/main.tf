# Tetragon, watch-only (network IDS plan phase 4b,
# docs/plans/2026-11-10-network-ids.md; runbook docs/runbooks/network-ids.md).
#
# One agent per node records, through eBPF, which program in which pod started
# and which program opened a TCP connection to the internet. Nothing is enforced:
# no policy here, or anywhere else, may carry a Sigkill, Signal, Override or
# NotifyEnforcer action (plan decision 11).
#
# Path of an event: tetragon writes JSON to its export file on a tmpfs
# (/run/tetragon-export on the node), the node's Alloy tails that file and
# sends the lines over OTLP to the netsec Vector, which writes netsec.tetragon
# (30 days) on the claude-sessions ClickHouse.

locals {
  rg        = local.restart_groups.critical
  namespace = "tetragon"

  # Rollout stage. Empty means every node. Phase 4b started on k8s-node1 only
  # on 2026-11-10 (peak 275 MiB, 13m CPU, ~66 exec events a minute, measured
  # over 18 minutes) and was then widened to every node.
  nodes = []

  # Process starts in these namespaces are not exported: platform components
  # that exec constantly and run no third-party application code. "" is the
  # host itself (kubelet, containerd, systemd). Their outbound connects ARE
  # exported (the tcp_connect policy has no namespace filter).
  exec_quiet_namespaces = [
    "",
    "kube-system",
    "kube-public",
    "kube-node-lease",
    "calico-system",
    "tigera-operator",
    "metallb-system",
    "monitoring",
    "kyverno",
    "cnpg-system",
    "external-secrets",
    "sealed-secrets",
    "reloader",
    "descheduler",
    "kured",
    "nfs-csi",
    "proxmox-csi",
    "local-path-storage",
    "metrics-server",
    "nvidia",
    "trivy-system",
    "pvc-autoresizer",
    "netsec",
    "tetragon",
  ]

  # tcp_connect destinations that are NOT exported: ours and non-routable.
  quiet_destinations = [
    "127.0.0.0/8",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "100.64.0.0/10",
    "169.254.0.0/16",
    "::1/128",
    "fe80::/10",
    "fc00::/7",
    "2001:470:5a7f::/48",
    "2001:470:6f:43d::/64",
    "2001:470:6e:43d::/64",
  ]

  values = {
    # A tmpfs, not the chart's /var/log/tetragon on the node root disk. Until
    # 2026-12-10 every event was written twice to disk, to this file and by
    # the chart's export-stdout sidecar into /var/log/pods, ~22 GB/day across
    # the nodes. Alloy reads the file here (alloy.yaml in stacks/monitoring,
    # loki.source.file.netsec_tetragon_export). Events Alloy has not shipped
    # are lost on a node reboot; Viktor accepted that.
    exportDirectory = "/run/tetragon-export"
    # The agent DaemonSet; the operator takes its own key below.
    priorityClassName = local.rg.class
    # Annotation-based scrape (Prometheus kubernetes-pods job), metrics on 2112.
    podAnnotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/port"   = "2112"
    }
    affinity = length(local.nodes) == 0 ? {} : {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "kubernetes.io/hostname"
              operator = "In"
              values   = local.nodes
            }]
          }]
        }
      }
    }
    tetragon = {
      resources = {
        # 320Mi = node1 peak working set (275 MiB) x 1.1, rounded up to 64Mi.
        requests = { cpu = "20m", memory = "320Mi" }
        limits   = { memory = "768Mi" }
      }
      exportAllowList = jsonencode({ event_set = ["PROCESS_EXEC", "PROCESS_KPROBE"] })
      exportDenyList = join("\n", [
        jsonencode({ health_check = true }),
        jsonencode({ event_set = ["PROCESS_EXEC"], namespace = local.exec_quiet_namespaces }),
      ])
      # Labels and annotations differ per pod and would each become a JSON path.
      fieldFilters = jsonencode({
        fields = "process.pod.pod_labels,process.pod.pod_annotations,parent.pod.pod_labels,parent.pod.pod_annotations"
        action = "EXCLUDE"
      })
      # Keep obvious secrets out of the arguments column.
      redactionFilters = jsonencode({
        redact = ["(?i)(?:--?(?:password|passwd|pass|token|secret|api-key|apikey))(?:\\s+|=)(\\S+)"]
      })
      # The file lives in RAM and counts against this container's memory, so
      # at most 20 MB live + one 20 MB rotated file. Alloy tails only the live
      # file; the rotated one is kept for a manual look. 0 backups would mean
      # "keep all" in the rotation library, so 1 is the floor.
      exportFileMaxSizeMB  = 20
      exportFileMaxBackups = 1
      # The chart's own startup probe (the same gRPC check) allows about
      # 30 s, and it killed the agent 3 times right after a node boot
      # (2026-12-30, 26-33 s; 87 s on 12-26). 10 min to start; then liveness.
      # 6789 is the chart's healthGrpc.port.
      startupProbe = {
        grpc             = { port = 6789, service = "startup" }
        timeoutSeconds   = 60
        periodSeconds    = 10
        failureThreshold = 60
      }
    }
    # No export-stdout sidecar: it printed the export file into the pod log,
    # a second disk copy of every event. Alloy reads the file directly.
    export = {
      mode = ""
    }
    tetragonOperator = {
      priorityClassName = local.rg.class
      resources = {
        requests = { cpu = "10m", memory = "64Mi" }
        limits   = { memory = "128Mi" }
      }
    }
  }
}

resource "kubernetes_namespace" "tetragon" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "helm_release" "tetragon" {
  namespace = kubernetes_namespace.tetragon.metadata[0].name
  name      = "tetragon"

  repository = "oci://quay.io/cilium/charts"
  chart      = "tetragon"
  version    = "1.8.0"

  # A failed upgrade rolls back instead of leaving a release with no deployed revision.
  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = [yamlencode(local.values)]
}

# Outbound TCP connects to the internet: tcp_connect sees the socket in the pod's
# own network namespace, so the destination is the real one (Calico NATs the
# source later). Observe only: no matchActions.
resource "kubectl_manifest" "connect_policy" {
  depends_on = [helm_release.tetragon]

  yaml_body = yamlencode({
    apiVersion = "cilium.io/v1alpha1"
    kind       = "TracingPolicy"
    metadata = {
      name = "netsec-external-connect"
    }
    spec = {
      kprobes = [{
        call    = "tcp_connect"
        syscall = false
        args = [{
          index = 0
          type  = "sock"
        }]
        selectors = [{
          matchArgs = [{
            index    = 0
            operator = "NotDAddr"
            values   = local.quiet_destinations
          }]
        }]
      }]
    }
  })
}
