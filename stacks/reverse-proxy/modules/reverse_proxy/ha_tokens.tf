# Dedicated secret holding ONLY the Home Assistant API tokens, for the
# `homelab ha token` CLI verb (cli/cmd_ha.go, docs/adr/0012). It serves
# non-admin operators (emo = emil.barzin@gmail.com, group "Home Server Admins")
# WITHOUT granting them read on the full skill_secrets blob, which also carries
# slack_webhook and uptime_kuma_password.
#
# It lives here because this stack fronts both Home Assistant instances
# (ha-sofia and ha-london). It sat in the openclaw namespace until OpenClaw was
# retired on 2026-12-28.
resource "kubernetes_manifest" "ha_tokens_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ha-tokens"
      namespace = kubernetes_namespace.reverse-proxy.metadata[0].name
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
      # Vault secret/openclaw keeps its name after OpenClaw's retirement: the
      # HA tokens' canonical home, read by several other stacks too.
      data = [{
        secretKey = "skill_secrets"
        remoteRef = { key = "openclaw", property = "skill_secrets" }
      }]
    }
  }
}

# get on JUST the ha-tokens secret (resource_names pins it to this one object),
# bound to the "Home Server Admins" OIDC group — the group emo authenticates
# into. Scope deliberately excludes every other secret in this namespace.
resource "kubernetes_role" "ha_tokens_reader" {
  metadata {
    name      = "ha-tokens-reader"
    namespace = kubernetes_namespace.reverse-proxy.metadata[0].name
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
    namespace = kubernetes_namespace.reverse-proxy.metadata[0].name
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
  # not their OIDC identity, so agent sessions on the devvm never hold the group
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
