"""The shared policies of Cloud Apps' sign-in, run against fake Authentik objects.

cloud-app-vouched and cloud-app-member (app-signup.tf; Cloud spec
002-app-sign-in, infra item 3) are Authentik expression policies the
reconciler binds, enabled, to each Cloud App's application under
policy_engine_mode "all", beside the App's group bindings, which it keeps
disabled; cloud-app-any-active is the public marker it binds disabled.
cloud-app-joining and cloud-app-join-confirmed are bound inside the
authorization flow cloud-app-authorization, after its consent stages. These
tests take each expression body out of the .tf file, fill in its Terraform
interpolations, and run it the way Authentik does: as the body of a function
of `request`, with `request.obj` the application the binding belongs to, or,
in the flow, the plan context in `request.context`. `engine` runs the
application's two bindings the way mode "all" does: both must pass.

Run: python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
"""

import datetime
import os
import re
import sys
import textwrap
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
NOW = datetime.datetime(2026, 12, 23, 12, 0, tzinfo=datetime.timezone.utc)
SLUG = "cloud-app-notes-a1b2c3"
AUTHORIZE = "/application/o/authorize/"


def read(name):
    with open(os.path.join(HERE, name), encoding="utf-8") as f:
        return f.read()


def local(tf_file, name):
    """A plain quoted-string local."""
    match = re.search(rf'^\s*{name}\s*=\s*"([^"]*)"', read(tf_file), re.M)
    if not match:
        raise AssertionError(f"local {name} not found in {tf_file}")
    return match.group(1)


def heredoc(text, start, what):
    body = re.search(r"<<-EOT\n(.*?)\n\s*EOT", text[start:], re.S)
    if not body:
        raise AssertionError(f"no heredoc in {what}")
    return textwrap.dedent(body.group(1))


def expression(tf_file, resource):
    """The heredoc body of `resource "authentik_policy_expression" "<resource>"`."""
    text = read(tf_file)
    start = text.index(f'resource "authentik_policy_expression" "{resource}"')
    code = heredoc(text, start, resource)
    signup = read("app-signup.tf")
    for name in ("cloud_app_join_lookup", "cloud_app_admitted_lookup", "app_signup_lookup"):
        lookup = heredoc(signup, signup.index(f"{name} = <<-EOT"), name)
        code = code.replace("${local." + name + "}", lookup)
    values = {
        "local.cloud_apps_verified_path": local("cloud-apps.tf", "cloud_apps_verified_path"),
        "local.cloud_apps_vouched_group": local("cloud-apps.tf", "cloud_apps_vouched_group"),
        "local.cloud_app_slug_prefix": local("app-signup.tf", "cloud_app_slug_prefix"),
    }
    for key, value in values.items():
        code = code.replace("${" + key + "}", value)
    if "${" in code:
        raise AssertionError(f"unfilled interpolation in {resource}")
    return code


class QuerySet(list):
    def first(self):
        return self[0] if self else None

    def exists(self):
        return len(self) > 0


class Group:
    def __init__(self, pk, name, attributes=None, is_superuser=False, roles=(), parents=()):
        self.pk = pk
        self.name = name
        self.attributes = attributes or {}
        self.is_superuser = is_superuser
        self.roles = QuerySet(roles)
        self.parents = QuerySet(parents)


class Binding:
    """A group binding. Cloud binds an App's groups with enabled = false."""

    def __init__(self, group, enabled=False):
        self.group = group
        self.group_id = group.pk
        self.enabled = enabled


class PolicyBinding:
    """Non-negated group bindings per application slug, enabled or not, and
    the names of the policies bound to each application."""

    by_app = {}
    policies_by_app = {}

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(target, **kw):
            if "policy__name" in kw:
                assert set(kw) == {"policy__name"}
                names = PolicyBinding.policies_by_app.get(target.slug, [])
                return QuerySet(n for n in names if n == kw["policy__name"])
            # Never filtered on `enabled`: the engine skips a disabled
            # binding, the policies read it.
            assert kw == {"negate": False, "group__isnull": False}, kw
            return QuerySet(PolicyBinding.by_app.get(target.slug, []))


class Role:
    """An approver role; records the object permissions it was given."""

    store = {}

    def __init__(self, pk):
        self.pk = pk
        self.granted = []

    def assign_perms(self, perm, obj=None):
        self.granted.append((perm, obj.username))

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(pk):
            return QuerySet([r for k, r in Role.store.items() if k == pk])


class Groups:
    """user.groups: direct membership."""

    def __init__(self, user):
        self.user = user

    def add(self, group):
        if group not in self.user.direct:
            self.user.direct.append(group)

    def filter(self, name=None, pk__in=None):
        return QuerySet(g for g in self.user.direct if (name is None or g.name == name) and (pk__in is None or g.pk in pk__in))


class User:
    def __init__(self, username="ann@example.com", type="internal", path="goauthentik.io/sources/google",
                 is_active=True, is_authenticated=True, attributes=None, groups=()):
        self.username = username
        self.type = type
        self.path = path
        self.is_active = is_active
        self.is_authenticated = is_authenticated
        self.attributes = dict({"goauthentik.io/user/sources": ["google"]} if attributes is None else attributes)
        self.direct = list(groups)
        self.groups = Groups(self)
        self.saved = []

    def all_groups(self):
        return Groups(self)

    def save(self, update_fields=None):
        self.saved.append(update_fields)


