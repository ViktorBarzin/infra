"""The guest-invite guards, run against fake Authentik objects.

validate-invite-code and assign-invite-group (invite-flow.tf) and
invitation-made-by-cloud-inviter (cloud-inviter.tf) are Authentik expression
policies. These tests take each
expression body out of the .tf file, fill in its Terraform interpolations,
and run it the way Authentik does: as the body of a function of `request`.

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
NOW = datetime.datetime(2026, 11, 14, 12, 0, tzinfo=datetime.timezone.utc)
INVITER_PK = 42
ADMIN_PK = 7


def read(name):
    with open(os.path.join(HERE, name), encoding="utf-8") as f:
        return f.read()


def local(name):
    """A plain local from cloud-inviter.tf: a quoted string or a number."""
    match = re.search(rf"^\s*{name}\s*=\s*(\"[^\"]*\"|\d+)", read("cloud-inviter.tf"), re.M)
    if not match:
        raise AssertionError(f"local {name} not found")
    return match.group(1).strip('"')


def expression(tf_file, resource):
    """The heredoc body of `resource "authentik_policy_expression" "<resource>"`."""
    text = read(tf_file)
    start = text.index(f'resource "authentik_policy_expression" "{resource}"')
    body = re.search(r"<<-EOT\n(.*?)\n\s*EOT", text[start:], re.S)
    if not body:
        raise AssertionError(f"no heredoc in {resource}")
    code = textwrap.dedent(body.group(1))
    values = {
        "authentik_user.cloud_inviter.id": str(INVITER_PK),
        "local.cloud_guest_group_name": local("cloud_guest_group_name"),
        "local.cloud_invite_max_days": local("cloud_invite_max_days"),
    }
    for key, value in values.items():
        code = code.replace("${" + key + "}", value)
    if "${" in code:
        raise AssertionError(f"unfilled interpolation in {resource}: {code}")
    return code


class QuerySet(list):
    def first(self):
        return self[0] if self else None


class Invitation:
    """The fields of authentik's Invitation the policies read."""

    store = []
    made = 0

    def __init__(self, fixed_data, created_by_id=ADMIN_PK, single_use=True,
                 expires=None, expiring=True):
        Invitation.made += 1
        self.pk = f"00000000-0000-4000-8000-{Invitation.made:012d}"
        self.fixed_data = fixed_data
        self.created_by_id = created_by_id
        self.single_use = single_use
        self.expires = expires
        self.expiring = expiring

    def delete(self):
        Invitation.store.remove(self)

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(fixed_data__code=None, pk=None):
            if pk is not None:
                return QuerySet(i for i in Invitation.store if i.pk == pk)
            return QuerySet(i for i in Invitation.store if (i.fixed_data or {}).get("code") == fixed_data__code)


class Related(list):
    """A related manager: roles or parents of a group."""

    def exists(self):
        return len(self) > 0


class Group:
    """authentik's Group as the policies read it. Group.store holds the groups
    that exist; a name not in it is looked up as a plain group, so the older
    tests need not list every group they name."""

    store = {}

    def __init__(self, name, attributes=None, is_superuser=False, roles=(), parents=()):
        self.name = name
        self.attributes = attributes or {}
        self.is_superuser = is_superuser
        self.roles = Related(roles)
        self.parents = Related(parents)

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(name):
            if Group.store:
                return QuerySet([g for g in Group.store.values() if g.name == name])
            return QuerySet([Group(name)])


def groups(*items):
    Group.store = {g.name: g for g in items}


def app_users(name="notes.viktorbarzin.me Users (a1b2c3)", **overrides):
    fields = {"attributes": {"managed_by": "cloud", "cloud": {"project_id": "p1", "app": "notes"}}}
    fields.update(overrides)
    return Group(name, **fields)


