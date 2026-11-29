# Passkey signup without a social provider (infra#87, infra#51 story 18).
#
# The third door into the homelab, alongside social signup and recovery. Given
# out as its own URL with the invite code rather than added to signup-start,
# Viktor's call: signup-start is a single Identification stage rendering the
# three provider buttons and cannot show a fourth option beside them, an
# enrollment flow cannot branch, and putting a chooser in front would add a
# click to the route every existing account came through in order to serve a
# route nobody has needed yet.
#
#   /if/flow/signup-passkey/
#     order  1  user logout   signs out a browser that is signed in (guest)
#     order 10  prompt        email + invite code, gated by validate-invite-code
#     order 20  user write    creates the user INACTIVE
#     order 30  email verify  link activates the user (activate_user_on_success)
#     order 40  passkey setup discoverable credential
#     order 50  login         assign-invite-group adds the group + consumes the code
#
# An app that takes sign-ups (modules/authentik/app_signup) sends people here
# with ?next=<its authorize request>, and they take the APP PATH instead, with
# no invite code. "The app path" at the end of this file has its stages.
#
# IDENTITY IS VERIFIED, not self-asserted — also Viktor's call, and the reason
# this is worth building at all. Story 18 asked for signup with "no external
# redirect", and the literal reading of that is invite code plus passkey and
# nothing else. That would have produced the first account here whose address
# nobody has proved, unrecoverable and unreachable. The email round trip is a
# redirect of a different kind, and it buys an address as trustworthy as the one
# a provider hands over.
#
# WHY THIS IS CHEAP NOW: the recovery flow built the same shape and it is
# already driven end to end, so the stages, the email path and the WebAuthn
# enrolment are known-good rather than hoped-for.

# --- Prompt: email + invite code ---------------------------------------------
#
# Its own fields rather than reusing invite-flow.tf's invite-code-field. That
# one is wired into the social flow, so a wording or ordering change here would
# silently alter the page every social invitee sees.

resource "authentik_stage_prompt_field" "signup_passkey_email" {
  name        = "signup-passkey-email-field"
  field_key   = "email"
  label       = "Email address"
  type        = "email"
  required    = true
  placeholder = "you@example.com"
  sub_text    = "We send a confirmation link here. It is also how you get back in if you lose your passkey."
  order       = 100
}

resource "authentik_stage_prompt_field" "signup_passkey_code" {
  name        = "signup-passkey-code-field"
  field_key   = "invite_code"
  label       = "Invite code"
  type        = "text"
  required    = true
  placeholder = "e.g. R7K-M4Q"
  sub_text    = "Case- and dash-insensitive."
  order       = 200
}

# validate-invite-code (invite-flow.tf) is REUSED deliberately, not copied: it is
# the single gate that decides whether an invite is real, and a second copy would
# be a second thing to keep correct. It returns False on a bad or expired code,
# which rejects the prompt so no user row is written without a valid invite, and
# it stamps attributes.invite_group for the login stage to read.
#
# It also sets a username, falling back to the typed email — which is exactly
# what this flow provides, unlike a source enrollment where no username exists.
resource "authentik_stage_prompt" "signup_passkey_prompt" {
  name = "signup-passkey-prompt"
  fields = [
    authentik_stage_prompt_field.signup_passkey_email.id,
    authentik_stage_prompt_field.signup_passkey_code.id,
  ]
  validation_policies = [authentik_policy_expression.validate_invite_code.id]
}

# --- User write: INACTIVE until the email is confirmed -----------------------
#
# create_users_as_inactive is the whole mechanism. The row is written here so
# the email stage has a user to send to and a token to bind, but the account
# cannot be used until the link is clicked, so an unverified address never
# becomes a working account. Its own stage rather than
# default-source-enrollment-write, which creates users ACTIVE (correct there —
# a provider has already verified the address).
#
# user_path_template marks the account as one whose email a link proved:
# Cloud's cloud-apps-active-users policy (cloud-apps.tf) admits accounts on
# that path, because Cloud's private Apps trust the email. Authentik sets the
# path only when the stage creates the user.
resource "authentik_stage_user_write" "signup_passkey_write" {
  name                     = "signup-passkey-write"
  create_users_as_inactive = true
  user_creation_mode       = "always_create"
  user_type                = "internal"
  user_path_template       = local.cloud_apps_verified_path
}