class HttpRequest:
    def __init__(self, path, user):
        self.path = path
        self.user = user
        self.session = {}


class App:
    def __init__(self, slug=SLUG):
        self.slug = slug


class Logger:
    def __init__(self):
        self.lines = []

    def info(self, msg, **kw):
        self.lines.append(("info", msg, kw))

    def warning(self, msg, **kw):
        self.lines.append(("warning", msg, kw))


def logout(http):
    http.user = User(username="AnonymousUser", is_authenticated=False)


def install_fakes():
    timezone = types.ModuleType("django.utils.timezone")
    timezone.now = lambda: NOW
    utils = types.ModuleType("django.utils")
    utils.timezone = timezone
    auth = types.ModuleType("django.contrib.auth")
    auth.logout = logout
    policies = types.ModuleType("authentik.policies.models")
    policies.PolicyBinding = PolicyBinding
    rbac = types.ModuleType("authentik.rbac.models")
    rbac.Role = Role
    for name in ("django", "django.contrib", "authentik", "authentik.policies", "authentik.rbac"):
        sys.modules.setdefault(name, types.ModuleType(name))
    sys.modules["django.utils"] = utils
    sys.modules["django.utils.timezone"] = timezone
    sys.modules["django.contrib.auth"] = auth
    sys.modules["authentik.policies.models"] = policies
    sys.modules["authentik.rbac.models"] = rbac


def compile_policy(code):
    source = "def policy(request, ak_logger):\n" + textwrap.indent(code, "    ")
    scope = {}
    exec(compile(source, "<policy>", "exec"), scope)  # noqa: S102 - the policy under test
    return scope["policy"]


FLOW_PATH = "/api/v3/flows/executor/cloud-app-authorization/"


class Plan:
    def __init__(self, context):
        self.context = context


class Request:
    """An application binding's request (default), or with flow=True a
    stage binding's request inside cloud-app-authorization: obj is the
    binding, the application is in the plan context."""

    def __init__(self, user, app=None, path=AUTHORIZE, flow=False):
        self.user = user
        app = app if app is not None else App()
        if flow:
            self.obj = object()
            plan = Plan({"application": app, "pending_user": user})
            self.context = {"flow_plan": plan}
            self.context.update(plan.context)
            path = FLOW_PATH if path == AUTHORIZE else path
        else:
            self.obj = app
            self.context = {}
        self.http_request = HttpRequest(path, user) if path is not None else None


install_fakes()
VOUCHED = compile_policy(expression("app-signup.tf", "cloud_app_vouched"))
MEMBER = compile_policy(expression("app-signup.tf", "cloud_app_member"))
JOINING = compile_policy(expression("app-signup.tf", "cloud_app_joining"))
CONFIRMED = compile_policy(expression("app-signup.tf", "cloud_app_join_confirmed"))
ANY_ACTIVE = compile_policy(expression("app-signup.tf", "cloud_app_any_active"))
ACTIVE_USERS = compile_policy(expression("cloud-apps.tf", "cloud_apps_active_users"))
VOUCHED_GROUP = local("cloud-apps.tf", "cloud_apps_vouched_group")
VERIFIED_PATH = local("cloud-apps.tf", "cloud_apps_verified_path")
APPROVER_ROLE = "7f0c0d1e-0000-4000-8000-000000000001"


def cloud_group(pk, kind, signup=None, **kw):
    attributes = {"managed_by": "cloud", "cloud": {"project_id": "p1", "app": "notes"}}
    if signup is not None:
        attributes["signup"] = signup
    return Group(pk, f"notes.viktorbarzin.me {kind} (a1b2c3)", attributes, **kw)


def app_groups(mode, public=False, **users_kw):
    """The App's three groups as the reconciler makes and binds them; a
    public App also has cloud-app-any-active bound."""
    signup = None
    if mode == "request":
        signup = {"app": SLUG, "mode": "request", "approver_role": APPROVER_ROLE,
                  "pending_url": "https://notes.viktorbarzin.me/pending"}
    elif mode == "open":
        signup = {"app": SLUG, "mode": "open"}
    users = cloud_group(1, "Users", signup, **users_kw)
    admins = cloud_group(2, "Admins")
    agents = cloud_group(3, "Agents")
    PolicyBinding.by_app = {SLUG: [Binding(users), Binding(admins), Binding(agents)]}
    PolicyBinding.policies_by_app = {
        SLUG: ["cloud-app-vouched", "cloud-app-member"] + (["cloud-app-any-active"] if public else [])
    }
    Role.store = {APPROVER_ROLE: Role(APPROVER_ROLE)}
    return users, admins, agents


def join(user, **kw):
    """cloud-app-member on the application, by default at the authorize
    request: the join path for a non-member."""
    log = Logger()
    return MEMBER(Request(user, **kw), log), log


def engine(user, **kw):
    """The application's bindings under mode "all": cloud-app-vouched (order
    0) and cloud-app-member (order 20) must both pass; the group bindings
    are disabled, so the engine skips them."""
    return VOUCHED(Request(user, **kw), Logger()) and MEMBER(Request(user, **kw), Logger())


def joining(user, **kw):
    """cloud-app-joining in the flow: which consent stage runs."""
    return JOINING(Request(user, flow=True, **kw), Logger())


def confirmed(user, **kw):
    """cloud-app-join-confirmed in the flow, after the consent stage."""
    log = Logger()
    return CONFIRMED(Request(user, flow=True, **kw), log), log