class User:
    """The pending user the write stage saved, as assign-invite-group sees it."""

    def __init__(self, attributes):
        self.pk = 1
        self.username = "guest-r7km4q"
        self.email = "guest@example.com"
        self.attributes = attributes
        self.groups = []
        self.saved = False
        user = self

        class Groups:
            @staticmethod
            def add(group):
                user.groups.append(group.name)

        self.ak_groups = Groups

    def save(self):
        self.saved = True


def install_fakes():
    timezone = types.ModuleType("django.utils.timezone")
    timezone.now = lambda: NOW
    utils = types.ModuleType("django.utils")
    utils.timezone = timezone
    models = types.ModuleType("authentik.stages.invitation.models")
    models.Invitation = Invitation
    core = types.ModuleType("authentik.core.models")
    core.Group = Group
    for name in ("django", "authentik", "authentik.stages", "authentik.stages.invitation",
                 "authentik.core"):
        sys.modules.setdefault(name, types.ModuleType(name))
    sys.modules["django.utils"] = utils
    sys.modules["django.utils.timezone"] = timezone
    sys.modules["authentik.stages.invitation.models"] = models
    sys.modules["authentik.core.models"] = core


def compile_policy(code):
    source = "def policy(request, ak_logger=None):\n" + textwrap.indent(code, "    ")
    scope = {}
    exec(compile(source, "<policy>", "exec"), scope)  # noqa: S102 - the policy under test
    return scope["policy"]


class Request:
    def __init__(self, context):
        self.context = context


install_fakes()
VALIDATE = compile_policy(expression("invite-flow.tf", "validate_invite_code"))
ASSIGN = compile_policy(expression("invite-flow.tf", "assign_invite_group"))
REFUSE = compile_policy(expression("cloud-inviter.tf", "cloud_inviter_invitation"))
GUESTS = local("cloud_guest_group_name")


def cloud(**overrides):
    fields = {
        "fixed_data": {"code": "R7KM4Q", "target_group": GUESTS},
        "created_by_id": INVITER_PK,
        "single_use": True,
        "expires": NOW + datetime.timedelta(days=7),
        "expiring": True,
    }
    fields.update(overrides)
    return Invitation(**fields)


def validate(typed="r7k-m4q"):
    request = Request({"prompt_data": {"invite_code": typed, "email": "guest@example.com"}})
    return VALIDATE(request), request.context["prompt_data"]


