#!/usr/bin/env python3
"""Tests for scripts/maintenance-gate.py, the fail-closed deploy gate.

Spec 005 marker.fail-closed (User Story 4, scenarios 1-3): scripts/tg and
first-party-deploy refuse a listed app, and the cloudflared stack, when either
maintenance marker is set or cannot be read.

Run: python3 -m pytest -q scripts/maintenance_gate_test.py

Hermetic: a fake `vault` on PATH answers from FAKE_VAULT_MARKER and logs every
call, and a local http.server stands in for the Cloudflare API. Both record
what they receive, so a test can assert that an unlisted target made no
outside call at all.
"""
import http.server
import importlib.util
import json
import os
import subprocess
import threading
from pathlib import Path

import pytest

SCRIPTS_DIR = Path(__file__).resolve().parent
GATE = SCRIPTS_DIR / "maintenance-gate.py"
REAL_LIST = SCRIPTS_DIR.parent / "maintenance-apps.yaml"

ACCOUNT = "acct0123"
NS_ID = "ns0123"
TITLE = "maintenance-marker"
EMAIL = "gate-test@example.test"
API_KEY = "fake-global-key-0123"

# Same shape as maintenance-apps.yaml: `marker` and `apps` block style, other
# sections in any style, nested lists the reader must step over.
LIST_FIXTURE = f"""\
# Listed apps for planned maintenance (fixture).
marker:
  vault_path: secret/maintenance
  kv_namespace_title: {TITLE}   # created by the cloudflared stack
  kv_key: active
  cloudflare_account_id: "{ACCOUNT}"
precision:
  node: dell-worker
  resolvers: [1.1.1.1, 8.8.8.8]
tunnels:
  sof: {{namespace: cloudflared, deployment: cloudflared}}
  com:
    namespace: tatkovagradina
    deployment: cloudflared
apps:
  - namespace: vaultwarden
    deployment: vaultwarden
    stack: vaultwarden
    tunnel: sof
    hosts: [vaultwarden.viktorbarzin.me]
    host_port: 18081
    allow:
      - mail.viktorbarzin.me
  - namespace: tatkovagradina
    deployment: tatkovagradina
    stack: 'tatkovagradina'
    tunnel: com
    hosts:
    - tatkovagradina.com
    - www.tatkovagradina.com
    allow:
      - namespace: not-an-app
        stack: not-a-stack
"""

FAKE_VAULT = """\
#!/usr/bin/env python3
import os, sys
with open(os.environ["FAKE_VAULT_LOG"], "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\\n")
args = sys.argv[1:]
if args[-1] == "secret/platform" and "-field=cloudflare_api_key" in args:
    print(os.environ["FAKE_API_KEY"])
    sys.exit(0)
mode = os.environ["FAKE_VAULT_MARKER"]
if mode == "set":
    print('{"data": {"data": {"active": "true", "started_at": "2026-12-21T10:00:00Z"}}}')
elif mode == "unset":
    print('{"data": {"data": {"active": "false"}}}')
elif mode == "absent":
    sys.stderr.write("No value found at secret/data/maintenance\\n")
    sys.exit(2)
elif mode == "garbled":
    print('{"data": {"data": {"active": "maybe"}}}')
else:
    sys.stderr.write("Error making API request. Code: 503\\n")
    sys.exit(1)
"""


