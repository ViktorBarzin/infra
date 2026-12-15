# Mail. The shop and Listmonk submit to the in-cluster mailserver on 587,
# authenticated as spam@, and send From: tatkovagradina@viktorbarzin.me, which
# the alias in stacks/mailserver extra/aliases.txt allows. Brevo relays it out
# (300 a day, shared). The mailserver's certificate names *.viktorbarzin.me,
# not mailserver.mailserver.svc, so a client that checks the name fails.
#
# spam@'s password comes from its source, secret/platform mailserver_accounts,
# the map the mailserver itself reads, so a password change reaches the shop
# without a copy to update (tripit holds the same value as a copy in
# secret/tripit PLANS_IMAP_PASSWORD). The template keeps only spam@'s entry.
locals {
  mail_secret = "tatkovagradina-smtp"
  mail_secret_env = [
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
            password = "{{ .accounts | fromJson | dig \"spam@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      data = [
        { secretKey = "accounts", remoteRef = { key = "platform", property = "mailserver_accounts" } },
      ]
    }
  }
}
