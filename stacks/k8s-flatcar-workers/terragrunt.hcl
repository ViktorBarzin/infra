# Flatcar Kubernetes workers: a read-only OS on the ssd VG, image layers on
# local-lvm (docs/agents/nodes.md, "Flatcar workers").
#
# Standalone on purpose, like stacks/devvm and stacks/opnsense: the root
# terragrunt.hcl already declares the local name "proxmox" for telmate/proxmox,
# and a module may hold only one required_providers block. This stack keeps the
# same PG state backend as every Tier 1 stack and generates only the providers
# it uses.

remote_state {
  backend = "pg"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = {
    # No conn_str: the pg backend reads PG_CONN_STR from the environment
    # (scripts/tg sets it).
    schema_name = "k8s_flatcar_workers"
  }
}

terraform {
  extra_arguments "no_backup" {
    commands  = ["apply", "plan", "destroy", "import"]
    arguments = ["-backup=-"]
  }

  # One token, "-var=name=value": on an apply of a saved plan terragrunt drops
  # every argument that starts with -var, and a two-token -var pair
  # would leave the value behind as a stray argument that OpenTofu rejects.
  extra_arguments "kube_config" {
    commands = get_terraform_commands_that_need_vars()
    arguments = [
      "-var=kube_config_path=${get_repo_root()}/config"
    ]
  }
}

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
      source  = "hashicorp/vault"
      version = "5.14.0"
    }
    proxmoxbpg = {
      source = "bpg/proxmox"
      # renovate: datasource=terraform-provider depName=bpg/proxmox
      version = "0.125.1"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
      # renovate: datasource=terraform-provider depName=hashicorp/kubernetes
      version = "3.3.0"
    }
    ct = {
      source = "poseidon/ct"
      # renovate: datasource=terraform-provider depName=poseidon/ct
      version = "0.14.0"
    }
    http = {
      source = "hashicorp/http"
      # renovate: datasource=terraform-provider depName=hashicorp/http
      version = "3.6.3"
    }
    random = {
      source = "hashicorp/random"
      # renovate: datasource=terraform-provider depName=hashicorp/random
      version = "3.9.1"
    }
  }
}

provider "vault" {
  address          = "${get_env("VAULT_ADDR", "https://vault.viktorbarzin.me")}"
  skip_child_token = true
}

variable "kube_config_path" {
  type = string
}

provider "kubernetes" {
  config_path = var.kube_config_path
}
PROVIDERS
}
