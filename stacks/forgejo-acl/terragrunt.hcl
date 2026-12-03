include "root" {
  path           = find_in_parent_folders()
  merge_strategy = "deep"
}

# Forgejo's shared rate-limit chain answers 429 when Terraform reads this
# stack's 60-odd repos, collaborators and webhooks at the default 10 at a
# time. One at a time stays under it, for plans and applies alike.
terraform {
  extra_arguments "forgejo_rate_limit" {
    commands  = ["plan", "apply", "refresh", "import", "destroy"]
    arguments = ["-parallelism=1"]
  }
}

# Forgejo must be up before its API can be configured.
dependency "forgejo" {
  config_path  = "../forgejo"
  skip_outputs = true
}
