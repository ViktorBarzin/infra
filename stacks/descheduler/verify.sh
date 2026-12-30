# shellcheck shell=bash
# Verify checks for stacks/descheduler (docs/runbooks/verify-jobs.md).
# The descheduler is a Deployment that runs one pass when its pod starts and
# then one an hour, so its function is a pass logged by the running pod. The
# floor rollout check already covers the pod running the current image.
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="descheduler"

_pass_logged() {
  local logs
  logs=$(kubectl logs -n descheduler deploy/descheduler)
  grep -E 'Number of evictions|unknown field|forbidden|E[0-9]{4} ' <<<"$logs" | tail -3
  grep -q 'Number of evictions' <<<"$logs" && ! grep -Eq 'unknown field|forbidden' <<<"$logs"
}

verify_component() {
  local wait=60
  [ "${VERIFY_QUICK:-0}" = 1 ] || wait=300
  check "the descheduler pod logged a pass's eviction summary, no policy or RBAC errors" retry "$wait" 15 _pass_logged
}
