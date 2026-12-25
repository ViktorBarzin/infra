# The server image tag follows the chart version (values.yaml sets no image),
# so anything else that runs `ak` (signup-passkey-sweep.tf) uses this to stay
# on the same release as the server and its database schema.
output "version" {
  value = helm_release.authentik.version
}

# Authentik's own in-cluster address (sign-in-address.tf), for Cloud
# (stacks/cloud: AUTHENTIK_ADDRESS, AUTHENTIK_SIGN_IN_NAMESPACE,
# AUTHENTIK_SIGN_IN_POD_SELECTOR, AUTHENTIK_SIGN_IN_PORT, and the floors'
# Allow to the terminator).
output "sign_in" {
  value = {
    host         = local.sign_in.host
    address      = kubernetes_service_v1.sign_in.spec[0].cluster_ip
    namespace    = kubernetes_namespace.authentik.metadata[0].name
    pod_selector = local.sign_in.pod_labels
    port         = local.sign_in.container_port
    service_port = local.sign_in.service_port
  }
}
