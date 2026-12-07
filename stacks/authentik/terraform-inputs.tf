# Secret values this stack must put in normal arguments, which cannot take an
# ephemeral value (ADR-0046):
#   tf_api_token             the Authorization header of the access-binding
#                            check (app-access-guard.tf, data "http")
#   google_consumer_secret   the Google source's client secret (google-source.tf)
#   tv_access_changed_token  the header the tv-access-changed webhook sends
#                            (tv-access-notice.tf), a hash of tv's
#                            url_signing_key
# The stack reads its sources ephemerally and writes only these three values
# to secret/generated/authentik/terraform-inputs, then reads that path back.
# So the state holds these three (Residual secrets, encrypted) and not the
# rest of secret/authentik and secret/tv.
#
# A changed source value reaches this copy only when data_json_wo_version
# changes. After rotating tf_api_token or google_consumer_secret in
# secret/authentik, or url_signing_key in secret/tv, bump it and apply twice:
# the first apply writes the copy, the second reads it. Bootstrap (the path
# does not exist yet): homelab tf apply authentik
# -target=vault_kv_secret_v2.terraform_inputs, then a full apply.

ephemeral "vault_kv_secret_v2" "tv" {
  mount = "secret"
  name  = "tv"
}

resource "vault_kv_secret_v2" "terraform_inputs" {
  mount = "secret"
  name  = "generated/authentik/terraform-inputs"
  data_json_wo = jsonencode({
    tf_api_token           = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
    google_consumer_secret = ephemeral.vault_kv_secret_v2.authentik_tf.data["google_consumer_secret"]
    # tv/internal_auth.py `hashed_token`: a hash of the scope and tv's
    # URL-signing key, so the key itself never reaches Authentik.
    tv_access_changed_token = sha256("tv-internal-v1:access-changed:${ephemeral.vault_kv_secret_v2.tv.data["url_signing_key"]}")
  })
  data_json_wo_version = 1
  disable_read         = true
}

data "vault_kv_secret_v2" "terraform_inputs" {
  mount = "secret"
  name  = vault_kv_secret_v2.terraform_inputs.name
}

locals {
  terraform_inputs = data.vault_kv_secret_v2.terraform_inputs.data
}
