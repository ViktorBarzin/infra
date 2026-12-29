#!/usr/bin/env bash
# Run by cloud-access.test.sh from inside `tofu test` (a terraform_data
# local-exec that depends on every module), after Cloud's modules have
# written a Project into the kind cluster and before the test destroys it.
# Waits until each Deployment's ReplicaSet has had the chance to create its
# pod, then saves every object in the Project namespace, the namespace and
# the namespace's events as admin, and whether calico-apiserver's
# v3.projectcalico.org APIService is Available while the Project exists.
# Then, while the Project's Deployments exist, sign_in_probe.py makes the
# real writes Kyverno's cloud-edge-sign-in judges (it skips dry runs).
#
# Environment: ADMIN_KUBECONFIG, KUBE_CONFIG_PATH (the reconciler),
# CLOUD_NAMESPACE, CLOUD_DUMP_DIR.
set -uo pipefail
k() { kubectl --kubeconfig "$ADMIN_KUBECONFIG" "$@"; }
ns="$CLOUD_NAMESPACE"
# One pod per replica: a suspended App's Deployment runs 0.
want="$(k get deployments -n "$ns" -o jsonpath='{range .items[*]}{.spec.replicas}{"\n"}{end}' | awk '{s += $1} END {print s + 0}')"
for _ in $(seq 1 60); do
  have="$(k get pods -n "$ns" -o name | wc -l)"
  failed="$(k get events -n "$ns" --field-selector reason=FailedCreate -o name | wc -l)"
  [ "$have" -ge "$want" ] && break
  [ "$failed" -gt 0 ] && break
  sleep 1
done
k get namespace "$ns" -o json >"$CLOUD_DUMP_DIR/namespace.json"
k get deployments,cronjobs.batch,services,ingresses,configmaps,serviceaccounts,rolebindings,resourcequotas,limitranges,poddisruptionbudgets,externalsecrets,secretstores,networkpolicies.projectcalico.org,pods \
  -n "$ns" -o json >"$CLOUD_DUMP_DIR/objects.json"
k get events -n "$ns" -o json >"$CLOUD_DUMP_DIR/events.json"
k get apiservice v3.projectcalico.org -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' >"$CLOUD_DUMP_DIR/apiservice.txt" 2>/dev/null
rc=$?
k get validatingpolicies.policies.kyverno.io cloud-edge-sign-in >/dev/null 2>&1 \
  && python3 "$(dirname "$0")/sign_in_probe.py" "$CLOUD_DUMP_DIR" >"$CLOUD_DUMP_DIR/sign-in-probe.log" 2>&1
exit $rc
