# Which images may run, and where Kyverno sets imagePullPolicy. Locals only,
# so tests/cloud-access.test.sh and tests/cloud-deploy.test.sh read them with
# `tofu console`, as generate-conditions.tf is read.
#
# trusted_registry_patterns is require-trusted-registries' allowlist
# (security-policies.tf). Cloud's IMAGE_REGISTRIES, the hosts a Project File
# may name for a published image (stacks/cloud deploy_rules.tf,
# cloud_image_registries), must stay a subset of its explicit hosts:
# tests/cloud-deploy.test.sh checks it, so a host Cloud offers is never one
# this policy refuses at admission with a worse message than the Plan's.
#
# pull_policy_namespace_selector is the namespaces set-image-pull-policy
# mutates: every one but Cloud's Project namespaces (label
# cloud.viktorbarzin.me/managed=true, which the reconciler sets on each
# p-* namespace; stacks/cloud). Cloud renders imagePullPolicy Always for a
# published image and for another Project's image (the cloud repo's spec
# 003-app-sources, image.no-pull-credential), so the kubelet asks the
# registry with the pod's own credentials, which it has none of, on every
# start. IfNotPresent would let such a pod start from an image another
# workload left on the node, a private one included. Cloud's own builds
# keep the Kubernetes default (IfNotPresent for a tag and digest), the
# value Kyverno gave them before. tests/cloud-access.test.sh probes the
# selector on a real API server with a stand-in policy.
locals {
  # Image allowlist for require-trusted-registries. Every entry is a prefix
  # followed by one trailing "*", which the ValidatingPolicy checks with
  # startsWith (the ClusterPolicy matched the same strings as wildcards).
  trusted_registry_patterns = [
    # Explicit registries
    "docker.io/*", "ghcr.io/*", "quay.io/*", "registry.k8s.io/*",
    "gcr.io/*", "us-docker.pkg.dev/*", "lscr.io/*",
    "codeberg.org/*", "mcr.microsoft.com/*", "nvcr.io/*",
    "oci.external-secrets.io/*", "reg.kyverno.io/*",
    "docker.n8n.io/*", "registry.gitlab.com/*",
    # Trivy Operator (2026-10-10): the trivy-operator chart
    # 0.37.0 pulls the operator, the Trivy server and every scan
    # job from mirror.gcr.io/aquasec/{trivy-operator,trivy}.
    # Scoped to the aquasec path rather than all of mirror.gcr.io.
    # The node-collector comes from ghcr.io, already allowed.
    "mirror.gcr.io/aquasec/*",
    # Private
    "forgejo.viktorbarzin.me/*", "10.0.20.10*",
    # Legacy private registry (decommissioned 2026-05-07 per CLAUDE.md).
    # No live workload pulls from it; only stale completed Job records
    # (e.g. old wealthfolio-sync jobs) still carry the image ref.
    "registry.viktorbarzin.me/*",
    # DockerHub library (bare image names without slash)
    "alpine*", "busybox*", "kong*", "mysql*", "nginx*", "postgres*", "python*",
    # DockerHub user repos (no registry prefix, has slash) —
    # enumerated from current cluster state. New entries added
    # 2026-05-22 after Enforce caught these as unallowlisted:
    # amruthpillai (resume), athomasson2 (ebook2audiobook),
    # nousresearch (hermes-agent), opentripplanner (osm-routing),
    # rhasspy (whisper/piper). netboxcommunity went with netbox (2026-12-26).
    # 2026-06-05: mauriceboe (TREK group-trip planner trial).
    "actualbudget/*", "afadil/*", "amruthpillai/*", "athomasson2/*",
    "binwiederhier/*", "bitnami/*",
    "apache/*", "clickhouse/*", "cloudflare/*", "coturn/*", "crowdsecurity/*",
    "curlimages/*", "deluan/*", "dgtlmoon/*", "dolthub/*",
    "dpage/*", "dperson/*", "edoburu/*", "esanchezm/*",
    "freikin/*", "gotenberg/*", "hackmdio/*", "hashicorp/*",
    "headscale/*", "jhonderson/*", "kebe/*", "library/*",
    "lissy93/*", "louislam/*", "matrixdotorg/*", "mauriceboe/*",
    "mendhak/*",
    "mghee/*", "mindflavor/*", "mpepping/*",
    "netsampler/*", "nousresearch/*", "nvidia/*",
    # 2026-10-30: osminogin (tor-simple, replaced dperson/torproxy).
    "osminogin/*",
    "openresty/*", "opentripplanner/*",
    "phpipam/*", "phpmyadmin/*", "privatebin/*", "prom/*",
    # 2026-07-12: sablierapp (scale-to-zero wake layer, ADR-0022).
    "prompve/*", "rancher/*", "rhasspy/*", "roundcube/*",
    "sablierapp/*", "sclevine/*",
    "shadowsocks/*", "shlinkio/*", "stirlingtools/*",
    "technitium/*", "teddysun/*", "temporalio/*",
    "typhonragewind/*", "tzahi12345/*", "vabene1111/*",
    "vaultwarden/*", "viktorbarzin/*", "viren070/*",
    "woodpeckerci/*", "zelest/*",
  ]
  trusted_registry_prefixes = [for p in local.trusted_registry_patterns : trimsuffix(p, "*")]

  pull_policy_namespace_selector = {
    matchExpressions = [{
      key      = "cloud.viktorbarzin.me/managed"
      operator = "NotIn"
      values   = ["true"]
    }]
  }
}