def unchanged(test, user):
    test.assertEqual(user.direct, [])
    test.assertEqual(user.saved, [])
    test.assertNotIn("signup_request", user.attributes)
    test.assertEqual(Role.store.get(APPROVER_ROLE, Role(APPROVER_ROLE)).granted, [])


class CloudAppJoinRequestMode(unittest.TestCase):
    def test_signup_request_approved_in_app(self):
        """signup.request-approved-in-app: an existing account in request mode gets a request recorded once it allows"""
        users, _, _ = app_groups("request")
        user = User()
        # The authorize request lets the person through to the consent
        # screen that is shown every time, and records nothing yet.
        ok, _ = join(user)
        self.assertTrue(ok)
        self.assertTrue(joining(user))
        unchanged(self, user)
        # After Allow:
        ok, _ = confirmed(user)
        self.assertTrue(ok)
        self.assertNotIn(users, user.direct)
        request = user.attributes["signup_request"]
        self.assertEqual(request["app"], SLUG)
        # Whichever fake clock the test run installed last (test_invite_guards
        # installs its own); the policy reads it at run time.
        self.assertEqual(request["requested_at"], sys.modules["django.utils.timezone"].now().isoformat())
        self.assertIn(["attributes"], user.saved)
        # The App's approver may now see this one account, so an Admin can
        # approve it inside the App.
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [("authentik_core.view_user", user.username)])

    def test_signup_request_approved_in_app_keeps_the_first_request_time(self):
        """signup.request-approved-in-app: signing in again keeps one request"""
        app_groups("request")
        user = User(attributes={"goauthentik.io/user/sources": ["google"],
                                "signup_request": {"app": SLUG, "requested_at": "2026-12-01T00:00:00+00:00"}})
        ok, _ = confirmed(user)
        self.assertTrue(ok)
        self.assertEqual(user.attributes["signup_request"]["requested_at"], "2026-12-01T00:00:00+00:00")

    def test_signup_request_approved_in_app_beside_another_apps_request(self):
        """signup.request-approved-in-app: an account that asked another app may still ask this one"""
        app_groups("request")
        other = {"app": "f1-stream", "requested_at": "2026-11-01T00:00:00+00:00"}
        user = User(attributes={"goauthentik.io/user/sources": ["google"], "signup_request": dict(other)})
        ok, _ = confirmed(user)
        self.assertTrue(ok)
        # The other app's record stays; app-kit keeps its own requests table.
        self.assertEqual(user.attributes["signup_request"], other)
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [("authentik_core.view_user", user.username)])

    def test_a_missing_approver_role_still_lets_the_person_reach_the_pending_page(self):
        app_groups("request")
        Role.store = {}
        user = User()
        ok, log = confirmed(user)
        self.assertTrue(ok)
        self.assertIn("warning", [line[0] for line in log.lines])


class CloudAppJoinOpenMode(unittest.TestCase):
    def test_signup_open_joins(self):
        """signup.open-joins: an existing account in open mode is added to the Users group once it allows"""
        users, admins, agents = app_groups("open")
        user = User()
        ok, _ = join(user)
        self.assertTrue(ok)
        self.assertTrue(joining(user))
        unchanged(self, user)
        ok, _ = confirmed(user)
        self.assertTrue(ok)
        self.assertEqual(user.direct, [users])
        self.assertNotIn("signup_request", user.attributes)
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [])

    def test_signup_open_joins_an_email_signup_account_too(self):
        """signup.open-joins: an account made by the email sign-up joins the same way"""
        users, _, _ = app_groups("open")
        user = User(path=VERIFIED_PATH, attributes={})
        self.assertTrue(join(user)[0])
        ok, _ = confirmed(user)
        self.assertTrue(ok)
        self.assertEqual(user.direct, [users])


