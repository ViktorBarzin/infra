variable "namespace" { type = string }
variable "tls_secret_name" {}
variable "tls_crt" {
  default = ""
}
variable "tls_key" {
  default = ""
}

# The wildcard certificate no longer comes from this module (ADR-0046). It
# copied secrets/privkey.pem into the state of every stack that called it.
# Now .woodpecker/renew-tls.yml writes the certificate to Vault secret/tls,
# the ExternalSecret kyverno/tls-secret reads it, and the Kyverno policy
# sync-tls-secret clones that Secret into every namespace.
#
# This block makes OpenTofu forget the Secret without deleting it, so the
# live tls-secret in each namespace stays in place for Kyverno and the
# renewal loop to keep current.
removed {
  from = kubernetes_secret.tls_secret
  lifecycle {
    destroy = false
  }
}
