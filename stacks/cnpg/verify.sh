# shellcheck shell=bash
# Verify checks for stacks/cnpg, the CloudNativePG operator
# (docs/runbooks/verify-jobs.md). pg-cluster-v18 (the active Postgres cluster) is checked by
# stacks/dbaas/verify.sh; here the operator must keep it healthy.
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="cnpg-system"
VERIFY_ALERTNAMES="^(CNPG.*|PostgreSQL.*|PgCluster.*)$"

_cluster_healthy() {
  local j
  j=$(kubectl get clusters.postgresql.cnpg.io -n dbaas pg-cluster-v18 -o json) || return 1
  jq -r '"phase=\(.status.phase) ready=\(.status.readyInstances)/\(.spec.instances) primary=\(.status.currentPrimary)"' <<<"$j"
  [ "$(jq -r '.status.phase' <<<"$j")" = "Cluster in healthy state" ] &&
    [ "$(jq -r '.status.readyInstances == .spec.instances' <<<"$j")" = true ]
}

# The operator runs without leader election (stacks/cnpg, one replica), so
# nothing renews its old Lease. A renewal means a chart change put
# --leader-elect back last on the command line.
_no_leader_lease() {
  local t
  t=$(kubectl -n cnpg-system get lease db9c8771.cnpg.io -o jsonpath='{.spec.renewTime}' 2>/dev/null)
  [ -z "$t" ] && { echo "no lease"; return 0; }
  echo "lease db9c8771.cnpg.io renewed $(age_seconds "$t")s ago"
  [ "$(age_seconds "$t")" -gt 120 ]
}

_webhook_validates() {
  expect_dry_run_denied '{"apiVersion":"postgresql.cnpg.io/v1","kind":"Cluster","metadata":{"name":"verify-webhook-probe","namespace":"verify"},
    "spec":{"instances":1,"storage":{"size":"1Gi"},"postgresql":{"parameters":{"wal_level":"minimal"}}}}' 'wal_level'
}

verify_component() {
  check "operator converged" retry 300 10 workload_ready cnpg-system deployment/cnpg-cloudnative-pg
  check "operator renews no leader-election Lease" retry 300 30 _no_leader_lease
  check "pg-cluster-v18 healthy with every instance ready" retry 900 30 _cluster_healthy
  check "every instance's metrics exporter is up" expect_prom 'min(cnpg_collector_up{cluster="pg-cluster-v18"})' -eq 1
  check "primary streams to every replica" expect_prom 'max(cnpg_pg_replication_streaming_replicas{cnpg_cluster="pg-cluster-v18",cnpg_role="primary"}) - (count(cnpg_collector_up{cluster="pg-cluster-v18"}) - 1)' -eq 0
  check "replication lag under 5 s" expect_prom 'max(cnpg_pg_replication_lag{cnpg_cluster="pg-cluster-v18"})' -lt 5
  check "validating webhook refuses an invalid Cluster (dry run)" _webhook_validates
  check "no webhook or certificate errors in operator logs (15m)" expect_no_log_errors cnpg-system app.kubernetes.io/name=cloudnative-pg 'x509|webhook.*(error|fail)|panic'
}