class ValidateInviteCode(unittest.TestCase):
    def setUp(self):
        Invitation.store = []
        Group.store = {}

    def test_an_admin_code_keeps_working_in_any_shape(self):
        Invitation.store = [Invitation({"code": "R7KM4Q", "target_group": "Proxy Users", "note": "x"},
                                       single_use=False)]
        ok, pd = validate()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], "Proxy Users")

    def test_a_cloud_code_in_the_guarded_shape_is_accepted(self):
        invitation = cloud()
        Invitation.store = [invitation]
        ok, pd = validate()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], GUESTS)
        self.assertEqual(pd["invite_code"], "R7KM4Q")
        self.assertEqual(pd["attributes.invite_pk"], invitation.pk)

    def test_a_cloud_code_used_just_after_it_was_made_passes_the_skew_margin(self):
        Invitation.store = [cloud(expires=NOW + datetime.timedelta(days=7, minutes=5))]
        self.assertTrue(validate()[0])

    def test_refused_cloud_codes_create_no_account(self):
        cases = {
            "another group": cloud(fixed_data={"code": "R7KM4Q", "target_group": "Home Server Admins"}),
            "extra fixed_data": cloud(fixed_data={"code": "R7KM4Q", "target_group": GUESTS,
                                                  "attributes.cloud_apps_email_vouched": True}),
            "an email in fixed_data": cloud(fixed_data={"code": "R7KM4Q", "target_group": GUESTS,
                                                        "email": "victim@example.com"}),
            "no target_group": cloud(fixed_data={"code": "R7KM4Q"}),
            "multi use": cloud(single_use=False),
            "no expiry": cloud(expires=None),
            "never expiring": cloud(expiring=False),
            "eight days left": cloud(expires=NOW + datetime.timedelta(days=8)),
            "a year left": cloud(expires=NOW + datetime.timedelta(days=365)),
            "expired": cloud(expires=NOW - datetime.timedelta(minutes=1)),
        }
        for name, invitation in cases.items():
            with self.subTest(name):
                Invitation.store = [invitation]
                ok, pd = validate()
                self.assertFalse(ok)
                self.assertNotIn("attributes.invite_group", pd)

    def test_a_refused_cloud_code_does_not_hide_a_valid_one_with_the_same_code(self):
        Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": "Home Server Admins"}),
                            Invitation({"code": "R7KM4Q", "target_group": "Proxy Users"})]
        ok, pd = validate()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], "Proxy Users")

    def test_a_cloud_code_for_an_app_users_group_is_accepted(self):
        # Cloud spec 002-app-sign-in, infra item 4: a code joins the App's own
        # Users group, which the reconciler marks managed_by cloud.
        users = app_users()
        groups(users, Group(GUESTS))
        Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": users.name})]
        ok, pd = validate()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], users.name)

    def test_a_cloud_code_never_makes_an_app_admin_or_agent(self):
        """signup.open-joins: a cloud-inviter code joins the App's Users group only"""
        users = app_users()
        admins = app_users(name="notes.viktorbarzin.me Admins (a1b2c3)")
        agents = app_users(name="notes.viktorbarzin.me Agents (a1b2c3)")
        groups(users, admins, agents, Group(GUESTS))
        for group, accepted in ((users, True), (admins, False), (agents, False)):
            with self.subTest(group.name):
                Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": group.name})]
                ok, pd = validate()
                self.assertEqual(ok, accepted)
                self.assertEqual(pd.get("attributes.invite_group"), group.name if accepted else None)

    def test_cloud_app_guests_still_works_beside_app_groups(self):
        groups(app_users(), Group(GUESTS, attributes={"managed_by": "infra/stacks/authentik/cloud-inviter.tf"}))
        Invitation.store = [cloud()]
        ok, pd = validate()
        self.assertTrue(ok)
        self.assertEqual(pd["attributes.invite_group"], GUESTS)

    def test_refused_cloud_target_groups_create_no_account(self):
        cases = {
            "a group infra manages": Group("Home Server Admins", attributes={"managed_by": "infra"}),
            "a group with no attributes": Group("Proxy Users"),
            "managed_by spelled another way": app_users(attributes={"managed_by": "Cloud"}),
            "a cloud group with a role": app_users(roles=["approver role"]),
            "a cloud group with a parent": app_users(parents=["Home Server Admins"]),
            "a cloud superuser group": app_users(is_superuser=True),
            # Review round 5: only an App's Users group, never its Admins or
            # Agents group, whatever else holds.
            "the App's Admins group": app_users(name="notes.viktorbarzin.me Admins (a1b2c3)"),
            "the App's Agents group": app_users(name="notes.viktorbarzin.me Agents (a1b2c3)"),
            "a Users name for another App": app_users(name="other.viktorbarzin.me Users (a1b2c3)"),
            "a Users name with no cloud.app": app_users(attributes={"managed_by": "cloud"}),
            "a Users name with uppercase hex": app_users(name="notes.viktorbarzin.me Users (A1B2C3)"),
            "a Users name with a short suffix": app_users(name="notes.viktorbarzin.me Users (a1b2c)"),
            "a Users name with trailing text": app_users(name="notes.viktorbarzin.me Users (a1b2c3) x"),
            "an Admins name hiding a Users word": app_users(name="notes.viktorbarzin.me Admins Users (a1b2c3)"),
        }
        for name, group in cases.items():
            with self.subTest(name):
                groups(group)
                Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": group.name})]
                ok, pd = validate()
                self.assertFalse(ok)
                self.assertNotIn("attributes.invite_group", pd)

    def test_a_cloud_code_for_a_group_that_does_not_exist_is_refused(self):
        groups(app_users())
        Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": "gone.viktorbarzin.me Users (ffffff)"})]
        self.assertFalse(validate()[0])

    def test_a_cloud_code_whose_target_group_is_not_a_name_is_refused(self):
        groups(app_users())
        Invitation.store = [cloud(fixed_data={"code": "R7KM4Q", "target_group": ["Cloud App Guests"]})]
        self.assertFalse(validate()[0])

    def test_no_code_or_an_unknown_code_is_refused(self):
        Invitation.store = [cloud()]
        self.assertFalse(validate("")[0])
        self.assertFalse(validate("AAA-AAA")[0])


