# Mail. The shop and Listmonk submit to the in-cluster mailserver on 587,
# authenticated as the shop's own mailbox tatkovagradina@viktorbarzin.me, and
# send From: that address. Bounces and replies stay in that mailbox (its
# self-alias is in stacks/mailserver extra/aliases.txt). Brevo relays it out
# (300 a day, shared). The mailserver's certificate names *.viktorbarzin.me,
# not mailserver.mailserver.svc, so a client that checks the name fails.
#
# The password comes from its source, secret/platform mailserver_accounts,
# the map the mailserver itself reads, so a password change reaches the shop
# without a copy to update. The template keeps only the shop's entry. A copy
# for reading the mailbox over IMAP is in secret/ivanpetrov/tatkovagradina/app
# (smtp_user, smtp_password); the app does not read it.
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
            password = "{{ .accounts | fromJson | dig \"tatkovagradina@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      data = [
        { secretKey = "accounts", remoteRef = { key = "platform", property = "mailserver_accounts" } },
      ]
    }
  }
}
