# tv: a new or changed user tells the tv Worker to send the admins' access
# requests list again (tv ADR 2026-11-30-pages-update-from-change-notices).
#
# Sign-ups happen in Authentik, not in tv, and an email sign-up becomes active
# only on a later save, so the rule fires on created and updated users. The
# Worker only takes it as a signal: it reads Authentik itself, at most once a
# second, so a burst of saves costs one read.

data "vault_kv_secret_v2" "tv" {
  mount = "secret"
  name  = "tv"
}

locals {
  # The Worker's token for this one route (tv/internal_auth.py
  # `hashed_token`): a hash of the scope and tv's URL-signing key, so the key
  # itself never reaches Authentik.
  tv_access_changed_token = sha256(
    "tv-internal-v1:access-changed:${data.vault_kv_secret_v2.tv.data["url_signing_key"]}"
  )
}

resource "authentik_property_mapping_notification" "tv_access_changed_headers" {
  name       = "tv-access-changed-headers"
  expression = "return {'X-TV-Internal': '${local.tv_access_changed_token}'}"
}

resource "authentik_property_mapping_notification" "tv_access_changed_body" {
  name       = "tv-access-changed-body"
  expression = "return {}"
}

resource "authentik_event_transport" "tv_access_changed" {
  name                    = "tv-access-changed"
  mode                    = "webhook"
  webhook_url             = "http://tv-worker.tv.svc.cluster.local/internal/access/changed"
  webhook_mapping_body    = authentik_property_mapping_notification.tv_access_changed_body.id
  webhook_mapping_headers = authentik_property_mapping_notification.tv_access_changed_headers.id
  # One webhook per event, not one per member of the destination group.
  send_once = true
}

# No `app` on either matcher: see notify.tf, an `app` matched no event.
resource "authentik_policy_event_matcher" "tv_user_created" {
  name   = "tv-user-created"
  action = "model_created"
  model  = "authentik_core.user"
}

resource "authentik_policy_event_matcher" "tv_user_updated" {
  name   = "tv-user-updated"
  action = "model_updated"
  model  = "authentik_core.user"
}

resource "authentik_event_rule" "tv_access_changed" {
  name     = "tv-access-on-user-change"
  severity = "notice"
  # A sign-up's events have no signed-in user, so the rule needs a group to
  # fire; with send_once the webhook goes out once and no member is notified.
  destination_group = "54559f22-54be-4701-9c91-ac8a16cc7d30" # Home Server Admins
  transports        = [authentik_event_transport.tv_access_changed.id]
}

resource "authentik_policy_binding" "tv_user_created" {
  target = authentik_event_rule.tv_access_changed.id
  policy = authentik_policy_event_matcher.tv_user_created.id
  order  = 0
}

resource "authentik_policy_binding" "tv_user_updated" {
  target = authentik_event_rule.tv_access_changed.id
  policy = authentik_policy_event_matcher.tv_user_updated.id
  order  = 1
}
