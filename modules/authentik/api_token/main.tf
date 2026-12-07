# An Authentik API token, managed over the REST API instead of the
# `authentik_token` resource.
#
# Why this exists (infra#249): Authentik 2026.11 returns a token's `user_obj`
# as a PartialUser with no `date_joined`. Every goauthentik provider release so
# far (newest v2026.8.2) is built on client-go 2026.8, which decodes
# `user_obj` as a full User where `date_joined` is required. So every refresh of
# an `authentik_token` fails with "no value given for required property
# date_joined", and so does every plan of a stack that holds one. Upstream
# tracks it as goauthentik/terraform-provider-authentik#1021.
#
# How it works:
#   - terraform_data.token runs one curl "ensure" on create. It PATCHes the
#     token when the identifier already exists and POSTs it when it does not,
#     so adopting a token created earlier by `authentik_token` leaves its key
#     as it was.
#   - terraform_data.key copies the key from /core/tokens/<identifier>/view_key/
#     to Vault, secret/<vault_path> (default generated/authentik/tokens/
#     <identifier>), field <vault_field>. Nothing here decodes `user_obj`.
#   - Neither the admin token nor the key is saved in state (ADR-0046): the
#     admin token is an ephemeral read that only the provisioners see, and
#     the key goes from curl to `vault kv put` on stdin. A consumer copies
#     the key into its namespace with an ExternalSecret (outputs vault_path,
#     vault_field and key_version).
#
# Deleting: the token belongs to a dedicated service user, and Authentik
# deletes a user's tokens along with the user. Removing the module together
# with its user therefore cleans up. Removing only the module leaves the
# token in place.
#
# Rotating: delete the token in Authentik, `taint` terraform_data.token and
# apply again. A new key is minted, terraform_data.key writes it to Vault, and
# the consumers' ExternalSecrets sync at once through their force-sync
# annotation (key_version).
#
# Going back: once a provider release built on client-go >= 2026.11 is out,
# replace these module calls with `authentik_token` resources again, adopting
# the live tokens with `import {}` blocks keyed by identifier.

terraform {
  required_providers {
    vault = {
      source = "hashicorp/vault"
    }
  }
}

# Ephemeral: a data source would save the whole of secret/authentik in state.
ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

locals {
  api        = trimsuffix(var.authentik_url, "/")
  token      = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
  vault_path = var.retrieve_key ? coalesce(var.vault_path, "generated/authentik/tokens/${var.identifier}") : null
}

resource "terraform_data" "token" {
  # A change to any of these runs the ensure again. Replacing this object
  # deletes nothing in Authentik; the create step PATCHes the live token.
  triggers_replace = {
    identifier  = var.identifier
    user        = var.user
    intent      = var.intent
    description = var.description
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      auth="Authorization: Bearer $AK_TOKEN"
      body=$(jq -n --arg id "$AK_ID" --argjson user "$AK_USER" \
        --arg intent "$AK_INTENT" --arg desc "$AK_DESC" \
        '{identifier: $id, user: $user, intent: $intent, description: $desc, expiring: false}')
      code=$(curl -sS -o /dev/null -w '%%{http_code}' -H "$auth" "$AK_API/core/tokens/$AK_ID/")
      case "$code" in
        200) method=PATCH; url="$AK_API/core/tokens/$AK_ID/" ;;
        404) method=POST;  url="$AK_API/core/tokens/" ;;
        *)   echo "GET token $AK_ID returned HTTP $code" >&2; exit 1 ;;
      esac
      curl -sS --fail-with-body -o /dev/null -X "$method" -H "$auth" \
        -H 'Content-Type: application/json' -d "$body" "$url"
      echo "authentik token $AK_ID: $method ok"
    EOT
    environment = {
      AK_API    = local.api
      AK_TOKEN  = local.token
      AK_ID     = var.identifier
      AK_USER   = tostring(var.user)
      AK_INTENT = var.intent
      AK_DESC   = var.description
    }
  }
}

# Copies the key to Vault once per token: on the first apply, and again when
# terraform_data.token is replaced (a rotation) or the target path changes.
# The key travels from curl to `vault kv put` on stdin, so it is on no command
# line and in no state. `vault` takes VAULT_ADDR and the token from the
# environment scripts/tg runs in; the ci and terraform-state policies may
# write secret/generated/*.
resource "terraform_data" "key" {
  count = var.retrieve_key ? 1 : 0

  triggers_replace = {
    token = terraform_data.token.id
    path  = local.vault_path
    field = var.vault_field
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      key=$(curl -sS --fail -H "Authorization: Bearer $AK_TOKEN" -H 'Accept: application/json' \
        "$AK_API/core/tokens/$AK_ID/view_key/" | jq -er .key)
      printf '%s' "$key" | vault kv put -mount=secret "$VAULT_PATH" "$VAULT_FIELD=-" >/dev/null
      echo "authentik token $AK_ID: key written to secret/$VAULT_PATH"
    EOT
    environment = {
      AK_API      = local.api
      AK_TOKEN    = local.token
      AK_ID       = var.identifier
      VAULT_PATH  = local.vault_path
      VAULT_FIELD = var.vault_field
    }
  }
}