# --- Email verification ------------------------------------------------------
resource "authentik_stage_email" "signup_passkey_verify" {
  name                = "signup-passkey-verify"
  use_global_settings = true
  # Activates the inactive row written above when the link is followed. This is
  # the step that turns a typed address into a verified one.
  activate_user_on_success = true
  subject                  = "Confirm your account"
  # account_confirmation.html is the RIGHT template here — it opens "Welcome!"
  # with a "Confirm Account" button, which is what this is. The recovery flow
  # reuses password_reset.html instead and has to live with wrong wording,
  # because neither stock template fits regaining access.
  template = "email/account_confirmation.html"
  # Settable at last: the provider floor moved to ~> 2025.8 (resolving 2025.12.1),
  # where token_expiry is a string. Under the previous 2024.12.1 it was typed as a
  # NUMBER and the server rejected every value, which is why recovery-email still
  # runs on authentik's minutes=30 default.
  token_expiry = "hours=1"
}

# --- Flow --------------------------------------------------------------------
resource "authentik_flow" "signup_passkey" {
  # depends_on so the flow is the LAST object created. On 2026-09-02 an apply
  # that failed midway through the recovery flow left a reachable, half-built
  # flow that granted a session with no email proof. A flow is reachable at its
  # slug URL whether or not anything links to it, so a stage failure must leave
  # unreferenced stages, never a live flow.
  depends_on = [
    authentik_stage_prompt.signup_passkey_prompt,
    authentik_stage_user_write.signup_passkey_write,
    authentik_stage_email.signup_passkey_verify,
    authentik_stage_authenticator_webauthn.signup_passkey,
    data.authentik_stage.default_authentication_login,
    authentik_stage_user_logout.app_signup_signout,
  ]

  name        = "signup-passkey"
  slug        = "signup-passkey"
  title       = "Create your account"
  designation = "enrollment"
  # "none", with the logout stage at order 1, rather than
  # require_unauthenticated: a browser that opened any public-tier page is
  # signed in as `guest` (guest.tf), and require_unauthenticated refused it
  # with "Flow does not apply" before any stage ran. For a browser that is not
  # signed in, nothing changes.
  authentication = "none"
}

resource "authentik_flow_stage_binding" "spk_signout" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_user_logout.app_signup_signout.id
  order                = 1
  evaluate_on_plan     = true
  re_evaluate_policies = false
}

resource "authentik_flow_stage_binding" "spk_prompt" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_prompt.signup_passkey_prompt.id
  order                = 10
  evaluate_on_plan     = true
  re_evaluate_policies = true
}

resource "authentik_flow_stage_binding" "spk_write" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_user_write.signup_passkey_write.id
  order                = 20
  evaluate_on_plan     = true
  re_evaluate_policies = true
}

resource "authentik_flow_stage_binding" "spk_verify" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_email.signup_passkey_verify.id
  order                = 30
  evaluate_on_plan     = true
  re_evaluate_policies = true
}

# The same WebAuthn stage the social flow uses: user_verification and
# resident_key both required, so the credential is discoverable and can later be
# the whole login. Shared on purpose here — this IS signup, so the two doors
# should enrol identically; diverging would be a bug, not a feature.
resource "authentik_flow_stage_binding" "spk_passkey" {
  target = authentik_flow.signup_passkey.uuid
  stage  = authentik_stage_authenticator_webauthn.signup_passkey.id
  order  = 40
  # Re-evaluated at run time: on the app path the passkey comes earlier
  # (spk_app_passkey, order 25) and this binding drops out.
  evaluate_on_plan     = true
  re_evaluate_policies = true
}

