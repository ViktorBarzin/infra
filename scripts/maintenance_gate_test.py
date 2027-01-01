#!/usr/bin/env python3
"""Tests for scripts/maintenance-gate.py, the maintenance deploy gate.

Spec 005 gate.window-wide (User Story 4, scenarios 1-3): while the Vault
maintenance marker is set or cannot be read, scripts/tg refuses its state
verbs on every stack and first-party-deploy refuses every deploy. The gate
reads no list and makes no Cloudflare call.

Spec 005 gate.drill-scoped (User Story 6, scenario 7): during `drill trial`,
named in the marker's `state.drill`, the gate passes everything; during
`drill app` or `drill nice-to-have` it refuses only the stacks whose Terraform
files name a moved namespace and the deploys into a moved namespace.

Run: python3 -m pytest -q scripts/maintenance_gate_test.py

Hermetic: a fake `vault` on PATH answers from FAKE_VAULT_MARKER and FAKE_TOKEN
and logs every call, so a test can count the calls.
"""
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPTS_DIR = Path(__file__).resolve().parent
GATE = SCRIPTS_DIR / "maintenance-gate.py"
REAL_LIST = SCRIPTS_DIR.parent / "maintenance-apps.yaml"

FAKE_VAULT = r'''#!/usr/bin/env python3
import os, sys
with open(os.environ["FAKE_VAULT_LOG"], "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
args = sys.argv[1:]
token = os.environ.get("FAKE_TOKEN", "valid")
if args[:2] == ["token", "lookup"]:
    if token == "valid":
        print("Key    Value")
        sys.exit(0)
    sys.stderr.write("Error looking up token: Code: 403. Errors:\n\n* permission denied\n")
    sys.exit(2)
mode = os.environ["FAKE_VAULT_MARKER"]
if token == "invalid":
    # What the vault CLI prints for a revoked or expired token.
    sys.stderr.write("Error reading secret/data/maintenance: Error making API request.\n\n"
                     "Code: 403. Errors:\n\n* permission denied\n* invalid token\n\n")
    sys.exit(2)
if token == "missing" or mode == "denied":
    # A missing token and a valid token without the grant print the same text.
    sys.stderr.write("Error reading secret/data/maintenance: Error making API request.\n\n"
                     "URL: GET http://vault.test/v1/secret/data/maintenance\n"
                     "Code: 403. Errors:\n\n* permission denied\n\n")
    sys.exit(2)
if mode == "set":
    print('{"data": {"data": {"active": "true", "started_at": "2026-12-21T10:00:00Z"}}}')
elif mode == "unset":
    print('{"data": {"data": {"active": "false"}}}')
elif mode == "absent":
    sys.stderr.write("No value found at secret/data/maintenance\n")
    sys.exit(2)
elif mode == "state":
    import json
    print(json.dumps({"data": {"data": {"active": "true", "started_at": "2027-01-01T20:00:00Z",
                                        "state": os.environ["FAKE_VAULT_STATE"]}}}))
elif mode == "garbled":
    print('{"data": {"data": {"active": "maybe"}}}')
else:
    sys.stderr.write("Error making API request. Code: 503\n")
    sys.exit(1)
'''


