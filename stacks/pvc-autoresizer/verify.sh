# shellcheck shell=bash
# Verify checks for stacks/pvc-autoresizer (docs/runbooks/verify-jobs.md).
# One replica with no leader election (our build, images/pvc-autoresizer).
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="pvc-autoresizer"

_loop_metrics() {
  local pod ip m
  pod=$(kubectl get pod -n pvc-autoresizer -l app.kubernetes.io/name=pvc-autoresizer \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
  ip=$(kubectl get pod -n pvc-autoresizer "$pod" -o jsonpath='{.status.podIP}' 2>/dev/null)
  [ -n "$ip" ] || { echo "no running controller pod"; return 1; }
  m=$(curl -sS --max-time 10 "http://$ip:8080/metrics")
  echo "pod=$pod $(grep -E '^pvcautoresizer_(kubernetes_client_fail_total|metrics_client_fail_total|loop_seconds_total)' <<<"$m" | tr '\n' ' ')"
  grep -q '^pvcautoresizer_loop_seconds_total' <<<"$m" &&
    grep -Eq '^pvcautoresizer_kubernetes_client_fail_total 0$' <<<"$m"
}

# Nothing renews the release's old Lease any more. A renewal means the
# official image (leader election hardcoded) or --leader-election=true is back.
_no_leader_lease() {
  local t
  t=$(kubectl -n pvc-autoresizer get lease 49e22f61.topolvm.io -o jsonpath='{.spec.renewTime}' 2>/dev/null)
  [ -z "$t" ] && { echo "no lease"; return 0; }
  echo "lease 49e22f61.topolvm.io renewed $(age_seconds "$t")s ago"
  [ "$(age_seconds "$t")" -gt 120 ]
}

verify_component() {
  check "controller deployment converged" retry 300 10 workload_ready pvc-autoresizer deployment/pvc-autoresizer-controller
  check "controller renews no leader-election Lease" retry 300 30 _no_leader_lease
  check "controller runs the resize loop with no API client failures" retry 660 60 _loop_metrics
  check "no Prometheus client errors in the last 15m" expect_no_log_errors pvc-autoresizer app.kubernetes.io/name=pvc-autoresizer 'failed to (get|query) .*prometheus|metrics client'
}
