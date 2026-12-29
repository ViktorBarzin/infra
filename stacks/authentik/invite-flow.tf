# Invite-code enrollment (spec ViktorBarzin/infra#82, Phase 3).
#
# The invite code is entered in a PROMPT *after* the Google auth returns, so it
# never crosses the OAuth round-trip — this deletes the reason the fragile
# capture/validate session-cache bridge existed. One validation policy gates the
# code; assign-invite-group drops the new user into the invite's target_group.
# Codes are native authentik Invitations with fixed_data {code, target_group}
# minted by `homelab invite`. No URL token, no InvitationStage.
#
# Flow (Google source enrollment_flow = google_proxy_enrollment):
#   order 0  invite-code-prompt  (validate-invite-code gates + stashes the group)
#   order 1  source-enrollment-write  (creates the user)  [gpe_write, google-social-signup.tf]
#   order 2  source-enrollment-login  (assign-invite-group adds the group + consumes)  [gpe_login]

resource "authentik_stage_prompt_field" "invite_code" {
  name        = "invite-code-field"
  field_key   = "invite_code"
  label       = "Invite code"
  type        = "text"
  required    = true
  placeholder = "e.g. R7K-M4Q"
  order       = 100
}

# Validation policy on the prompt: match the typed code to an open Invitation
# (fixed_data.code), stash the target group on the flow plan, and set a username
# (source enrollments provide none). Returns False on a bad/expired code, which
# rejects the prompt so NO user is created without a valid invite.
#
# Cloud's guest codes (cloud-inviter.tf): an invitation that cloud-inviter
# created counts only in the one shape Cloud makes. Its fixed_data keys are
# exactly code and target_group, it is single use, and it expires (expiring
# set, expires set) at most 7 days from now. target_group is Cloud App Guests,
# or (Cloud spec 002-app-sign-in, infra item 4) a Cloud App's Users group: the
# one group of that name, whose attributes.managed_by is exactly "cloud", with
# no roles, no parent and no superuser flag (the rule the shared sign-up
# lookup in app-signup.tf applies to a sign-up group), and whose name is
# "<app>.<base domain> Users (<6 hex>)" for the App its attributes.cloud.app
# names (Cloud's groupNamesFor). Cloud's reconciler marks every App group it
# makes that way, and the console names the App's Users group. An App's
# Admins and Agents groups are never a target.
# An Invitation records no creation time, so "7 days after it was made" is
# checked as "at most 7 days left when it is used", plus 10 minutes for clock
# skew. Any other cloud-inviter invitation is skipped as if it did not exist,
# so a stolen inviter token cannot mint a code for a group outside Cloud's
# Apps' Users groups, stamp attributes on the new account, or make a code
# that lasts. A code it mints makes a new account a Member of some App, never
# an Admin or Agent.
#
# Before any edit to this policy or assign-invite-group, run the guard tests
# (test_invite_guards.py; no pipeline runs them):
#   python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
resource "authentik_policy_expression" "validate_invite_code" {
  name = "validate-invite-code"
  expression = trimspace(<<-EOT
from datetime import timedelta
from authentik.core.models import Group
from authentik.stages.invitation.models import Invitation
from django.utils import timezone
CLOUD_INVITER_PK = int("${authentik_user.cloud_inviter.id}")
CLOUD_GUEST_GROUP = "${local.cloud_guest_group_name}"
CLOUD_INVITE_MAX = timedelta(days=${local.cloud_invite_max_days}, minutes=10)
def cloud_users_group_name(name, app):
    # "<app>.<base domain> Users (<6 hex>)", Cloud's groupNamesFor, for the
    # App the group's attributes.cloud.app names. Admins and Agents fail here.
    if not isinstance(app, str) or not app:
        return False
    host, sep, suffix = name.partition(" Users (")
    if not sep or " " in host or not host.startswith(app + "."):
        return False
    if len(suffix) != 7 or not suffix.endswith(")"):
        return False
    return all(c in "0123456789abcdef" for c in suffix[:6])
def cloud_target_group_ok(name):
    if not isinstance(name, str) or not name:
        return False
    if name == CLOUD_GUEST_GROUP:
        return True
    found = list(Group.objects.filter(name=name)[:2])
    if len(found) != 1:
        return False
    group = found[0]
    if (group.attributes or {}).get("managed_by") != "cloud":
        return False
    if group.is_superuser or group.roles.exists() or group.parents.exists():
        return False
    return cloud_users_group_name(name, ((group.attributes or {}).get("cloud") or {}).get("app"))
# setdefault so our writes to prompt_data persist to the write stage.
pd = request.context.setdefault("prompt_data", {})
# Normalize the typed code so matching is forgiving: upper-case, no dashes/spaces.
# Codes are minted/displayed as e.g. R7K-M4Q but stored canonical ("R7KM4Q").
code = (pd.get("invite_code") or "").strip().upper().replace("-", "").replace(" ", "")
if not code:
    return False
pd["invite_code"] = code
inv = None
for cand in Invitation.objects.filter(fixed_data__code=code):
    if cand.expires and cand.expires < timezone.now():
        continue
    if cand.created_by_id == CLOUD_INVITER_PK:
        fd = cand.fixed_data if isinstance(cand.fixed_data, dict) else {}
        if sorted(fd.keys()) != ["code", "target_group"]:
            continue
        if not cloud_target_group_ok(fd.get("target_group")):
            continue
        if cand.single_use is not True or not cand.expiring or cand.expires is None:
            continue
        if cand.expires > timezone.now() + CLOUD_INVITE_MAX:
            continue
    inv = cand
    break
if inv is None:
    return False
tg = (inv.fixed_data or {}).get("target_group")
if not tg:
    return False
# Source enrollments carry no username; set one directly on prompt_data (a flow
# plan is NOT in this validation context — the original empty-username abort).
if not pd.get("username"):
    pd["username"] = pd.get("email") or ("guest-" + code.lower())
# Stamp the invite's group + code onto the NEW USER via attributes.* (the write
# stage persists attributes.*), so the login-stage assign policy reads them from
# the saved user — prompt_data does not reliably survive to the login stage.
pd["attributes.invite_group"] = tg
pd["attributes.invite_code"] = code
# The accepted invitation itself, so assign-invite-group consumes this one and
# not another invitation that shares the code.
pd["attributes.invite_pk"] = str(inv.pk)
return True
EOT
  )
}