class FakeCloudflare(http.server.BaseHTTPRequestHandler):
    """Answers the two GETs the gate makes, per server.mode."""

    def do_GET(self):  # noqa: N802 (http.server API)
        srv = self.server
        srv.requests.append({
            "path": self.path,
            "email": self.headers.get("X-Auth-Email"),
            "key": self.headers.get("X-Auth-Key"),
        })
        mode = srv.mode
        base = f"/client/v4/accounts/{ACCOUNT}/storage/kv/namespaces"
        if self.path == f"{base}?per_page=100":
            if mode in ("list403", "list401", "list429"):
                return self._send(int(mode[4:]), b'{"success": false}')
            title = "something-else" if mode.startswith("notitle") else TITLE
            pages = 2 if mode == "notitle_paged" else 1
            body = {"success": True, "result": [
                {"id": "other", "title": "outage-cache"},
                {"id": NS_ID, "title": title},
            ], "result_info": {"page": 1, "total_pages": pages}}
            return self._send(200, json.dumps(body).encode())
        if self.path == f"{base}/{NS_ID}/values/active":
            if mode == "set":
                return self._send(200, b"true")
            if mode == "value429":
                return self._send(429, b'{"success": false}')
            if mode == "value500":
                return self._send(500, b"oops")
            return self._send(404, b'{"success": false, "errors": [{"code": 10009}]}')
        return self._send(400, b"unexpected path")

    def _send(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


@pytest.fixture()
def cf():
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeCloudflare)
    srv.mode = "clear"
    srv.requests = []
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    yield srv
    srv.shutdown()
    srv.server_close()


@pytest.fixture()
def env(tmp_path, cf):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    vault = bindir / "vault"
    vault.write_text(FAKE_VAULT)
    vault.chmod(0o755)
    lst = tmp_path / "maintenance-apps.yaml"
    lst.write_text(LIST_FIXTURE)
    tfvars = tmp_path / "config.tfvars"
    tfvars.write_text(f'nfs_server = "192.168.1.127"\ncloudflare_email      = "{EMAIL}"\n')
    return {
        "PATH": f"{bindir}:/usr/bin:/bin",
        "FAKE_VAULT_LOG": str(tmp_path / "vault_calls.txt"),
        "FAKE_VAULT_MARKER": "unset",
        "FAKE_API_KEY": API_KEY,
        "MAINTENANCE_LIST": str(lst),
        "MAINTENANCE_TFVARS": str(tfvars),
        "MAINTENANCE_CF_API": f"http://127.0.0.1:{cf.server_address[1]}/client/v4",
    }


def gate(env, *args, vault="unset"):
    e = dict(env, FAKE_VAULT_MARKER=vault)
    p = subprocess.run(["python3", str(GATE), *args], env=e, capture_output=True, text=True, timeout=60)
    log = Path(env["FAKE_VAULT_LOG"])
    calls = log.read_text().splitlines() if log.exists() else []
    return p.returncode, p.stdout + p.stderr, calls


# ── Unlisted targets ──

def test_unlisted_stack_exits_at_once_with_no_calls(env, cf):
    """marker.fail-closed: an unlisted stack passes without reading any marker."""
    rc, out, calls = gate(env, "stack", "monitoring", vault="error")
    assert rc == 0, out
    assert calls == []
    assert cf.requests == []


def test_unlisted_deploy_target_exits_at_once_with_no_calls(env, cf):
    """marker.fail-closed: an unlisted Deployment passes without reading any marker."""
    rc, out, calls = gate(env, "deploy", "learning/learning", "k8s-portal/k8s-portal", vault="error")
    assert rc == 0, out
    assert calls == []
    assert cf.requests == []


def test_nested_keys_are_not_listed(env, cf):
    """marker.fail-closed: keys under an app's own lists do not make a stack listed."""
    rc, out, calls = gate(env, "stack", "not-a-stack", vault="set")
    assert rc == 0, out
    assert calls == []


# ── Listed targets: refusals ──

def test_listed_stack_refused_when_vault_marker_set(env, cf):
    """marker.fail-closed (US4 scenario 1): Vault marker set refuses a listed stack."""
    rc, out, _ = gate(env, "stack", "vaultwarden", vault="set")
    assert rc == 3, out
    assert "secret/maintenance" in out
    assert len(out.strip().splitlines()) == 1, "the reason is one line"


def test_listed_stack_refused_when_kv_marker_set(env, cf):
    """marker.fail-closed (US4 scenario 1): KV marker set refuses even when Vault says clear."""
    cf.mode = "set"
    rc, out, _ = gate(env, "stack", "tatkovagradina", vault="unset")
    assert rc == 3, out
    assert "KV" in out
    assert len(cf.requests) == 2


