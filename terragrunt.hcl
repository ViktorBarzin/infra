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

  # Providers: see generate "k8s_providers" below.
  # Every version is pinned exactly, and Renovate owns the pin (the
  # "# renovate:" line above each one; renovate.json5 holds the majors that
  # need a supervised migration). Lockfiles are gitignored, so the pin is
  # what CI resolves: each version is what an unpinned CI init resolved on
  # 2026-10-12, so pinning changed nothing that runs. scripts/tg re-inits a
  # workstation whose local lockfile predates a bump.
  provider_pins = {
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
    # v5 since 2026-10-16 (rewrite: cloudflare_record became
    # cloudflare_dns_record, worker_* became workers_*, zone_settings_override
    # became per-setting zone_setting). The renames were carried by moved
    # blocks, applied to every stack holding Cloudflare objects and then
    # removed the same day.
    cloudflare = {
      source = "cloudflare/cloudflare"
      # renovate: datasource=terraform-provider depName=cloudflare/cloudflare
      version = "5.30.0"
    }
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
    authentik = {
      source = "goauthentik/authentik"
      # renovate: datasource=terraform-provider depName=goauthentik/authentik
      version = "2026.8.0"
    }
    # kubectl (gavinbunney): workaround for hashicorp/kubernetes
    # `kubernetes_manifest` panics on Kyverno CRDs. See beads code-e2dp.
    kubectl = {
      source = "gavinbunney/kubectl"
      # renovate: datasource=terraform-provider depName=gavinbunney/kubectl
      version = "1.19.0"
    }
    # Configured by stacks/infra's own generate "proxmox_provider".
    proxmox = {
      source = "telmate/proxmox"
      # renovate: datasource=terraform-provider depName=telmate/proxmox
      version = "3.0.2-rc10"
    }
    # Forgejo's own objects: push lists, collaborators and teams. The stacks
    # that use it configure it themselves (stacks/forgejo-acl).
    forgejo = {
      source = "svalabs/forgejo"
      # renovate: datasource=terraform-provider depName=svalabs/forgejo
      version = "1.7.0"
    }
  }

  code_providers = compact(split(",", run_cmd("--terragrunt-quiet", "python3", "${get_repo_root()}/scripts/stack-providers", get_terragrunt_dir())))
  # The Cloudflare provider block reads its key from Vault (cloudflare_provider
  # below), so a stack that uses Cloudflare needs vault too.
  stack_providers = [
    for name in sort(keys(local.provider_pins)) : name
    if contains(local.code_providers, name) || (name == "vault" && contains(local.code_providers, "cloudflare"))
  ]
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

# Providers. A stack declares and configures only the shared providers its
# code uses: scripts/stack-providers reads the stack's .tf files, the
# generate blocks in its terragrunt.hcl and every local module it calls, and
# prints the provider names. Until 2026-12-28 every stack declared all eight
# and started each of them on every plan, used or not.
#
# A stack adds a provider outside this list (oracle/oci, go-gitea/gitea,
# tailscale) through an *_override.tf generate block, as stacks/backup-mx
# does: OpenTofu merges it into the one required_providers block below.
# The pins and the per-stack list are in locals at the top of this file.
generate "k8s_providers" {
  path      = "providers.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOF
terraform {
  required_providers {
%{for name in local.stack_providers~}
    ${name} = {
      source  = "${local.provider_pins[name].source}"
      version = "${local.provider_pins[name].version}"
    }
%{endfor~}
  }
}

# Declared in every stack: the kube_config extra argument passes it to every
# command, and an undeclared -var is an error.
variable "kube_config_path" {
  type    = string
  default = "~/.kube/config"
}
%{if contains(local.stack_providers, "kubernetes")~}

provider "kubernetes" {
  config_path = var.kube_config_path
  # GoKubeDownscaler writes downscaler/ on namespaces and workloads after a
  # Cold start (ADR-0058, ADR-0068). Without it, any apply during a Hold
  # would remove the replica records and the apps would not come back.
  # The cold-start.viktorbarzin.me/ entry covers only the hub annotation,
  # which the controller no longer writes. Remove it in the same landing as
  # the authentik, dbaas and vault stacks that declare the annotation, not
  # before: an apply of one of them from code without the declaration would
  # strip the annotation, and nothing puts it back. Heredocs keep
  # backslashes, so the generated regex is ^cold-start\.viktorbarzin\.me/.
  ignore_annotations = ["^downscaler/", "^cold-start\\.viktorbarzin\\.me/"]
}
%{endif~}
%{if contains(local.stack_providers, "helm")~}

provider "helm" {
  kubernetes = {
    config_path = var.kube_config_path
  }
}
%{endif~}
%{if contains(local.stack_providers, "vault")~}

provider "vault" {
  # VAULT_ADDR when set: CI sets the in-cluster http://vault-active.vault.svc.cluster.local:8200,
  # which skips the public ingress and its rate limit. The devvm default is the public URL.
  address          = "${get_env("VAULT_ADDR", "https://vault.viktorbarzin.me")}"
  skip_child_token = true
}
%{endif~}
%{if contains(local.stack_providers, "kubectl")~}

provider "kubectl" {
  config_path      = var.kube_config_path
  load_config_file = true
}
%{endif~}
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
  path        = "cloudflare_provider.tf"
  if_exists   = "overwrite_terragrunt"
  disable     = !contains(local.stack_providers, "cloudflare")
  if_disabled = "remove_terragrunt"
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

  # A namespace's restart group and the PriorityClass of its pods (ADR-0066,
  # ADR-0068). A stack picks ONE entry per namespace and takes the namespace
  # label, the hub annotation and the pods' class from it, so no stack writes a
  # group or class string. Pod templates name their class so a pod created
  # while Kyverno is down (every boot) still gets it.
  _restart_groups = {
    critical_hub = { group = "1-critical", class = "critical-hub", gpu_class = "critical-hub", hub = true }
    critical     = { group = "1-critical", class = "critical", gpu_class = "critical-gpu", hub = false }
    user_facing  = { group = "2-user-facing", class = "user-facing", gpu_class = "user-facing-gpu", hub = false }
    nice_to_have = { group = "3-nice-to-have", class = "nice-to-have", gpu_class = "nice-to-have-gpu", hub = false }
    # Woodpecker only: restarts with group 3, runs at the ci class.
    ci = { group = "3-nice-to-have", class = "ci", gpu_class = "ci", hub = false }
  }
  restart_groups = { for k, v in local._restart_groups : k => merge(v, {
    ns_labels      = { "restart-group" = v.group }
    ns_annotations = v.hub ? { "cold-start.viktorbarzin.me/hub" = "true" } : {}
  }) }
}
EOF
}
