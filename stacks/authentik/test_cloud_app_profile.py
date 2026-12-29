"""cloud-app-profile (cloud-app-profile.tf), run against fake Authentik objects.

The expression is the `profile` scope mapping of every Cloud App's client,
which Authentik runs for the ID token and for userinfo alike: as the body of
a function of `request` (request.user the person) and `provider` (the App's
OAuth2 provider, whose `application` is the App's application). The test
takes the body out of the .tf file and runs it that way.

Run: python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
"""

import os
import re
import sys
import textwrap
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def expression():
    with open(os.path.join(HERE, "cloud-app-profile.tf"), encoding="utf-8") as f:
        text = f.read()
    start = text.index('resource "authentik_property_mapping_provider_scope" "cloud_app_profile"')
    body = re.search(r"<<-EOT\n(.*?)\n\s*EOT", text[start:], re.S)
    if not body:
        raise AssertionError("no heredoc in cloud_app_profile")
    code = textwrap.dedent(body.group(1))
    if "${" in code:
        raise AssertionError("unfilled interpolation in cloud_app_profile")
    return code


class QuerySet(list):
    def exists(self):
        return len(self) > 0


class Group:
    def __init__(self, pk, name):
        self.pk = pk
        self.name = name


class Binding:
    def __init__(self, target, group, enabled=False, negate=False):
        self.target = target
        self.group = group
        self.enabled = enabled
        self.negate = negate


class PolicyBinding:
    store = []

    class objects:  # noqa: N801 - Django's manager name
        @staticmethod
        def filter(**kw):
            # The mapping must not filter on `enabled`: Cloud binds an App's
            # groups disabled.
            assert set(kw) == {"target", "negate", "group__isnull"}, kw
            assert kw["group__isnull"] is False
            return QuerySet(
                b for b in PolicyBinding.store
                if b.target is kw["target"] and b.negate == kw["negate"] and b.group is not None
            )


class Groups:
    def __init__(self, groups):
        self.direct = list(groups)

    def filter(self, pk__in):
        return QuerySet(g for g in self.direct if g.pk in pk__in)


class User:
    def __init__(self, groups):
        self.name = "Ann Example"
        self.username = "ann@example.com"
        self.groups = Groups(groups)


class Application:
    def __init__(self, slug):
        self.slug = slug


class Provider:
    def __init__(self, application):
        if application is not None:
            self.application = application


def install_fakes():
    for name in ("authentik", "authentik.policies"):
        sys.modules.setdefault(name, types.ModuleType(name))
    models = types.ModuleType("authentik.policies.models")
    models.PolicyBinding = PolicyBinding
    sys.modules["authentik.policies.models"] = models


def compile_mapping(code):
    source = "def mapping(request, provider):\n" + textwrap.indent(code, "    ")
    scope = {}
    exec(compile(source, "<mapping>", "exec"), scope)  # noqa: S102 - the mapping under test
    return scope["mapping"]


MAPPING = compile_mapping(expression())


def claims(user, application):
    # Each test installs the fake module again: other test files install
    # their own authentik.policies.models.
    install_fakes()
    return MAPPING(types.SimpleNamespace(user=user), Provider(application))


class CloudAppProfile(unittest.TestCase):
    def setUp(self):
        self.app_a = Application("cloud-app-notes-a1b2c3")
        self.app_b = Application("cloud-app-blog-d4e5f6")
        self.a_users = Group("g1", "notes.viktorbarzin.me Users (a1b2c3)")
        self.a_admins = Group("g2", "notes.viktorbarzin.me Admins (a1b2c3)")
        self.a_agents = Group("g3", "notes.viktorbarzin.me Agents (a1b2c3)")
        self.family = Group("g4", "family")
        self.b_users = Group("g5", "blog.viktorbarzin.me Users (d4e5f6)")
        self.home_admins = Group("g6", "Home Server Admins")
        self.operators = Group("g7", "Cloud Operators")
        PolicyBinding.store = [
            Binding(self.app_a, self.a_users),
            Binding(self.app_a, self.a_admins),
            Binding(self.app_a, self.a_agents),
            Binding(self.app_a, self.family, enabled=False),
            Binding(self.app_b, self.b_users),
            Binding(self.app_b, self.family),
            # Another stack's app bound to the homelab groups.
            Binding(Application("grafana"), self.home_admins, enabled=True),
            Binding(Application("cloud"), self.operators, enabled=True),
        ]

    def test_signin_app_groups_only_names_only_this_apps_groups(self):
        """signin.app-groups-only: a person in App A's Users, App B's Users, Home Server Admins and Cloud Operators gets only App A's Users group from App A"""
        user = User([self.a_users, self.b_users, self.home_admins, self.operators])
        got = claims(user, self.app_a)
        self.assertEqual(got["groups"], [self.a_users.name])
        self.assertEqual(got["name"], "Ann Example")
        self.assertEqual(got["given_name"], "Ann Example")
        self.assertEqual(got["preferred_username"], "ann@example.com")
        self.assertEqual(got["nickname"], "ann@example.com")
        # App B sees its own Users group and nothing of App A.
        self.assertEqual(claims(user, self.app_b)["groups"], [self.b_users.name])

    def test_signin_app_groups_only_keeps_the_groups_the_app_reads(self):
        """signin.app-groups-only: Users, Admins, Agents and an admitted group stay, enabled or not, sorted"""
        user = User([self.family, self.a_agents, self.a_admins, self.a_users, self.home_admins])
        self.assertEqual(
            claims(user, self.app_a)["groups"],
            sorted([self.a_users.name, self.a_admins.name, self.a_agents.name, self.family.name]),
        )

    def test_signin_app_groups_only_skips_a_negated_binding(self):
        """signin.app-groups-only: a group bound negated is never sent"""
        PolicyBinding.store.append(Binding(self.app_a, self.home_admins, negate=True))
        user = User([self.a_users, self.home_admins])
        self.assertEqual(claims(user, self.app_a)["groups"], [self.a_users.name])

    def test_signin_app_groups_only_no_application_no_groups(self):
        """signin.app-groups-only: a provider with no application sends no groups"""
        user = User([self.a_users, self.home_admins])
        self.assertEqual(claims(user, None)["groups"], [])


if __name__ == "__main__":
    unittest.main()
