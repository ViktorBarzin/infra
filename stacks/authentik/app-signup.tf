# Per-app sign-up paths (ADR-0001 in app-kit docs/adr, "Sign-up"), generalised
# from f1-stream ADR-0042.
#
# Everyone who signs up with Google, GitHub or Facebook runs one shared flow,
# social-signup (google-social-signup.tf): invite-code prompt, user write,
# login, passkey. This file adds a second way through that flow for people who
# arrive from an app that has opted in to sign-up, and leaves the invite path
# as it is for everyone else.
#
# HOW THE FLOW KNOWS WHICH APP. An app sends a new person to Authentik with its
# own OAuth authorize request. Authentik's login page keeps that request as
# `next`, the "Sign up" link and the source buttons carry it along, and when
# the person comes back from Google the source flow manager puts it in the
# enrollment plan as context["redirect"] (core/sources/flow_manager.py,
# _prepare_flow, read from the 2026.8.4 source). So the plan names the app's
# client_id. app_signup_lookup below parses it and finds the app's member
# group, which says whether the app takes sign-ups and in which mode.
#
# An app opts in through modules/authentik/app_signup, which creates its
# "<App> Users" group with `attributes.signup = {app, mode, ...}`. Nothing in
# this file changes per app. Anyone can start an authorize request for any
# client_id, so the request is not proof of anything beyond "this person asked
# to use that app"; what it unlocks is limited to that app's own group (open)
# or to no group at all (request).
#
#   order -10  signup-turnstile     only on an app path      (new)
#   order   0  invite-code-prompt   only off an app path     (new negated policy)
#   order   1  user write
#   order   2  login                app-signup-finish added  (new, order 10)
#   order   3  passkey
#
# FAILURE DIRECTION. If the lookup raises, app-signup-path returns False: the
# negated binding then keeps the invite prompt and the captcha is skipped, so
# an error sends the person down the invite path, never past it. An exception
# the policy does not catch gets the same result through failure_result on
# the invite-prompt binding below.
#
# The old Simplified Flow Executor (iOS 16.3 and older, see
# docs/architecture/authentication.md) cannot render a captcha, so those
# browsers can use the invite path but not an app path.

locals {
  # Shared by both expression policies. Returns the app's member group when the
  # enrollment came from a registered app's authorize request, else None.
  # Kept free of "$${" and "%%{" sequences, which HCL would interpolate.
  app_signup_lookup = <<-EOT
    from urllib.parse import parse_qs, urlsplit

    from authentik.core.models import Application, Group
    from authentik.providers.oauth2.models import OAuth2Provider

    APP_SIGNUP_MODES = ("open", "request")


    def app_signup_group_for_slug(slug):
        # Exactly one group may register an app. A group that grants anything
        # beyond its own bindings (superuser, RBAC roles, a parent group whose
        # bindings its members inherit) is never a sign-up target.
        groups = list(Group.objects.filter(attributes__signup__app=slug)[:2])
        if len(groups) != 1:
            return None
        group = groups[0]
        signup = (group.attributes or {}).get("signup") or {}
        if signup.get("mode") not in APP_SIGNUP_MODES:
            return None
        if group.is_superuser or group.roles.exists() or group.parents.exists():
            return None
        return group


    def app_signup_group(ctx):
        # Only a social-source enrollment counts. Entering social-signup
        # directly has no source and no provider-vouched email.
        if ctx.get("source") is None:
            return None
        return app_signup_group_for_target(ctx.get("redirect"))


    def app_signup_group_for_target(target):
        # The app behind an authorize request: the social path passes the
        # plan's redirect, the email path (signup-passkey.tf) the `next` it
        # copied at flow start.
        if not isinstance(target, str) or not target:
            return None
        parts = urlsplit(target)
        if parts.scheme not in ("", "https"):
            return None
        if parts.netloc not in ("", "authentik.viktorbarzin.me"):
            return None
        if parts.path != "/application/o/authorize/":
            return None
        client_ids = parse_qs(parts.query).get("client_id") or []
        if len(client_ids) != 1:
            return None
        provider = OAuth2Provider.objects.filter(client_id=client_ids[0]).first()
        if provider is None:
            return None
        app = Application.objects.filter(provider=provider).first()
        if app is None:
            return None
        return app_signup_group_for_slug(app.slug)


    STATE_CHARS = frozenset(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-~"
    )


    def app_signup_state(ctx):
        return app_signup_state_for_target(ctx.get("redirect"))


    def app_signup_state_for_target(target):
        # The authorize request's OAuth `state`, which the app chose. Recorded
        # on a request-mode account so the app can tell which of its own
        # requests the account came from (f1-stream ties it to the TV that
        # showed the QR). URL-safe and at most 256 characters, else None.
        if not isinstance(target, str):
            return None
        states = parse_qs(urlsplit(target).query).get("state") or []
        if len(states) != 1:
            return None
        state = states[0]
        if not state or len(state) > 256 or not set(state) <= STATE_CHARS:
            return None
        return state
  EOT
}