resource "authentik_flow_stage_binding" "spk_login" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = data.authentik_stage.default_authentication_login.id
  order                = 50
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

# Same group assignment the social flow uses, bound to the login stage: it reads
# attributes.invite_group off the saved user (prompt_data does not reliably
# survive to the login stage) and consumes the invitation.
resource "authentik_policy_binding" "spk_assign_invite_group" {
  target = authentik_flow_stage_binding.spk_login.id
  policy = authentik_policy_expression.assign_invite_group.id
  order  = 0
}

# --- The app path ------------------------------------------------------------
#
# An app that takes sign-ups (modules/authentik/app_signup) sends a new person
# to /if/flow/signup-passkey/?next=<the app's authorize request>. When `next`
# names such an app, the flow runs:
#
#   order  1  user logout     as on every path
#   order  5  captcha         signup-turnstile (app-signup.tf)          app path
#   order 10  invite prompt                                       not app path
#   order 11  email prompt    email only, address must be free          app path
#   order 20  user write      INACTIVE, username <email>#<random>
#   order 25  passkey setup   in the browser that started               app path
#   order 30  email verify    the link may open in another browser
#   order 40  passkey setup                                       not app path
#   order 50  login           confirms the account, then app-signup-finish
#                             sends the person to the app's pending page
#
# HOW THE FLOW KNOWS THE APP. The executor stores the page's query string in
# the session on every request (flows/views/executor.py, dispatch), but the
# email link starts a new query in a new browser. So signup-email-app-start
# copies `next` into the plan context under app_signup_next, once and only
# when it names an app that takes sign-ups. The email stage pickles the whole
# plan into its FlowToken (stages/email/stage.py, get_token), so the copy
# survives into the browser that opens the link. Every later app-path
# decision reads only app_signup_next.
#
# WHY THE PASSKEY COMES BEFORE THE EMAIL. A link opened in another browser
# (Gmail's in-app browser, say) cannot make a passkey for the phone's own
# browser, and the passkey is the only way back in. The account stays
# inactive until the link is opened, and a passkey on an inactive account
# signs nobody in.
#
# WHY THE USERNAME IS NOT THE EMAIL YET. Social sign-ups name accounts by
# their email (app-signup-path). An unconfirmed account named after somebody
# else's address would take that name from its real owner. The username is
# <email>#<6 hex> until the link is opened, when signup-email-confirmed
# renames it. The passkey keeps the name it was made with.
#
# PLAN CACHE. Authentik caches a flow's plan per user, and every anonymous
# visitor is the same user, so a stage left out of a cached plan stays out for
# the next person. The app-path bindings therefore never evaluate on plan; all
# of them are in every plan and decide at run time.
#
# FAILURE DIRECTION. When the start policy fails, app_signup_next is never
# set: the captcha, email prompt and early passkey drop out, and the invite
# prompt and late passkey stay (their negated bindings have
# failure_result = true). An error never skips the invite code.
#
# UNCONFIRMED ACCOUNTS carry attributes.signup_email = "unconfirmed" until the
# link is opened. signup-passkey-sweep.tf deletes them once their link has
# expired, so nobody holds another person's address: the Google, GitHub and
# Facebook sources match accounts by email (google-source.tf), active or not.

locals {
  # Kept free of "$${" and "%%{" sequences, which HCL would interpolate.
  signup_email_lookup = <<-EOT
    ${local.app_signup_lookup}

    APP_NEXT_KEY = "app_signup_next"
  EOT

  # Shared by signup-email-only-check and the sweep: an unconfirmed email
  # sign-up whose email link can no longer be used.
  signup_email_stale = <<-EOT
    from datetime import timedelta

    from django.utils import timezone

    from authentik.flows.models import FlowToken


    def signup_email_stale(user):
        if user.is_active:
            return False
        if (user.attributes or {}).get("signup_email") != "unconfirmed":
            return False
        now = timezone.now()
        if user.date_joined > now - timedelta(hours=1):
            return False
        return not FlowToken.objects.filter(user=user, expires__gt=now).exists()
  EOT
}

