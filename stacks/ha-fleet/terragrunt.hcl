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
