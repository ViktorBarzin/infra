# Mail. The shop and Listmonk send through the shop's own Brevo account
# (smtp-relay.brevo.com:587, STARTTLS), From: info@tatkovagradina.com, whose
# domain is authenticated in Brevo (SPF and DKIM in Ivan's zone, infra#307).
# Replies to info@ reach the shop's Gmail through Cloudflare Email Routing.
#
# The Brevo SMTP login and key live in secret/ivanpetrov/tatkovagradina/app
# (brevo_smtp_login, brevo_smtp_key); this ExternalSecret hands them to both.
locals {
  mail_secret = "tatkovagradina-smtp"
  mail_secret_env = [
    { name = "SMTP_USER", secret = local.mail_secret, key = "user" },
    { name = "SMTP_PASSWORD", secret = local.mail_secret, key = "password" },
  ]
}

resource "kubernetes_manifest" "mail" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.mail_secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.mail_secret
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            user     = "{{ .user }}"
            password = "{{ .password }}"
          }
        }
      }
      data = [
        { secretKey = "user", remoteRef = { key = "ivanpetrov/tatkovagradina/app", property = "brevo_smtp_login" } },
        { secretKey = "password", remoteRef = { key = "ivanpetrov/tatkovagradina/app", property = "brevo_smtp_key" } },
      ]
    }
  }
}