resource "authentik_stage_prompt" "invite_code_prompt" {
  name                = "invite-code-prompt"
  fields              = [authentik_stage_prompt_field.invite_code.id]
  validation_policies = [authentik_policy_expression.validate_invite_code.id]
}

# On the login stage (after write, so the user exists): add the new user to the
# invite's target_group and consume a single-use invite. Replaces the hardcoded
# assign-proxy-group.
#
# The fallback lookup by code skips every cloud-inviter invitation: a Cloud
# guest code counts only through validate-invite-code's shape checks, which
# stamp attributes.invite_group and attributes.invite_pk. So an invitation a
# stolen inviter token made with a live admin code can neither pick the group
# nor be the one consumed in place of the accepted one.
resource "authentik_policy_expression" "assign_invite_group" {
  name = "assign-invite-group"
  expression = trimspace(<<-EOT
from authentik.core.models import Group
from authentik.stages.invitation.models import Invitation
CLOUD_INVITER_PK = int("${authentik_user.cloud_inviter.id}")
# Add the new user to the invite's target group. Resolve the group from EITHER
# source, so a single stash mechanism failing can't drop the assignment:
#   1. attributes.invite_group — stamped by validate-invite-code via the write stage
#   2. the invite code (attributes.invite_code, else prompt_data) re-looked-up,
#      never a cloud-inviter invitation
# Then upgrade the guest- placeholder username to the real email, consume the
# accepted single-use invite (attributes.invite_pk), and drop the transient
# bookkeeping attributes.
u = request.context.get("pending_user")
if u is None or not getattr(u, "pk", None):
    return True
attrs = u.attributes or {}
pd = request.context.get("prompt_data", {}) or {}
code = attrs.get("invite_code") or (pd.get("invite_code") or "").strip().upper().replace("-", "").replace(" ", "")
tg = attrs.get("invite_group")
accepted = None
if attrs.get("invite_pk"):
    try:
        accepted = Invitation.objects.filter(pk=attrs.get("invite_pk")).first()
    except Exception:
        accepted = None
fallback = None
if accepted is None and code:
    for cand in Invitation.objects.filter(fixed_data__code=code):
        if cand.created_by_id == CLOUD_INVITER_PK:
            continue
        fallback = cand
        break
source = accepted if accepted is not None else fallback
if not tg and source is not None:
    tg = (source.fixed_data or {}).get("target_group")
if tg:
    g = Group.objects.filter(name=tg).first()
    if g is not None:
        u.ak_groups.add(g)
# Google provides no username, so the write stage stored a guest- placeholder;
# make the account identifiable by its email.
try:
    if u.username.startswith("guest-") and u.email:
        u.username = u.email
except Exception:
    pass
if source is not None and source.single_use:
    try:
        source.delete()
    except Exception:
        pass
for k in ("invite_group", "invite_code", "invite_pk"):
    attrs.pop(k, None)
u.attributes = attrs
try:
    u.save()
except Exception:
    pass
return True
EOT
  )
}

