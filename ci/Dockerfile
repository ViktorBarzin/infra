FROM alpine:3.20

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

# SOPS: reads the old Tier-0 state files until ADR-0046's Finish step removes them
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