# Decides "is this an app path" and, when it is, prepares the plan for the
# write stage: a username (social sources supply none; the invite prompt's
# policy sets it on the invite path) and the mode's marker.
#   open     attributes.invite_group, which assign-invite-group
#            (invite-flow.tf) turns into membership on the login stage.
#   request  attributes.signup_request.{app,requested_at,state}, which
#            app-signup-finish reads after the user exists. `state` is the
#            authorize request's OAuth state, when it is URL-safe; the app
#            uses it to find which of its requests the account belongs to,
#            and it is appended to pending_url as ?state=.
# Bound twice: to the captcha binding as is, and to the invite-prompt binding
# negated. Both bindings evaluate on plan and again at run time; the writes are
# idempotent.
resource "authentik_policy_expression" "app_signup_path" {
  name              = "app-signup-path"
  execution_logging = true
  expression        = <<-EOT
    ${local.app_signup_lookup}

    from django.utils import timezone

    try:
        group = app_signup_group(request.context)
    except Exception as exc:  # fail toward the invite path
        ak_logger.warning("app-signup-path: lookup failed", error=str(exc))
        return False
    if group is None:
        return False
    pd = request.context.get("prompt_data")
    if not isinstance(pd, dict) or not pd.get("email"):
        return False
    signup = group.attributes["signup"]
    if not pd.get("username"):
        pd["username"] = pd["email"]
    if signup["mode"] == "open":
        pd["attributes.invite_group"] = group.name
    else:
        pd["attributes.signup_request.app"] = signup["app"]
        pd["attributes.signup_request.requested_at"] = timezone.now().isoformat()
        state = app_signup_state(request.context)
        if state:
            pd["attributes.signup_request.state"] = state
    return True
  EOT
}

# Runs on the login stage, after the user row exists. For a request-mode
# sign-up it lets that app's approver role see this one account (view_user on
# the object, which is what both the users listing and add_user check), and
# sends the person to the app's pending page instead of back into an authorize
# request their account cannot pass yet. Always returns True: the login
# binding must never be skipped because of this policy.
resource "authentik_policy_expression" "app_signup_finish" {
  name              = "app-signup-finish"
  execution_logging = true
  expression        = <<-EOT
    ${local.app_signup_lookup}

    from urllib.parse import urlencode

    from authentik.rbac.models import Role

    try:
        user = request.context.get("pending_user")
        if user is None or not getattr(user, "pk", None):
            return True
        wanted = ((user.attributes or {}).get("signup_request") or {}).get("app")
        if not wanted:
            return True
        group = app_signup_group_for_slug(wanted)
        if group is None:
            return True
        signup = group.attributes["signup"]
        if signup.get("mode") != "request":
            return True
        role = Role.objects.filter(pk=signup.get("approver_role")).first()
        if role is not None:
            role.assign_perms("authentik_core.view_user", obj=user)
        else:
            ak_logger.warning("app-signup-finish: approver role missing", app=wanted)
        plan = request.context.get("flow_plan")
        pending_url = signup.get("pending_url")
        if plan is not None and pending_url:
            # The app's own state rides along, so its pending page knows
            # which request this was.
            state = ((user.attributes or {}).get("signup_request") or {}).get("state")
            if isinstance(state, str) and state:
                joiner = "&" if "?" in pending_url else "?"
                pending_url = pending_url + joiner + urlencode({"state": state})
            plan.context["redirect"] = pending_url
    except Exception as exc:
        ak_logger.warning("app-signup-finish: failed", error=str(exc))
    return True
  EOT
}