@pytest.fixture()
def env(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    vault = bindir / "vault"
    vault.write_text(FAKE_VAULT)
    vault.chmod(0o755)
    return {
        "PATH": f"{bindir}:/usr/bin:/bin",
        "FAKE_VAULT_LOG": str(tmp_path / "vault_calls.txt"),
        "FAKE_VAULT_MARKER": "unset",
        # Any network use fails fast: the gate must not make one.
        "HTTPS_PROXY": "http://127.0.0.1:9",
        "HTTP_PROXY": "http://127.0.0.1:9",
    }


def gate(env, *args, vault="unset", token="valid", script=GATE, state=None):
    """Run the gate. `state` (a dict, or a raw string) makes the marker set with that
    `state` value, as `start` or `drill` writes it."""
    e = dict(env, FAKE_VAULT_MARKER=vault, FAKE_TOKEN=token)
    if state is not None:
        e.update(FAKE_VAULT_MARKER="state",
                 FAKE_VAULT_STATE=state if isinstance(state, str) else json.dumps(state))
    p = subprocess.run(["python3", str(script), *args], env=e, capture_output=True, text=True, timeout=60)
    log = Path(env["FAKE_VAULT_LOG"])
    calls = log.read_text().splitlines() if log.exists() else []
    return p.returncode, p.stdout + p.stderr, calls


# ── Refusals ──

@pytest.mark.parametrize("stack", ["monitoring", "faketest", "vaultwarden", "cloudflared"])
def test_any_stack_refused_when_vault_marker_set(env, stack):
    """gate.window-wide (US4 scenario 1): Vault marker set refuses every stack."""
    rc, out, calls = gate(env, "stack", stack, vault="set")
    assert rc == 3, out
    assert f"refused stack {stack}" in out
    assert "secret/maintenance" in out
    assert "gate.window-wide" in out
    assert len(out.strip().splitlines()) == 1, "the reason is one line"
    assert calls == ["kv get -format=json secret/maintenance"]


@pytest.mark.parametrize("vault", ["error", "garbled"])
def test_stack_refused_when_vault_unreadable(env, vault):
    """gate.window-wide (US4 scenario 2): an unreadable Vault marker refuses. While the
    R730 is off Vault is unreachable, so this is what keeps the gate shut during a window."""
    rc, out, _ = gate(env, "stack", "monitoring", vault=vault)
    assert rc == 3, out
    assert "unreadable" in out


def test_stack_refused_when_token_cannot_read_marker(env):
    """gate.window-wide (US4 scenario 2): a valid token without read on the marker refuses,
    and the reason names the missing grant, not a window."""
    rc, out, calls = gate(env, "stack", "ha-fleet", vault="denied")
    assert rc == 3, out
    assert "cannot read secret/maintenance" in out
    assert "says nothing about a window" in out
    assert "token lookup" in calls[-1]


@pytest.mark.parametrize("token", ["invalid", "missing"])
def test_stack_refused_with_login_hint_when_token_bad(env, token):
    """gate.window-wide (US4 scenario 2): an expired, revoked or missing token is a login
    problem. The reason says to log in, not that the token lacks a grant."""
    rc, out, _ = gate(env, "stack", "monitoring", vault="unset", token=token)
    assert rc == 3, out
    assert "vault login -method=oidc" in out
    assert "cannot read secret/maintenance" not in out


# ── Allowed ──

@pytest.mark.parametrize("stack", ["monitoring", "vaultwarden", "cloudflared"])
@pytest.mark.parametrize("vault", ["unset", "absent"])
def test_any_stack_allowed_when_marker_clear(env, vault, stack):
    """gate.window-wide: a clear Vault marker lets any stack through with one Vault read
    and no Cloudflare call (the proxy env would fail any network use)."""
    rc, out, calls = gate(env, "stack", stack, vault=vault)
    assert rc == 0, out
    assert calls == ["kv get -format=json secret/maintenance"]


# ── Deploy mode ──

def test_deploy_any_target_refused_when_marker_set(env):
    """gate.window-wide (US4 scenario 3): first-party-deploy of any app is refused in a window."""
    rc, out, _ = gate(env, "deploy", "learning/learning", "k8s-portal/k8s-portal", vault="set")
    assert rc == 3, out
    assert "refused deploy learning/learning k8s-portal/k8s-portal" in out


def test_deploy_any_target_allowed_when_clear(env):
    """gate.window-wide (US4 scenario 3): with the marker clear any app deploys."""
    rc, out, calls = gate(env, "deploy", "learning/learning")
    assert rc == 0, out
    assert len(calls) == 1


@pytest.mark.parametrize("args", [[], ["stack"], ["deploy"], ["nuke", "x"], ["stack", "a", "b"],
                                  ["deploy", "vaultwarden"], ["deploy", "a/b/c"],
                                  ["listed", "stack", "x"], ["listed", "deploy", "a/b"]])
def test_usage_errors(env, args):
    """gate.window-wide: bad usage, including the removed `listed` mode, exits 2 and calls nothing."""
    rc, out, calls = gate(env, *args, vault="set")
    assert rc == 2, out
    assert calls == []


# ── The gate reads no list ──

@pytest.mark.parametrize("list_text", [None, "apps: [{{{ not yaml\n\tstack: monitoring\n"])
@pytest.mark.parametrize("vault,want", [("set", 3), ("unset", 0)])
def test_gate_ignores_the_list(env, tmp_path, list_text, vault, want):
    """gate.window-wide: a missing or garbled maintenance-apps.yaml changes nothing; only the
    marker decides."""
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    script = repo / "scripts" / "maintenance-gate.py"
    shutil.copy(GATE, script)
    if list_text is not None:
        (repo / "maintenance-apps.yaml").write_text(list_text)
    rc, out, _ = gate(env, "stack", "monitoring", vault=vault, script=script)
    assert rc == want, out
    assert "maintenance-apps.yaml" not in out


# ── Contract with the CLI's list ──

def test_vault_path_matches_the_list():
    """gate.window-wide: the Go CLI sets the marker named in maintenance-apps.yaml; the gate
    must read the same path. The test parses the list; the gate does not."""
    yaml = pytest.importorskip("yaml")
    marker = (yaml.safe_load(REAL_LIST.read_text()) or {}).get("marker") or {}
    spec = importlib.util.spec_from_file_location("maintenance_gate", GATE)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    assert marker.get("vault_path") == mod.VAULT_PATH


# ── Drill batches (gate.drill-scoped) ──

# The batches that gate only their moved namespaces. `trial` gates nothing.
SCOPED_BATCHES = ["app", "nice-to-have"]


def drill_state(batch, namespaces):
    """The Vault `state` JSON with the drill key, as the Go CLI writes it (mtWindow.Drill)."""
    return {"started_at": "2027-01-01T20:00:00Z", "set": {"apps": []},
            "drill": {"batch": batch, "namespaces": namespaces}}


@pytest.fixture()
def repo(tmp_path):
    """A copy of the gate in a scratch repo with a few stacks, so the scan is hermetic."""
    root = tmp_path / "repo"
    (root / "scripts").mkdir(parents=True)
    shutil.copy(GATE, root / "scripts" / "maintenance-gate.py")
    files = {
        "stacks/basket/main.tf": 'resource "kubernetes_namespace" "basket" {\n  metadata { name = "basket" }\n}\n',
        "stacks/basket/terragrunt.hcl": 'include "root" { path = find_in_parent_folders() }\n',
        "stacks/blog/main.tf": 'resource "kubernetes_namespace" "website" {\n  metadata {\n    name = "website"\n  }\n}\n',
        "stacks/monitoring/main.tf": '# scrapes basket and website\nlocals { ns = "monitoring" }\n',
        "stacks/nested/terragrunt.hcl": 'include "root" { path = find_in_parent_folders() }\n',
        "stacks/nested/modules/app/main.tf": 'locals { namespace = "chess-coach" }\n',
        "stacks/mention/main.tf": '# the drill list: "basket"\n',
        "stacks/lookalike/main.tf": 'locals {\n  a = "basket-old"\n  b = "my-basket"\n  c = basket\n}\n',
        "stacks/cached/main.tf": 'locals { ns = "cached" }\n',
        "stacks/cached/.terragrunt-cache/x/main.tf": 'locals { ns = "basket" }\n',
        "stacks/cached/.terraform/modules/m/main.tf": 'locals { ns = "basket" }\n',
        "stacks/other/notes.md": 'namespace "basket"\n',
        "stacks/other/main.tf": 'locals { ns = "other" }\n',
    }
    for rel, text in files.items():
        f = root / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)
    return root / "scripts" / "maintenance-gate.py"


