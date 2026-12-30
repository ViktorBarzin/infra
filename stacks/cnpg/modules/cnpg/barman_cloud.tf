# -----------------------------------------------------------------------------
# Barman Cloud plugin (CNPG-I): WAL archive and base backups of pg-cluster-v18
# to the Garage bucket pg-cluster-v18-wal. Plan:
# docs/plans/2026-12-26-postgres-wal-archive.md. The ObjectStore and the
# Cluster's `plugins` entry live in stacks/dbaas.
#
# The plugin runs as a Deployment behind the Service `barman-cloud` (the chart
# fixes that name). The CNPG operator finds it by the Service's labels and talks
# to it over mTLS, with the two Secrets the Service annotations name:
#   barman-cloud-server-tls  the plugin's server certificate; the operator
#                            checks it against this Secret's ca.crt and the
#                            DNS name `barman-cloud`.
#   barman-cloud-client-tls  the operator's client certificate; the plugin
#                            trusts exactly this certificate (--client-cert).
# The chart makes them with cert-manager by default. cert-manager is not
# installed here, so Terraform makes both as self-signed certificates valid for
# 10 years, and the chart's certificate objects are off. The private keys are a
# Residual secret in this stack's encrypted state (docs/agents/secrets.md,
# "Limits"): nothing outside the cluster can use them, and the Service is
# reachable only in-cluster.
#
# To rotate: taint both tls_self_signed_cert resources and apply; then restart
# the plugin Deployment and the CNPG operator so both sides reload.
# -----------------------------------------------------------------------------

terraform {
  required_providers {
    tls = {
      source = "hashicorp/tls"
      # renovate: datasource=terraform-provider depName=hashicorp/tls
      version = "4.4.2"
    }
  }
}

locals {
  barman_cloud_certs = {
    server = {
      secret      = "barman-cloud-server-tls"
      common_name = "barman-cloud"
      dns_names   = ["barman-cloud", "barman-cloud.cnpg-system", "barman-cloud.cnpg-system.svc"]
      usages      = ["digital_signature", "key_encipherment", "server_auth"]
    }
    client = {
      secret      = "barman-cloud-client-tls"
      common_name = "cnpg-operator"
      dns_names   = []
      usages      = ["digital_signature", "key_encipherment", "client_auth"]
    }
  }
}

resource "tls_private_key" "barman_cloud" {
  for_each    = local.barman_cloud_certs
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "barman_cloud" {
  for_each        = local.barman_cloud_certs
  private_key_pem = tls_private_key.barman_cloud[each.key].private_key_pem
  subject {
    common_name = each.value.common_name
  }
  dns_names             = each.value.dns_names
  allowed_uses          = each.value.usages
  validity_period_hours = 87600
}

resource "kubernetes_secret_v1" "barman_cloud_tls" {
  for_each = local.barman_cloud_certs
  metadata {
    name      = each.value.secret
    namespace = kubernetes_namespace.cnpg_system.metadata[0].name
  }
  type = "kubernetes.io/tls"
  data = {
    "tls.crt" = tls_self_signed_cert.barman_cloud[each.key].cert_pem
    "tls.key" = tls_private_key.barman_cloud[each.key].private_key_pem
    # Self-signed, so the certificate is its own CA.
    "ca.crt" = tls_self_signed_cert.barman_cloud[each.key].cert_pem
  }
}

resource "helm_release" "barman_cloud" {
  namespace        = kubernetes_namespace.cnpg_system.metadata[0].name
  create_namespace = false
  name             = "plugin-barman-cloud"
  atomic           = true
  cleanup_on_fail  = true
  timeout          = 300

  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "plugin-barman-cloud"
  # 0.9.0 = plugin v0.16.0, which needs CNPG 1.30 or later (operator 1.30.2
  # above). The chart owns the ObjectStore CRD (crds.create).
  version = "0.9.0"

  values = [yamlencode({
    crds = { create = true }
    # The pod's class, from the namespace's restart group.
    priorityClassName = var.restart_group.class
    certificate = {
      createClientCertificate = false
      createServerCertificate = false
      createIssuer            = false
    }
    # The plugin Deployment only answers the operator's gRPC calls and
    # reconciles ObjectStores; the work happens in the sidecar it injects into
    # each instance pod (resources set on the ObjectStore in stacks/dbaas).
    resources = {
      requests = { cpu = "10m", memory = "64Mi" }
      limits   = { memory = "256Mi" }
    }
  })]

  # No leader election: with controller-runtime's 15s/10s lease a slow etcd
  # write made the plugin exit (4 restarts in 30 min on 2026-12-26), and while
  # it is down the operator stops reconciling pg-cluster-v18. One replica with
  # the Recreate strategy needs no election. The chart hard-codes the flag, so
  # a post-renderer removes it (tests/cnpg-barman-postrender.test.sh).
  postrender = {
    binary_path = "${path.module}/files/barman-cloud-postrender.sh"
  }

  depends_on = [helm_release.cnpg, kubernetes_secret_v1.barman_cloud_tls]
}
