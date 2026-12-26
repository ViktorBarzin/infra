# =============================================================================
# CoreDNS — Scaling, Anti-Affinity, PDB
# =============================================================================
#
# CoreDNS is kube-system / kubeadm-managed. We only patch replicas + affinity
# here (the Corefile ConfigMap is in main.tf). The hashicorp/kubernetes v3
# provider has no resource that patches part of a Deployment, so the desired
# state is applied with `kubectl patch` inside a null_resource. The patch is
# idempotent: a no-op when the deployment already matches.
#
# Required anti-affinity puts the 3 replicas on 3 different nodes. With
# `preferred`, the scheduler put all 3 on k8s-master (seen 2026-12-26), so
# losing that one node would have left pods on NodeLocal DNSCache's cache.
#
# Two things put the placement back when something else resets it:
#   - this null_resource re-runs whenever the live Deployment no longer matches
#     (read every plan below), so the nightly drift detection reports the drift
#     and the next apply repairs it;
#   - the k8s-version-upgrade postflight (scripts/coredns-sync.py) re-applies
#     the affinity it reads from the kube-system/coredns-affinity ConfigMap
#     below, right after a Kubernetes upgrade.

locals {
  coredns_replicas = 3

  # The one copy of CoreDNS's placement rule. The postflight reads it from the
  # ConfigMap below, so this file stays its only source.
  coredns_affinity = {
    podAntiAffinity = {
      requiredDuringSchedulingIgnoredDuringExecution = [{
        labelSelector = {
          matchExpressions = [{ key = "k8s-app", operator = "In", values = ["kube-dns"] }]
        }
        topologyKey = "kubernetes.io/hostname"
      }]
    }
  }

  # The provider reads the live object through the API's schema, so every
  # field nobody set reads as null (namespaceSelector, matchLabelKeys, ...).
  # Compare only the fields the rule above sets: the required terms, and no
  # preferred terms left over from kubeadm's default.
  coredns_live      = one(data.kubernetes_resources.coredns_live.objects)
  coredns_live_anti = try(local.coredns_live.spec.template.spec.affinity.podAntiAffinity, null)
  coredns_live_required = try([
    for t in local.coredns_live_anti.requiredDuringSchedulingIgnoredDuringExecution : {
      labelSelector = { matchExpressions = t.labelSelector.matchExpressions }
      topologyKey   = t.topologyKey
    }
  ], [])
  coredns_live_in_sync = (
    try(local.coredns_live.spec.replicas, null) == local.coredns_replicas &&
    jsonencode(local.coredns_live_required) == jsonencode(local.coredns_affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution) &&
    try(length(local.coredns_live_anti.preferredDuringSchedulingIgnoredDuringExecution), 0) == 0
  )

  # The patch trigger. A drifted Deployment gives "drifted@generation-<n>",
  # which differs from what the last run stored, so the patch runs. After a
  # successful run the patch writes that same value into the annotation below,
  # and an in-sync Deployment reads it back. So the run that repairs the drift
  # leaves the next plan clean, and the next drift (a new generation) triggers
  # again.
  coredns_receipt_annotation = "infra.viktorbarzin.me/coredns-placement-repaired"
  coredns_placement = (
    local.coredns_live_in_sync
    ? try(local.coredns_live.metadata.annotations[local.coredns_receipt_annotation], "none")
    : "drifted@generation-${try(local.coredns_live.metadata.generation, "unknown")}"
  )
}

# The live Deployment, read every plan.
data "kubernetes_resources" "coredns_live" {
  api_version    = "apps/v1"
  kind           = "Deployment"
  namespace      = "kube-system"
  field_selector = "metadata.name=coredns"
}

# Published for the k8s-version-upgrade postflight, which re-applies it after
# each Kubernetes upgrade (its ClusterRole may `get` this name only).
resource "kubernetes_config_map" "coredns_affinity" {
  metadata {
    name      = "coredns-affinity"
    namespace = "kube-system"
  }
  data = {
    "affinity.json" = jsonencode(local.coredns_affinity)
  }
}

resource "null_resource" "coredns_scale_and_affinity" {
  triggers = {
    replicas  = local.coredns_replicas
    affinity  = jsonencode(local.coredns_affinity)
    placement = local.coredns_placement
    spec_hash = sha256(file("${path.module}/coredns.tf"))
  }

  provisioner "local-exec" {
    environment = {
      REPLICAS   = self.triggers.replicas
      AFFINITY   = self.triggers.affinity
      RECEIPT    = self.triggers.placement
      ANNOTATION = local.coredns_receipt_annotation
    }
    command     = <<-BASH
      set -euo pipefail
      # 1. Replicas and the pod template's whole affinity in one patch. JSON
      #    patch "add" replaces the field when it exists and creates it when it
      #    does not. Any failure stops the apply.
      kubectl -n kube-system patch deploy/coredns --type=json -p "[
        {\"op\": \"replace\", \"path\": \"/spec/replicas\", \"value\": $REPLICAS},
        {\"op\": \"add\", \"path\": \"/spec/template/spec/affinity\", \"value\": $AFFINITY}
      ]"

      # 2. Wait for the rollout. The Deployment replaces one pod at a time
      #    (maxUnavailable 1), so 2 of 3 stay up, as the PDB asks.
      kubectl -n kube-system rollout status deploy/coredns --timeout=300s

      # 3. Check the spread: REPLICAS pods on REPLICAS different nodes. Old
      #    pods can take a few seconds to leave after the rollout ends.
      for TRY in $(seq 1 12); do
        NODES=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.spec.nodeName}}{{"\n"}}{{end}}{{end}}')
        PODS=$(printf '%s\n' "$NODES" | awk 'NF' | wc -l)
        DISTINCT=$(printf '%s\n' "$NODES" | awk 'NF' | sort -u | wc -l)
        if [ "$PODS" -eq "$REPLICAS" ] && [ "$DISTINCT" -eq "$REPLICAS" ]; then
          break
        fi
        if [ "$TRY" -eq 12 ]; then
          echo "ERROR: CoreDNS runs $PODS pods on $DISTINCT nodes, want $REPLICAS on $REPLICAS:" $NODES
          exit 1
        fi
        sleep 5
      done
      echo "CoreDNS: $PODS pods on $DISTINCT nodes:" $NODES

      # 4. Record this repair, so the next plan reads the Deployment as in sync
      #    (see local.coredns_placement).
      kubectl -n kube-system annotate deploy/coredns --overwrite "$ANNOTATION=$RECEIPT"
    BASH
    interpreter = ["/bin/bash", "-c"]
  }
}

# PDB — keep at least 2 CoreDNS pods running during voluntary disruptions.
resource "kubernetes_pod_disruption_budget_v1" "coredns" {
  metadata {
    name      = "coredns"
    namespace = "kube-system"
  }
  spec {
    min_available = "2"
    selector {
      match_labels = {
        "k8s-app" = "kube-dns"
      }
    }
  }
}