# --- Turnstile captcha ---------------------------------------------------------
#
# Reuses the Cloudflare Turnstile widget stacks/turnstile-gate creates
# ("site-gate", managed mode, domain viktorbarzin.me, which covers
# authentik.viktorbarzin.me). Its keys live only in that stack's state and in
# Cloudflare, not in Vault, and CI's Vault role cannot write KV, so this stack
# reads them from the Cloudflare API with the same credentials its cloudflare
# provider uses. Turnstile is free; nothing here creates a widget or enables a
# paid feature. If turnstile-gate ever recreates the widget, the next authentik
# apply picks up the new keys.

# The Cloudflare account, pinned from config.tfvars. Never
# data.cloudflare_accounts...result[0]: the API key sees more than one account,
# the list order is not stable, and on 2026-12-12 result[0] became the other
# account, so this stack planned to replace its widget (and authentik's lookup
# of the widget found none).
variable "cloudflare_account_id" { type = string }

# The key goes into data "http" request headers, which have no ephemeral form,
# so the state keeps it (a Residual secret, ADR-0046). kv_field reads that one
# field, not the rest of secret/platform.
module "cloudflare_api_key" {
  source = "../../modules/vault/kv_field"
  path   = "platform"
  field  = "cloudflare_api_key"
}

locals {
  turnstile_widgets_api = "https://api.cloudflare.com/client/v4/accounts/${var.cloudflare_account_id}/challenges/widgets"
  turnstile_api_headers = {
    Accept       = "application/json"
    X-Auth-Email = "vbarzin@gmail.com"
    X-Auth-Key   = sensitive(module.cloudflare_api_key.value)
  }
  turnstile_widget_name = "site-gate"
}

data "http" "turnstile_widgets" {
  url             = "${local.turnstile_widgets_api}?per_page=50"
  request_headers = local.turnstile_api_headers

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Listing Turnstile widgets failed (HTTP ${self.status_code})."
    }
    postcondition {
      condition     = length([for w in jsondecode(self.response_body).result : w if w.name == local.turnstile_widget_name]) == 1
      error_message = "Expected exactly one Turnstile widget named ${local.turnstile_widget_name} (created by stacks/turnstile-gate)."
    }
  }
}

locals {
  turnstile_sitekey = one([
    for w in jsondecode(data.http.turnstile_widgets.response_body).result : w.sitekey
    if w.name == local.turnstile_widget_name
  ])
}

data "http" "turnstile_widget" {
  url             = "${local.turnstile_widgets_api}/${local.turnstile_sitekey}"
  request_headers = local.turnstile_api_headers

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Reading the ${local.turnstile_widget_name} Turnstile widget failed (HTTP ${self.status_code})."
    }
  }
}

resource "authentik_stage_captcha" "signup_turnstile" {
  name        = "signup-turnstile"
  public_key  = local.turnstile_sitekey
  private_key = sensitive(jsondecode(data.http.turnstile_widget.response_body).result.secret)
  js_url      = "https://challenges.cloudflare.com/turnstile/v0/api.js"
  api_url     = "https://challenges.cloudflare.com/turnstile/v0/siteverify"
  # Turnstile renders a widget the person may have to click.
  interactive = true
  # Turnstile's siteverify answer carries no score, so these never apply;
  # set to the full range so a score field appearing later cannot reject.
  score_min_threshold    = 0
  score_max_threshold    = 1
  error_on_invalid_score = true
}

# --- Wiring into social-signup ---------------------------------------------------

# Until its policy binding below exists (seconds, within one apply) this
# binding has no policy and would show the captcha on the invite path too.
# That is harmless, and it cannot be ordered the other way: a policy binding
# needs its target to exist first.
resource "authentik_flow_stage_binding" "gpe_turnstile" {
  target               = authentik_flow.google_proxy_enrollment.uuid
  stage                = authentik_stage_captcha.signup_turnstile.id
  order                = -10
  evaluate_on_plan     = true
  re_evaluate_policies = true
  depends_on           = [authentik_policy_expression.app_signup_path]
}

resource "authentik_policy_binding" "app_signup_turnstile" {
  target = authentik_flow_stage_binding.gpe_turnstile.id
  policy = authentik_policy_expression.app_signup_path.id
  order  = 0
}

# The invite prompt runs unless this is an app path.
#
# failure_result = true matters here: when a policy raises, Authentik uses the
# binding's failure_result and does NOT apply negate (policies/process.py), so
# an error keeps the invite prompt.
resource "authentik_policy_binding" "app_signup_skip_invite" {
  target         = authentik_flow_stage_binding.gpe_invite_prompt.id
  policy         = authentik_policy_expression.app_signup_path.id
  negate         = true
  failure_result = true
  order          = 0
}

