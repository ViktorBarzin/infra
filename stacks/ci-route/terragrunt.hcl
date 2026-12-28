include "root" {
  path           = find_in_parent_folders()
  merge_strategy = "deep"
}

# The Forgejo system webhook (main.tf) goes through Forgejo's admin API. In
# a pod (CI, drift detection) the provider talks to the Forgejo Service, as
# stacks/forgejo-acl does; from the devvm, the public host.
inputs = {
  forgejo_api_host = get_env("KUBERNETES_SERVICE_HOST", "") != "" ? "http://forgejo.forgejo.svc.cluster.local" : "https://forgejo.viktorbarzin.me"
}

# svalabs/forgejo and go-gitea/gitea manage repo webhooks only, not system
# webhooks, so the one instance-wide hook is a plain REST object. The root
# generates the only required_providers block a module may have, so this
# adds restapi through an _override.tf, as stacks/ha-fleet adds gitea.
generate "restapi_provider" {
  path      = "restapi_provider_override.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<EOT
terraform {
  required_providers {
    restapi = {
      source = "Mastercard/restapi"
      # renovate: datasource=terraform-provider depName=Mastercard/restapi
      version = "3.0.1"
    }
  }
}
EOT
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

dependency "forgejo" {
  config_path  = "../forgejo"
  skip_outputs = true
}
