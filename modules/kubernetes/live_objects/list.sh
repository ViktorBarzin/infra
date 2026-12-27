#!/usr/bin/env bash
# Program for data.external in modules/kubernetes/live_objects. Reads the
# query {resource, kubeconfig} on stdin, lists that resource in every
# namespace and prints {"items": "<JSON array of the objects>"}: data.external
# takes only string values. A failed list fails the plan; an empty list would
# drop every host the caller computes.
set -euo pipefail
query=$(cat)
resource=$(jq -r .resource <<<"$query")
kubeconfig=$(jq -r .kubeconfig <<<"$query")
list=$(kubectl --kubeconfig "$kubeconfig" get "$resource" --all-namespaces -o json) || {
  echo "live_objects: kubectl get $resource --all-namespaces failed" >&2
  exit 1
}
jq -ce '{items: ([.items[] | del(.metadata.managedFields, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])] | tojson)}' <<<"$list" || {
  echo "live_objects: kubectl returned no item list for $resource" >&2
  exit 1
}