class CloudAppJoinNeedsConsent(unittest.TestCase):
    """Review round 1: a link to an App's authorize URL, opened in a homelab
    user's signed-in browser, must not join them or expose their account."""

    def test_signup_open_joins_a_link_alone_changes_nothing(self):
        """signup.open-joins: the authorize request alone adds nobody"""
        for mode in ("open", "request"):
            with self.subTest(mode):
                app_groups(mode)
                user = User()
                ok, _ = join(user)
                self.assertTrue(ok)
                unchanged(self, user)

    def test_signup_request_approved_in_app_a_link_alone_grants_no_view_user(self):
        """signup.request-approved-in-app: the authorize request alone gives the approver nothing"""
        app_groups("request")
        for _ in range(3):
            user = User()
            join(user)
            self.assertEqual(Role.store[APPROVER_ROLE].granted, [])
            self.assertEqual(user.saved, [])

    def test_joining_and_asking_always_ask_for_consent(self):
        """The join consent stage runs exactly for those who join or ask."""
        for mode in ("open", "request"):
            with self.subTest(mode):
                users, _, _ = app_groups(mode)
                self.assertTrue(joining(User()))
                self.assertFalse(joining(User(groups=[users])))
        app_groups("invite")
        self.assertFalse(joining(User()))
        self.assertFalse(joining(User(), app=App("f1-stream")))

    def test_the_flow_binds_the_join_after_a_consent_shown_every_time(self):
        text = read("app-signup.tf")

        def block(kind, name):
            start = text.index(f'resource "{kind}" "{name}"')
            return text[start:text.index("\n}\n", start)]

        def attr(body, key):
            match = re.search(rf"^\s*{key}\s*=\s*(.+?)\s*$", body, re.M)
            return match.group(1) if match else None

        self.assertEqual(attr(block("authentik_flow", "cloud_app_authorization"), "slug"), '"cloud-app-authorization"')
        self.assertEqual(attr(block("authentik_stage_consent", "cloud_app_join"), "mode"), '"always_require"')
        stages = {}
        for name in ("cloud_app_consent", "cloud_app_join_consent", "cloud_app_join"):
            stage = block("authentik_flow_stage_binding", name)
            policy = block("authentik_policy_binding", name)
            self.assertEqual(attr(stage, "target"), "authentik_flow.cloud_app_authorization.uuid")
            # Judged when reached, uncached, after the stages before it.
            self.assertEqual(attr(stage, "evaluate_on_plan"), "false")
            self.assertEqual(attr(stage, "re_evaluate_policies"), "true")
            self.assertEqual(attr(policy, "target"), f"authentik_flow_stage_binding.{name}.id")
            self.assertEqual(attr(policy, "failure_result"), "true")
            stages[name] = (int(attr(stage, "order")), attr(stage, "stage"), attr(policy, "policy"), attr(policy, "negate"))
        consent, join_consent, join_step = (stages[n] for n in ("cloud_app_consent", "cloud_app_join_consent", "cloud_app_join"))
        self.assertEqual(join_consent[1], "authentik_stage_consent.cloud_app_join.id")
        self.assertEqual(join_consent[2], "authentik_policy_expression.cloud_app_joining.id")
        self.assertIsNone(join_consent[3])
        self.assertEqual(consent[2], "authentik_policy_expression.cloud_app_joining.id")
        self.assertEqual(consent[3], "true")
        # The join runs last, as a deny stage its policy takes out (negated),
        # so a failure keeps the deny.
        self.assertGreater(join_step[0], join_consent[0])
        self.assertGreater(join_step[0], consent[0])
        self.assertEqual(join_step[1], "authentik_stage_deny.cloud_app_join_failed.id")
        self.assertEqual(join_step[2], "authentik_policy_expression.cloud_app_join_confirmed.id")
        self.assertEqual(join_step[3], "true")
        # Only the confirmed policy writes.
        for name in ("cloud_app_vouched", "cloud_app_member", "cloud_app_joining"):
            body = block("authentik_policy_expression", name)
            for write in (".groups.add(", ".save(", "assign_perms("):
                self.assertNotIn(write, body, f"{name} writes on page load")


class CloudAppJoinRefuses(unittest.TestCase):
    def test_invite_mode_admits_nobody(self):
        """signup.invite-refuses-strangers: no attributes.signup, no way in"""
        app_groups("invite")
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        confirmed(user)
        unchanged(self, user)

    def test_a_member_is_admitted_and_joins_nothing(self):
        for mode in ("open", "request", "invite"):
            with self.subTest(mode):
                users, admins, _ = app_groups(mode)
                for group in (users, admins):
                    user = User(groups=[group])
                    ok, _ = join(user)
                    self.assertTrue(ok)
                    self.assertFalse(joining(user))
                    ok, _ = confirmed(user)
                    self.assertTrue(ok)
                    self.assertEqual(user.direct, [group])
                    self.assertEqual(user.saved, [])

    def test_only_authorize_requests(self):
        """The device code page, token requests and the app library let no one through."""
        app_groups("open")
        for path in ("/device/", "/application/o/token/", "/api/v3/core/applications/", None):
            with self.subTest(path):
                user = User()
                ok, _ = join(user, path=path)
                self.assertFalse(ok)
                unchanged(self, user)

    def test_only_cloud_apps(self):
        app_groups("open")
        PolicyBinding.by_app["f1-stream"] = PolicyBinding.by_app[SLUG]
        user = User()
        ok, _ = join(user, app=App("f1-stream"))
        self.assertFalse(ok)
        ok, _ = confirmed(user, app=App("f1-stream"))
        self.assertTrue(ok)
        unchanged(self, user)

    def test_accounts_that_are_not_people(self):
        cases = {
            "service account": User(type="service_account"),
            "internal service account": User(type="internal_service_account"),
            "inactive": User(is_active=False),
            "anonymous": User(is_authenticated=False),
            "a system account": User(username="akadmin-sync", path="users/system"),
        }
        for name, user in cases.items():
            with self.subTest(name):
                app_groups("open")
                ok, _ = join(user)
                self.assertFalse(ok)
                self.assertFalse(joining(user))
                confirmed(user)
                unchanged(self, user)

    def test_guest_is_signed_out_and_never_joins(self):
        app_groups("open")
        guest = User(username="guest", path="users/system")
        request = Request(guest)
        ok = MEMBER(request, Logger())
        # True only once the browser is signed out, so the authorize view asks
        # for a real sign-in; guest itself joins nothing.
        self.assertTrue(ok)
        self.assertFalse(request.http_request.user.is_authenticated)
        confirmed(guest)
        unchanged(self, guest)

    def test_unsafe_users_groups(self):
        cases = {
            "a role on Users": {"roles": ["role"]},
            "a parent on Users": {"parents": ["Home Server Admins"]},
            "a superuser Users group": {"is_superuser": True},
        }
        for name, kw in cases.items():
            with self.subTest(name):
                app_groups("open", **kw)
                user = User()
                ok, _ = join(user)
                self.assertFalse(ok)
                confirmed(user)
                unchanged(self, user)

    def test_a_users_group_not_managed_by_cloud(self):
        users, _, _ = app_groups("open")
        users.attributes["managed_by"] = "infra/modules/authentik/app_signup"
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        confirmed(user)
        unchanged(self, user)

    def test_a_signup_that_names_another_app(self):
        users, _, _ = app_groups("open")
        users.attributes["signup"]["app"] = "cloud-app-other-ffffff"
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        confirmed(user)
        unchanged(self, user)

    def test_two_users_groups_are_ambiguous(self):
        users, admins, _ = app_groups("open")
        admins.attributes["signup"] = dict(users.attributes["signup"])
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        confirmed(user)
        unchanged(self, user)

    def test_an_unknown_mode(self):
        users, _, _ = app_groups("open")
        users.attributes["signup"]["mode"] = "anyone"
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        confirmed(user)
        unchanged(self, user)

    def test_a_flow_without_an_application_changes_nothing(self):
        app_groups("open")
        user = User()
        request = Request(user, flow=True)
        request.context = {}
        self.assertTrue(CONFIRMED(request, Logger()))
        unchanged(self, user)


