# Per-app sign-up paths (ADR-0001 in app-stack docs/adr, "Sign-up"), generalised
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
    from authentik.policies.models import PolicyBinding
    from authentik.providers.oauth2.models import OAuth2Provider

    APP_SIGNUP_MODES = ("open", "request")
    APP_SIGNUP_CLOUD_PREFIX = "${local.cloud_app_slug_prefix}"
    APP_SIGNUP_PUBLIC_POLICY = "cloud-app-any-active"


    def app_signup_public_cloud_app(slug):
        # A public Cloud App (cloud-app-any-active bound to its application,
        # enabled or not) takes no sign-ups: signing in to it makes nobody a
        # Member, new account or old (signin.public-any-account), the rule
        # cloud_app_joiner below applies to existing accounts. A Cloud slug
        # with no application is refused the same way.
        if not slug.startswith(APP_SIGNUP_CLOUD_PREFIX):
            return False
        app = Application.objects.filter(slug=slug).first()
        if app is None:
            return True
        return PolicyBinding.objects.filter(target=app, policy__name=APP_SIGNUP_PUBLIC_POLICY).exists()


    def app_signup_group_for_slug(slug):
        # Exactly one group may register an app. A group that grants anything
        # beyond its own bindings (superuser, RBAC roles, a parent group whose
        # bindings its members inherit) is never a sign-up target.
        if not isinstance(slug, str) or not slug:
            return None
        if app_signup_public_cloud_app(slug):
            return None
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

# --- Cloud Apps: who may sign in -------------------------------------------------
#
# Cloud spec 002-app-sign-in, infra item 3. Each Cloud App has its own
# application (slug cloud-app-<app>-<6 hex>), public client and three groups,
# made by Cloud's reconciler (cloud-reconciler.tf): "<App> Users", "Admins"
# and "Agents", each with attributes.managed_by = "cloud" and
# attributes.cloud = {project_id, app}. In request and open mode the Users
# group also carries attributes.signup with the key names
# modules/authentik/app_signup writes ({app, mode, approver_role,
# pending_url}), so a NEW person arriving from the App's authorize request
# takes the app path of the sign-up flows above, unchanged. In invite mode it
# carries none. A public App takes the app path in no mode
# (app_signup_public_cloud_app): a new person there goes down the invite
# path, as an existing account joins nothing (cloud_app_joiner), so a public
# App's Members come only from its owner (invites, `cloud members add`).
#
# WHO GETS IN (Viktor, 2026-12-27). A person reaches an App only when the
# vouched-email rule of cloud-apps-active-users admits them (the same gate
# the shared cloud-apps client has today) AND they are a Member, in a group
# the App admits, or pass the App's join or public path. The App's own agent
# service accounts are exempt from the vouch; nobody else is, a person in
# the Agents group included. Each application therefore runs
# policy_engine_mode "all" with two enabled policy bindings:
#   order  0  cloud-app-vouched  cloud_app_admitted(user), or Cloud's agent
#                                service account in the App's Agents group
#   order 20  cloud-app-member   in a gate group of the App (Users 0,
#                                Admins 1, Agents 2, admitted groups 10+),
#                                or the App is public, or the join path
# The gate groups stay bound to the application with enabled = false: the
# engine skips a disabled binding (under "all" an enabled group binding
# would have to pass too, so a Member would need every group), and
# cloud-app-member, cloud_app_joiner, cloud_app_agent and the
# cloud-app-profile scope mapping (cloud-app-profile.tf) read them, enabled
# or not. A public App also has cloud-app-any-active bound, disabled: the
# marker the sign-up lookup, cloud_app_joiner and cloud-app-member read.
#
# Why not a gate in the authorization flow alone: every App client has the
# client_credentials grant (Cloud's APP_GRANT_TYPES), which checks the
# application's bindings and runs no flow, so a person's app password would
# pass a flow-only gate. The device code page checks the bindings too
# (device-code.tf).
#
# Neither policy may be destroyed and made again: Authentik deletes a
# policy's bindings with it, and an App with one of the two left is open to
# what the other admits until Cloud's next job binds it again. Their
# expressions change in place; prevent_destroy holds them.
#
# An EXISTING account outside the App's groups joins (open) or asks (request)
# only after it clicks Allow on a consent screen that Authentik always shows
# for that step. Nothing happens on page load: a Cloud User who controls an
# App could otherwise send a homelab user a link to the App's authorize URL
# and, from that user's session alone, add them to the App's Users group (and
# read their name and email through `cloud members`) or give the App's
# approver role view_user on their account (review round 1). An OAuth state
# prefix, which <slug>-access-request uses, does not help here: the App's
# owner chooses the state.
#
# So the work is split in two:
#   cloud-app-member      bound to the application. Its join path lets such
#                         an account through to the authorization flow and
#                         changes nothing (it only signs the shared `guest`
#                         account out, as <slug>-access-request does).
#   cloud-app-authorization, the authorization flow of every Cloud App's
#                         provider (Cloud's AUTHENTIK_AUTHORIZATION_FLOW):
#     order 0  cloud-app-consent       expiring consent, for everyone who
#                                      is not joining or asking
#     order 1  cloud-app-join-consent  consent every time, for those who are
#     order 10 cloud-app-join-failed   a deny stage that cloud-app-join-
#                                      confirmed takes out of the plan after
#                                      it joined or asked; kept when it fails
# Each binding is judged when the flow reaches it (evaluate_on_plan false,
# re_evaluate_policies true, uncached), so cloud-app-join-confirmed runs only
# after the consent stage before it was passed in this flow. The executor's
# POSTs need the session's CSRF token, so another site cannot click Allow.
# The OAuth view puts the application in the plan context ("application"),
# which these policies read. The token the App then gets is made after the
# flow, so in open mode the first ID token already carries the group.
#
# The policies are shared by every Cloud App, so nothing here changes per
# App; the reconciler binds them. app-access-guard.tf accepts an application
# whose slug starts with cloud-app- as gated when it runs mode "all" with
# both policies bound, enabled and not negated, by name.

