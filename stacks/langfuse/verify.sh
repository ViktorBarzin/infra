# shellcheck shell=bash
# Verify checks for stacks/langfuse, the Session viewer (docs/runbooks/verify-jobs.md).
# The stack has a helm_release, so without this file every Renovate bump of
# the chart or the image failed closed (scripts/verify/run exit 3) and the
# rails reverted it. A revert is the dangerous path here: the new image has
# already applied its ClickHouse migrations, which only go forward, and the
# old web pod then crash-loops on "no migration found for version <N>"
# (4.105.0 on 2026-12-24, 4.106.0 on 2026-12-27; docs/runbooks/session-viewer.md).
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="langfuse"
VERIFY_ALERTNAMES="^Langfuse.*$"

WEB="http://langfuse-web.langfuse.svc.cluster.local:3000"

# The chart gives the worker no Service; probe its pod on the health port its
# own startup probe uses.
_worker_health() {
  local ip
  ip=$(k get pods -n langfuse -l app=worker --field-selector=status.phase=Running -o jsonpath='{.items[0].status.podIP}') || return 1
  [ -n "$ip" ] || { echo "no running worker pod"; return 1; }
  expect_body "http://$ip:3030/api/health" '"status":"ok"'
}

verify_component() {
  check "langfuse-web converged" retry 600 10 workload_ready langfuse deployment/langfuse-web
  check "langfuse-worker converged" retry 600 10 workload_ready langfuse deployment/langfuse-worker
  check "langfuse-valkey converged" workload_ready langfuse deployment/langfuse-valkey
  check "web health OK" expect_body "$WEB/api/public/health" '"status":"OK"'
  check "web ready (Postgres, ClickHouse, Valkey reachable)" expect_body "$WEB/api/public/ready" '"status":"OK"'
  check "worker health ok" _worker_health
  check "no migration errors in the last 15m" expect_no_log_errors langfuse app.kubernetes.io/name=langfuse 'no migration found|migrations failed|Error: P[0-9]{4}'
}
