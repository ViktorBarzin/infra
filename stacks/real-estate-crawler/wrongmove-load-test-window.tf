# TEMPORARY: the launch load test window (realestate-crawler
# specs/003-launch-caching, research R8 and R9, quickstart step 8). Revert
# this file and the local.wrongmove_load_test_secret_env line in
# wrongmove.tf's app_secret_env once the test has run.
#
# 1. LOAD_TEST_TOKEN, from Vault secret/wrongmove load_test_token, reaches the
#    web pods through the wrongmove-secrets ExternalSecret, and Reloader
#    restarts them. A request whose x-wrongmove-load-test header equals it is
#    metered but never refused for a daily cap, and the app's per-minute
#    limits pass it (web/src/server/load-test.server.ts). Removing only the
#    Vault key is no revert: the ExternalSecret then fails and the Secret
#    keeps its last value.
#
# 2. The devvm (10.0.10.10) reaches wrongmove.viktorbarzin.me without the
#    app's Traefik limiter (100 a second per client, burst 300, per Traefik
#    pod), as stacks/vault does for vault.viktorbarzin.me. The test sends about
#    114 requests a second for 10 minutes from that one address. This route
#    matches only that client address, which Traefik reads from the TCP peer,
#    not from a header. It carries the Ingress's middlewares except
#    wrongmove-rate-limit, in the same order. Its priority of 1000 is above the
#    Ingress (rule length) and below the Rybbit ingest paths (10000). Everyone
#    else still goes through the Ingress and its limiter.
#
# CrowdSec needs no change: it keys on Traefik's ClientHost, and 10.0.0.0/8 is
# in its parser whitelist crowdsecurity/whitelist-trusted-ips
# (stacks/crowdsec), so 429s from the devvm cannot ban it.

locals {
  wrongmove_load_test_secret_env = { LOAD_TEST_TOKEN = "load_test_token" }
}

resource "kubernetes_manifest" "wrongmove_load_test_devvm_route" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "wrongmove-load-test-devvm"
      namespace = "wrongmove"
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match    = "Host(`wrongmove.viktorbarzin.me`) && ClientIP(`10.0.10.10/32`)"
        kind     = "Rule"
        priority = 1000
        middlewares = [
          { name = "real-ip", namespace = "traefik" },
          { name = "strip", namespace = "turnstile-gate" },
          { name = "retry", namespace = "traefik" },
          { name = "error-pages", namespace = "traefik" },
          { name = "ai-bot-block", namespace = "traefik" },
          { name = "anti-ai-headers", namespace = "traefik" },
          { name = "auth", namespace = "turnstile-gate" },
          { name = "anubis", namespace = "turnstile-gate" },
          { name = "custom-csp-wrongmove", namespace = "wrongmove" },
          { name = "strip-auth-headers", namespace = "traefik" },
        ]
        services = [{
          name = "wrongmove"
          port = 3000
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }

  depends_on = [module.wrongmove]
}
