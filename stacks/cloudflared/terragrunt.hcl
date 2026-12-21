include "root" {
  path = find_in_parent_folders()
}

dependency "infra" {
  config_path  = "../infra"
  skip_outputs = true
}

# coverage.fail-open (specs/004-saved-pages): the cloudflare provider has no
# request_limit_fail_open on Worker routes (still missing in 5.30), so every
# apply of this stack, in CI through scripts/tg and locally, sets it on every
# script route afterwards. A failing run fails the apply.
terraform {
  after_hook "worker_routes_fail_open" {
    commands     = ["apply"]
    execute      = ["python3", "${get_repo_root()}/scripts/cf-worker-routes-fail-open"]
    run_on_error = false
  }
}
