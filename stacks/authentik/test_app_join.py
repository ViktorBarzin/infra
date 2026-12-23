"""The shared policies of Cloud Apps' sign-in, run against fake Authentik objects.

cloud-app-join and cloud-app-any-active (app-signup.tf; Cloud spec
002-app-sign-in, infra item 3) are Authentik expression policies the
reconciler binds to each Cloud App's application. These tests take each
expression body out of the .tf file, fill in its Terraform interpolations,
and run it the way Authentik does: as the body of a function of `request`,
with `request.obj` the application the binding belongs to.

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


def expression(tf_file, resource):
    """The heredoc body of `resource "authentik_policy_expression" "<resource>"`."""
    text = read(tf_file)
    start = text.index(f'resource "authentik_policy_expression" "{resource}"')
    body = re.search(r"<<-EOT\n(.*?)\n\s*EOT", text[start:], re.S)
    if not body:
        raise AssertionError(f"no heredoc in {resource}")
    code = textwrap.dedent(body.group(1))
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
    def __init__(self, group):
        self.group = group
        self.group_id = group.pk


class PolicyBinding:
    """Enabled, non-negated group bindings per application slug."""

    by_app = {}

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(target, enabled, negate, group__isnull):
            assert enabled is True and negate is False and group__isnull is False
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


class Request:
    def __init__(self, user, app=None, path=AUTHORIZE):
        self.user = user
        self.obj = app if app is not None else App()
        self.http_request = HttpRequest(path, user) if path is not None else None
        self.context = {}


install_fakes()
JOIN = compile_policy(expression("app-signup.tf", "cloud_app_join"))
ANY_ACTIVE = compile_policy(expression("app-signup.tf", "cloud_app_any_active"))
ACTIVE_USERS = compile_policy(expression("cloud-apps.tf", "cloud_apps_active_users"))
VOUCHED = local("cloud-apps.tf", "cloud_apps_vouched_group")
VERIFIED_PATH = local("cloud-apps.tf", "cloud_apps_verified_path")
APPROVER_ROLE = "7f0c0d1e-0000-4000-8000-000000000001"


def cloud_group(pk, kind, signup=None, **kw):
    attributes = {"managed_by": "cloud", "cloud": {"project_id": "p1", "app": "notes"}}
    if signup is not None:
        attributes["signup"] = signup
    return Group(pk, f"notes.viktorbarzin.me {kind} (a1b2c3)", attributes, **kw)


def app_groups(mode, **users_kw):
    """The App's three groups as the reconciler makes and binds them."""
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
    Role.store = {APPROVER_ROLE: Role(APPROVER_ROLE)}
    return users, admins, agents


def join(user, **kw):
    log = Logger()
    return JOIN(Request(user, **kw), log), log


class CloudAppJoinRequestMode(unittest.TestCase):
    def test_signup_request_approved_in_app(self):
        """signup.request-approved-in-app: an existing account in request mode gets a request recorded"""
        users, _, _ = app_groups("request")
        user = User()
        ok, _ = join(user)
        # Through to the App, which shows its pending page to a non-member.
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
        ok, _ = join(user)
        self.assertTrue(ok)
        self.assertEqual(user.attributes["signup_request"]["requested_at"], "2026-12-01T00:00:00+00:00")

    def test_signup_request_approved_in_app_beside_another_apps_request(self):
        """signup.request-approved-in-app: an account that asked another app may still ask this one"""
        app_groups("request")
        other = {"app": "f1-stream", "requested_at": "2026-11-01T00:00:00+00:00"}
        user = User(attributes={"goauthentik.io/user/sources": ["google"], "signup_request": dict(other)})
        ok, _ = join(user)
        self.assertTrue(ok)
        # The other app's record stays; app-kit keeps its own requests table.
        self.assertEqual(user.attributes["signup_request"], other)
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [("authentik_core.view_user", user.username)])

    def test_a_missing_approver_role_still_lets_the_person_reach_the_pending_page(self):
        app_groups("request")
        Role.store = {}
        user = User()
        ok, log = join(user)
        self.assertTrue(ok)
        self.assertIn("warning", [line[0] for line in log.lines])


