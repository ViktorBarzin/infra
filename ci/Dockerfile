FROM alpine:3.20

# Pin versions to match CI requirements
# 1.15.4 matches the devvm fleet (which has applied every stack on it).
# The old 1.5.7 pin (last-MPL era) combined with hashicorp/kubernetes 3.x
# produced provider-side "Missing Resource Identity After Update" failures
# on redis/dbaas updates that a modern core does not (issue #68) — the
# old-core + new-provider-SDK pairing is the broken combination.
ARG TERRAFORM_VERSION=1.15.4
ARG TERRAGRUNT_VERSION=0.99.4
# sops 3.12.0+ reads post-quantum age recipients (age1pq1...); keep it in step
# with devvm_sops_version in playbooks/devvm.yml. CI needs no age binary: sops
# carries its own age code, and CI decrypts with Vault Transit.
ARG SOPS_VERSION=3.13.3
ARG SOPS_SHA256=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
ARG KUBECTL_VERSION=1.34.0
ARG VAULT_VERSION=1.18.1

# Install system packages (single layer).
# python3: required by scripts/check-ingress-auth-comments.py, invoked
#   by scripts/tg before every plan/apply.
# py3-yaml: required by scripts/state-sync, which reads the age recipients out
#   of .sops.yaml. Alpine's python3 does NOT bundle PyYAML, and its absence was
#   SILENT and destructive: the extraction ends in `2>/dev/null || echo ""`, so
#   the import error was swallowed and AGE_RECIPIENTS became the empty string,
#   and `sops -e --age ""` writes a state file with NO age recipient at all.
#   Every Tier-0 state CI encrypted was therefore recoverable only through
#   Vault Transit — and only at the in-cluster address CI itself records, so
#   platform, cnpg, dbaas and external-secrets could not be decrypted from
#   anywhere but inside the cluster whose recovery they exist to serve. Found
#   and repaired 2026-09-16. state-sync now refuses to encrypt with an empty
#   recipient list, so this can fail loudly rather than silently again.
RUN apk add --no-cache \
    bash curl git git-crypt jq openssh-client openssl python3 py3-yaml unzip \
    && rm -rf /var/cache/apk/*

# Terraform
RUN curl -fsSL "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" \
    -o /tmp/terraform.zip \
    && unzip -o /tmp/terraform.zip terraform -d /usr/local/bin/ \
    && rm /tmp/terraform.zip \
    && terraform version

# Terragrunt
RUN curl -fsSL "https://github.com/gruntwork-io/terragrunt/releases/download/v${TERRAGRUNT_VERSION}/terragrunt_linux_amd64" \
    -o /usr/local/bin/terragrunt \
    && chmod +x /usr/local/bin/terragrunt \
    && terragrunt --version

# SOPS (for state encryption)
RUN curl -fsSL "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.amd64" \
    -o /usr/local/bin/sops \
    && echo "${SOPS_SHA256}  /usr/local/bin/sops" | sha256sum -c - \
    && chmod +x /usr/local/bin/sops \
    && sops --version --disable-version-check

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

WORKDIR /workspace

# ci-route: the route step of every repo's .woodpecker/build.yml (plan
# docs/plans/2026-11-26-gha-quota-fallback.md). Stdlib Python only.
COPY route/ci_route.py /usr/local/bin/ci-route
