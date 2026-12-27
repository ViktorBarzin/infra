# shellcheck shell=bash
# Verify checks for stacks/kyverno (docs/runbooks/verify-jobs.md).
# Admission is exercised with server-side dry runs in the verify namespace,
# which persist nothing.
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="kyverno"

_policies_ready() {
  # The CEL policy types replaced the kyverno.io ClusterPolicies (Kyverno 1.20
  # removes them). Expect 28: 5 validating, 8 mutating, 14 generating,
  # 1 deleting. Kyverno 1.19.1 left the DeletingPolicy without any status for
  # the first hour after the 2026-10-12 migration, while every other kind
  # reported Ready, so that kind only has to exist.
  local out
  out=$(kubectl get validatingpolicies.policies.kyverno.io,mutatingpolicies.policies.kyverno.io,generatingpolicies.policies.kyverno.io,deletingpolicies.policies.kyverno.io -o json 2>/dev/null | jq -r '
    [.items[] | {n:(.kind + "/" + .metadata.name), r:(if .kind == "DeletingPolicy" then true else (.status.conditionStatus.ready // false) end)}] as $a
    | [$a[] | select(.r != true) | .n] as $bad
    | "cel policies=\($a|length) not ready=\($bad)", (if ($a|length) >= 28 and ($bad|length)==0 then 0 else 1 end)')
  head -1 <<<"$out"
  [ "$(tail -1 <<<"$out")" = 0 ]
}

_no_legacy_policies() {
  local a b c
  a=$(kubectl get clusterpolicies.kyverno.io --no-headers 2>/dev/null | wc -l)
  b=$(kubectl get clustercleanuppolicies.kyverno.io --no-headers 2>/dev/null | wc -l)
  c=$(kubectl get policyexceptions.kyverno.io -A --no-headers 2>/dev/null | wc -l)
  echo "clusterpolicies=$a clustercleanuppolicies=$b legacy policyexceptions=$c"
  [ "$a" -eq 0 ] && [ "$b" -eq 0 ] && [ "$c" -eq 0 ]
}

_denies_privileged() {
  expect_dry_run_denied '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"verify-kyverno-priv","namespace":"verify"},
    "spec":{"containers":[{"name":"c","image":"docker.io/library/busybox:1.36","securityContext":{"privileged":true}}]}}' 'deny-privileged-containers'
}

_denies_wrong_priority() {
  # verify is restart group 3, so its class is nice-to-have (ADR-0066).
  expect_dry_run_denied '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"verify-kyverno-prio","namespace":"verify"},
    "spec":{"priorityClassName":"critical","containers":[{"name":"c","image":"docker.io/library/busybox:1.36"}]}}' 'require-priority-class-of-restart-group'
}

_mutates() {
  local out p d
  out=$(printf '%s' '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"verify-kyverno-mut","namespace":"verify"},
    "spec":{"containers":[{"name":"c","image":"docker.io/library/busybox:1.36"}]}}' | kubectl create --dry-run=server -o json -f - 2>&1)
  p=$(jq -r '.spec.priorityClassName // "none"' <<<"$out" 2>/dev/null)
  d=$(jq -r '[.spec.dnsConfig.options[]? | select(.name=="ndots") | .value][0] // "none"' <<<"$out" 2>/dev/null)
  echo "priorityClassName=$p ndots=$d"
  [ "$p" = "nice-to-have" ] && [ "$d" = "2" ]
}

_mutates_dnsconfig_without_options() {
  # Woodpecker step pods set dnsConfig.searches only; this branch of
  # inject-ndots panicked the webhook until 2026-10-13.
  local out d
  out=$(printf '%s' '{"apiVersion":"v1","kind":"Pod","metadata":{"name":"verify-kyverno-dns","namespace":"verify"},
    "spec":{"dnsConfig":{"searches":["verify.svc.cluster.local"]},"containers":[{"name":"c","image":"docker.io/library/busybox:1.36"}]}}' | kubectl create --dry-run=server -o json -f - 2>&1)
  d=$(jq -c '.spec.dnsConfig' <<<"$out" 2>/dev/null)
  echo "dnsConfig=$d"
  [ "$(jq -r '[.spec.dnsConfig.options[]? | select(.name=="ndots") | .value][0] // "none"' <<<"$out" 2>/dev/null)" = "2" ] &&
    [ "$(jq -r '.spec.dnsConfig.searches[0] // "none"' <<<"$out" 2>/dev/null)" = "verify.svc.cluster.local" ]
}

_reports_off() {
  local a b
  a=$(kubectl get ephemeralreports.reports.kyverno.io -A --no-headers 2>/dev/null | wc -l)
  b=$(kubectl get clusterephemeralreports.reports.kyverno.io --no-headers 2>/dev/null | wc -l)
  echo "ephemeralreports=$a clusterephemeralreports=$b"
  # Reports are off; the 2026-06-21 upgrade created about 10.5k and flapped etcd.
  [ "$a" -lt 100 ] && [ "$b" -lt 100 ]
}

_updaterequests_bounded() {
  local n
  n=$(kubectl get updaterequests.kyverno.io -A --no-headers 2>/dev/null | wc -l)
  echo "updaterequests=$n"
  [ "$n" -lt 2000 ]
}

verify_component() {
  check "admission controller converged" retry 300 10 workload_ready kyverno deployment/kyverno-admission-controller
  check "background controller converged" retry 300 10 workload_ready kyverno deployment/kyverno-background-controller
  check "cleanup controller converged" retry 300 10 workload_ready kyverno deployment/kyverno-cleanup-controller
  check "every CEL policy is Ready" _policies_ready
  check "no kyverno.io ClusterPolicy, cleanup policy or exception is left" _no_legacy_policies
  check "a privileged pod is denied (dry run)" _denies_privileged
  check "a plain pod gets its restart group's priority class and ndots=2 (dry run)" _mutates
  check "a pod naming another class than its restart group's is denied (dry run)" _denies_wrong_priority
  check "a pod with dnsConfig but no options gets ndots=2 (dry run)" _mutates_dnsconfig_without_options
  check "policy reports stay off" _reports_off
  check "background update requests are bounded" _updaterequests_bounded
  check "no panics in Kyverno logs (15m)" expect_no_log_errors kyverno app.kubernetes.io/instance=kyverno 'panic|fatal'
}