@pytest.mark.parametrize("vault", ["error", "garbled"])
def test_listed_stack_refused_when_vault_unreadable(env, cf, vault):
    """marker.fail-closed (US4 scenario 2): an unreadable Vault marker refuses."""
    rc, out, _ = gate(env, "stack", "vaultwarden", vault=vault)
    assert rc == 3, out
    assert "unreadable" in out
    assert cf.requests == [], "a refusal from Vault spends no Cloudflare call"


@pytest.mark.parametrize("mode,status", [("list403", "403"), ("list401", "401"), ("list429", "429")])
def test_listed_stack_refused_on_kv_auth_or_rate_limit(env, cf, mode, status):
    """marker.fail-closed (US4 scenario 2): 401/403/429 from Cloudflare refuses, prints the status, stops."""
    cf.mode = mode
    rc, out, _ = gate(env, "stack", "vaultwarden")
    assert rc == 3, out
    assert status in out
    assert len(cf.requests) == 1, "one attempt, no second call after an auth or rate-limit answer"


@pytest.mark.parametrize("mode,needle", [("value429", "429"), ("value500", "500")])
def test_listed_stack_refused_on_kv_value_error(env, cf, mode, needle):
    """marker.fail-closed (US4 scenario 2): any value status but 200 or 404 refuses."""
    cf.mode = mode
    rc, out, _ = gate(env, "stack", "vaultwarden")
    assert rc == 3, out
    assert needle in out


@pytest.mark.parametrize("stack", ["vaultwarden", "cloudflared"])
def test_missing_kv_namespace_with_vault_clear_passes(env, cf, stack):
    """marker.fail-closed (bootstrap): the KV namespace does not exist until cloudflared is
    applied, and start sets Vault before it can set KV. So a missing namespace with a clear
    Vault marker cannot be an open window, and cloudflared can create the namespace."""
    cf.mode = "notitle"
    rc, out, _ = gate(env, "stack", stack, vault="absent")
    assert rc == 0, out
    assert f"KV namespace {TITLE} does not exist" in out
    assert len(cf.requests) == 1, "no value read without a namespace"


def test_missing_kv_namespace_with_vault_set_refuses(env, cf):
    """marker.fail-closed: a namespace deleted mid-window still refuses through Vault."""
    cf.mode = "notitle"
    rc, out, _ = gate(env, "stack", "cloudflared", vault="set")
    assert rc == 3, out
    assert cf.requests == []


def test_missing_kv_namespace_in_partial_listing_refuses(env, cf):
    """marker.fail-closed (US4 scenario 2): when the namespace list has more pages, a title
    absent from page 1 is unknown, not missing, so the marker is unreadable."""
    cf.mode = "notitle_paged"
    rc, out, _ = gate(env, "stack", "vaultwarden")
    assert rc == 3, out
    assert "unreadable" in out


def test_listed_stack_refused_when_cloudflare_unreachable(env, cf):
    """marker.fail-closed (US4 scenario 2): no answer from Cloudflare refuses."""
    env = dict(env, MAINTENANCE_CF_API="http://127.0.0.1:9/client/v4")
    rc, out, _ = gate(env, "stack", "vaultwarden")
    assert rc == 3, out


def test_listed_stack_refused_when_tfvars_locked(env, cf, tmp_path):
    """marker.fail-closed: without the Cloudflare email (git-crypt locked) the KV marker is unreadable."""
    Path(env["MAINTENANCE_TFVARS"]).write_bytes(b"\x00GITCRYPT\x00\x01\x02")
    rc, out, _ = gate(env, "stack", "vaultwarden")
    assert rc == 3, out
    assert "config.tfvars" in out
    assert cf.requests == []


BROKEN_LIST = (LIST_FIXTURE.split("apps:")[0]
               + "apps: [{namespace: vaultwarden, deployment: vaultwarden, stack: vaultwarden}]\n")


