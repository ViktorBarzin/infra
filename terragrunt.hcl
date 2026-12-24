# Root Terragrunt configuration
# Provides DRY provider, backend, and variable loading for all stacks.

# OpenTofu runs every stack (ADR-0046); scripts/tg points terragrunt at tofu.
# Two-tier state backend, both encrypted by OpenTofu (generate "encryption" below):
#   Tier 0 (bootstrap): local state, committed to git as
#     state/stacks/<stack>/terraform.tfstate.tofu; must exist before PG is reachable.
#   Tier 1 (everything else): PG backend on CNPG cluster, native pg_advisory_lock.
locals {
  tier0_stacks = ["infra", "platform", "cnpg", "vault", "dbaas", "external-secrets"]
  stack_name   = replace(path_relative_to_include(), "stacks/", "")
  is_tier0     = contains(local.tier0_stacks, local.stack_name)
}

remote_state {
  backend = local.is_tier0 ? "local" : "pg"
  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }
  config = local.is_tier0 ? {
    path = "${get_repo_root()}/state/${path_relative_to_include()}/terraform.tfstate"
  } : {
    # No conn_str: the pg backend reads PG_CONN_STR from the environment
    # (scripts/tg sets it). A conn_str here would copy the state password into
    # the generated backend.tf and .terraform/terraform.tfstate, and from there
    # into the devvm home backups (ADR-0046).
    schema_name = local.stack_name
  }
}

# Load config.tfvars (plaintext). Secrets come from Vault KV — authenticate via `vault login -method=oidc`.
terraform {
  extra_arguments "common_vars" {
    commands = get_terraform_commands_that_need_vars()
    required_var_files = [
      "${get_repo_root()}/config.tfvars"
    ]
  }

  extra_arguments "no_backup" {
    commands = ["apply", "plan", "destroy", "import"]
    arguments = ["-backup=-"]
  }

  extra_arguments "kube_config" {
    commands = get_terraform_commands_that_need_vars()
    arguments = [
      "-var", "kube_config_path=${get_repo_root()}/config"
    ]
  }
}

# Generate kubernetes + helm + cloudflare + proxmox providers for all stacks.
# (Stacks that don't use proxmox simply omit any `provider "proxmox" {}` block;
# the required_providers entry is harmless. The pre-2026-05-26 trick of the
# infra stack overriding this block to add proxmox stopped working under
# Terragrunt v0.77 — same-name generate blocks are now forbidden — so proxmox
# is declared globally instead. The `provider "proxmox" {}` config lives in
# stacks/infra/terragrunt.hcl, generated under a different filename so it
# doesn't collide with this providers.tf.)
generate "k8s_providers" {
  path      = "providers.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  required_providers {
    # Every provider is pinned to one exact version, and Renovate owns the
    # pin (the "# renovate:" line above each one; renovate.json5 holds the
    # majors that need a supervised migration). Lockfiles are gitignored, so
    # the pin is what CI resolves: each version below is what an unpinned CI
    # init resolved on 2026-10-12, so pinning changed nothing that runs.
    # scripts/tg re-inits a workstation whose local lockfile predates a bump.
    #
    # hashicorp/kubernetes 3.0.x-3.1.x ship a provider-side resource-identity
    # bug ("Missing Resource Identity After Update") that failed redis/dbaas
    # on every CI apply that touched a resource (issue #68); fixed upstream
    # in 3.2.1. Never pin below 3.2.1.
    kubernetes = {
      source = "hashicorp/kubernetes"
      # renovate: datasource=terraform-provider depName=hashicorp/kubernetes
      version = "3.3.0"
    }
    helm = {
      source = "hashicorp/helm"
      # renovate: datasource=terraform-provider depName=hashicorp/helm
      version = "3.3.0"
    }
    vault = {
      source = "hashicorp/vault"
      # renovate: datasource=terraform-provider depName=hashicorp/vault
      version = "5.13.0"
    }
    cloudflare = {
      source = "cloudflare/cloudflare"
      # v5 since 2026-10-16 (rewrite: cloudflare_record became
      # cloudflare_dns_record, worker_* became workers_*, zone_settings_override
      # became per-setting zone_setting). The renames were carried by moved
      # blocks, applied to every stack holding Cloudflare objects and then
      # removed the same day.
      # renovate: datasource=terraform-provider depName=cloudflare/cloudflare
      version = "5.30.0"
    }
    authentik = {
      source = "goauthentik/authentik"
      # 2026.x since 2026-10-16, matching the server's year line (server
      # 2026.8.4). Measured before landing: all five consumer stacks
      # (authentik, rbac, k8s-dashboard, f1-stream, tripit) planned on 2026.8.0
      # with no destroy or replace. The one difference: 2026.5 reads back
      # `redirect_uri_type` on each allowed_redirect_uris entry, so every entry
      # now sets it to "authorization" (the server default) to keep plans at
      # zero. 2026.x also manages `grant_types`, which replaced the f1-stream
      # API workaround and fixed the empty list on kubernetes-agent.
      #
      # Earlier history: the floor was raised from ~> 2024.10 on 2026-09-02
      # because 2024.12.1 sent email-stage token_expiry as a number, which the
      # 2026.8 server rejects with a 400.
      # renovate: datasource=terraform-provider depName=goauthentik/authentik
      version = "2026.8.0"
    }
    # kubectl (gavinbunney) — workaround for hashicorp/kubernetes
    # `kubernetes_manifest` panics on Kyverno CRDs. See beads code-e2dp.
    # Declared for all stacks but only used where opted-in.
    kubectl = {
      source = "gavinbunney/kubectl"
      # renovate: datasource=terraform-provider depName=gavinbunney/kubectl
      version = "1.19.0"
    }
    proxmox = {
      source = "telmate/proxmox"
      # renovate: datasource=terraform-provider depName=telmate/proxmox
      version = "3.0.2-rc10"
    }
    # Forgejo's own objects: push lists, collaborators and teams
    # (stacks/forgejo-acl). Declared for all stacks like proxmox; only
    # forgejo-acl configures it.
    forgejo = {
      source = "svalabs/forgejo"
      # renovate: datasource=terraform-provider depName=svalabs/forgejo
      version = "1.7.0"
    }
  }
}

