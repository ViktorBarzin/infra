include "root" {
  path           = find_in_parent_folders()
  merge_strategy = "deep"
}

# Forgejo's shared rate-limit chain (Traefik, 10 req/s average, burst 50 per
# client and pod) answers 429 when Terraform reads this stack's ~100 repos,
# collaborators and webhooks. Parallelism 1 alone did not keep it under: the
# nightly drift plan still died on 429s reading forgejo_repository_webhook in
# 3 of the 4 runs from 2026-12-07 to 12-10 (DriftStackErrored), because
# sequential calls to a fast API still run above 10 a second.
#
# So inside the cluster, where every CI apply and drift plan runs, the
# provider talks to the Forgejo Service directly and skips Traefik and its
# limiter. KUBERNETES_SERVICE_HOST is set in every pod and nowhere else; from
# the devvm the public host is used, still at parallelism 1.
inputs = {
  forgejo_api_host = get_env("KUBERNETES_SERVICE_HOST", "") != "" ? "http://forgejo.forgejo.svc.cluster.local" : "https://forgejo.viktorbarzin.me"
}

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