# --- wire into the Google enrollment flow ---
# Prompt first (order 0), before the write stage (gpe_write, order 1).
resource "authentik_flow_stage_binding" "gpe_invite_prompt" {
  target               = authentik_flow.google_proxy_enrollment.uuid
  stage                = authentik_stage_prompt.invite_code_prompt.id
  order                = 0
  evaluate_on_plan     = true
  re_evaluate_policies = true
}

# assign-invite-group on the login stage (replaces assign-proxy-group binding).
resource "authentik_policy_binding" "assign_invite_group_on_login" {
  target = authentik_flow_stage_binding.gpe_login.id
  policy = authentik_policy_expression.assign_invite_group.id
  order  = 0
}

# --- Passkey registration for new signups (infra#51, stories 3 and 18) -------
#
# A SEPARATE stage from the built-in default-authenticator-webauthn-setup
# (pk 870b2a6a). That one is the configuration_stages target of the `webauthn`
# validate stage, which is itself the conf_stage of
# default-authentication-mfa-validation — so editing it to `required` would
# change forced-MFA enrollment for every password user too.
#
# required + required is what guarantees a DISCOVERABLE credential, which the
# already-live passwordless login flow (`webauthn`, 0b60c2a5, wired as
# default-authentication-identification.passwordless_flow) depends on to resolve
# the user with no username typed. So the login half of passkeys already exists;
# enrollment was the only missing piece.
#
# configure_flow deliberately unset: pointing it at the built-in setup flow
# would add a second "Passkey" row beside "WebAuthn device" in every user's
# settings page.
resource "authentik_stage_authenticator_webauthn" "signup_passkey" {
  name                     = "signup-passkey-setup"
  friendly_name            = "Passkey"
  user_verification        = "required"
  resident_key_requirement = "required"
}

# Order 3: AFTER gpe_write (order 1) and AFTER gpe_login (order 2).
#
# AFTER WRITE IS MANDATORY, read from the running 2026.8.1 source rather than
# guessed. AuthenticatorWebAuthnStageView.challenge_valid does
# WebAuthnDevice.objects.create(user=self.get_pending_user()) — an FK insert,
# which Django rejects for an unsaved User. And get_challenge passes
# user_id=user.uid, where User.uid is sha256(f"{self.id}-{unique}")
# (core/models.py:607), so an unsaved user (id=None) yields the SAME WebAuthn
# user handle for every signup and a discoverable credential would overwrite the
# previous user's on the same authenticator. user_write/stage.py puts an UNSAVED
# User in PLAN_CONTEXT_PENDING_USER at :92 and only saves it at :221.
#
# AFTER LOGIN IS A CHOICE, and it is the safer one. assign-invite-group runs on
# the login stage, so a cancelled Face ID prompt here leaves a fully
# provisioned, logged-in account that can add a passkey later from settings.
# Placed BEFORE login, a cancel would leave a user row with no group and no
# session — and a retry through Google then finds the existing source link and
# LOGS IN rather than re-running enrollment, so they would never get either.
# UserLoginStage does not pop PLAN_CONTEXT_PENDING_USER (user_login/stage.py:176),
# so get_pending_user() still resolves the saved user at this point.
#
# Order 3 needs no renumbering, so gpe_login and the
# assign_invite_group_on_login binding that depends on its id are untouched.
resource "authentik_flow_stage_binding" "gpe_passkey" {
  target = authentik_flow.google_proxy_enrollment.uuid
  stage  = authentik_stage_authenticator_webauthn.signup_passkey.id
  order  = 3
  # Authentik rejects a binding with both evaluation modes off:
  # "Either evaluation on plan or evaluation on run must be enabled" (400 on
  # POST /flows/bindings/). No policies are bound here, so both settings are
  # a no-op either way — plan-time evaluation is on so the passkey prompt is
  # part of the plan from the start, matching gpe_write above.
  evaluate_on_plan     = true
  re_evaluate_policies = false
}