@pytest.mark.parametrize("batch", SCOPED_BATCHES)
@pytest.mark.parametrize("stack", ["monitoring", "lookalike", "cached", "other"])
def test_drill_scoped_stack_outside_moved_namespaces_passes(env, repo, batch, stack):
    """gate.drill-scoped (US6 scenario 7): during batch app or nice-to-have, a stack whose
    .tf and .hcl files do not name a moved namespace as a quoted string passes. An unquoted
    name, a longer name, a Markdown file and generated caches (.terragrunt-cache, .terraform)
    do not count. The gate still reads Vault once."""
    rc, out, calls = gate(env, "stack", stack, script=repo, state=drill_state(batch, ["basket", "website"]))
    assert rc == 0, out
    assert calls == ["kv get -format=json secret/maintenance"]
    assert "gate.drill-scoped" in out, "a pass during a drill says why it passed"


@pytest.mark.parametrize("batch", SCOPED_BATCHES)
@pytest.mark.parametrize("stack,ns,file", [
    ("basket", "basket", "stacks/basket/main.tf"),
    ("nested", "chess-coach", "stacks/nested/modules/app/main.tf"),
    ("mention", "basket", "stacks/mention/main.tf"),
])
def test_drill_scoped_stack_naming_a_moved_namespace_refused(env, repo, batch, stack, ns, file):
    """gate.drill-scoped (US6 scenario 7): a stack whose Terraform files name a moved namespace
    as a quoted string is refused, in any subdirectory and even in a comment; the reason
    names the batch, the namespace and the file."""
    rc, out, _ = gate(env, "stack", stack, script=repo, state=drill_state(batch, ["basket", "chess-coach"]))
    assert rc == 3, out
    assert f"refused stack {stack}" in out
    assert f"drill batch {batch}" in out
    assert ns in out and file in out
    assert "gate.drill-scoped" in out
    assert len(out.strip().splitlines()) == 1, "the reason is one line"


def test_drill_scoped_namespace_of_another_stack_name_refused(env):
    """gate.drill-scoped (US6 scenario 7, edge case): namespace `website` is made by stacks/blog,
    a stack of another name. With `website` moved the real stacks/blog is refused, and the
    real stacks/monitoring, which names no moved namespace, passes."""
    state = drill_state("app", ["website"])
    rc, out, _ = gate(env, "stack", "blog", state=state)
    assert rc == 3, out
    assert "stacks/blog/main.tf" in out
    rc, out, _ = gate(env, "stack", "monitoring", state=state)
    assert rc == 0, out


