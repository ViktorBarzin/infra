"""The cloud-reconciler role's global rights (cloud-reconciler.tf; Cloud spec
002-app-sign-in, infra item 1, decision D33).

D33 accepts global rights, but only those Cloud's calls need. Review round 2
found rights no call used that let a leaked key read every token's key
(Terraform's admin token included) and join any RBAC role. These tests read
the role's permission list out of the .tf file and hold it to the calls.

Run: python3 -m unittest discover -s stacks/authentik -p 'test_*.py'
"""

import os
import pathlib
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TF = os.path.join(HERE, "cloud-reconciler.tf")


def global_permissions():
    """local.cloud_reconciler_global_permissions, evaluated by hand."""
    text = pathlib.Path(TF).read_text(encoding="utf-8")
    start = text.index("cloud_reconciler_global_permissions = toset(concat(")
    body = text[start : text.index("\n  ))\n", start)]
    code = re.sub(r"#[^\n]*", "", body)
    models_part = re.search(r"for model in \[(.*?)\]\s*:", code, re.S)
    verbs_part = re.search(r"for verb in \[(.*?)\]\s*:", code, re.S)
    if not models_part or not verbs_part:
        raise AssertionError("the model and verb lists moved; update this test")
    models = re.findall(r'"([^"]+)"', models_part.group(1))
    verbs = re.findall(r'"([^"]+)"', verbs_part.group(1))
    rest = code[verbs_part.end() :]
    rest = rest[rest.index("]),") :]
    literals = re.findall(r'"([a-z0-9_]+\.[a-z0-9_]+)"', rest)
    perms = {f"{m.split('.')[0]}.{v}_{m.split('.')[1]}" for m in models for v in verbs}
    return perms | set(literals)


def crud(model):
    app, name = model.split(".")
    return {f"{app}.{verb}_{name}" for verb in ("add", "change", "delete", "view")}


# Each right and the call in the cloud repo (src/reconciler/authentik.ts,
# used by app-sign-in.ts and app-agents.ts) that needs it.
EXPECTED = (
    crud("authentik_core.application")
    | crud("authentik_providers_oauth2.oauth2provider")
    | crud("authentik_core.group")
    | crud("authentik_policies.policybinding")
    | crud("authentik_core.user")
    | {
        # POST /core/users/service_account/ (createServiceAccount).
        "authentik_core.add_token",
        # deleteToken of an agent's or an earlier approver's token.
        "authentik_core.delete_token",
        # objectPermissions lists roles; deleteRole of an earlier approver role.
        "authentik_rbac.view_role",
        "authentik_rbac.delete_role",
        "authentik_core.add_user_to_group",
        "authentik_core.remove_user_from_group",
        "authentik_crypto.view_certificatekeypair",
        "authentik_providers_oauth2.view_scopemapping",
        "authentik_flows.view_flow",
        "authentik_policies_expression.view_expressionpolicy",
    }
)


class GlobalRights(unittest.TestCase):
    def test_D33_the_role_holds_exactly_what_cloud_calls(self):
        self.assertEqual(global_permissions(), EXPECTED)

    def test_a_leaked_key_reads_no_token_key(self):
        perms = global_permissions()
        for right in ("authentik_core.view_token_key", "authentik_core.view_token", "authentik_core.change_token"):
            self.assertNotIn(right, perms)

    def test_a_leaked_key_cannot_join_or_make_a_role(self):
        perms = global_permissions()
        for right in ("authentik_rbac.add_role", "authentik_rbac.change_role"):
            self.assertNotIn(right, perms)

    def test_agents_can_still_be_minted(self):
        # core/api/users.py service_account checks both, globally.
        self.assertLessEqual({"authentik_core.add_user", "authentik_core.add_token"}, global_permissions())

    def test_assign_rights_on_the_inviter_role_only(self):
        # Authentik 2026.11.1's assign (POST) and unassign (PATCH) also check
        # add_role and change_role on the role (rbac/decorators.py,
        # ObjectPermissions.allows_object); without them every assign is 403.
        text = pathlib.Path(TF).read_text(encoding="utf-8")
        start = text.index("cloud_reconciler_role_assign_permissions = toset([")
        body = re.sub(r"#[^\n]*", "", text[start : text.index("])", start)])
        self.assertEqual(
            set(re.findall(r'"([a-z_]+)"', body)),
            {"assign_role_permissions", "unassign_role_permissions", "add_role", "change_role"},
        )
        resource = block(code_of(TF), 'resource "authentik_rbac_permission_role" "cloud_reconciler_assign_to_inviter"')
        self.assertRegex(resource, r"object_id\s*=\s*authentik_rbac_role\.cloud_inviter\.id")

    def test_no_initial_permissions_for_roles_it_cannot_make(self):
        text = pathlib.Path(TF).read_text(encoding="utf-8")
        self.assertNotIn('resource "authentik_rbac_initial_permissions"', text)


