# Speedy's daily payout email reaches the shop by itself (viktor/tatkovagradina
# spec 006, payouts.email-*; issue #19). Ivan decided on 2026-12-19: the shop's
# Gmail forwards Speedy's "СПИДИ Парични Преводи" to payouts@tatkovagradina.com,
# an address on the shop's own domain, and this Email Worker posts each such
# message to the shop, which marks the paid orders Платена. No mailbox and no
# Gmail password; the test mailbox tatkovagradina-payouts@viktorbarzin.me is no
# longer needed once Ivan's Gmail filter points here.
#
# Email Routing is already on for the zone (Ivan's side set it up; info@
# forwards to the shop's Gmail, a verified destination). This adds one rule,
# payouts@ to the Worker, and touches no other rule and no DNS record.
#
# The Worker (files/payout-email.js, tests beside it) posts only mail from
# infonp@speedy.bg that the shop's Gmail forwarded and that names contract
# 508253; it forwards anything not from Speedy (Gmail's forwarding
# confirmation) to the shop's Gmail. The shop checks the sender, contract and
# totals again.
#
# The shared secret is payout_email_token in secret/ivanpetrov/tatkovagradina/app
# (random, written 2026-12-19); the app reads it as PAYOUT_EMAIL_TOKEN
# (main.tf app_secret_env) and the Worker gets the same value as a secret
# binding. The shop's Gmail address is shop_owner_email there. Rotate: write a
# new payout_email_token, raise data_json_wo_version below and apply twice;
# the app picks it up from the ExternalSecret within the hour, so a payout
# email in between is refused with 401 and Gmail retries it.

# The Worker's bindings are normal arguments, so the two values stay in the
# state as Residual secrets (docs/agents/residual-secrets.md). The stack
# copies just these two from secret/ivanpetrov/tatkovagradina/app, which
# holds the shop's other logins too, to their own path and reads that back
# (the pattern of stacks/authentik/terraform-inputs.tf). A changed source
# reaches the copy only when data_json_wo_version changes: after a new
# payout_email_token or shop_owner_email, raise it and apply twice (the first
# apply writes the copy, the second reads it).
ephemeral "vault_kv_secret_v2" "shop_app" {
  mount = "secret"
  name  = "ivanpetrov/tatkovagradina/app"
}

resource "vault_kv_secret_v2" "payout_email" {
  mount = "secret"
  name  = "generated/tatkovagradina/payout-email"
  data_json_wo = jsonencode({
    payout_email_token = ephemeral.vault_kv_secret_v2.shop_app.data["payout_email_token"]
    shop_owner_email   = ephemeral.vault_kv_secret_v2.shop_app.data["shop_owner_email"]
  })
  data_json_wo_version = 1
  disable_read         = true
}

data "vault_kv_secret_v2" "payout_email" {
  mount = "secret"
  name  = vault_kv_secret_v2.payout_email.name
}

resource "cloudflare_workers_script" "payout_email" {
  account_id         = local.com_account_id
  script_name        = "tatkovagradina-payout-email"
  content            = file("${path.module}/files/payout-email.js")
  main_module        = "worker.mjs"
  compatibility_date = "2026-12-01"

  bindings = [
    {
      name = "SHOP_URL"
      type = "plain_text"
      text = "https://tatkovagradina.com/api/payouts/speedy-email"
    },
    {
      name = "PAYOUT_EMAIL_TOKEN"
      type = "secret_text"
      text = data.vault_kv_secret_v2.payout_email.data["payout_email_token"]
    },
    {
      name = "SHOP_GMAIL"
      type = "secret_text"
      text = data.vault_kv_secret_v2.payout_email.data["shop_owner_email"]
    },
  ]
}

resource "cloudflare_email_routing_rule" "payouts" {
  zone_id  = local.com_zone_id
  name     = "payouts@ to the payout Email Worker (infra stacks/tatkovagradina)"
  enabled  = true
  priority = 0
  matchers = [{
    type  = "literal"
    field = "to"
    value = "payouts@tatkovagradina.com"
  }]
  actions = [{
    type  = "worker"
    value = [cloudflare_workers_script.payout_email.script_name]
  }]
}