def test_broken_list_passes_an_unrelated_stack(env, cf, tmp_path):
    """marker.fail-closed: a style mistake in the list must not block the 100+ unlisted
    stacks. An unrelated stack passes with a warning and no outside call."""
    lst = tmp_path / "broken.yaml"
    lst.write_text(BROKEN_LIST)
    rc, out, calls = gate(dict(env, MAINTENANCE_LIST=str(lst)), "stack", "monitoring")
    assert rc == 0, out
    assert "broken.yaml" in out
    assert calls == [] and cf.requests == []


@pytest.mark.parametrize("args", [("stack", "vaultwarden"), ("stack", "cloudflared"),
                                  ("deploy", "vaultwarden/vaultwarden")])
def test_broken_list_refuses_a_stack_it_names(env, cf, tmp_path, args):
    """marker.fail-closed: with an unreadable list, cloudflared and any stack or namespace
    the raw text names are refused outright."""
    lst = tmp_path / "broken.yaml"
    lst.write_text(BROKEN_LIST)
    rc, out, calls = gate(dict(env, MAINTENANCE_LIST=str(lst)), *args, vault="unset")
    assert rc == 3, out
    assert calls == [] and cf.requests == []


def test_missing_list_refuses_only_cloudflared(env, cf, tmp_path):
    """marker.fail-closed: without the list only cloudflared is known to be listed."""
    env = dict(env, MAINTENANCE_LIST=str(tmp_path / "nope.yaml"))
    rc, out, _ = gate(env, "stack", "monitoring")
    assert rc == 0, out
    assert "nope.yaml" in out
    rc, out, _ = gate(env, "stack", "cloudflared")
    assert rc == 3, out


def test_cloudflared_is_always_listed(env, cf, tmp_path):
    """marker.fail-closed (US4 scenario 1): the cloudflared stack is refused even with no apps listed."""
    lst = tmp_path / "empty.yaml"
    lst.write_text(LIST_FIXTURE.split("apps:")[0] + "apps: []\n")
    rc, out, _ = gate(dict(env, MAINTENANCE_LIST=str(lst)), "stack", "cloudflared", vault="set")
    assert rc == 3, out


# ── Listed targets: allowed ──

@pytest.mark.parametrize("vault", ["unset", "absent"])
def test_listed_stack_allowed_when_both_markers_clear(env, cf, vault):
    """marker.fail-closed: both markers clear lets a listed stack through."""
    rc, out, calls = gate(env, "stack", "vaultwarden", vault=vault)
    assert rc == 0, out
    assert len(calls) == 2, calls
    assert len(cf.requests) == 2
    for r in cf.requests:
        assert r["email"] == EMAIL
        assert r["key"] == API_KEY
    assert not any(API_KEY in c for c in calls), "the key never reaches a command line"


# ── Deploy mode ──

def test_deploy_listed_target_refused_when_marker_set(env, cf):
    """marker.fail-closed (US4 scenario 3): first-party-deploy of a listed app is refused."""
    rc, out, _ = gate(env, "deploy", "learning/learning", "vaultwarden/vaultwarden", vault="set")
    assert rc == 3, out
    assert "vaultwarden/vaultwarden" in out


def test_deploy_listed_target_allowed_when_clear(env, cf):
    """marker.fail-closed (US4 scenario 3): with both markers clear a listed app deploys."""
    rc, out, _ = gate(env, "deploy", "tatkovagradina/tatkovagradina")
    assert rc == 0, out


def test_deploy_needs_namespace_slash_deployment(env, cf):
    """marker.fail-closed: a malformed target is a usage error, never a pass."""
    rc, out, calls = gate(env, "deploy", "vaultwarden")
    assert rc == 2, out
    assert calls == []


@pytest.mark.parametrize("args", [[], ["stack"], ["deploy"], ["nuke", "x"], ["stack", "a", "b"],
                                  ["listed"], ["listed", "deploy"], ["listed", "x", "y"]])
