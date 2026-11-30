variable "tls_secret_name" {}
variable "tier" { type = string }

module "tls_secret" {
  source          = "../../../../modules/kubernetes/setup_tls_secret"
  namespace       = kubernetes_namespace.nvidia.metadata[0].name
  tls_secret_name = var.tls_secret_name
}

resource "kubernetes_namespace" "nvidia" {
  metadata {
    name = "nvidia"
    labels = {
      "istio-injection" : "disabled"
      tier                                    = var.tier
      "resource-governance/custom-quota"      = "true"
      "resource-governance/custom-limitrange" = "true"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Custom LimitRange — overrides Kyverno tier-2-gpu default (1Gi per container)
# which was inflating NVIDIA operator init container requests by ~2.5Gi total.
# Init containers do quick validation checks and need minimal memory.
resource "kubernetes_limit_range" "nvidia_defaults" {
  metadata {
    name      = "tier-defaults"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
  spec {
    limit {
      type = "Container"
      default = {
        memory = "128Mi"
      }
      default_request = {
        cpu    = "50m"
        memory = "128Mi"
      }
      max = {
        memory = "16Gi"
      }
    }
  }
}

resource "kubernetes_resource_quota" "nvidia_quota" {
  metadata {
    name      = "tier-quota"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
  spec {
    hard = {
      "limits.memory"   = "48Gi"
      "requests.cpu"    = "8"
      "requests.memory" = "12Gi"
      pods              = "40"
    }
  }
}

# Apply GPU taint dynamically based on NFD-discovered GPU nodes. The
# NFD label `feature.node.kubernetes.io/pci-10de.present=true` is
# auto-applied on any node with an NVIDIA PCI device (vendor 0x10de),
# so the taint follows the card if it moves between nodes. Workload
# nodeSelectors key off `nvidia.com/gpu.present=true` (applied by
# gpu-feature-discovery once the operator is up).
resource "null_resource" "gpu_node_config" {
  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      for node in $(kubectl get nodes -l feature.node.kubernetes.io/pci-10de.present=true -o jsonpath='{.items[*].metadata.name}'); do
        # `kubectl taint --overwrite` keys on key+EFFECT, so setting
        # PreferNoSchedule does NOT replace an existing nvidia.com/gpu:NoSchedule
        # taint; the two would coexist and the hard one would still win. Remove
        # any NoSchedule first, then set PreferNoSchedule. Both idempotent.
        kubectl taint nodes "$node" nvidia.com/gpu:NoSchedule- 2>/dev/null || true
        kubectl taint nodes "$node" nvidia.com/gpu=true:PreferNoSchedule --overwrite
      done
    EOT
  }

  # Soft taint, so the GPU node can take overflow during a drain (2026-11-02).
  #
  # History: the taint was PreferNoSchedule until 2026-07-19, then NoSchedule
  # (code-j3tx), because after the 2026-07-18 power-outage reboot non-GPU pods
  # filled node1's memory requests and left frigate and llama-swap Pending for
  # ~3h. The hard taint fixed that, but it also took node1's ~25 GiB of free
  # requests out of the pool a drain can use. The four untainted workers have
  # less free than one of them holds, so the 2026-11-01 k8s upgrade left ~100
  # pods Pending and 51 deployments down while each worker drained.
  #
  # What now protects the GPU tenants instead: every GPU pod runs at
  # priorityClass gpu-workload (1,200,000, PreemptLowerPriority), so if
  # overflow pods fill node1 a Pending GPU pod preempts the lowest-priority
  # ones. The tv Transcoder runs one above it, at gpu-workload-first
  # (1,300,000, since 2026-11-30). PreferNoSchedule also keeps non-GPU pods off node1
  # whenever another node fits them, so in normal operation it stays GPU-only.
  # Overflow pods that land on node1 during a drain stay there until their next
  # restart; nothing moves them back.
  #
  # DaemonSets tolerate the taint already (the 8 non-tolerating system
  # DaemonSets gained an nvidia.com/gpu toleration in July), and a NoSchedule
  # toleration does not match a PreferNoSchedule taint, which only affects
  # scoring, so GPU tenants (pinned by nodeSelector) are unaffected.
  triggers = {
    namespace    = kubernetes_namespace.nvidia.metadata[0].name
    command_hash = "dynamic-taint-v4-prefernoschedule-remove-hard"
  }
}

# The device plugin is pointed at this ConfigMap by the top-level
# `devicePlugin.config` block in values.yaml (name + default key `any`), so
# the ClusterPolicy carries it through Helm. Before 2026-10-09 that block sat
# under `driver:` and was ignored; a manual `kubectl patch` of the
# ClusterPolicy was what actually kept time-slicing on. No patch is needed now.

resource "kubernetes_config_map" "time_slicing_config" {
  metadata {
    name      = "time-slicing-config"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }

  data = {
    any = <<-EOF
      flags:
        migStrategy: none
      sharing:
        timeSlicing:
          renameByDefault: false
          failRequestsGreaterThanOne: false
          resources:
            - name: nvidia.com/gpu
              replicas: 100
    EOF
  }
  depends_on = [kubernetes_namespace.nvidia]
}

resource "helm_release" "nvidia-gpu-operator" {
  namespace = kubernetes_namespace.nvidia.metadata[0].name
  name      = "nvidia-gpu-operator"

  repository      = "https://helm.ngc.nvidia.com/nvidia"
  chart           = "gpu-operator"
  atomic          = true
  cleanup_on_fail = true
  # Pinned since 2026-05-17, when k8s-node1 had been upgraded to Ubuntu 26.04
  # and the operator (v25.10.1 and v26.3.1 alike) built
  # `driver:<version>-ubuntu26.04` image tags that NVIDIA does not publish.
  # The node was mitigated rather than the chart: kernel rolled back to
  # 6.8.0-117-generic and apt-held, /etc/os-release replaced with the 24.04
  # content, so NFD and the node report Ubuntu 24.04.4 / 6.8.0-117-generic
  # and the ubuntu24.04 driver image is used. Chart v26.7.1 (2026-10-10)
  # takes the OS for the driver tag from the NFD label, which still says
  # 24.04, and was tested against that setup with the 570.195.03 driver pin
  # in values.yaml. Bumping the driver is a separate step with its own GPU
  # outage. See docs/known-issues.md and post-mortem
  # 2026-05-17-gpu-driver-ubuntu2604-mismatch.md.
  # Every chart bump also changes the helm.sh/chart label on the driver
  # DaemonSet, which is OnDelete with driver.upgradePolicy.autoUpgrade off,
  # so the ClusterPolicy stays notReady on state-driver until the driver pod
  # is restarted. null_resource.roll_driver_on_chart_bump below does that
  # restart in the same apply, so Renovate bumps pass the rails (infra#200;
  # v26.7.2 and v26.7.3 were both reverted for this). Expect 4-10 minutes
  # without GPU per chart bump.
  version = "v26.7.3"
  timeout = 6000

  values     = [templatefile("${path.module}/values.yaml", {})]
  depends_on = [kubernetes_config_map.time_slicing_config]
}

# The driver DaemonSet is OnDelete (the operator sets it; autoUpgrade is off so
# a driver *version* change stays a supervised step). A chart bump changes only
# the helm.sh/chart label in its template, but the pod never rolls by itself and
# the ClusterPolicy stays notReady. This step waits for the operator to rewrite
# the template with the new chart label, deletes only driver pods whose label
# differs, and waits until the replacement is Ready, so the verify that follows
# sees a converged stack. It is a no-op when the pods already match.
resource "null_resource" "roll_driver_on_chart_bump" {
  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      ns=${kubernetes_namespace.nvidia.metadata[0].name}
      ds=nvidia-driver-daemonset
      want="gpu-operator-${helm_release.nvidia-gpu-operator.version}"
      deadline=$((SECONDS + 900))
      until [ "$(kubectl -n "$ns" get ds "$ds" -o jsonpath='{.spec.template.metadata.labels.helm\.sh/chart}' 2>/dev/null)" = "$want" ]; do
        [ $SECONDS -lt $deadline ] || { echo "driver DaemonSet template never reached $want"; exit 1; }
        sleep 10
      done
      desired=$(kubectl -n "$ns" get ds "$ds" -o jsonpath='{.status.desiredNumberScheduled}')
      [ "$${desired:-0}" -gt 0 ] || { echo "no GPU node schedules $ds; nothing to roll"; exit 0; }
      kubectl -n "$ns" get pods -l app="$ds" \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.helm\.sh/chart}{"\n"}{end}' |
        while read -r pod chart; do
          if [ "$chart" != "$want" ]; then
            echo "restarting $pod ($chart -> $want)"
            kubectl -n "$ns" delete pod "$pod" --wait=false
          fi
        done
      deadline=$((SECONDS + 1800))
      while :; do
        ready=$(kubectl -n "$ns" get pods -l "app=$ds,helm.sh/chart=$want" \
          -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c '^True$' || true)
        [ "$ready" -ge "$desired" ] && break
        [ $SECONDS -lt $deadline ] || { echo "driver pods on $want not Ready after 30 min"; exit 1; }
        sleep 15
      done
      echo "driver DaemonSet on $want: $ready/$desired Ready"
    EOT
  }
  triggers = {
    chart_version = helm_release.nvidia-gpu-operator.version
    command_hash  = "roll-driver-on-chart-bump-v1"
  }
}

# CONSOLIDATED 2026-07-18 (Viktor: "fix the nvidia issues, consolidate tf"):
# the standalone `nvidia-exporter` dcgm-exporter Deployment was REMOVED. It was
# redundant with the GPU-operator's own `nvidia-dcgm-exporter` (both dcgm-exporter
# on the same time-sliced T4) and crashlooped fighting over DCGM's exclusive
# profiling module after the 2026-07-18 reboot changed init order
# ("Profiling module returned an unrecoverable error"; post-mortem
# docs/post-mortems/2026-07-18-sofia-power-outage-unclean-shutdown.md, bead
# code-9d5p). The Service below now points at the operator's dcgm-exporter pods
# (app=nvidia-dcgm-exporter, :9400), which serve the same device-level metrics
# incl. the four HA-Sofia tesla_t4_gpu_* fields (GPU_TEMP/POWER_USAGE/GPU_UTIL/
# FB_USED, verified live). The Service + ingress keep the stable endpoint so the
# HA REST sensors + the Prometheus scrape need no repointing.

resource "kubernetes_service" "nvidia-exporter" {
  metadata {
    name      = "nvidia-exporter"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
    labels = {
      "app" = "nvidia-exporter"
    }
  }

  spec {
    # Points at the GPU-operator's dcgm-exporter pods (see consolidation note
    # above), not a standalone deployment. Overlapping the operator's own
    # Service selector is fine — a pod can back multiple Services.
    selector = {
      app = "nvidia-dcgm-exporter"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 9400
    }
  }
}


module "ingress" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # Auth disabled — HA Sofia REST sensors poll /metrics; the OIDC flow
  # would 302 every request. Same pattern as idrac-redfish-exporter +
  # snmp-exporter (commit 5c594291).
  # auth = "none": HA Sofia REST sensors poll /metrics programmatically; OIDC flow would 302 every request breaking automation.
  auth                    = "none"
  namespace               = kubernetes_namespace.nvidia.metadata[0].name
  name                    = "nvidia-exporter"
  homepage_group          = "Infrastructure"
  root_domain             = "viktorbarzin.lan"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  extra_annotations = {
    "gethomepage.dev/description" = "GPU metrics exporter"
    "gethomepage.dev/icon"        = "nvidia.png"
  }
}

# resource "kubernetes_ingress_v1" "nvidia-exporter" {
#   metadata {
#     name      = "nvidia-exporter"
#    namespace = kubernetes_namespace.nvidia.metadata[0].name
#     annotations = {
#       "kubernetes.io/ingress.class" = "nginx"
#       "nginx.ingress.kubernetes.io/whitelist-source-range" : "192.168.1.0/24, 10.0.0.0/8"
#       "nginx.ingress.kubernetes.io/ssl-redirect" : "false" # used only in LAN

#     }
#   }
#   spec {
#     tls {
#       hosts       = ["nvidia-exporter.viktorbarzin.lan"]
#       secret_name = var.tls_secret_name
#     }
#     rule {
#       host = "nvidia-exporter.viktorbarzin.lan"
#       http {
#         path {
#           backend {
#             service {
#               name = "nvidia-exporter"
#               port {
#                 number = 80
#               }
#             }
#           }
#         }
#       }
#     }
#   }
# }


# resource "kubernetes_deployment" "gpu-container" {
#   metadata {
#     name      = "gpu-container"
#     namespace = kubernetes_namespace.nvidia.metadata[0].name
#     labels = {
#       app = "gpu-container"
#     }
#   }
#   spec {
#     replicas = 1
#     selector {
#       match_labels = {
#         app = "gpu-container"
#       }
#     }
#     template {
#       metadata {
#         labels = {
#           app = "gpu-container"
#         }
#       }
#       spec {
#         node_selector = {
#           "gpu" : "true"
#         }
#         container {
#           image   = "ubuntu"
#           name    = "gpu-container"
#           command = ["/usr/bin/sleep", "3600"]
#           # security_context {
#           #   privileged = true
#           #   capabilities {
#           #     add = ["SYS_ADMIN"]
#           #   }
#           # }
#           resources {
#             limits = {
#               "nvidia.com/gpu" = "1"
#             }
#           }
#         }
#       }
#     }
#   }
#   depends_on = [helm_release.nvidia-gpu-operator]
# }

# GPU Pod Memory Exporter - exposes per-pod GPU memory usage as Prometheus metrics
resource "kubernetes_config_map" "gpu_pod_exporter_script" {
  metadata {
    name      = "gpu-pod-exporter-script"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }

  data = {
    "exporter.py" = <<-EOF
#!/usr/bin/env python3
"""GPU Pod Memory Exporter - Collects per-pod GPU memory usage."""

import subprocess
import time
import re
import os
import json
import urllib.request
import ssl
from http.server import HTTPServer, BaseHTTPRequestHandler

METRICS_PORT = 9401
SCRAPE_INTERVAL = 15

# Kubernetes API configuration
K8S_API = "https://kubernetes.default.svc"
TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CA_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

# Cache for container ID to pod info mapping
container_cache = {}
cache_refresh_time = 0
CACHE_TTL = 60  # Refresh cache every 60 seconds

def get_k8s_token():
    """Read Kubernetes service account token."""
    try:
        with open(TOKEN_PATH, 'r') as f:
            return f.read().strip()
    except:
        return None

def refresh_container_cache():
    """Refresh the container ID to pod mapping from Kubernetes API."""
    global container_cache, cache_refresh_time

    token = get_k8s_token()
    if not token:
        return

    try:
        # Create SSL context with K8s CA
        ctx = ssl.create_default_context()
        if os.path.exists(CA_PATH):
            ctx.load_verify_locations(CA_PATH)

        # Get all pods on this node
        node_name = os.environ.get('NODE_NAME', '')
        url = f"{K8S_API}/api/v1/pods?fieldSelector=spec.nodeName={node_name}"

        req = urllib.request.Request(url, headers={
            'Authorization': f'Bearer {token}',
            'Accept': 'application/json'
        })

        with urllib.request.urlopen(req, context=ctx, timeout=10) as resp:
            data = json.loads(resp.read().decode())

        new_cache = {}
        for pod in data.get('items', []):
            pod_name = pod['metadata']['name']
            namespace = pod['metadata']['namespace']

            # Get container statuses
            for status in pod.get('status', {}).get('containerStatuses', []):
                container_id = status.get('containerID', '')
                # Extract the ID part (e.g., "containerd://abc123..." -> "abc123")
                if '://' in container_id:
                    container_id = container_id.split('://')[-1]
                if container_id:
                    short_id = container_id[:12]
                    new_cache[short_id] = {
                        'pod': pod_name,
                        'namespace': namespace,
                        'container': status.get('name', 'unknown')
                    }

        container_cache = new_cache
        cache_refresh_time = time.time()
        print(f"Refreshed container cache: {len(new_cache)} containers")

    except Exception as e:
        print(f"Error refreshing container cache: {e}")

def get_pod_info(container_id):
    """Look up pod info for a container ID."""
    global cache_refresh_time

    # Refresh cache if stale
    if time.time() - cache_refresh_time > CACHE_TTL:
        refresh_container_cache()

    return container_cache.get(container_id, {
        'pod': 'unknown',
        'namespace': 'unknown',
        'container': 'unknown'
    })

def get_gpu_processes():
    """Run nvidia-smi to get GPU process info."""
    try:
        result = subprocess.run(
            ["nvidia-smi", "--query-compute-apps=pid,used_memory,process_name", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=10
        )
        if result.returncode != 0:
            print(f"nvidia-smi error: {result.stderr}")
            return []

        processes = []
        for line in result.stdout.strip().split('\n'):
            if not line.strip():
                continue
            parts = [p.strip() for p in line.split(',')]
            if len(parts) >= 3:
                pid, memory_mib, process_name = parts[0], parts[1], parts[2]
                processes.append({
                    'pid': pid,
                    'memory_bytes': int(memory_mib) * 1024 * 1024,
                    'process_name': process_name
                })
        return processes
    except Exception as e:
        print(f"Error running nvidia-smi: {e}")
        return []

def get_container_id(pid):
    """Map PID to container ID via cgroup."""
    cgroup_path = f"/host_proc/{pid}/cgroup"
    try:
        with open(cgroup_path, 'r') as f:
            for line in f:
                # Match container ID patterns (docker, containerd, cri-o)
                match = re.search(r'[:/]([a-f0-9]{64})', line)
                if match:
                    return match.group(1)[:12]
                match = re.search(r'cri-containerd-([a-f0-9]{64})', line)
                if match:
                    return match.group(1)[:12]
    except (FileNotFoundError, PermissionError):
        pass
    return "host"

# Global metrics storage
current_metrics = []

def collect_metrics():
    """Collect GPU memory metrics."""
    global current_metrics
    metrics = []
    processes = get_gpu_processes()

    for proc in processes:
        container_id = get_container_id(proc['pid'])
        pod_info = get_pod_info(container_id)
        metrics.append({
            'container_id': container_id,
            'pid': proc['pid'],
            'process_name': proc['process_name'],
            'memory_bytes': proc['memory_bytes'],
            'pod': pod_info['pod'],
            'namespace': pod_info['namespace'],
            'container': pod_info['container']
        })

    current_metrics = metrics

def format_metrics():
    """Format metrics in Prometheus exposition format."""
    lines = [
        "# HELP gpu_pod_memory_used_bytes GPU memory used by pod",
        "# TYPE gpu_pod_memory_used_bytes gauge"
    ]

    for m in current_metrics:
        labels = ','.join([
            f'namespace="{m["namespace"]}"',
            f'pod="{m["pod"]}"',
            f'container="{m["container"]}"',
            f'process_name="{m["process_name"]}"',
            f'pid="{m["pid"]}"'
        ])
        lines.append(f'gpu_pod_memory_used_bytes{{{labels}}} {m["memory_bytes"]}')

    return '\n'.join(lines) + '\n'

class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/metrics':
            content = format_metrics()
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain; charset=utf-8')
            self.end_headers()
            self.wfile.write(content.encode())
        elif self.path == '/health':
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'ok')
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, format, *args):
        pass  # Suppress request logging

def background_collector():
    """Background thread to collect metrics periodically."""
    import threading
    def run():
        while True:
            collect_metrics()
            time.sleep(SCRAPE_INTERVAL)
    thread = threading.Thread(target=run, daemon=True)
    thread.start()

if __name__ == '__main__':
    print(f"Starting GPU Pod Memory Exporter on port {METRICS_PORT}")
    refresh_container_cache()  # Initial cache load
    collect_metrics()  # Initial collection
    background_collector()

    server = HTTPServer(('', METRICS_PORT), MetricsHandler)
    server.serve_forever()
EOF
  }
}

