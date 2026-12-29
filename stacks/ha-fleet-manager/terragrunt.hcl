include "root" {
  path = find_in_parent_folders()
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

dependency "vault" {
  config_path  = "../vault"
  skip_outputs = true
}

dependency "external-secrets" {
  config_path  = "../external-secrets"
  skip_outputs = true
}

# The infra git-crypt key file, which a stack in this folder turns into a
# Secret. It lives in the common git dir: ../../.git in the main checkout and
# in CI, the main checkout's .git in a `homelab work` worktree, whose own .git
# is a file.
inputs = {
  git_crypt_key_path = "${run_cmd("--terragrunt-quiet", "git", "rev-parse", "--path-format=absolute", "--git-common-dir")}/git-crypt/keys/default"
}