locals {
  cloud_app_slug_prefix = "cloud-app-"
  cloud_app_gate_policies = [
    "cloud-app-vouched",
    "cloud-app-member",
  ]

  # Shared by cloud-app-any-active and the four policies below.
  # cloud_app_admitted(user) is True for an active person whose email
  # something vouched for: the checks of cloud-apps-active-users
  # (cloud-apps.tf), which test_app_join.py holds equal. It refuses guest,
  # service accounts, an account the shared proxy invitation made
  # (attributes.proxy_only, ADR-0031) and an unvouched account. Change it,
  # cloud-apps-active-users and Cloud's admitted() (the cloud repo,
  # src/server/homelab-accounts.server.ts) together.
  cloud_app_admitted_lookup = <<-EOT
    def cloud_app_admitted(user):
        if user is None or not user.is_authenticated or not user.is_active:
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

  # Shared by cloud-app-vouched, cloud-app-member and the two flow policies.
  #   cloud_app_gate_groups(app)  the groups bound to the application, not
  #       negated, enabled or not (Cloud binds them disabled, see above).
  #   cloud_app_is_public(app)  cloud-app-any-active is bound to it, enabled
  #       or not.
  #   cloud_app_agent(user, app)  True for Cloud's own agent service account
  #       of this App: type service_account (never internal_service_account),
  #       active, attributes.managed_by "cloud" with attributes.cloud naming
  #       the App, and a DIRECT member of a gate group that Cloud manages,
  #       whose attributes.cloud names the same Project and App, and whose
  #       name is the App's Agents group, "<app>.<domain> Agents (<6 hex of
  #       the slug>)". A person in that group is not an agent.
  #   cloud_app_guest_signed_out(request)  None unless the account is the
  #       shared `guest` under users/system. On an App's authorize request
  #       guest is signed out first, as <slug>-access-request does, and the
  #       answer says whether that worked, so the authorize view asks for a
  #       real sign-in; the flow requires an authenticated account, so guest
  #       itself gets no token. Anywhere else, False.
  #   cloud_app_joiner(user, app)  the App's Users group when this signed-in
  #       person is outside every gate group and that Users group takes
  #       joiners (open or request), else None. None for: an application
  #       whose slug does not start with cloud-app-, a public App (signing
  #       in to a public App makes nobody a Member,
  #       signin.public-any-account), a member of any gate group, an account
  #       cloud_app_admitted refuses (so joining admits nobody a public App
  #       would refuse), an account that is not a person (internal or
  #       external), any account under users/system (`guest` included), and a
  #       Users group that the shared sign-up lookup would not accept (not
  #       exactly one gate group whose attributes.signup.app is the slug,
  #       managed_by not "cloud", superuser, or with roles or parents).
  # Kept free of "$${" and "%%{" sequences, which HCL would interpolate.
  cloud_app_join_lookup = <<-EOT
    ${local.cloud_app_admitted_lookup}

    from authentik.policies.models import PolicyBinding

    CLOUD_APP_SLUG_PREFIX = "${local.cloud_app_slug_prefix}"
    CLOUD_APP_JOIN_MODES = ("open", "request")
    CLOUD_APP_PUBLIC_POLICY = "cloud-app-any-active"
    CLOUD_APP_AUTHORIZE_PATH = "/application/o/authorize/"


    def cloud_app_is_cloud_app(app):
        slug = getattr(app, "slug", None)
        return isinstance(slug, str) and slug.startswith(CLOUD_APP_SLUG_PREFIX)


    def cloud_app_of(request):
        # In cloud-app-authorization: the application the OAuth view planned
        # the flow for.
        app = request.context.get("application")
        if app is None:
            plan = request.context.get("flow_plan")
            if plan is not None:
                app = plan.context.get("application")
        return app


    def cloud_app_gate_groups(app):
        return [
            b.group
            for b in PolicyBinding.objects.filter(
                target=app, negate=False, group__isnull=False
            )
        ]


    def cloud_app_is_public(app):
        return PolicyBinding.objects.filter(target=app, policy__name=CLOUD_APP_PUBLIC_POLICY).exists()


    def cloud_app_agent(user, app):
        if not cloud_app_is_cloud_app(app):
            return False
        if user is None or not user.is_authenticated or not user.is_active:
            return False
        if str(user.type) != "service_account":
            return False
        mine = user.attributes or {}
        if mine.get("managed_by") != "cloud":
            return False
        owner = mine.get("cloud") or {}
        gates = [g.pk for g in cloud_app_gate_groups(app)]
        if not gates:
            return False
        for group in user.groups.filter(pk__in=gates):
            attrs = group.attributes or {}
            if attrs.get("managed_by") != "cloud":
                continue
            cloud = attrs.get("cloud") or {}
            name = cloud.get("app")
            project = cloud.get("project_id")
            if not isinstance(name, str) or not name or not project:
                continue
            if owner.get("app") != name or owner.get("project_id") != project:
                continue
            prefix = CLOUD_APP_SLUG_PREFIX + name + "-"
            if not app.slug.startswith(prefix):
                continue
            suffix = " Agents (" + app.slug[len(prefix):] + ")"
            if group.name.startswith(name + ".") and group.name.endswith(suffix):
                return True
        return False


    def cloud_app_guest_signed_out(request):
        from django.contrib.auth import logout

        user = request.user
        if user is None or not user.is_authenticated or user.username != "guest":
            return None
        if not (user.path or "").startswith("users/system"):
            return None
        http = request.http_request
        if http is None or http.path != CLOUD_APP_AUTHORIZE_PATH or not hasattr(http, "session"):
            return False
        logout(http)
        signed_out = not http.user.is_authenticated
        ak_logger.info("cloud-app: signed guest out", app=getattr(request.obj, "slug", None), signed_out=signed_out)
        return signed_out


    def cloud_app_joiner(user, app):
        if not cloud_app_is_cloud_app(app):
            return None
        if user is None or not user.is_authenticated or not user.is_active:
            return None
        if user.type not in ("internal", "external"):
            return None
        if (user.path or "").startswith("users/system"):
            return None
        if not cloud_app_admitted(user):
            return None
        if cloud_app_is_public(app):
            return None
        bound = cloud_app_gate_groups(app)
        if user.all_groups().filter(pk__in=[g.pk for g in bound]).exists():
            return None
        users_groups = [
            g for g in bound
            if ((g.attributes or {}).get("signup") or {}).get("app") == app.slug
        ]
        if len(users_groups) != 1:
            return None
        group = users_groups[0]
        attrs = group.attributes or {}
        if attrs.get("managed_by") != "cloud":
            return None
        if group.is_superuser or group.roles.exists() or group.parents.exists():
            return None
        if (attrs.get("signup") or {}).get("mode") not in CLOUD_APP_JOIN_MODES:
            return None
        return group
  EOT
}