class CloudAppJoinAdmitsOnlyWhomPublicAppsAdmit(unittest.TestCase):
    """Review round 3: joining must not admit an account cloud-app-any-active
    and cloud-apps-active-users refuse."""

    def refused(self):
        return {
            "proxy_only": User(attributes={"goauthentik.io/user/sources": ["google"], "proxy_only": True}),
            "proxy_only on the email sign-up path": User(path=VERIFIED_PATH, attributes={"proxy_only": True}),
            "unvouched": User(path="users", attributes={}),
        }

    def test_signup_open_joins_refuses_proxy_only_and_unvouched_accounts(self):
        """signup.open-joins: a proxy-only or unvouched account opening the authorize URL joins nothing"""
        for name, user in self.refused().items():
            with self.subTest(name):
                app_groups("open")
                ok, _ = join(user)
                self.assertFalse(ok)
                self.assertFalse(joining(user))
                ok, _ = confirmed(user)
                self.assertTrue(ok)
                unchanged(self, user)

    def test_signup_request_approved_in_app_refuses_proxy_only_and_unvouched_accounts(self):
        """signup.request-approved-in-app: a proxy-only or unvouched account records no request"""
        for name, user in self.refused().items():
            with self.subTest(name):
                app_groups("request")
                ok, _ = join(user)
                self.assertFalse(ok)
                confirmed(user)
                unchanged(self, user)

    def test_signup_open_joins_vouched_accounts(self):
        """signup.open-joins: every account a public App admits may join an open App"""
        cases = {
            "vouched by an Operator": lambda: User(path="users", attributes={}, groups=[Group(9, VOUCHED_GROUP)]),
            "vouched by attribute": lambda: User(path="users", attributes={"cloud_apps_email_vouched": True}),
        }
        for name, make in cases.items():
            with self.subTest(name):
                users, _, _ = app_groups("open")
                user = make()
                self.assertTrue(join(user)[0])
                confirmed(user)
                self.assertIn(users, user.direct)

    def test_joiners_are_a_subset_of_whom_public_apps_admit(self):
        for name, user in CloudAppAnyActive().people().items():
            with self.subTest(name):
                app_groups("open")
                if join(user)[0] and name != "guest":
                    self.assertTrue(any_active(user))


class CloudAppPublicJoinsNobody(unittest.TestCase):
    """Review round 3: signin.public-any-account says signing in to a public
    App makes nobody a Member, whatever signUp the Users group carries."""

    def test_signin_public_any_account_makes_nobody_a_member(self):
        """signin.public-any-account: signing in to a public App with signUp open or request joins and records nothing"""
        for mode in ("open", "request"):
            with self.subTest(mode):
                app_groups(mode, public=True)
                user = User()
                self.assertTrue(any_active(user))
                self.assertFalse(joining(user))
                ok, _ = confirmed(user)
                self.assertTrue(ok)
                unchanged(self, user)

    def test_the_same_app_private_still_joins(self):
        users, _, _ = app_groups("open", public=False)
        user = User()
        confirmed(user)
        self.assertEqual(user.direct, [users])


class Provider:
    """An OAuth2 provider; Cloud makes one per App with client_id = slug."""

    def __init__(self, client_id):
        self.client_id = client_id


class SignupApplication:
    """authentik's Application as the shared sign-up lookup reads it."""

    store = []

    def __init__(self, slug):
        self.slug = slug
        self.provider = Provider(slug)

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(provider=None, slug=None):
            return QuerySet(a for a in SignupApplication.store
                            if (provider is None or a.provider is provider) and (slug is None or a.slug == slug))


class SignupProvider:
    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(client_id):
            return QuerySet(a.provider for a in SignupApplication.store if a.provider.client_id == client_id)


class SignupGroup:
    """Group.objects for the shared sign-up lookup: groups by attributes.signup.app."""

    store = []

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(attributes__signup__app):
            return QuerySet(g for g in SignupGroup.store
                            if ((g.attributes or {}).get("signup") or {}).get("app") == attributes__signup__app)


APP_SIGNUP_PATH = compile_policy(expression("app-signup.tf", "app_signup_path"))
APP_SIGNUP_FINISH = compile_policy(expression("app-signup.tf", "app_signup_finish"))


