# shellcheck shell=bash
# Verify checks for stacks/kube-downscaler (docs/runbooks/verify-jobs.md).
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="kube-downscaler"

_uptime_always() {
  local args
  args=$(kubectl get deploy -n kube-downscaler go-kube-downscaler -o jsonpath='{.spec.template.spec.containers[0].args}')
  echo "args=$args"
  # Without an uptime, removing a hold restores nothing (ADR-0058).
  grep -q -- '--default-uptime=always' <<<"$args"
}

verify_component() {
  check "downscaler deployment converged" retry 300 10 workload_ready kube-downscaler deployment/go-kube-downscaler
  check "downscaler runs with uptime always on" _uptime_always
  check "no RBAC or list errors in downscaler logs" expect_no_log_errors kube-downscaler application=go-kube-downscaler 'forbidden| ERROR |panic'
}
