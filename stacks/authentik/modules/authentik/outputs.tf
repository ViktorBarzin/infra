# The server image tag follows the chart version (values.yaml sets no image),
# so anything else that runs `ak` (signup-passkey-sweep.tf) uses this to stay
# on the same release as the server and its database schema.
output "version" {
  value = helm_release.authentik.version
}
