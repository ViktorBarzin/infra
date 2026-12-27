# Every object of some kinds in every namespace, read at plan time with one
# list call per kind.
#
# data "kubernetes_resources" reads one namespace per data source (it has no
# all-namespaces option; provider 3.3.0 lists only "default" when namespace is
# omitted or ""), and each read costs about 2 s, mostly the provider fetching
# the API's schema. Over the cluster's 192 namespaces that was 384 reads, about
# 75 s of each 106 s stacks/cloud apply, and 576 reads in stacks/cloudflared
# (measured 2026-12-27). One `kubectl get -A` per kind takes under a second.
#
# objects holds the API's JSON for each object with metadata.managedFields
# and the kubectl last-applied annotation dropped. Fields the object
# does not set are absent (kubernetes_resources filled them with null), so
# read them through try() or can().

terraform {
  required_providers {
    external = {
      source  = "hashicorp/external"
      version = "~> 2.4"
    }
  }
}

data "external" "list" {
  for_each = toset(var.resources)
  program  = ["bash", "${path.module}/list.sh"]
  query = {
    resource   = each.key
    kubeconfig = var.kube_config_path
  }
}