def assign(attributes):
    user = User(dict(attributes))
    ASSIGN(Request({"pending_user": user, "prompt_data": {}}))
    return user


class AssignInviteGroup(unittest.TestCase):
    def setUp(self):
        Invitation.store = []
        Group.store = {}

    def test_consumes_exactly_the_invitation_validate_accepted(self):
        # A malformed cloud-inviter invitation shares the code and comes first.
        bad = cloud(fixed_data={"code": "R7KM4Q", "target_group": "Home Server Admins"})
        good = cloud()
        Invitation.store = [bad, good]
        ok, pd = validate()
        self.assertTrue(ok)
        user = assign({k.split(".", 1)[1]: v for k, v in pd.items() if k.startswith("attributes.")})
        self.assertEqual(user.groups, [GUESTS])
        self.assertEqual(Invitation.store, [bad])
        self.assertEqual(user.attributes, {})
        self.assertEqual(user.username, "guest@example.com")

    def test_the_fallback_by_code_never_takes_a_cloud_inviter_invitation(self):
        bad = cloud(fixed_data={"code": "R7KM4Q", "target_group": "Home Server Admins"})
        admin = Invitation({"code": "R7KM4Q", "target_group": "Proxy Users"})
        Invitation.store = [bad, admin]
        # The stash failed: only the code reached the saved user.
        user = assign({"invite_code": "R7KM4Q"})
        self.assertEqual(user.groups, ["Proxy Users"])
        self.assertEqual(Invitation.store, [bad])

    def test_a_cloud_inviter_invitation_alone_gives_no_group_through_the_fallback(self):
        bad = cloud(fixed_data={"code": "R7KM4Q", "target_group": "Home Server Admins"})
        Invitation.store = [bad]
        user = assign({"invite_code": "R7KM4Q"})
        self.assertEqual(user.groups, [])
        self.assertEqual(Invitation.store, [bad])

    def test_an_admin_code_without_a_stashed_pk_still_works(self):
        admin = Invitation({"code": "R7KM4Q", "target_group": "Proxy Users"})
        Invitation.store = [admin]
        user = assign({"invite_group": "Proxy Users", "invite_code": "R7KM4Q"})
        self.assertEqual(user.groups, ["Proxy Users"])
        self.assertEqual(Invitation.store, [])


class RefuseOnInvitationStageFlows(unittest.TestCase):
    def test_a_cloud_inviter_invitation_includes_the_deny_stage(self):
        self.assertTrue(REFUSE(Request({"invitation": cloud()})))

    def test_other_invitations_and_none_pass(self):
        self.assertFalse(REFUSE(Request({"invitation": Invitation({"attributes.proxy_only": True})})))
        self.assertFalse(REFUSE(Request({})))


class DenyStageWiring(unittest.TestCase):
    """The binding must keep the stage in the plan and fail closed."""

    def test_binding_settings(self):
        text = read("cloud-inviter.tf")
        binding = text[text.index('resource "authentik_flow_stage_binding" "cloud_guest_invite_deny"'):]
        binding = binding[: binding.index("\n}\n")]
        self.assertRegex(binding, r"evaluate_on_plan\s*=\s*false")
        self.assertRegex(binding, r"re_evaluate_policies\s*=\s*true")
        policy = text[text.index('resource "authentik_policy_binding" "cloud_guest_invite_deny"'):]
        self.assertRegex(policy, r"failure_result\s*=\s*true")
        self.assertIn('"invitation-enrollment"', text)


if __name__ == "__main__":
    unittest.main()