resource "kubernetes_service_account" "gpu_pod_exporter" {
  metadata {
    name      = "gpu-pod-exporter"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "gpu_pod_exporter" {
  metadata {
    name = "gpu-pod-exporter"
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list"]
  }
}

resource "kubernetes_cluster_role_binding" "gpu_pod_exporter" {
  metadata {
    name = "gpu-pod-exporter"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.gpu_pod_exporter.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.gpu_pod_exporter.metadata[0].name
    namespace = kubernetes_namespace.nvidia.metadata[0].name
  }
}

resource "kubernetes_daemonset" "gpu_pod_exporter" {
  metadata {
    name      = "gpu-pod-exporter"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
    labels = {
      app  = "gpu-pod-exporter"
      tier = var.tier
    }
  }

  spec {
    selector {
      match_labels = {
        app = "gpu-pod-exporter"
      }
    }

    template {
      metadata {
        labels = {
          app = "gpu-pod-exporter"
        }
      }

      spec {
        host_pid             = true
        service_account_name = kubernetes_service_account.gpu_pod_exporter.metadata[0].name

        # nvidia.com/gpu.deploy.client: the GPU operator's driver-manager
        # flips this label off before a driver restart and waits for pods
        # selecting on it to leave. Without it this DaemonSet pod (it holds
        # an nvidia.com/gpu slot) is counted as a GPU pod the drain helper
        # cannot evict, and the restart fails with "cannot proceed until
        # all GPU pods are drained" (seen 2026-10-10, driver-manager v0.12.1).
        node_selector = {
          "nvidia.com/gpu.present" : "true"
          "nvidia.com/gpu.deploy.client" : "true"
        }

        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }

        container {
          name  = "exporter"
          image = "library/python:3.15.2-slim"

          command = ["/bin/bash", "-c"]
          args = [
            "python3 /scripts/exporter.py"
          ]

          env {
            name = "NODE_NAME"
            value_from {
              field_ref {
                field_path = "spec.nodeName"
              }
            }
          }

          port {
            container_port = 9401
            name           = "metrics"
          }

          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }

          volume_mount {
            name       = "host-proc"
            mount_path = "/host_proc"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory           = "128Mi"
              "nvidia.com/gpu" = "1"
            }
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = 9401
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 5
          }
        }

        volume {
          name = "scripts"
          config_map {
            name         = kubernetes_config_map.gpu_pod_exporter_script.metadata[0].name
            default_mode = "0755"
          }
        }

        volume {
          name = "host-proc"
          host_path {
            path = "/proc"
            type = "Directory"
          }
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }

  depends_on = [helm_release.nvidia-gpu-operator]
}

resource "kubernetes_service" "gpu_pod_exporter" {
  metadata {
    name      = "gpu-pod-exporter"
    namespace = kubernetes_namespace.nvidia.metadata[0].name
    labels = {
      app = "gpu-pod-exporter"
    }
  }

  spec {
    selector = {
      app = "gpu-pod-exporter"
    }

    port {
      name        = "metrics"
      port        = 80
      target_port = 9401
    }
  }
}
