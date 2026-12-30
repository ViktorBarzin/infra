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
# Task gitguardian of the Loop in the Pushgateway's pod (pushgateway_loop.tf)
# since 2026-12-30, instead of a CronJob that started a pod each hour.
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
