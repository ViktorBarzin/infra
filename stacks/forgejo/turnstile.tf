# Cloudflare Turnstile widget guarding the open Forgejo signup form
# (main.tf: FORGEJO__service__ENABLE_CAPTCHA + CAPTCHA_TYPE=cfturnstile).
# Managed here so the sitekey/secret are IaC rather than a dashboard artifact.
# The CF Global API Key (cloudflare_provider.tf) has account-wide access, so it
# can manage Turnstile. Cloudflare returns the widget secret, so it lands in
# the encrypted Tier-1 state. ADR-0046 lists it as a Residual secret, and the
# forgejo-turnstile Secret below holds the same value. Forgejo is
# non-proxied, but Turnstile is a client-side JS widget served
# from challenges.cloudflare.com, so proxy status is irrelevant.
# The Cloudflare account, pinned from config.tfvars. Never
# data.cloudflare_accounts...result[0]: the API key sees more than one account,
# the list order is not stable, and on 2026-12-12 result[0] became the other
# account, so this stack planned to replace its widget (and authentik's lookup
# of the widget found none).
variable "cloudflare_account_id" { type = string }

resource "cloudflare_turnstile_widget" "forgejo_signup" {
  account_id = var.cloudflare_account_id
  name       = "forgejo-signup"
  domains    = ["forgejo.viktorbarzin.me"]
  # "managed" = Cloudflare adaptively decides whether to show an interactive
  # challenge; lowest friction for real users, strong against bots.
  mode = "managed"
}

# Turnstile secret -> K8s Secret consumed by the Forgejo deployment via
# secret_key_ref (FORGEJO__service__CF_TURNSTILE_SECRET). The sitekey is public
# and passed as a plain env value in main.tf.
resource "kubernetes_secret" "forgejo_turnstile" {
  metadata {
    name      = "forgejo-turnstile"
    namespace = kubernetes_namespace.forgejo.metadata[0].name
  }
  data = {
    "cf-turnstile-secret" = cloudflare_turnstile_widget.forgejo_signup.secret
  }
}
