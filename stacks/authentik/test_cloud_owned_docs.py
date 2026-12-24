"""The docs agents follow name Cloud's Authentik objects as Cloud's (Cloud spec
002-app-sign-in, decision D33).

Since spec 002 Cloud's reconciler makes each App's application and client
(`cloud-app-<app>-<6 hex>`), its three groups, their bindings and agent
service accounts `svc-cloud-app-...`, as `cloud-reconciler`. Review round 9
found AGENTS.md still saying Cloud creates nothing in Authentik but invite
codes, so a drift or cleanup pass guided by it would delete those objects
and break every App's sign-in. These tests hold the docs to the code.

Run: python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
"""

import os
import pathlib
import re
import unittest

HERE = pathlib.Path(os.path.dirname(os.path.abspath(__file__)))
ROOT = HERE.parent.parent

# Docs an agent reads before touching Authentik or Cloud.
AGENT_DOCS = [
    "AGENTS.md",
    "docs/architecture/cloud.md",
    "docs/agents/terraform.md",
    "docs/agents/security.md",
    "docs/agents/secrets.md",
    "docs/runbooks/cloud.md",
    ".claude/reference/service-catalog.md",
]

# Claims true before spec 002 and false since.
STALE_CLAIMS = [
    "Cloud creates nothing in Authentik",
    "creates no Authentik object",
    "holds no Authentik credential",
]


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


def slug_prefix():
    """local.cloud_app_slug_prefix in app-signup.tf."""
    m = re.search(r'cloud_app_slug_prefix\s*=\s*"([^"]+)"', read("stacks/authentik/app-signup.tf"))
    if not m:
        raise AssertionError("cloud_app_slug_prefix moved out of app-signup.tf; update this test")
    return m.group(1)


def cloud_owned_section(agents_md):
    start = agents_md.index("## Cloud-owned objects")
    end = agents_md.index("\n## ", start + 1)
    return agents_md[start:end]


def missing_owned_names(section, prefix):
    """The names of Cloud's Authentik objects the section does not give."""
    wanted = [
        f"`{prefix}<app>-<6 hex>`",  # application and client
        "Users (<6 hex>)",
        "Admins (<6 hex>)",
        "Agents (<6 hex>)",
        f"`svc-{prefix}",  # agent service accounts
        "`cloud-reconciler`",
        "`cloud-inviter`",
    ]
    return [w for w in wanted if w not in section]


def stale_claims(text):
    return [c for c in STALE_CLAIMS if c in text]


def carried_keys(tf_text):
    m = re.search(r"cloud_system_carried_keys\s*=\s*\[(.*?)\]", tf_text, re.S)
    if not m:
        raise AssertionError("cloud_system_carried_keys moved out of cloud-apps.tf; update this test")
    code = re.sub(r"#[^\n]*", "", m.group(1))
    return re.findall(r'"([a-z0-9_]+)"', code)


def missing_carried(secrets_md, tf_text):
    return [k for k in carried_keys(tf_text) if f"`{k}`" not in secrets_md]


class CloudOwnedDocs(unittest.TestCase):
    def test_agents_md_names_cloud_owned_authentik_objects(self):
        section = cloud_owned_section(read("AGENTS.md"))
        self.assertEqual(missing_owned_names(section, slug_prefix()), [])

    def test_no_agent_doc_says_cloud_makes_nothing_in_authentik(self):
        found = {rel: stale_claims(read(rel)) for rel in AGENT_DOCS}
        self.assertEqual({rel: c for rel, c in found.items() if c}, {})

    def test_secrets_md_lists_every_carried_system_key(self):
        missing = missing_carried(
            read("docs/agents/secrets.md"), read("stacks/authentik/cloud-apps.tf")
        )
        self.assertEqual(missing, [])

    def test_checks_catch_the_round_9_text(self):
        # The sentence AGENTS.md held before this fix.
        old = (
            "## Cloud-owned objects (scope rule)\n\nCloud creates nothing in "
            "Authentik, with one exception: guest invite codes, which Cloud's "
            "console mints as the service account `cloud-inviter`.\n\n## Next\n"
        )
        self.assertNotEqual(missing_owned_names(cloud_owned_section(old), "cloud-app-"), [])
        self.assertEqual(stale_claims(old), ["Cloud creates nothing in Authentik"])
        tf = 'cloud_system_carried_keys = [\n  "smtp_password",\n  # x\n  "authentik_token",\n]'
        self.assertEqual(missing_carried("`smtp_password`", tf), ["authentik_token"])


if __name__ == "__main__":
    unittest.main()