# Bound to every Cloud App's application at order 0, enabled, under mode
# "all": the vouched-email gate. True for an account cloud_app_admitted
# admits (the rule of cloud-apps-active-users) and for Cloud's own agent
# service account of this App (cloud_app_agent); False for everyone else,
# so an unvouched or proxy_only account is refused at authorize, at
# /device and at the client_credentials token endpoint, whatever group it
# is in. guest is signed out on an authorize request (see
# cloud_app_guest_signed_out). An error inside it denies.
resource "authentik_policy_expression" "cloud_app_vouched" {
  name       = "cloud-app-vouched"
  expression = <<-EOT
    ${local.cloud_app_join_lookup}

    app = request.obj
    if not cloud_app_is_cloud_app(app):
        return False
    guest = cloud_app_guest_signed_out(request)
    if guest is not None:
        return guest
    user = request.user
    if cloud_app_admitted(user):
        return True
    return cloud_app_agent(user, app)
  EOT

  lifecycle {
    prevent_destroy = true
  }
}

# Bound to every Cloud App's application at order 20, enabled, under mode
# "all", beside cloud-app-vouched. True for:
#   - a member of a gate group (Users, Admins, Agents and the groups the
#     App's `groups` admits), directly or through a parent group, as a group
#     binding would judge it;
#   - anyone on a public App (cloud-app-any-active bound): the vouch decides;
#   - on an authorize request only, an existing account that may join or
#     ask (cloud_app_joiner), so it reaches the authorization flow. It
#     writes nothing there. In invite mode (no attributes.signup) the join
#     path is closed: only invites and `cloud members add` let anyone in.
# False for anything else: a non-member at the device code page, at the
# token endpoint and in the app library. guest is signed out on an
# authorize request. An error inside it denies.
resource "authentik_policy_expression" "cloud_app_member" {
  name              = "cloud-app-member"
  execution_logging = true
  expression        = <<-EOT
    ${local.cloud_app_join_lookup}

    app = request.obj
    if not cloud_app_is_cloud_app(app):
        return False
    guest = cloud_app_guest_signed_out(request)
    if guest is not None:
        return guest
    user = request.user
    if user is None or not user.is_authenticated or not user.is_active:
        return False
    gates = [g.pk for g in cloud_app_gate_groups(app)]
    if gates and user.all_groups().filter(pk__in=gates).exists():
        return True
    if cloud_app_is_public(app):
        return True
    http = request.http_request
    if http is None or http.path != CLOUD_APP_AUTHORIZE_PATH:
        return False
    return cloud_app_joiner(user, app) is not None
  EOT

  lifecycle {
    prevent_destroy = true
  }
}