def test_usage_errors(env, cf, args):
    """marker.fail-closed: bad usage exits 2 and calls nothing."""
    rc, out, calls = gate(env, *args)
    assert rc == 2, out
    assert calls == []


# ── Listed mode (credential-free pre-check for CI) ──

def test_listed_mode_prints_only_listed_targets_with_no_calls(env, cf):
    """marker.fail-closed (US4 scenario 3): `listed deploy` reads only the list, so the CI
    step logs in to Vault only when a listed app is among the targets."""
    rc, out, calls = gate(env, "listed", "deploy", "learning/learning", "vaultwarden/vaultwarden",
                          vault="error")
    assert rc == 0, out
    assert out.split() == ["vaultwarden/vaultwarden"]
    assert calls == [] and cf.requests == []


def test_listed_mode_prints_nothing_for_unlisted(env, cf):
    """marker.fail-closed: no listed target means empty output and exit 0."""
    rc, out, calls = gate(env, "listed", "deploy", "trading-bot/trading-bot-workers", vault="error")
    assert rc == 0, out
    assert out == ""
    assert calls == [] and cf.requests == []


def test_listed_mode_with_broken_list_keeps_named_targets(env, cf, tmp_path):
    """marker.fail-closed: a broken list keeps a target the raw text names, so the full gate
    still sees it and refuses."""
    lst = tmp_path / "broken.yaml"
    lst.write_text(BROKEN_LIST)
    rc, out, _ = gate(dict(env, MAINTENANCE_LIST=str(lst)), "listed", "deploy",
                      "vaultwarden/vaultwarden", "learning/learning")
    assert rc == 0, out
    assert "vaultwarden/vaultwarden" in out.split()
    assert "learning/learning" not in out.split()


# ── The line reader ──

def _load_gate():
    spec = importlib.util.spec_from_file_location("maintenance_gate", GATE)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _yaml_view(text):
    yaml = pytest.importorskip("yaml")
    doc = yaml.safe_load(text)
    marker = {k: str(v) for k, v in doc["marker"].items() if not isinstance(v, (dict, list))}
    apps = [(a["namespace"], a["deployment"], a["stack"]) for a in doc["apps"] or []]
    return marker, apps


def _reader_view(text):
    parsed = _load_gate().parse_list(text)
    return parsed.marker, [(a.namespace, a.deployment, a.stack) for a in parsed.apps]


def test_line_reader_agrees_with_pyyaml_on_fixture():
    """marker.fail-closed: the stdlib reader sees the same marker and apps as PyYAML."""
    assert _reader_view(LIST_FIXTURE) == _yaml_view(LIST_FIXTURE)


def test_line_reader_agrees_with_pyyaml_on_real_list():
    """marker.fail-closed: the stdlib reader sees the same marker and apps as PyYAML in maintenance-apps.yaml."""
    if not REAL_LIST.exists():
        pytest.skip(f"{REAL_LIST} is not written yet (cli-twin owns it)")
    text = REAL_LIST.read_text()
    reader = _reader_view(text)
    assert reader == _yaml_view(text)
    assert reader[1], "the real list names at least one app"


def test_line_reader_rejects_flow_style_apps():
    """marker.fail-closed: a list the reader cannot follow is an error, never an empty list."""
    mod = _load_gate()
    with pytest.raises(mod.ListError):
        mod.parse_list("marker:\n  vault_path: a\n  kv_namespace_title: b\n  kv_key: c\n"
                       "apps: [{namespace: x, deployment: y, stack: z}]\n")


def test_line_reader_rejects_app_without_stack():
    """marker.fail-closed: an entry missing a key is an error."""
    mod = _load_gate()
    with pytest.raises(mod.ListError):
        mod.parse_list("marker:\n  vault_path: a\n  kv_namespace_title: b\n  kv_key: c\n"
                       "apps:\n  - namespace: x\n    deployment: y\n")