class NewAccountsOnCloudApps(unittest.TestCase):
    """Review round 5: a NEW account made through a Cloud App's authorize URL
    (app-signup-path and app-signup-finish, the shared sign-up flow) follows
    the rule cloud_app_joiner applies to existing accounts: a public App,
    whatever its signUp, makes nobody a Member."""

    MODULES = ("authentik.core.models", "authentik.providers.oauth2.models")

    def setUp(self):
        # Other test files install their own authentik.core.models; put
        # theirs back afterwards, since the policies import at run time.
        self.saved = {name: sys.modules.get(name) for name in self.MODULES}
        for name in ("authentik.core", "authentik.providers", "authentik.providers.oauth2"):
            sys.modules.setdefault(name, types.ModuleType(name))
        core = types.ModuleType("authentik.core.models")
        core.Application = SignupApplication
        core.Group = SignupGroup
        oauth2 = types.ModuleType("authentik.providers.oauth2.models")
        oauth2.OAuth2Provider = SignupProvider
        sys.modules["authentik.core.models"] = core
        sys.modules["authentik.providers.oauth2.models"] = oauth2

    def tearDown(self):
        for name, module in self.saved.items():
            if module is None:
                sys.modules.pop(name, None)
            else:
                sys.modules[name] = module

    def cloud_app(self, mode, public):
        users, admins, agents = app_groups(mode, public=public)
        SignupApplication.store = [SignupApplication(SLUG)]
        SignupGroup.store = [users, admins, agents]
        return users

    def sign_up(self, slug=SLUG):
        pd = {"email": "new@example.com"}
        context = {
            "source": object(),
            "redirect": f"{AUTHORIZE}?client_id={slug}&state=tv-1",
            "prompt_data": pd,
        }
        return APP_SIGNUP_PATH(types.SimpleNamespace(context=context), Logger()), pd

    def finish(self, user):
        plan = Plan({})
        user.pk = 5
        APP_SIGNUP_FINISH(types.SimpleNamespace(context={"pending_user": user, "flow_plan": plan}), Logger())
        return plan

    def test_signin_public_any_account_a_new_account_on_a_public_app_joins_nothing(self):
        """signin.public-any-account: a new account made from a public App's sign-in, signUp open or request, is no Member and records no request"""
        for mode in ("open", "request"):
            with self.subTest(mode):
                self.cloud_app(mode, public=True)
                ok, pd = self.sign_up()
                self.assertFalse(ok)
                self.assertNotIn("attributes.invite_group", pd)
                self.assertFalse(any(k.startswith("attributes.signup_request") for k in pd))

    def test_signup_open_joins_a_new_account_on_a_private_app(self):
        """signup.open-joins: a new account made from a private open App's sign-in joins its Users group"""
        users = self.cloud_app("open", public=False)
        ok, pd = self.sign_up()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], users.name)

    def test_signin_public_any_account_finish_grants_nothing_on_a_public_app(self):
        """signin.public-any-account: a request recorded before an App went public gives its approver nothing"""
        self.cloud_app("request", public=True)
        plan = self.finish(User(attributes={"signup_request": {"app": SLUG}}))
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [])
        self.assertNotIn("redirect", plan.context)

    def test_the_same_request_on_a_private_app_reaches_the_approver(self):
        self.cloud_app("request", public=False)
        plan = self.finish(User(attributes={"signup_request": {"app": SLUG}}))
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [("authentik_core.view_user", "ann@example.com")])
        self.assertEqual(plan.context["redirect"], "https://notes.viktorbarzin.me/pending")

    def test_a_cloud_slug_with_no_application_takes_no_signups(self):
        self.cloud_app("request", public=False)
        SignupApplication.store = []
        plan = self.finish(User(attributes={"signup_request": {"app": SLUG}}))
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [])
        self.assertNotIn("redirect", plan.context)

    def test_apps_outside_cloud_keep_their_signups(self):
        group = Group(20, "F1 Users", {"signup": {"app": "f1-stream", "mode": "open"}})
        SignupApplication.store = [SignupApplication("f1-stream")]
        SignupGroup.store = [group]
        PolicyBinding.policies_by_app = {}
        ok, pd = self.sign_up("f1-stream")
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], "F1 Users")


def any_active(user, app=None):
    return ANY_ACTIVE(Request(user, app=app, path=None), Logger())


class CloudAppAnyActive(unittest.TestCase):
    """signin.public-any-account: what a public App admits."""

    def people(self):
        vouched_group = Group(9, VOUCHED_GROUP)
        return {
            "social sign-up": User(),
            "email sign-up": User(path=VERIFIED_PATH, attributes={}),
            "vouched by an Operator": User(attributes={}, groups=[vouched_group]),
            "vouched by attribute": User(attributes={"cloud_apps_email_vouched": True}),
            "unvouched": User(attributes={}),
            "proxy_only": User(attributes={"goauthentik.io/user/sources": ["google"], "proxy_only": True}),
            "guest": User(username="guest", path="users/system", attributes={}),
            "service account": User(type="service_account"),
            "internal service account": User(type="internal_service_account"),
            "inactive": User(is_active=False),
            "anonymous": User(is_authenticated=False),
        }

    def test_admits_exactly_whom_cloud_apps_admits(self):
        # A public App on its own client admits nobody that today's public
        # Apps on cloud-apps refuse, and refuses nobody they admit.
        for name, user in self.people().items():
            with self.subTest(name):
                self.assertEqual(any_active(user), ACTIVE_USERS(Request(user, path=None), Logger()))

    def test_admits_vouched_people(self):
        people = self.people()
        for name in ("social sign-up", "email sign-up", "vouched by an Operator", "vouched by attribute"):
            with self.subTest(name):
                self.assertTrue(any_active(people[name]))
        for name in ("unvouched", "proxy_only", "guest", "service account", "inactive", "anonymous"):
            with self.subTest(name):
                self.assertFalse(any_active(people[name]))

    def test_only_on_cloud_apps(self):
        self.assertFalse(any_active(User(), app=App("f1-stream")))
        self.assertFalse(any_active(User(), app=App("")))


