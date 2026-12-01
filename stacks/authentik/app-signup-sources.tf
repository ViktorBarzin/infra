# One-source sign-in flows for apps that send a new person straight to one
# provider (tv plan docs/plans/2026-11-29-new-people-sign-up-in-one-choice.md
# in viktor/tv). The app shows its own choice page and sends the browser to
#
#   /if/flow/sign-in-with-<google|github|facebook>/?next=<authorize path>
#
# where <authorize path> is the app's own relative /application/o/authorize/
# request. Each flow:
#
#   order  0  deny          only when `next` is not a relative authorize path
#   order 10  user logout   signs out whoever the browser is signed in as
#   order 20  identification  one source, no user fields, no links
#
# The identification stage has exactly one source and nothing else, so
# Authentik's flow UI goes to that source by itself, with no click (2026.8.7,
# web/dist chunk GC7FVOYP.js: sources.length === 1, no user fields, no
# passwordless link). From there it is the normal source login: an existing
# account signs in and returns to `next`; a new person runs social-signup
# (google-social-signup.tf, app path in app-signup.tf) and lands on the app's
# pending page.
#
# WHY THE SIGN-OUT. When the browser is already signed in, the source flow
# manager LINKS the new provider identity to that account
# (core/sources/flow_manager.py, get_action). A browser that opened any
# public-tier page is signed in as the shared `guest` account (guest.tf), so
# without this step a stranger's Google identity would be linked to `guest`.
#
# WHY A STAGE, NOT A POLICY. Django's logout() flushes the session, which
# holds the stored query (`authentik/flows/get`) that the source flow manager
# reads `next` from. As a stage it still works: UserLogoutStageView calls
# logout() and then stage_ok(), which writes the in-memory plan into the new
# session and redirects to the executor with the same ?query=, and the
# executor stores that query again on its next request (flows/views/executor.py,
# dispatch). So the identification stage, and the source after it, see `next`.
#
# WHY THE DENY STAGE. The source flow manager copies `next` into the plan's
# redirect unchecked, and the jump to the source has no click, so an absolute
# `next` would be a zero-click redirect off the site after a sign-in. The
# deny binding evaluates at run time only (never cached) and fails closed:
# failure_result = true, so an error shows the deny page. It runs before the
# sign-out, so a refused link does not sign anyone out.

locals {
  app_signup_sources = {
    google   = { slug = "google", title = "Google" }
    github   = { slug = "github", title = "GitHub" }
    facebook = { slug = "facebook", title = "Facebook" }
  }
}

# GitHub and Facebook are UI-managed sources (google-social-signup.tf);
# Google is google-source.tf. Read all three by slug for one shape.
data "authentik_source" "app_signup" {
  for_each = local.app_signup_sources
  slug     = each.value.slug
}

resource "authentik_policy_expression" "app_signup_next_refused" {
  name              = "app-signup-next-refused"
  execution_logging = true
  expression        = <<-EOT
    from urllib.parse import urlsplit

    from authentik.flows.views.executor import NEXT_ARG_NAME, SESSION_KEY_GET

    # True refuses: the deny stage runs. Only a relative authorize request
    # passes.
    http = request.http_request
    if http is None or not hasattr(http, "session"):
        return True
    stored = http.session.get(SESSION_KEY_GET) or {}
    target = stored.get(NEXT_ARG_NAME)
    if not isinstance(target, str) or not target:
        return True
    if not target.startswith("/application/o/authorize/?"):
        return True
    parts = urlsplit(target)
    if parts.scheme or parts.netloc or parts.path != "/application/o/authorize/":
        return True
    return False
  EOT
}

resource "authentik_stage_deny" "app_signup_next_refused" {
  name         = "app-signup-next-refused"
  deny_message = "This sign-in link is not valid. Go back to the app and start again."
}

resource "authentik_stage_user_logout" "app_signup_signout" {
  name = "app-signup-signout"
}

resource "authentik_stage_identification" "app_signup_source" {
  for_each = local.app_signup_sources

  name               = "sign-in-with-${each.key}-identification"
  user_fields        = []
  sources            = [data.authentik_source.app_signup[each.key].uuid]
  show_source_labels = true
  # Each of these, when set, adds a link that stops the jump to the source.
  password_stage    = null
  passwordless_flow = null
  enrollment_flow   = null
  recovery_flow     = null
}

resource "authentik_flow" "app_signup_source" {
  for_each = local.app_signup_sources

  # Created last, so a failed apply leaves unreferenced stages, never a
  # reachable flow without its deny and sign-out bindings (signup-passkey.tf
  # has the 2026-09-02 story).
  depends_on = [
    authentik_stage_deny.app_signup_next_refused,
    authentik_stage_user_logout.app_signup_signout,
    authentik_stage_identification.app_signup_source,
    authentik_policy_expression.app_signup_next_refused,
  ]

  name  = "sign-in-with-${each.key}"
  slug  = "sign-in-with-${each.key}"
  title = "Sign in with ${each.value.title}"
  # The stages work for an anonymous browser and for one signed in as
  # anybody: the logout stage handles the second.
  designation    = "authentication"
  authentication = "none"
  denied_action  = "message"
}

resource "authentik_flow_stage_binding" "app_signup_source_deny" {
  for_each = local.app_signup_sources

  target               = authentik_flow.app_signup_source[each.key].uuid
  stage                = authentik_stage_deny.app_signup_next_refused.id
  order                = 0
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

resource "authentik_policy_binding" "app_signup_source_deny" {
  for_each = local.app_signup_sources

  target         = authentik_flow_stage_binding.app_signup_source_deny[each.key].id
  policy         = authentik_policy_expression.app_signup_next_refused.id
  failure_result = true
  order          = 0
}

resource "authentik_flow_stage_binding" "app_signup_source_signout" {
  for_each = local.app_signup_sources

  target               = authentik_flow.app_signup_source[each.key].uuid
  stage                = authentik_stage_user_logout.app_signup_signout.id
  order                = 10
  evaluate_on_plan     = true
  re_evaluate_policies = false
}

resource "authentik_flow_stage_binding" "app_signup_source_identification" {
  for_each = local.app_signup_sources

  target               = authentik_flow.app_signup_source[each.key].uuid
  stage                = authentik_stage_identification.app_signup_source[each.key].id
  order                = 20
  evaluate_on_plan     = true
  re_evaluate_policies = false

  # Never a moment with the source reachable and no refusal in front of it.
  depends_on = [
    authentik_policy_binding.app_signup_source_deny,
    authentik_flow_stage_binding.app_signup_source_signout,
  ]
}