# After assign-invite-group (order 0), which adds open-mode members.
# failure_result = true so an error can never take the login stage out of
# the plan.
resource "authentik_policy_binding" "app_signup_finish_on_login" {
  target         = authentik_flow_stage_binding.gpe_login.id
  policy         = authentik_policy_expression.app_signup_finish.id
  failure_result = true
  order          = 10
}

# --- Passkey after a social sign-up, per app ----------------------------------
#
# social-signup asks every new account for a passkey (gpe_passkey,
# invite-flow.tf). An app whose sign-up group says `signup.passkey = "skip"`
# (modules/authentik/app_signup, var.social_passkey) takes it out of the plan
# for its own sign-ups: the person signs in with the same provider next time.
# Every other path keeps it: the invite path has no app, and the email path in
# signup-passkey.tf never binds this policy, because there the passkey is the
# only way back in.
#
# gpe_passkey evaluates on plan only. The source flow manager plans
# social-signup with the source and the authorize request in the context
# (core/sources/flow_manager.py, _prepare_flow) and with the plan cache off,
# so the answer is per sign-up. failure_result = true: an error keeps the
# passkey step.
resource "authentik_policy_expression" "app_signup_social_passkey" {
  name              = "app-signup-social-passkey"
  execution_logging = true
  expression        = <<-EOT
    ${local.app_signup_lookup}

    group = app_signup_group(request.context)
    if group is None:
        return True
    return group.attributes["signup"].get("passkey") != "skip"
  EOT
}

resource "authentik_policy_binding" "app_signup_social_passkey" {
  target         = authentik_flow_stage_binding.gpe_passkey.id
  policy         = authentik_policy_expression.app_signup_social_passkey.id
  failure_result = true
  order          = 0
}

# --- Cloud Apps: existing accounts and public Apps ------------------------------
#
# Cloud spec 002-app-sign-in, infra item 3. Each Cloud App has its own
# application (slug cloud-app-<app>-<6 hex>), public client and three groups,
# made by Cloud's reconciler (cloud-reconciler.tf): "<App> Users", "Admins"
# and "Agents", each with attributes.managed_by = "cloud". In request and open
# mode the Users group also carries attributes.signup with the key names
# modules/authentik/app_signup writes ({app, mode, approver_role,
# pending_url}), so a NEW person arriving from the App's authorize request
# takes the app path of the sign-up flows above, unchanged. In invite mode it
# carries none.
#
# The two policies below are shared by every Cloud App, so nothing here
# changes per App; the reconciler binds them:
#   cloud-app-join        on a private App in request or open mode, at
#                         order 20, beside the group bindings (Users 0,
#                         Admins 1, Agents 2).
#   cloud-app-any-active  on a public App, at order 30.
# app-access-guard.tf accepts a binding to either by name, only on an
# application whose slug starts with cloud-app-.

locals {
  cloud_app_slug_prefix = "cloud-app-"
  cloud_app_shared_policies = [
    "cloud-app-join",
    "cloud-app-any-active",
  ]
}