# Bound to the captcha binding, which is the first app-path binding, so it
# runs on the request that follows the sign-out. True shows the captcha.
resource "authentik_policy_expression" "signup_email_app_start" {
  name              = "signup-email-app-start"
  execution_logging = true
  expression        = <<-EOT
    ${local.signup_email_lookup}

    from authentik.flows.views.executor import NEXT_ARG_NAME, SESSION_KEY_GET

    plan = request.context.get("flow_plan")
    if plan is None:
        return False
    try:
        target = plan.context.get(APP_NEXT_KEY)
        if target is None:
            http = request.http_request
            if http is None or not hasattr(http, "session"):
                return False
            target = (http.session.get(SESSION_KEY_GET) or {}).get(NEXT_ARG_NAME)
            if app_signup_group_for_target(target) is None:
                return False
            plan.context[APP_NEXT_KEY] = target
            return True
        return app_signup_group_for_target(target) is not None
    except Exception as exc:  # fail toward the invite path
        ak_logger.warning("signup-email-app-start: lookup failed", error=str(exc))
        return False
  EOT
}

# "Is this the app path": true only when signup-email-app-start copied a
# `next` that still names an app that takes sign-ups. When true it also
# stamps the plan for the write stage, as app-signup-path does on the social
# path: open mode gets attributes.invite_group (assign-invite-group adds the
# membership at login), request mode gets attributes.signup_request. Bound to
# four bindings; the writes are idempotent.
resource "authentik_policy_expression" "signup_email_app_path" {
  name              = "signup-email-app-path"
  execution_logging = true
  expression        = <<-EOT
    ${local.signup_email_lookup}

    from django.utils import timezone

    plan = request.context.get("flow_plan")
    if plan is None:
        return False
    target = plan.context.get(APP_NEXT_KEY)
    group = app_signup_group_for_target(target)
    if group is None:
        return False
    signup = group.attributes["signup"]
    pd = plan.context.setdefault("prompt_data", {})
    if signup["mode"] == "open":
        pd["attributes.invite_group"] = group.name
    else:
        pd["attributes.signup_request.app"] = signup["app"]
        pd.setdefault("attributes.signup_request.requested_at", timezone.now().isoformat())
        state = app_signup_state_for_target(target)
        if state:
            pd["attributes.signup_request.state"] = state
    return True
  EOT
}

# Validation on the email-only prompt. Refuses an address that any account
# already has, except an unconfirmed email sign-up whose link has expired,
# which it deletes first (the sweep would delete it within 15 minutes
# anyway). Then names the account <email>#<random> and marks it unconfirmed.
resource "authentik_policy_expression" "signup_email_only_check" {
  name              = "signup-email-only-check"
  execution_logging = true
  expression        = <<-EOT
    ${local.signup_email_stale}

    import secrets

    from authentik.core.models import User

    pd = request.context.setdefault("prompt_data", {})
    email = (pd.get("email") or "").strip().lower()
    if not email or "@" not in email:
        return False
    holders = list(User.objects.filter(email__iexact=email))
    live = [u for u in holders if not signup_email_stale(u)]
    if any(u.is_active for u in live):
        ak_message("This address already has an account. Go back and sign in instead.")
        return False
    if live:
        ak_message("A sign-up for this address is waiting for its email link. Open the link, or try again in an hour.")
        return False
    for u in holders:
        u.delete()
    pd["email"] = email
    pd["name"] = email
    pd["username"] = email + "#" + secrets.token_hex(3)
    pd["attributes.signup_email"] = "unconfirmed"
    return True
  EOT
}

