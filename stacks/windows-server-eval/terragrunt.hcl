# A Windows Server 2025 Standard evaluation VM (Proxmox VM 301) for remote
# desktop tests, next to VM 300 and apart from it. See main.tf.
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
    schema_name = "windows_server_eval"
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