variable "kube_config_path" {
  type    = string
  default = "~/.kube/config"
}

provider "kubernetes" {
  config_path = var.kube_config_path
  # `homelab restart hold` and GoKubeDownscaler write these on namespaces and
  # workloads during a host restart (ADR-0058). Without this, any apply in a
  # hold would remove the replica records and the apps would not come back.
  ignore_annotations = ["^downscaler/"]
}

provider "helm" {
  kubernetes = {
    config_path = var.kube_config_path
  }
}

provider "vault" {
  # VAULT_ADDR when set: CI sets the in-cluster http://vault-active.vault.svc.cluster.local:8200,
  # which skips the public ingress and its rate limit. The devvm default is the public URL.
  address          = "${get_env("VAULT_ADDR", "https://vault.viktorbarzin.me")}"
  skip_child_token = true
}

provider "kubectl" {
  config_path      = var.kube_config_path
  load_config_file = true
}
EOF
}

# Generate Cloudflare provider config (separate file to avoid conflicts
# with stacks that override providers.tf, e.g. infra stack).
# DNS records are created per-service via ingress_factory's dns_type param.
# The key comes from an ephemeral read: a data source would save a copy of the
# whole of secret/platform into every stack's state (docs/agents/terraform.md,
# "Provider credentials"). Ephemeral values fit only provider blocks, locals and
# write-only arguments, so a stack that needs another secret/platform key in a
# resource reads it with its own data source.
generate "cloudflare_provider" {
  path      = "cloudflare_provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
ephemeral "vault_kv_secret_v2" "cf_platform" {
  mount = "secret"
  name  = "platform"
}

provider "cloudflare" {
  api_key = ephemeral.vault_kv_secret_v2.cf_platform.data["cloudflare_api_key"]
  email   = "vbarzin@gmail.com"
}
EOF
}

# State and plan encryption (ADR-0046). OpenTofu encrypts each state and plan
# file with AES-GCM before it writes it.
#   Tier 1: a new data key per write from the Vault transit key tofu-state,
#     through scripts/tofu-transit-key. The state keeps only the wrapped key, so
#     reading a Tier-1 state needs Vault and a token with the transit grant.
#   Tier 0: a key derived (pbkdf2) from the Tier-0 passphrase, so these six
#     states open while Vault is down. The key_provider block is not here: it
#     holds the passphrase, so scripts/tg passes it in TF_ENCRYPTION, which
#     OpenTofu merges with this block. The passphrase lives in Vault at
#     secret/tofu-state#tier0_passphrase, in Vaultwarden and in the emergency kit.
# enforced = true: a state or plan that is not encrypted fails to load.
generate "encryption" {
  path      = "encryption.tf"
  if_exists = "overwrite_terragrunt"
  contents  = (local.is_tier0 ? <<EOF
terraform {
  encryption {
    method "aes_gcm" "tier0" {
      keys = key_provider.pbkdf2.tier0
    }
    state {
      method   = method.aes_gcm.tier0
      enforced = true
    }
    plan {
      method   = method.aes_gcm.tier0
      enforced = true
    }
  }
}
EOF
    : <<EOF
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
  )
}

# Generate shared tiers locals for all stacks.
# Previously duplicated in 67+ stacks; now defined once here.
generate "tiers" {
  path      = "tiers.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
locals {
  tiers = {
    core    = "0-core"
    cluster = "1-cluster"
    gpu     = "2-gpu"
    edge    = "3-edge"
    aux     = "4-aux"
  }
}
EOF
}
