# =============================================================================
# The Loop in the Pushgateway's pod (ADR-0069, docs/agents/loops.md)
# =============================================================================
# supercronic runs these tasks in the `loop` container of the Pushgateway's
# pod, which pushes to the Pushgateway over localhost:
#   gitguardian            hourly at :23 (gitguardian.tf)
#   image-flipflop-detect  every 6 hours (image_flipflop.tf)
#   ingress-readiness-audit every 6 hours at :30 (ingress_readiness_audit.tf)
# Each was a CronJob that started a pod per run until 2026-12-30.
#
# The pod spec is chart values (local.pushgateway_loop_values, merged into the
# prometheus release in prometheus.tf). Changing a task's schedule or command
# restarts the Pushgateway (Recreate, about a minute without pushes); a script
# change does not, because the scripts are ConfigMaps mounted without subPath.
# LoopTaskFailing and LoopDown watch the tasks.
#
# job-runtime has python3; both scripts use the standard library only.
# =============================================================================

module "pushgateway_loop" {
  source = "../../../../modules/kubernetes/loop"
  tasks = {
    gitguardian = {
      schedule = "23 * * * *"
      command  = "python3 /scripts/gitguardian.py"
    }
    image-flipflop-detect = {
      schedule = "0 */6 * * *"
      command  = "python3 /flipflop/image_flipflop_detect.py"
    }
    ingress-readiness-audit = {
      schedule = "30 */6 * * *"
      command  = "python3 /ingress-readiness/ingress_readiness_audit.py"
    }
  }
}

locals {
  # The Pushgateway's own ServiceAccount, made by the chart. Nothing else runs
  # as it; image-flipflop-detect's read of ReplicaSets is bound to it
  # (image_flipflop.tf), and so is ingress-readiness-audit's read of routes,
  # Services and workloads (ingress_readiness_audit.tf).
  pushgateway_service_account = "prometheus-prometheus-pushgateway"

  # Chart values for the prometheus-pushgateway subchart: the ServiceAccount
  # name, and the Loop's init container, container and volumes
  # (modules/kubernetes/loop/README.md).
  pushgateway_loop_values = {
    "prometheus-pushgateway" = {
      serviceAccount = { create = true, name = local.pushgateway_service_account }
      extraInitContainers = [{
        name         = module.pushgateway_loop.init.name
        image        = module.pushgateway_loop.init.image
        args         = module.pushgateway_loop.init.args
        volumeMounts = [{ name = module.pushgateway_loop.volume, mountPath = module.pushgateway_loop.mount_path }]
      }]
      extraContainers = [{
        name            = module.pushgateway_loop.container_name
        image           = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
        imagePullPolicy = "IfNotPresent"
        command         = module.pushgateway_loop.command
        ports           = [{ name = module.pushgateway_loop.port.name, containerPort = module.pushgateway_loop.port.number }]
        env = [
          { name = "PUSHGATEWAY_URL", value = "http://localhost:9091" },
          { name = "GITGUARDIAN_TOKEN", valueFrom = { secretKeyRef = { name = "gitguardian", key = "GITGUARDIAN_TOKEN" } } },
        ]
        volumeMounts = [
          { name = module.pushgateway_loop.volume, mountPath = module.pushgateway_loop.mount_path, readOnly = true },
          { name = "gitguardian-script", mountPath = "/scripts", readOnly = true },
          { name = "image-flipflop-detect-script", mountPath = "/flipflop", readOnly = true },
          { name = "ingress-readiness-audit-script", mountPath = "/ingress-readiness", readOnly = true },
        ]
        # The tasks never overlap (:23 hourly, :00 and :30 every 6h; each runs in
        # seconds), so the largest CronJob's resources plus 16Mi for
        # supercronic: image-flipflop-detect's 64Mi request and 192Mi limit,
        # which is measured (image_flipflop.tf).
        resources = {
          requests = { cpu = "10m", memory = "80Mi" }
          limits   = { memory = "208Mi" }
        }
      }]
      extraVolumes = [
        { name = module.pushgateway_loop.volume, emptyDir = {} },
        { name = "gitguardian-script", configMap = { name = kubernetes_config_map.gitguardian_script.metadata[0].name } },
        { name = "image-flipflop-detect-script", configMap = { name = kubernetes_config_map.image_flipflop_detect_script.metadata[0].name } },
        { name = "ingress-readiness-audit-script", configMap = { name = kubernetes_config_map.ingress_readiness_audit_script.metadata[0].name } },
      ]
    }
  }
}
