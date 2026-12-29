include "root" {
  path = find_in_parent_folders()
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

# The root declares the local name "proxmox" for telmate/proxmox, and a module
# may hold only one required_providers block. This stack needs bpg/proxmox for
# the controller's PVE user, ACL and token, so an override file swaps the
# source of that one name: OpenTofu merges required_providers entries from
# *_override.tf files per provider name. The file is generated, not committed
# (the *_override.tf gitignore rule), as in stacks/backup-mx.
generate "proxmox_override" {
  path      = "proxmox_override.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  required_providers {
    proxmox = {
      source = "bpg/proxmox"
      # renovate: datasource=terraform-provider depName=bpg/proxmox
      version = "0.125.1"
    }
  }
}
EOF
}
