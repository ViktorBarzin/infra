# tv: a new or changed user tells tv-control to send the admins' access
# requests list again (tv ADR 2026-11-30-pages-update-from-change-notices).
# This went to tv-worker until 2026-12-08, when the Python server was
# retired; tv-control serves the route since
# (tv server/roles/control/src/internal-routes.ts).
#
# Sign-ups happen in Authentik, not in tv, and an email sign-up becomes active
# only on a later save, so the rule fires on created and updated users.
# Control only takes it as a signal: it reads Authentik itself, at most once
# a second, so a burst of saves costs one read.

locals {
  # The token scoped to this one route, made in terraform-inputs.tf. Control
  # accepts it beside the app's own X-TV-Internal token.
  tv_access_changed_token = local.terraform_inputs["tv_access_changed_token"]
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
  webhook_url             = "http://tv-control.tv.svc.cluster.local/internal/access/changed"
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
