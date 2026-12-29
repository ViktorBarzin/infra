include "root" {
  path = find_in_parent_folders()
}

dependency "vault" {
  config_path  = "../vault"
  skip_outputs = true
}

# OCI and Tailscale are absent from the root's required_providers list, so
# they come in through a generated _override.tf, as in stacks/backup-mx.
generate "extra_providers" {
  path      = "extra_providers_override.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF2
terraform {
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = ">= 6.0.0"
    }
    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.30"
    }
  }
}
EOF2
}