class GuardException(unittest.TestCase):
    """app-access-guard.tf accepts a cloud-app- application under mode "all"
    with both gate policies bound by name, and no Cloud policy under "any"."""

    def test_the_guard_names_both_policies_the_mode_and_the_prefix(self):
        text = read("app-access-guard.tf")
        self.assertIn("local.cloud_app_gate_policies", text)
        self.assertIn("startswith(app.slug, local.cloud_app_slug_prefix)", text)
        self.assertIn('app.policy_engine_mode == "all"', text)
        self.assertNotIn("cloud_app_shared_policies", text)
        signup = read("app-signup.tf")
        names = re.search(r"cloud_app_gate_policies\s*=\s*\[(.*?)\]", signup, re.S)
        self.assertIsNotNone(names)
        self.assertEqual(re.findall(r'"([^"]+)"', names.group(1)), ["cloud-app-vouched", "cloud-app-member"])
        for name in ("cloud-app-vouched", "cloud-app-member", "cloud-app-any-active"):
            self.assertRegex(signup, rf'name\s*=\s*"{name}"')
        self.assertNotRegex(signup, r'name\s*=\s*"cloud-app-join"')

    def test_the_gate_policies_are_never_replaced(self):
        # Authentik deletes a policy's bindings with it; an App left with
        # one of the two is open to what the other admits.
        text = read("app-signup.tf")
        for name in ("cloud_app_vouched", "cloud_app_member"):
            start = text.index(f'resource "authentik_policy_expression" "{name}"')
            body = text[start:text.index("\n}\n", start)]
            self.assertRegex(body, r"prevent_destroy\s*=\s*true")


AGENTS_SLUG_HEX = "a1b2c3"


def family_group():
    """A homelab group the App's `groups` field admits."""
    return Group(4, "family")


def admitted(mode="invite", public=False):
    """The App's groups plus `family`, bound (disabled) as Cloud binds an
    admitted group."""
    users, admins, agents = app_groups(mode, public=public)
    family = family_group()
    PolicyBinding.by_app[SLUG].append(Binding(family))
    return users, admins, agents, family


def agent_account(app="notes", project="p1", type="service_account", groups=()):
    return User(
        username=f"svc-{SLUG}-ci",
        type=type,
        path="goauthentik.io/service-accounts",
        attributes={"managed_by": "cloud", "cloud": {"project_id": project, "app": app, "agent": "ci"}},
        groups=groups,
    )


PATHS = {
    "authorize": AUTHORIZE,
    "device": "/device/",
    "client_credentials": "/application/o/token/",
}