# In cloud-app-authorization: does this sign-in join or ask? Picks the
# consent stage (order 0 negated, order 1 as is). Writes nothing.
resource "authentik_policy_expression" "cloud_app_joining" {
  name       = "cloud-app-joining"
  expression = <<-EOT
    ${local.cloud_app_join_lookup}

    return cloud_app_joiner(request.user, cloud_app_of(request)) is not None
  EOT
}

# In cloud-app-authorization, after the consent stages: does what the person
# just allowed, then returns True, which (negated) takes the deny stage out.
#   request  records the request the way <slug>-access-request does
#            (attributes.signup_request.{app, requested_at} on the account
#            when it has none for another app, and view_user on the account
#            for the App's approver role). The App gets an ID token without
#            its groups and shows its pending page; an Admin approves inside
#            the App (app-kit keeps the request in its own table), and the
#            approver token adds the person to Users. An account that already
#            asked another app keeps that record and still gets this App's
#            request: the record is informational, the approver's view_user
#            is what the App needs.
#   open     adds the account to the Users group.
# Anyone else changes nothing: a member, an account cloud_app_admitted
# refuses, an App in invite mode, and a public App whatever its signUp
# (cloud_app_joiner returns None while cloud-app-any-active is bound to it).
resource "authentik_policy_expression" "cloud_app_join_confirmed" {
  name              = "cloud-app-join-confirmed"
  execution_logging = true
  expression        = <<-EOT
    ${local.cloud_app_join_lookup}

    from django.utils import timezone

    from authentik.rbac.models import Role

    user = request.user
    group = cloud_app_joiner(user, cloud_app_of(request))
    if group is None:
        return True
    slug = group.attributes["signup"]["app"]
    signup = group.attributes["signup"]

    if signup["mode"] == "open":
        user.groups.add(group)
        ak_logger.info("cloud-app-join: joined", app=slug, user=user.username)
        return True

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

resource "authentik_flow" "cloud_app_authorization" {
  name           = "Cloud App authorization"
  slug           = "cloud-app-authorization"
  title          = "Sign in to a Cloud App"
  designation    = "authorization"
  authentication = "require_authenticated"
}

# The stock explicit-consent flow's stage remembers consent for weeks
# (cli_sign_in.tf in stacks/cloud); members get the same here.
resource "authentik_stage_consent" "cloud_app" {
  name              = "cloud-app-consent"
  mode              = "expiring"
  consent_expire_in = "weeks=4"
}

# Joining or asking needs a click every time, so a consent remembered from an
# earlier sign-in, for example while the App was public, never joins anyone.
resource "authentik_stage_consent" "cloud_app_join" {
  name = "cloud-app-join-consent"
  mode = "always_require"
}

resource "authentik_stage_deny" "cloud_app_join_failed" {
  name         = "cloud-app-join-failed"
  deny_message = "Something went wrong while adding you to this app. Go back to the app and try again."
}

resource "authentik_flow_stage_binding" "cloud_app_consent" {
  target               = authentik_flow.cloud_app_authorization.uuid
  stage                = authentik_stage_consent.cloud_app.id
  order                = 0
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

# An error keeps this consent stage (failure_result, which negate does not
# touch, policies/process.py), and then the join consent below too.
resource "authentik_policy_binding" "cloud_app_consent" {
  target         = authentik_flow_stage_binding.cloud_app_consent.id
  policy         = authentik_policy_expression.cloud_app_joining.id
  negate         = true
  failure_result = true
  order          = 0
}

resource "authentik_flow_stage_binding" "cloud_app_join_consent" {
  target               = authentik_flow.cloud_app_authorization.uuid
  stage                = authentik_stage_consent.cloud_app_join.id
  order                = 1
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

resource "authentik_policy_binding" "cloud_app_join_consent" {
  target         = authentik_flow_stage_binding.cloud_app_join_consent.id
  policy         = authentik_policy_expression.cloud_app_joining.id
  failure_result = true
  order          = 0
}

resource "authentik_flow_stage_binding" "cloud_app_join" {
  target               = authentik_flow.cloud_app_authorization.uuid
  stage                = authentik_stage_deny.cloud_app_join_failed.id
  order                = 10
  evaluate_on_plan     = false
  re_evaluate_policies = true
}

# Fail closed: a policy that raises keeps the deny stage (failure_result), and
# one that returns False does too (negated).
resource "authentik_policy_binding" "cloud_app_join" {
  target         = authentik_flow_stage_binding.cloud_app_join.id
  policy         = authentik_policy_expression.cloud_app_join_confirmed.id
  negate         = true
  failure_result = true
  order          = 0
}

# The public marker. Cloud binds it to a public App's application at order
# 30 with enabled = false, so the engine never runs it there: the App then
# admits any active person whose email something vouched for, through
# cloud-app-vouched and cloud-app-member (cloud_app_is_public), and Cloud's
# agent service accounts of the App. The sign-up lookup, cloud_app_joiner
# and cloud-app-member read the binding, enabled or not, and it makes nobody
# a Member: while it is bound, cloud_app_joiner joins and records nothing.
# Members still carry App roles there, so the App's gate groups stay bound
# beside it. Its expression is cloud_app_admitted, the checks of
# cloud-apps-active-users (cloud-apps.tf), which test_app_join.py holds
# equal, so a binding of it that is enabled admits no more than cloud-apps
# does today.
resource "authentik_policy_expression" "cloud_app_any_active" {
  name       = "cloud-app-any-active"
  expression = <<-EOT
    ${local.cloud_app_admitted_lookup}

    SLUG_PREFIX = "${local.cloud_app_slug_prefix}"
    slug = getattr(request.obj, "slug", None)
    if not isinstance(slug, str) or not slug.startswith(SLUG_PREFIX):
        return False
    return cloud_app_admitted(request.user)
  EOT
}
