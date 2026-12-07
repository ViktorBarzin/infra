# Terraform-built devvm VMs: drills now, the replacement devvm later
# (docs/runbooks/devvm-drill.md, docs/plans/2026-11-11-disposable-devvm.md).
#
# Standalone on purpose: it does not include the root terragrunt.hcl. The root
# generates one providers.tf for every stack, which already declares the local
# name "proxmox" for telmate/proxmox, and a module may hold only one
# required_providers block. Adding bpg/proxmox there would be a global change
# (CI then re-applies every platform stack) for the sake of this stack. So this
# stack carries the same PG state backend as every Tier 1 stack and generates
# only the two providers it uses, the same way stacks/opnsense does.

remote_state {
  backend = "pg"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    # No conn_str: the pg backend reads PG_CONN_STR from the environment
    # (scripts/tg sets it). A conn_str here would copy the state password into
    # the generated backend.tf and .terraform/terraform.tfstate, and from there
    # into the devvm home backups (ADR-0046).
    schema_name = "devvm"
  }
}

terraform {
  extra_arguments "no_backup" {
    commands  = ["apply", "plan", "destroy", "import"]
    arguments = ["-backup=-"]
  }
}

# State encryption, as the root terragrunt.hcl generates for every Tier-1
# stack (ADR-0046). This stack does not include the root, so it carries its
# own copy; keep the two in step.
generate "encryption" {
  path      = "encryption.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  encryption {
    key_provider "external" "transit" {
      command = ["${get_repo_root()}/scripts/tofu-transit-key", "tofu-state"]
    }
    method "aes_gcm" "transit" {
      keys = key_provider.external.transit
    }
    state {
      method   = method.aes_gcm.transit
      enforced = true
    }
    plan {
      method   = method.aes_gcm.transit
      enforced = true
    }
  }
}
EOF
}

generate "providers" {
  path      = "providers.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<PROVIDERS
terraform {
  required_providers {
    vault = {
      source = "hashicorp/vault"
      # renovate: datasource=terraform-provider depName=hashicorp/vault
      version = "5.14.0"
    }
    proxmoxbpg = {
      source = "bpg/proxmox"
      # renovate: datasource=terraform-provider depName=bpg/proxmox
      version = "0.125.1"
    }
  }
}

provider "vault" {
  address          = "${get_env("VAULT_ADDR", "https://vault.viktorbarzin.me")}"
  skip_child_token = true
}
PROVIDERS
}