class EdgeGateByGroupsNeedsTheVouch(unittest.TestCase):
    """edge.gate-by-groups (Viktor, 2026-12-27): a person reaches an App only
    when the vouched-email rule admits them AND they are a Member, in an
    admitted group, or pass join or public; the App's own agent service
    accounts are exempt from the vouch."""

    def unvouched(self, groups):
        return User(path="users", attributes={}, groups=groups)

    def test_edge_gate_by_groups_refuses_an_unvouched_member_of_an_admitted_group(self):
        """edge.gate-by-groups: an unvouched member of an admitted group is refused at authorize, /device and the token endpoint"""
        for mode in ("invite", "open", "request"):
            _, _, _, family = admitted(mode)
            for where, path in PATHS.items():
                with self.subTest(mode=mode, where=where):
                    user = self.unvouched([family])
                    self.assertFalse(engine(user, path=path))
                    unchanged(self, User())

    def test_edge_gate_by_groups_refuses_an_unvouched_member(self):
        """edge.gate-by-groups: an unvouched account `cloud members add` put in Users is refused"""
        users, _, _, _ = admitted("invite")
        for where, path in PATHS.items():
            with self.subTest(where):
                self.assertFalse(engine(self.unvouched([users]), path=path))

    def test_edge_gate_by_groups_refuses_a_proxy_only_member(self):
        """edge.gate-by-groups: a proxy_only account in an admitted group or Users is refused"""
        users, _, _, family = admitted("invite")
        for group in (users, family):
            for where, path in PATHS.items():
                with self.subTest(group=group.name, where=where):
                    user = User(attributes={"goauthentik.io/user/sources": ["google"], "proxy_only": True}, groups=[group])
                    self.assertFalse(engine(user, path=path))

    def test_edge_gate_by_groups_admits_a_vouched_member_of_an_admitted_group(self):
        """edge.gate-by-groups: a vouched member of an admitted group, Users or Admins gets in everywhere"""
        users, admins, _, family = admitted("invite")
        for group in (users, admins, family):
            for where, path in PATHS.items():
                with self.subTest(group=group.name, where=where):
                    self.assertTrue(engine(User(groups=[group]), path=path))

    def test_edge_gate_by_groups_refuses_a_vouched_stranger(self):
        """edge.gate-by-groups: a vouched account in none of the App's groups is refused in invite mode"""
        admitted("invite")
        for where, path in PATHS.items():
            with self.subTest(where):
                self.assertFalse(engine(User(), path=path))

    def test_edge_gate_by_groups_admits_the_apps_agent_service_account(self):
        """edge.gate-by-groups: the App's agent service account in its Agents group is admitted without a vouch"""
        _, _, agents, _ = admitted("invite")
        self.assertTrue(agents.name.endswith(f" Agents ({AGENTS_SLUG_HEX})"))
        for where, path in PATHS.items():
            with self.subTest(where):
                self.assertTrue(engine(agent_account(groups=[agents]), path=path))

    def test_edge_gate_by_groups_admits_the_agent_on_a_public_app(self):
        """edge.gate-by-groups: a public App admits its own agent service account too"""
        _, _, agents, _ = admitted("invite", public=True)
        self.assertTrue(engine(agent_account(groups=[agents]), path=PATHS["client_credentials"]))

    def test_edge_gate_by_groups_vouches_a_person_in_agents(self):
        """edge.gate-by-groups: a person in the Agents group is vouch-checked like anyone else"""
        _, _, agents, _ = admitted("invite")
        for where, path in PATHS.items():
            with self.subTest(where):
                self.assertFalse(engine(self.unvouched([agents]), path=path))
                self.assertTrue(engine(User(groups=[agents]), path=path))

    def test_edge_gate_by_groups_exempts_only_cloud_s_own_agent_of_this_app(self):
        """edge.gate-by-groups: no other service account passes the vouch"""
        users, admins, agents, family = admitted("invite")
        other_agents = Group(30, "blog.viktorbarzin.me Agents (d4e5f6)",
                             {"managed_by": "cloud", "cloud": {"project_id": "p1", "app": "blog"}})
        PolicyBinding.by_app[SLUG].append(Binding(other_agents))
        cases = {
            "internal service account": agent_account(type="internal_service_account", groups=[agents]),
            "not marked Cloud's": User(type="service_account", path="goauthentik.io/service-accounts",
                                       attributes={}, groups=[agents]),
            "another App's agent": agent_account(app="blog", groups=[agents]),
            "another Project's agent": agent_account(project="p2", groups=[agents]),
            "in Users, not Agents": agent_account(groups=[users]),
            "in Admins": agent_account(groups=[admins]),
            "in an admitted group": agent_account(groups=[family]),
            "in a bound Agents group of another App": agent_account(app="blog", groups=[other_agents]),
            "in no group": agent_account(),
            "inactive": User(type="service_account", is_active=False,
                             attributes={"managed_by": "cloud", "cloud": {"project_id": "p1", "app": "notes"}},
                             groups=[agents]),
        }
        for name, user in cases.items():
            with self.subTest(name):
                self.assertFalse(engine(user, path=PATHS["client_credentials"]))

    def test_edge_gate_by_groups_an_agents_group_not_managed_by_cloud_exempts_nobody(self):
        _, _, agents, _ = admitted("invite")
        agents.attributes["managed_by"] = "someone"
        self.assertFalse(engine(agent_account(groups=[agents]), path=PATHS["client_credentials"]))

    def test_edge_gate_by_groups_an_unbound_agents_group_exempts_nobody(self):
        _, _, agents, _ = admitted("invite")
        PolicyBinding.by_app[SLUG] = [b for b in PolicyBinding.by_app[SLUG] if b.group is not agents]
        self.assertFalse(engine(agent_account(groups=[agents]), path=PATHS["client_credentials"]))

    def test_signin_public_any_account_needs_the_vouch(self):
        """signin.public-any-account: a public App admits a vouched stranger and refuses an unvouched one"""
        admitted("invite", public=True)
        for where, path in PATHS.items():
            with self.subTest(where):
                self.assertTrue(engine(User(), path=path))
                self.assertFalse(engine(self.unvouched([]), path=path))

    def test_signup_open_joins_only_at_authorize_and_only_vouched(self):
        """signup.open-joins: the join path admits a vouched stranger at authorize only"""
        admitted("open")
        self.assertTrue(engine(User(), path=AUTHORIZE))
        self.assertFalse(engine(User(), path="/device/"))
        self.assertFalse(engine(User(), path="/application/o/token/"))
        self.assertFalse(engine(self.unvouched([]), path=AUTHORIZE))

    def test_guest_is_signed_out_at_authorize_by_both_policies(self):
        """guest on an App's authorize request is signed out, so the authorize view asks for a sign-in"""
        for public in (False, True):
            with self.subTest(public=public):
                admitted("invite", public=public)
                guest = User(username="guest", path="users/system")
                vouched = Request(guest)
                self.assertTrue(VOUCHED(vouched, Logger()))
                self.assertFalse(vouched.http_request.user.is_authenticated)
                member = Request(guest)
                self.assertTrue(MEMBER(member, Logger()))
                self.assertFalse(member.http_request.user.is_authenticated)
                self.assertFalse(engine(guest, path="/device/"))
                self.assertFalse(engine(guest, path="/application/o/token/"))

    def test_disabled_group_bindings_still_count_as_the_apps_groups(self):
        """A Member of a disabled gate binding is a Member, never a joiner."""
        users, _, _, _ = admitted("open")
        self.assertFalse(PolicyBinding.by_app[SLUG][0].enabled)
        user = User(groups=[users])
        self.assertTrue(engine(user, path="/device/"))
        self.assertFalse(joining(user))


if __name__ == "__main__":
    unittest.main()
