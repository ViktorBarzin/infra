# =============================================================================
# GitGuardian open secret incidents -> Pushgateway (2026-12-10)
# =============================================================================
# Every hour, at :23, lists GitGuardian's open secret incidents for Viktor's
# GitHub repos and PUTs one gitguardian_incident_open{incident_id} series per
# incident. GitGuardianIncidentOpen (alert_rules/gitguardian.yaml) hands each
# one to the alert fixer, which ignores, resolves or escalates it through the
# GitGuardian API. GitGuardianPollStale fires when no run has pushed for 3
# hours.
#
# Hourly since 2026-12-28 (was every 15 minutes, 96 pods a day; Viktor's
# etcd and disk write cut, docs/plans/2026-12-27-iops-ci-programme.md).
# GitGuardian e-mails Viktor about a new incident itself, so the poll only
# feeds the alert fixer, and an hour's delay there costs nothing.
#
# The token is a free-plan personal access token (incidents:read,
# incidents:write), Vault secret/gitguardian property api_token. One attempt
# per run, no retries: a 401, 403 or 429 fails the job and the next run tries
# again in an hour. Runbook: docs/runbooks/gitguardian.md.
#
# A Loop (ADR-0069, docs/agents/loops.md) in the Pushgateway's pod since
# 2026-12-30, instead of a CronJob that started a pod each hour: supercronic
# runs the task in the `loop` container, which pushes to the Pushgateway over
# localhost. The pod spec is chart values (local.pushgateway_loop_values,
# merged into the prometheus release in prometheus.tf). Changing the task
# restarts the Pushgateway (Recreate, about a minute without pushes).
# LoopTaskFailing and LoopDown watch it; GitGuardianPollStale still reads the
# pushed last-success time.
#
# job-runtime has python3 baked in; the script is ConfigMap-mounted without
# subPath, so a script change reaches the next run with no restart
# (tests: python3 gitguardian_test.py).
# =============================================================================

resource "kubernetes_config_map" "gitguardian_script" {
  metadata {
    name      = "gitguardian-script"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "gitguardian.py" = file("${path.module}/gitguardian.py")
  }
}

module "pushgateway_loop" {
  source = "../../../../modules/kubernetes/loop"
  tasks = {
    gitguardian = {
      schedule = "23 * * * *"
      command  = "python3 /scripts/gitguardian.py"
    }
  }
}

# Chart values for the prometheus-pushgateway subchart: the Loop's init
# container, container and volumes (modules/kubernetes/loop/README.md).
locals {
  pushgateway_loop_values = {
    "prometheus-pushgateway" = {
      imagePullSecrets = [{ name = module.pushgateway_loop.image_pull_secret }]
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
        ]
        # The CronJob's 32Mi request and 128Mi limit, plus 16Mi for supercronic.
        resources = {
          requests = { cpu = "10m", memory = "48Mi" }
          limits   = { memory = "144Mi" }
        }
      }]
      extraVolumes = [
        { name = module.pushgateway_loop.volume, emptyDir = {} },
        { name = "gitguardian-script", configMap = { name = kubernetes_config_map.gitguardian_script.metadata[0].name } },
      ]
    }
  }
}
