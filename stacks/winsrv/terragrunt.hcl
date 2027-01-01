# Proxmox VM 301, the shared Windows machine (Windows Server 2025, WINSRV).
# See main.tf. State schema winsrv (windows_server_eval until 2026-12-29).
#
# Standalone like stacks/ha-fleet-sim and stacks/opnsense: it does not include
# the root terragrunt.hcl, whose providers.tf already declares the local name
# "proxmox" for telmate/proxmox. This stack carries the same PG state backend
# and encryption as every Tier 1 stack and generates only the providers it uses.

remote_state {
  backend = "pg"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    # No conn_str: the pg backend reads PG_CONN_STR from the environment
    # (scripts/tg sets it), so the state password stays out of generated files.
    schema_name = "winsrv"
  }
}

terraform {
  extra_arguments "no_backup" {
    commands  = ["apply", "plan", "destroy", "import"]
    arguments = ["-backup=-"]
  }

  # A snapshot of VM 301 before and after every apply, so a change that breaks
  # the shared Windows machine can be rolled back (scripts/pve-vm-snapshot).
  # The plan gate in scripts/tg runs `apply` only when the plan has changes,
  # so the hourly no-change runs take none. A failed snapshot stops the apply.
  # The after snapshot is taken only when the apply succeeds.
  before_hook "vm_snapshot" {
    commands = ["apply", "destroy"]
    execute  = ["bash", "-c", "${get_repo_root()}/scripts/pve-vm-snapshot 301 before \"terraform apply of stacks/winsrv at $(git -C ${get_repo_root()} rev-parse --short HEAD)\""]
  }
  after_hook "vm_snapshot" {
    commands = ["apply", "destroy"]
    execute  = ["bash", "-c", "${get_repo_root()}/scripts/pve-vm-snapshot 301 after \"terraform apply of stacks/winsrv at $(git -C ${get_repo_root()} rev-parse --short HEAD)\""]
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
