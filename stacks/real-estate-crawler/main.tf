# Wrongmove (wrongmove*.tf, authentik.tf, telemetry.tf). The old Python app
# and its namespace realestate-crawler are gone; everything here runs in the
# namespace wrongmove that module.wrongmove creates.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}
