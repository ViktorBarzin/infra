# Build context is the repo root (the build reads terragrunt.hcl for the
# provider pins); ci/Dockerfile.dockerignore sends only the files used below.
FROM alpine:3.20 AS base

# Pin versions to match CI requirements
# OpenTofu, not Terraform (ADR-0046): it encrypts every Stack state. 1.13.9 is
# Cloud's pin and matches devvm_tofu_version in playbooks/devvm.yml. A state
# written by a newer tofu cannot be read by an older one, so bump both
# together. The checksum is the linux_amd64.zip line of the release's
# SHA256SUMS. (History: Terraform 1.5.7 with hashicorp/kubernetes 3.x failed
# with "Missing Resource Identity After Update", issue #68; then 1.15.4.)
ARG TOFU_VERSION=1.13.9
ARG TOFU_SHA256=bc44eb6b06446ba83bd4072114891987f590f66cca712737a7f1147c50c539ce
ARG TERRAGRUNT_VERSION=0.99.4
ARG KUBECTL_VERSION=1.34.0
ARG VAULT_VERSION=1.18.1

# Install system packages (single layer).
# python3: required by scripts/check-ingress-auth-comments.py, invoked
#   by scripts/tg before every plan/apply.
# py3-yaml: for scripts that read YAML. (Until 2026-12-07 scripts/state-sync
#   read the SOPS age recipients with it; SOPS left the apply path then, ADR-0046.)
RUN apk add --no-cache \
    bash curl git git-crypt jq openssh-client openssl python3 py3-yaml unzip \
    && rm -rf /var/cache/apk/*

# OpenTofu
RUN curl -fsSL "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_linux_amd64.zip" \
    -o /tmp/tofu.zip \
    && echo "${TOFU_SHA256}  /tmp/tofu.zip" | sha256sum -c - \
    && unzip -o /tmp/tofu.zip tofu -d /usr/local/bin/ \
    && rm /tmp/tofu.zip \
    && tofu version

# Terragrunt runs tofu (scripts/tg sets this too).
ENV TG_TF_PATH=tofu

# Terragrunt
RUN curl -fsSL "https://github.com/gruntwork-io/terragrunt/releases/download/v${TERRAGRUNT_VERSION}/terragrunt_linux_amd64" \
    -o /usr/local/bin/terragrunt \
    && chmod +x /usr/local/bin/terragrunt \
    && terragrunt --version

# kubectl
RUN curl -fsSL "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl

# Vault CLI — required by scripts/tg for Tier 1 stack PG credential reads
# and Tier 0 advisory locks. Pinned to server version (1.18.1). Without this
# the CI pipeline surfaces the misleading "Cannot read PG credentials" error
# because scripts/tg swallows stderr ("vault: not found").
RUN curl -fsSL "https://releases.hashicorp.com/vault/${VAULT_VERSION}/vault_${VAULT_VERSION}_linux_amd64.zip" \
    -o /tmp/vault.zip \
    && unzip -o /tmp/vault.zip vault -d /usr/local/bin/ \
    && rm /tmp/vault.zip \
    && vault version

# Provider cache directory (shared across stacks)
ENV TF_PLUGIN_CACHE_DIR=/tmp/terraform-plugin-cache
ENV TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE=1
RUN mkdir -p /tmp/terraform-plugin-cache

# Providers baked into the cache, so an apply links them from the image
# instead of downloading ~500 MB into the pod (a write to the node's disk on
# every pipeline, and a failed apply whenever GitHub releases are down). The
# pins are local.provider_pins in terragrunt.hcl, read here so a Renovate
# bump there is the only edit; the build-infra-ci workflow runs on a
# terragrunt.hcl change. Every pinned provider is baked, though a stack
# declares only the ones its code uses. random, null and external are
# unpinned in the stacks that use them, so their newest release is baked; a
# stack that resolves another version downloads it as before.
FROM base AS providers
COPY terragrunt.hcl /src/terragrunt.hcl
RUN mkdir /src/pins \
    && awk 'BEGIN { print "terraform {"; print "  required_providers {"; \
                    print "    random   = { source = \"hashicorp/random\" }"; \
                    print "    null     = { source = \"hashicorp/null\" }"; \
                    print "    external = { source = \"hashicorp/external\" }" } \
            /^  provider_pins = \{/ {p=1; next} \
            p && /^  \}/ {p=0} \
            p && match($0, /^    ([a-z0-9]+) = \{/) {split($0, a, " "); name=a[1]} \
            p && /^      source *=/ {src=$3} \
            p && /^      version *=/ {printf "    %s = { source = %s, version = %s }\n", name, src, $3} \
            END { print "  }"; print "}" }' \
       /src/terragrunt.hcl > /src/pins/versions.tf \
    && grep -q 'hashicorp/kubernetes' /src/pins/versions.tf \
    && cd /src/pins \
    && tofu init -backend=false -input=false \
    && ls -R /tmp/terraform-plugin-cache | grep -c linux_amd64

FROM base
COPY --from=providers /tmp/terraform-plugin-cache /tmp/terraform-plugin-cache

WORKDIR /workspace

# ci-route: the route step of every repo's .woodpecker/build.yml (plan
# docs/plans/2026-11-26-gha-quota-fallback.md). Stdlib Python only.
COPY ci/route/ci_route.py /usr/local/bin/ci-route