# Review round 9: the key once went into secret/cloud/system. The reconciler
# image of before spec 002 reads that whole entry as a vault_kv_secret_v2
# data source (modules/app auth.tf, client_vault_name cloud/system), and
# OpenTofu keeps a data source's data in state, so every Project apply wrote
# an administrator-equivalent key into p_<project> state in cloud_state.
KEY_PATH = "cloud/reconciler-authentik"
KEY_FIELD = "token"
REPO = pathlib.Path(HERE).parent.parent


def code_of(path):
    """A .tf file without its comments."""
    return re.sub(r"#[^\n]*", "", pathlib.Path(path).read_text(encoding="utf-8"))


def block(code, header):
    """The body of the block that starts with header, braces balanced."""
    start = code.index(header)
    depth = 0
    for i in range(code.index("{", start), len(code)):
        depth += {"{": 1, "}": -1}.get(code[i], 0)
        if depth == 0:
            return code[start : i + 1]
    raise AssertionError(f"unbalanced block {header}")


class KeyPath(unittest.TestCase):
    def test_D33_the_key_has_its_own_path(self):
        module = block(code_of(TF), 'module "cloud_reconciler_token"')
        self.assertRegex(module, rf'vault_path\s*=\s*"{re.escape(KEY_PATH)}"')
        self.assertRegex(module, rf'vault_field\s*=\s*"{KEY_FIELD}"')

    def test_D33_the_key_stays_out_of_cloud_system(self):
        code = code_of(os.path.join(HERE, "cloud-apps.tf"))
        carried = block(code, "cloud_system_carried_keys = [")
        self.assertNotIn("authentik_token", carried)
        write = block(code, 'resource "vault_kv_secret_v2" "cloud_system"')
        self.assertNotIn("authentik_token", write)
        self.assertNotIn("cloud_reconciler_token", write)

    def test_D33_no_other_resource_in_this_stack_copies_the_key(self):
        for tf in pathlib.Path(HERE).glob("*.tf"):
            if tf.name == "cloud-reconciler.tf":
                continue
            self.assertNotIn("module.cloud_reconciler_token", code_of(tf), tf.name)

    def test_D33_the_reconciler_reads_the_key_from_its_own_path(self):
        # stacks/cloud: AUTHENTIK_TOKEN comes from the key's path, not from
        # the extract of cloud/system.
        cloud = "".join(code_of(f) for f in sorted((REPO / "stacks" / "cloud").glob("*.tf")))
        system_keys = block(cloud, "cloud_reconciler_system_keys = {")
        self.assertNotIn("authentik_token", system_keys)
        self.assertRegex(
            cloud,
            rf'remoteRef\s*=\s*\{{\s*key\s*=\s*"{re.escape(KEY_PATH)}",\s*property\s*=\s*"{KEY_FIELD}"\s*\}}',
        )

    def test_D33_ci_may_write_the_key_path_and_nothing_wider(self):
        vault = (REPO / "stacks" / "vault" / "main.tf").read_text(encoding="utf-8")
        ci = re.search(r'(?s)resource "vault_policy" "ci" \{.*?<<-EOT\n(.*?)\n\s*EOT', vault).group(1)
        for kind in ("data", "metadata"):
            grant = re.search(rf'path "secret/{kind}/{re.escape(KEY_PATH)}" \{{\s*capabilities\s*=\s*\[([^\]]*)\]', ci)
            self.assertIsNotNone(grant, f"ci policy lacks secret/{kind}/{KEY_PATH}")
            for cap in ("create", "update"):
                self.assertIn(f'"{cap}"', grant.group(1))
        self.assertNotRegex(ci, r'path "secret/data/cloud/\*"')


if __name__ == "__main__":
    unittest.main()
