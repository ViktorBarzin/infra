# Dedicated secret holding ONLY the Home Assistant API tokens, split out of
# openclaw-secrets so the `homelab ha token` CLI verb can serve non-admin
# operators (emo = emil.barzin@gmail.com, group "Home Server Admins") WITHOUT
# granting them read on the full skill_secrets blob (which also carries
# slack_webhook + uptime_kuma_password). openclaw's own deployment keeps reading
# openclaw-secrets — this is purely an additive, least-privilege carve-out for
# the CLI. See infra/cli/cmd_ha.go + docs/adr/0012.
resource "kubernetes_manifest" "ha_tokens_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-tokens"
      namespace = kubernetes_namespace.openclaw.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ha-tokens"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          # keys match the homelab `ha token --instance <sofia|london>` mapping
          data = {
            sofia  = "{{ .skill_secrets | fromJson | dig \"home_assistant_sofia_token\" \"\" }}"
            london = "{{ .skill_secrets | fromJson | dig \"home_assistant_token\" \"\" }}"
          }
        }
      }
      data = [{
        secretKey = "skill_secrets"
        remoteRef = { key = "openclaw", property = "skill_secrets" }
      }]
    }
  }
}

# The tokens come from the skill_secrets JSON in Vault secret/openclaw. ESO
# adopted the Secret that a kubernetes_secret used to write (ADR-0046).
removed {
  from = kubernetes_secret.ha_tokens
  lifecycle {
    destroy = false
  }
}

# get on JUST the ha-tokens secret (resource_names pins it to this one object),
# bound to the "Home Server Admins" OIDC group — the group emo authenticates
# into. Scope deliberately excludes openclaw-secrets and every other secret.
resource "kubernetes_role" "ha_tokens_reader" {
  metadata {
    name      = "ha-tokens-reader"
    namespace = kubernetes_namespace.openclaw.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = [kubernetes_manifest.ha_tokens_secret.manifest.spec.target.name]
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding" "ha_tokens_reader" {
  metadata {
    name      = "ha-tokens-reader"
    namespace = kubernetes_namespace.openclaw.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.ha_tokens_reader.metadata[0].name
  }
  subject {
    kind      = "Group"
    name      = "Home Server Admins"
    api_group = "rbac.authorization.k8s.io"
  }
  # emo's default kubeconfig is this ServiceAccount (stacks/chrome-service/rbac.tf),
  # not his OIDC identity, so agent sessions on the devvm never hold the group
  # above: the OIDC login needs a browser and expires. Without this subject
  # `homelab ha token` returned 403 in every agent session, and scripts that
  # ignored the exit code sent an empty Bearer token, which ha-sofia raised as
  # "Login attempt failed" notifications. The same token already sits in emo's
  # Vaultwarden and ~/.config/ha-sofia-token, so this adds no new exposure.
  subject {
    kind      = "ServiceAccount"
    name      = "emo-browser"
    namespace = "chrome-service"
  }
}