@pytest.mark.parametrize("stack", ["absent", "../blog", "blog/sub", ".", ""])
def test_drill_scoped_unknown_stack_refused(env, repo, stack):
    """gate.drill-scoped: a stack the gate cannot find under stacks/ cannot be scanned, so it
    is refused (fail closed)."""
    rc, out, _ = gate(env, "stack", stack, script=repo, state=drill_state("app", ["basket"]))
    assert rc == 3, out


@pytest.mark.parametrize("batch", SCOPED_BATCHES)
def test_drill_scoped_deploy_outside_moved_namespaces_passes(env, batch):
    """gate.drill-scoped (US6 scenario 7): a deploy into namespaces that did not move passes."""
    rc, out, calls = gate(env, "deploy", "learning/learning", "k8s-portal/k8s-portal",
                          state=drill_state(batch, ["basket"]))
    assert rc == 0, out
    assert len(calls) == 1


@pytest.mark.parametrize("batch", SCOPED_BATCHES)
def test_drill_scoped_deploy_into_moved_namespace_refused(env, batch):
    """gate.drill-scoped (US6 scenario 7): a deploy with any target in a moved namespace is
    refused, and the reason names only the moved targets."""
    rc, out, _ = gate(env, "deploy", "trading-bot/trading-bot-frontend", "basket/basket",
                      state=drill_state(batch, ["basket"]))
    assert rc == 3, out
    assert "basket/basket" in out
    assert "moved namespace basket" in out
    assert "gate.drill-scoped" in out
    assert len(out.strip().splitlines()) == 1, "the reason is one line"


@pytest.mark.parametrize("state", [
    drill_state("trial", ["basket", "website"]),
    # The trial passes before the gate reads the namespaces, so their shape does not matter.
    {"drill": {"batch": "trial"}},
    {"drill": {"batch": "trial", "namespaces": []}},
    {"drill": {"batch": "trial", "namespaces": "basket"}},
])
@pytest.mark.parametrize("args", [
    ["stack", "basket"],
    ["stack", "blog"],
    ["stack", "absent"],
    ["deploy", "basket/basket", "website/blog"],
])
def test_drill_trial_passes_every_stack_and_deploy(env, repo, args, state):
    """gate.window-wide, gate.drill-scoped: `drill trial` gates nothing, since a Twin trial
    changes nothing in Sofia. Every stack passes, even one naming a namespace the trial
    copied or one the gate could not scan, and so does every deploy. The gate still reads
    Vault once and says why it passed."""
    rc, out, calls = gate(env, *args, script=repo, state=state)
    assert rc == 0, out
    assert calls == ["kv get -format=json secret/maintenance"]
    assert "drill batch trial is open and gates nothing" in out
    assert "gate.drill-scoped" in out


@pytest.mark.parametrize("state", [
    drill_state("outage", ["basket"]),
    {"started_at": "2027-01-01T20:00:00Z", "set": {"apps": []}},
    {"drill": None},
])
@pytest.mark.parametrize("args", [["stack", "monitoring"], ["deploy", "learning/learning"]])
def test_drill_outage_or_real_window_refuses_everything(env, args, state):
    """gate.window-wide, gate.drill-scoped: the outage batch and a real window (no drill key)
    refuse every stack and every deploy, as before drills existed."""
    rc, out, _ = gate(env, *args, state=state)
    assert rc == 3, out
    assert "gate.window-wide" in out
    assert "a maintenance window is open" in out


@pytest.mark.parametrize("state", [
    "",
    "{not json",
    "[]",
    {"drill": "app"},
    {"drill": {"batch": "app"}},
    {"drill": {"namespaces": ["basket"]}},
    {"drill": {"batch": "soak", "namespaces": ["basket"]}},
    {"drill": {"batch": "app", "namespaces": []}},
    {"drill": {"batch": "app", "namespaces": "basket"}},
    {"drill": {"batch": "app", "namespaces": ["basket", 7]}},
    {"drill": {"batch": "app", "namespaces": ['bas"ket']}},
    {"drill": {"batch": "app", "namespaces": ["Basket"]}},
])
@pytest.mark.parametrize("args", [["stack", "monitoring"], ["deploy", "learning/learning"]])
def test_drill_state_unreadable_refuses_everything(env, args, state):
    """gate.drill-scoped, gate.window-wide: with the marker set, a state the gate cannot parse
    or a drill key of the wrong shape refuses everything (fail closed)."""
    rc, out, _ = gate(env, *args, state=state)
    assert rc == 3, out
    assert "unreadable" in out
    assert "gate.window-wide" in out


def test_drill_state_ignored_when_marker_clear(env):
    """gate.window-wide: a clear marker passes without reading the state."""
    rc, out, _ = gate(env, "stack", "blog", vault="unset")
    assert rc == 0, out