# On the login stage, after the link activated the account: drop the
# unconfirmed mark and rename the account to its email, like a social
# sign-up. Always True, so the login stage is never skipped because of it.
resource "authentik_policy_expression" "signup_email_confirmed" {
  name              = "signup-email-confirmed"
  execution_logging = true
  expression        = <<-EOT
    from authentik.core.models import User

    user = request.context.get("pending_user")
    if user is None or not getattr(user, "pk", None):
        return True
    attributes = dict(user.attributes or {})
    if attributes.get("signup_email") != "unconfirmed" or not user.is_active:
        return True
    attributes.pop("signup_email", None)
    user.attributes = attributes
    if user.email and not User.objects.filter(username=user.email).exclude(pk=user.pk).exists():
        user.username = user.email
    user.save()
    return True
  EOT
}

resource "authentik_stage_prompt" "signup_email_prompt" {
  name                = "signup-email-prompt"
  fields              = [authentik_stage_prompt_field.signup_passkey_email.id]
  validation_policies = [authentik_policy_expression.signup_email_only_check.id]
}

resource "authentik_flow_stage_binding" "spk_turnstile" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_captcha.signup_turnstile.id
  order                = 5
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

resource "authentik_policy_binding" "spk_turnstile_app_start" {
  target = authentik_flow_stage_binding.spk_turnstile.id
  policy = authentik_policy_expression.signup_email_app_start.id
  order  = 0
}

# The invite prompt runs unless this is the app path. failure_result = true
# keeps it on an error (negate does not apply to a failure, see
# app_signup_skip_invite in app-signup.tf).
resource "authentik_policy_binding" "spk_prompt_not_app" {
  target         = authentik_flow_stage_binding.spk_prompt.id
  policy         = authentik_policy_expression.signup_email_app_path.id
  negate         = true
  failure_result = true
  order          = 0
}

resource "authentik_flow_stage_binding" "spk_email_prompt" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_prompt.signup_email_prompt.id
  order                = 11
  evaluate_on_plan     = false
  re_evaluate_policies = true
  # Never a moment where an app path has neither prompt.
  depends_on = [authentik_policy_binding.spk_prompt_not_app]
}

resource "authentik_policy_binding" "spk_email_prompt_app" {
  target = authentik_flow_stage_binding.spk_email_prompt.id
  policy = authentik_policy_expression.signup_email_app_path.id
  order  = 0
}

resource "authentik_flow_stage_binding" "spk_app_passkey" {
  target               = authentik_flow.signup_passkey.uuid
  stage                = authentik_stage_authenticator_webauthn.signup_passkey.id
  order                = 25
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

resource "authentik_policy_binding" "spk_app_passkey_app" {
  target = authentik_flow_stage_binding.spk_app_passkey.id
  policy = authentik_policy_expression.signup_email_app_path.id
  order  = 0
}

resource "authentik_policy_binding" "spk_passkey_not_app" {
  target         = authentik_flow_stage_binding.spk_passkey.id
  policy         = authentik_policy_expression.signup_email_app_path.id
  negate         = true
  failure_result = true
  order          = 0
}

# After spk_assign_invite_group (order 0). failure_result = true so an error
# can never take the login stage out of the plan.
resource "authentik_policy_binding" "spk_email_confirmed" {
  target         = authentik_flow_stage_binding.spk_login.id
  policy         = authentik_policy_expression.signup_email_confirmed.id
  failure_result = true
  order          = 5
}

# The same finish as the social path: the approver role may see the account,
# and a request-mode sign-up lands on the app's pending_url?state=. A no-op
# for an account without attributes.signup_request, so the invite path is
# unchanged.
resource "authentik_policy_binding" "spk_app_signup_finish" {
  target         = authentik_flow_stage_binding.spk_login.id
  policy         = authentik_policy_expression.app_signup_finish.id
  failure_result = true
  order          = 10
}
