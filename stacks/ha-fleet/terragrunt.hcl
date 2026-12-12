include "root" {
  path           = find_in_parent_folders()
  merge_strategy = "deep"
}

# The root generates a default Cloudflare provider from the Global API key in
# secret/platform. This stack uses only its own provider (main.tf), with the
# fleet's token from secret/ha-fleet/_cf_seed, so it replaces that file and
# never opens secret/platform. The fleet manager worker that applies this
# stack then needs no read on secret/platform.
generate "cloudflare_provider" {
  path      = "cloudflare_provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = "# stacks/ha-fleet configures its Cloudflare providers in main.tf.\n"
}

# The site repo's site.yml (main.tf) is a file in a Forgejo repo, which
# svalabs/forgejo cannot write; go-gitea/gitea can, since Forgejo answers
# Gitea's API. The root generates the only required_providers block a module
# may have, so this adds gitea through an _override.tf, as stacks/backup-mx
# adds OCI. The *_override.tf gitignore rule keeps the file out of git.
generate "gitea_provider" {
  path      = "gitea_provider_override.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOT
terraform {
  required_providers {
    gitea = {
      source = "go-gitea/gitea"
      # renovate: datasource=terraform-provider depName=go-gitea/gitea
      version = "0.8.1"
    }
  }
}
EOT
}