# For an EXISTING account outside the App's groups, the counterpart of the
# per-app "<slug>-access-request" policy (modules/authentik/app_signup), keyed
# on the bound Users group's attributes.signup instead of a constant:
#   request  records the request the way <slug>-access-request does
#            (attributes.signup_request.{app, requested_at} on the account
#            when it has none for another app, and view_user on the account
#            for the App's approver role), then lets the authorize request
#            finish. The App gets an ID token without its groups and shows
#            its pending page; an Admin approves inside the App (app-kit keeps
#            the request in its own table), and the approver token adds the
#            person to Users. An account that already asked another app keeps
#            that record and still gets this App's request: the record is
#            informational, the approver's view_user is what the App needs.
#   open     adds the account to the Users group, then lets the request
#            finish, so the first ID token already carries the group.
#   invite   (no attributes.signup) returns False: only invites and
#            `cloud members add` let anyone in.
# Unlike <slug>-access-request it needs no OAuth state prefix: a Cloud App's
# sign-in button is the request.
#
# It returns False, and changes nothing, for: anything but an authorize
# request (the device code page, token requests, the app library), an
# application whose slug does not start with cloud-app-, a member of any
# group bound to the application, a service account, an inactive account,
# other users under users/system, and a Users group that the shared sign-up
# lookup would not accept (not exactly one group of the application's bound
# groups whose attributes.signup.app is the slug, managed_by not "cloud",
# superuser, or with roles or parents). The shared `guest` account is signed
# out first, as <slug>-access-request does, so the authorize view asks for a
# real sign-in. An error inside it denies, through the binding's default
# failure_result.
resource "authentik_policy_expression" "cloud_app_join" {
  name              = "cloud-app-join"
  execution_logging = true
  expression        = <<-EOT
    from django.contrib.auth import logout
    from django.utils import timezone

    from authentik.policies.models import PolicyBinding
    from authentik.rbac.models import Role

    SLUG_PREFIX = "${local.cloud_app_slug_prefix}"

    http = request.http_request
    if http is None or http.path != "/application/o/authorize/":
        return False
    app = request.obj
    slug = getattr(app, "slug", None)
    if not isinstance(slug, str) or not slug.startswith(SLUG_PREFIX):
        return False

    user = request.user
    if user is None or not user.is_authenticated or not user.is_active:
        return False
    if user.type not in ("internal", "external"):
        return False
    if user.username == "guest" and (user.path or "").startswith("users/system"):
        if not hasattr(http, "session"):
            return False
        logout(http)
        signed_out = not http.user.is_authenticated
        ak_logger.info("cloud-app-join: signed guest out", app=slug, signed_out=signed_out)
        return signed_out
    if (user.path or "").startswith("users/system"):
        return False

    bound = [
        b.group
        for b in PolicyBinding.objects.filter(
            target=app, enabled=True, negate=False, group__isnull=False
        )
    ]
    if user.all_groups().filter(pk__in=[g.pk for g in bound]).exists():
        return False

    users_groups = [
        g for g in bound
        if ((g.attributes or {}).get("signup") or {}).get("app") == slug
    ]
    if len(users_groups) != 1:
        return False
    group = users_groups[0]
    attrs = group.attributes or {}
    if attrs.get("managed_by") != "cloud":
        return False
    if group.is_superuser or group.roles.exists() or group.parents.exists():
        return False
    signup = attrs.get("signup") or {}
    mode = signup.get("mode")

    if mode == "open":
        user.groups.add(group)
        ak_logger.info("cloud-app-join: joined", app=slug, user=user.username)
        return True
    if mode != "request":
        return False

    attributes = dict(user.attributes or {})
    current = attributes.get("signup_request")
    current = dict(current) if isinstance(current, dict) else {}
    if current.get("app") in (None, slug):
        current["app"] = slug
        current.setdefault("requested_at", timezone.now().isoformat())
        attributes["signup_request"] = current
        user.attributes = attributes
        user.save(update_fields=["attributes"])
    role = Role.objects.filter(pk=signup.get("approver_role")).first()
    if role is not None:
        role.assign_perms("authentik_core.view_user", obj=user)
    else:
        ak_logger.warning("cloud-app-join: approver role missing", app=slug)
    ak_logger.info("cloud-app-join: request recorded", app=slug, user=user.username)
    return True
  EOT
}

# A public Cloud App admits any active person whose email something vouched
# for: the checks of cloud-apps-active-users (cloud-apps.tf), which today's
# public Apps pass through on cloud-apps, so a public App on its own client
# admits nobody they refuse (test_app_join.py compares the two). Members still
# carry App roles there, so the App's group bindings stay beside it. Change
# both policies together, and Cloud's admitted() (the cloud repo,
# src/server/homelab-accounts.server.ts).
resource "authentik_policy_expression" "cloud_app_any_active" {
  name       = "cloud-app-any-active"
  expression = <<-EOT
    SLUG_PREFIX = "${local.cloud_app_slug_prefix}"
    slug = getattr(request.obj, "slug", None)
    if not isinstance(slug, str) or not slug.startswith(SLUG_PREFIX):
        return False
    user = request.user
    if not user.is_authenticated or not user.is_active:
        return False
    if user.username == "guest":
        return False
    if str(user.type) in ("service_account", "internal_service_account"):
        return False
    attrs = user.attributes or {}
    if attrs.get("proxy_only"):
        return False
    if attrs.get("goauthentik.io/user/sources"):
        return True
    if user.path == "${local.cloud_apps_verified_path}":
        return True
    if user.groups.filter(name="${local.cloud_apps_vouched_group}").exists():
        return True
    return attrs.get("cloud_apps_email_vouched") is True
  EOT
}