class CloudAppJoinOpenMode(unittest.TestCase):
    def test_signup_open_joins(self):
        """signup.open-joins: an existing account in open mode is added to the Users group"""
        users, admins, agents = app_groups("open")
        user = User()
        ok, _ = join(user)
        self.assertTrue(ok)
        self.assertEqual(user.direct, [users])
        self.assertNotIn("signup_request", user.attributes)
        self.assertEqual(Role.store[APPROVER_ROLE].granted, [])

    def test_signup_open_joins_an_email_signup_account_too(self):
        """signup.open-joins: an account made by the email sign-up joins the same way"""
        users, _, _ = app_groups("open")
        user = User(path=VERIFIED_PATH, attributes={})
        ok, _ = join(user)
        self.assertTrue(ok)
        self.assertEqual(user.direct, [users])


class CloudAppJoinRefuses(unittest.TestCase):
    def test_invite_mode_admits_nobody(self):
        """signup.invite-refuses-strangers: no attributes.signup, no way in"""
        app_groups("invite")
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        self.assertEqual(user.direct, [])
        self.assertEqual(user.saved, [])

    def test_a_member_is_left_to_the_group_bindings(self):
        for mode in ("open", "request"):
            with self.subTest(mode):
                users, admins, _ = app_groups(mode)
                for group in (users, admins):
                    user = User(groups=[group])
                    ok, _ = join(user)
                    self.assertFalse(ok)
                    self.assertEqual(user.saved, [])

    def test_only_authorize_requests(self):
        """The device code page, token requests and the app library change nothing."""
        app_groups("open")
        for path in ("/device/", "/application/o/token/", "/api/v3/core/applications/", None):
            with self.subTest(path):
                user = User()
                ok, _ = join(user, path=path)
                self.assertFalse(ok)
                self.assertEqual(user.direct, [])

    def test_only_cloud_apps(self):
        app_groups("open")
        PolicyBinding.by_app["f1-stream"] = PolicyBinding.by_app[SLUG]
        user = User()
        ok, _ = join(user, app=App("f1-stream"))
        self.assertFalse(ok)
        self.assertEqual(user.direct, [])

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
                self.assertEqual(user.direct, [])

    def test_guest_is_signed_out_and_never_joins(self):
        app_groups("open")
        guest = User(username="guest", path="users/system")
        request = Request(guest)
        ok = JOIN(request, Logger())
        # True only once the browser is signed out, so the authorize view asks
        # for a real sign-in; guest itself joins nothing.
        self.assertTrue(ok)
        self.assertFalse(request.http_request.user.is_authenticated)
        self.assertEqual(guest.direct, [])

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
                self.assertEqual(user.direct, [])

    def test_a_users_group_not_managed_by_cloud(self):
        users, _, _ = app_groups("open")
        users.attributes["managed_by"] = "infra/modules/authentik/app_signup"
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)

    def test_a_signup_that_names_another_app(self):
        users, _, _ = app_groups("open")
        users.attributes["signup"]["app"] = "cloud-app-other-ffffff"
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        self.assertEqual(user.direct, [])

    def test_two_users_groups_are_ambiguous(self):
        users, admins, _ = app_groups("open")
        admins.attributes["signup"] = dict(users.attributes["signup"])
        user = User()
        ok, _ = join(user)
        self.assertFalse(ok)
        self.assertEqual(user.direct, [])

    def test_an_unknown_mode(self):
        users, _, _ = app_groups("open")
        users.attributes["signup"]["mode"] = "anyone"
        ok, _ = join(User())
        self.assertFalse(ok)


def any_active(user, app=None):
    return ANY_ACTIVE(Request(user, app=app, path=None), Logger())


class CloudAppAnyActive(unittest.TestCase):
    """signin.public-any-account: what a public App admits."""

    def people(self):
        vouched_group = Group(9, VOUCHED)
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
    """app-access-guard.tf accepts the two policies by name on cloud-app- slugs only."""

    def test_the_guard_names_both_policies_and_the_prefix(self):
        text = read("app-access-guard.tf")
        self.assertTrue("local.cloud_app_shared_policies" in text, "the guard names the shared policies")
        self.assertTrue("startswith(app.slug, local.cloud_app_slug_prefix)" in text, "only on cloud-app- slugs")
        signup = read("app-signup.tf")
        self.assertRegex(signup, r'name\s*=\s*"cloud-app-join"')
        self.assertRegex(signup, r'name\s*=\s*"cloud-app-any-active"')


if __name__ == "__main__":
    unittest.main()
