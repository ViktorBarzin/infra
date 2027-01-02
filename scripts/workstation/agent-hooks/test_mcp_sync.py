"""Tests for mcp_sync.py, which keeps ~/.agents/mcp.json as the one MCP list of a
user and copies it to Claude (~/.claude.json, through the claude CLI), Codex
(the [mcp_servers.*] tables of ~/.codex/config.toml) and Pi (a symlink).

Each test runs the script as a subprocess against a temporary HOME, with
mcp-fixtures/fake-claude standing in for the claude CLI.
"""
import fcntl
import json
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import time
import tomllib

import pytest

HERE = pathlib.Path(__file__).resolve().parent
SYNC = HERE / "mcp_sync.py"
FIXTURES = HERE / "mcp-fixtures"
SECRETS = (
    "fake-secret-notes-token",
    "fake-secret-memory-token",
    "fake-secret-paperless-token",
    "fake-secret-ipam-token",
    "fake-secret-ha-path",
)


@pytest.fixture
def home(tmp_path):
    h = tmp_path / "home"
    (h / ".codex").mkdir(parents=True)
    shutil.copy(FIXTURES / "claude.json", h / ".claude.json")
    shutil.copy(FIXTURES / "codex-config.toml", h / ".codex" / "config.toml")
    fake = tmp_path / "claude"
    shutil.copy(FIXTURES / "fake-claude", fake)
    fake.chmod(0o755)
    return h


def run(home, *extra, env_extra=None, wait=True):
    env = dict(os.environ, HOME=str(home))
    env.update(env_extra or {})
    cmd = [sys.executable, str(SYNC), "--home", str(home), "--claude-bin", str(home.parent / "claude"), *extra]
    if not wait:
        return subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60)


def source(home):
    return json.loads((home / ".agents" / "mcp.json").read_text())["mcpServers"]


def write_source(home, servers):
    path = home / ".agents" / "mcp.json"
    doc = json.loads(path.read_text())
    doc["mcpServers"] = servers
    path.write_text(json.dumps(doc, indent=2) + "\n")


def claude(home):
    return json.loads((home / ".claude.json").read_text()).get("mcpServers", {})


def codex(home):
    return tomllib.loads((home / ".codex" / "config.toml").read_text()).get("mcp_servers", {})


def calls(home):
    log = home / ".fake-claude-calls.jsonl"
    if not log.exists():
        return []
    return [json.loads(line) for line in log.read_text().splitlines()]


def non_mcp_sections(text):
    """(header, body) of every table outside mcp_servers, plus the preamble.

    A body drops its trailing blank and comment lines, which describe the next
    table rather than this one.
    """
    sections, header, body = [], None, []
    for line in text.splitlines():
        if line.startswith("["):
            sections.append((header, body))
            header, body = line, []
        else:
            body.append(line)
    sections.append((header, body))
    out = []
    for header, body in sections:
        if header is not None and header.startswith("[mcp_servers"):
            continue
        while body and (not body[-1].strip() or body[-1].lstrip().startswith("#")):
            body = body[:-1]
        out.append((header, body))
    return out


def test_first_run_imports_every_harness_server_and_drops_retired_ones(home):
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert set(source(home)) == {
        "google_workspace", "playwright", "notes",  # from Claude
        "paperless-mcp", "phpipam", "grafana",  # from Codex
        "context7",  # seeded default
    }
    assert set(claude(home)) == set(source(home))
    assert set(codex(home)) == set(source(home))
    assert "claude: removed retired tl-inbox" in r.stdout
    assert "codex: removed retired ha" in r.stdout
    assert "codex: removed retired claude_memory" in r.stdout
    assert "source: imported notes from claude" in r.stdout
    assert "source: imported phpipam from codex" in r.stdout
    assert "source: added default context7" in r.stdout
    # Claude needs a type on an url server; Codex keeps keys it alone knows.
    assert claude(home)["context7"] == {"type": "http", "url": "https://mcp.context7.com/mcp"}
    assert codex(home)["context7"] == {"url": "https://mcp.context7.com/mcp"}
    assert codex(home)["paperless-mcp"]["startup_timeout_sec"] == 30
    assert codex(home)["phpipam"]["tools"] == {"list_subnets": {"approval_mode": "approve"}}
    state = json.loads((home / ".agents" / ".mcp-synced.json").read_text())
    assert set(state["claude"]) == set(state["codex"]) == set(source(home))
    assert set(state["seededDefaults"]) == {"playwright", "context7"}


def test_source_is_mode_600_and_pi_file_is_a_symlink_to_it(home):
    assert run(home).returncode == 0
    src = home / ".agents" / "mcp.json"
    assert stat.S_IMODE(src.stat().st_mode) == 0o600
    pi = home / ".pi" / "agent" / "mcp.json"
    assert pi.is_symlink() and pi.resolve() == src.resolve()
    src.chmod(0o644)
    r = run(home)
    assert r.returncode == 0
    assert stat.S_IMODE(src.stat().st_mode) == 0o600
    assert r.stdout == "source: set mode 600\n"


def test_codex_config_outside_mcp_servers_survives_byte_for_byte(home):
    before = (home / ".codex" / "config.toml").read_text()
    assert run(home).returncode == 0
    after = (home / ".codex" / "config.toml").read_text()
    assert non_mcp_sections(after) == non_mcp_sections(before)
    for comment in (
        "# Codex config for the test user. Lines outside mcp_servers must survive.",
        "# The TUI section sits between mcp tables on purpose.",
        "# hook trust state written by codex",
        "# phpipam talks to the IPAM API",  # its server did not change
    ):
        assert comment in after
    assert "# Home Assistant, retired" not in after
    assert "fake-secret-ha-path" not in after and "fake-secret-memory-token" not in after
    rest = {k: v for k, v in tomllib.loads(after).items() if k != "mcp_servers"}
    assert rest == {k: v for k, v in tomllib.loads(before).items() if k != "mcp_servers"}


def test_second_run_prints_nothing_and_changes_nothing(home):
    assert run(home).returncode == 0
    files = [home / ".agents" / "mcp.json", home / ".claude.json", home / ".codex" / "config.toml",
             home / ".agents" / ".mcp-synced.json"]
    snapshot = [(f.read_bytes(), f.stat().st_mtime_ns) for f in files]
    n_calls = len(calls(home))
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert r.stdout == ""
    assert [(f.read_bytes(), f.stat().st_mtime_ns) for f in files] == snapshot
    assert len(calls(home)) == n_calls


def test_codex_bearer_and_env_headers_round_trip_through_the_source(home):
    assert run(home).returncode == 0
    assert source(home)["grafana"]["headers"] == {
        "X-Org": "${GRAFANA_ORG}",
        "Authorization": "Bearer ${GRAFANA_TOKEN}",
    }
    assert codex(home)["grafana"] == {
        "url": "https://grafana.example/mcp",
        "bearer_token_env_var": "GRAFANA_TOKEN",
        "env_http_headers": {"X-Org": "GRAFANA_ORG"},
    }
    servers = source(home)
    servers["shell-env"] = {"command": "/bin/srv", "env": {"TOKEN": "${TOKEN}", "MODE": "ro"}}
    write_source(home, servers)
    assert run(home).returncode == 0
    assert codex(home)["shell-env"] == {"command": "/bin/srv", "env": {"MODE": "ro"}, "env_vars": ["TOKEN"]}


def test_new_claude_server_is_imported_and_copied_to_codex(home):
    assert run(home).returncode == 0
    doc = json.loads((home / ".claude.json").read_text())
    doc["mcpServers"]["sentry"] = {"type": "http", "url": "https://mcp.sentry.dev/mcp"}
    (home / ".claude.json").write_text(json.dumps(doc))
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert source(home)["sentry"] == {"type": "http", "url": "https://mcp.sentry.dev/mcp"}
    assert codex(home)["sentry"] == {"url": "https://mcp.sentry.dev/mcp"}
    assert r.stdout == "source: imported sentry from claude\ncodex: added sentry\n"


def test_server_deleted_from_source_is_removed_from_claude_and_codex(home):
    assert run(home).returncode == 0
    servers = source(home)
    del servers["phpipam"]
    write_source(home, servers)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "phpipam" not in source(home)
    assert "phpipam" not in claude(home) and "phpipam" not in codex(home)
    assert "claude: removed phpipam" in r.stdout and "codex: removed phpipam" in r.stdout
    assert "phpipam" not in json.loads((home / ".agents" / ".mcp-synced.json").read_text())["codex"]
    assert run(home).stdout == ""


def test_default_is_seeded_once_and_its_deletion_is_kept(home):
    assert run(home).returncode == 0
    servers = source(home)
    del servers["context7"]
    write_source(home, servers)
    r = run(home)
    assert r.returncode == 0
    assert "context7" not in source(home)
    assert "context7" not in claude(home) and "context7" not in codex(home)
    assert run(home).stdout == ""
    assert "context7" not in source(home)


def test_enabled_false_keeps_a_server_only_in_the_source(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["paperless-mcp"]["enabled"] = False
    write_source(home, servers)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert source(home)["paperless-mcp"]["enabled"] is False
    assert "paperless-mcp" not in claude(home) and "paperless-mcp" not in codex(home)
    servers = source(home)
    del servers["paperless-mcp"]["enabled"]
    write_source(home, servers)
    assert run(home).returncode == 0
    assert "paperless-mcp" in claude(home) and "paperless-mcp" in codex(home)


def test_pi_only_fields_are_dropped_for_claude_and_codex(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["docs"] = {
        "url": "https://docs.example/mcp",
        "description": "Search the docs",
        "exposure": "direct",
        "toolExposure": {"search": "direct"},
    }
    write_source(home, servers)
    assert run(home).returncode == 0
    assert claude(home)["docs"] == {"type": "http", "url": "https://docs.example/mcp"}
    assert codex(home)["docs"] == {"url": "https://docs.example/mcp"}


def test_codex_skips_a_header_it_cannot_express_and_keeps_the_server_elsewhere(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["templated"] = {"url": "https://t.example/mcp", "headers": {"X-Key": "key-${API_KEY}"}}
    servers["computed"] = {"url": "https://c.example/mcp", "headers": {"Authorization": "!gh auth token"}}
    write_source(home, servers)
    for _ in range(2):  # the skip repeats on every run and never deletes
        r = run(home)
        assert r.returncode == 0, r.stderr
        assert "codex: skipped templated: header X-Key" in r.stderr
        assert "codex: skipped computed: header Authorization" in r.stderr
        assert "templated" in source(home) and "computed" in source(home)
        assert claude(home)["templated"]["headers"] == {"X-Key": "key-${API_KEY}"}
        assert "templated" not in codex(home) and "computed" not in codex(home)
    assert "!gh" not in r.stderr and "API_KEY" not in r.stderr


def test_codex_entry_of_a_skipped_server_is_left_alone(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["paperless-mcp"]["headers"] = {"Authorization": "Bearer ${PAPERLESS}-x"}
    write_source(home, servers)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "codex: skipped paperless-mcp" in r.stderr
    assert codex(home)["paperless-mcp"]["http_headers"] == {"Authorization": "Bearer fake-secret-paperless-token"}
    assert claude(home)["paperless-mcp"]["headers"] == {"Authorization": "Bearer ${PAPERLESS}-x"}
    assert "paperless-mcp" in source(home)


def test_sse_server_stays_in_source_and_claude_and_is_skipped_for_codex(home):
    doc = json.loads((home / ".claude.json").read_text())
    doc["mcpServers"]["legacy"] = {"type": "sse", "url": "https://legacy.example/sse"}
    (home / ".claude.json").write_text(json.dumps(doc))
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert source(home)["legacy"] == {"type": "sse", "url": "https://legacy.example/sse"}
    assert claude(home)["legacy"] == {"type": "sse", "url": "https://legacy.example/sse"}
    assert "legacy" not in codex(home)
    assert "codex: skipped legacy" in r.stderr


def test_changed_server_is_rewritten_in_claude_by_remove_then_add(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["playwright"] = {"command": "/usr/local/bin/tl-browser", "args": ["--headless"]}
    write_source(home, servers)
    before = len(calls(home))
    r = run(home)
    assert r.returncode == 0, r.stderr
    new = calls(home)[before:]
    assert [c["argv"] for c in new] == [
        ["mcp", "remove", "--scope", "user", "playwright"],
        ["mcp", "add-json", "--scope", "user", "playwright", "-"],
    ]
    assert json.loads(new[1]["stdin"]) == {
        "type": "stdio", "command": "/usr/local/bin/tl-browser", "args": ["--headless"], "env": {},
    }
    assert codex(home)["playwright"] == {"command": "/usr/local/bin/tl-browser", "args": ["--headless"]}
    assert "claude: updated playwright" in r.stdout and "codex: updated playwright" in r.stdout


def test_codex_update_keeps_the_comment_above_and_codex_only_keys(home):
    assert run(home).returncode == 0
    servers = source(home)
    servers["phpipam"]["env"]["PHPIPAM_URL"] = "https://ipam2.example/api"
    write_source(home, servers)
    before = (home / ".codex" / "config.toml").read_text()
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "codex: updated phpipam" in r.stdout
    after = (home / ".codex" / "config.toml").read_text()
    assert "# phpipam talks to the IPAM API\n[mcp_servers.phpipam]\n" in after
    assert codex(home)["phpipam"]["env"]["PHPIPAM_URL"] == "https://ipam2.example/api"
    assert codex(home)["phpipam"]["tools"] == {"list_subnets": {"approval_mode": "approve"}}
    assert non_mcp_sections(after) == non_mcp_sections(before)


def test_no_secret_reaches_claude_argv_or_output(home):
    r = run(home)
    assert r.returncode == 0, r.stderr
    recorded = calls(home)
    assert recorded
    argv_text = json.dumps([c["argv"] for c in recorded])
    stdin_text = "".join(c["stdin"] for c in recorded)
    for secret in SECRETS:
        assert secret not in argv_text
        assert secret not in r.stdout and secret not in r.stderr
    assert "fake-secret-paperless-token" in stdin_text
    assert "fake-secret-ipam-token" in stdin_text


def test_real_pi_file_is_merged_into_the_source_before_it_becomes_a_link(home):
    pi = home / ".pi" / "agent" / "mcp.json"
    pi.parent.mkdir(parents=True)
    pi.write_text(json.dumps({
        "autoEnableCodemode": False,
        "mcpServers": {"pi-only": {"command": "/bin/pi-srv"}, "ha": {"url": "https://ha.example/x"}},
    }))
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert pi.is_symlink()
    doc = json.loads((home / ".agents" / "mcp.json").read_text())
    assert doc["autoEnableCodemode"] is False
    assert doc["mcpServers"]["pi-only"] == {"command": "/bin/pi-srv"}
    assert "ha" not in doc["mcpServers"]
    assert "pi-only" in claude(home) and "pi-only" in codex(home)
    backup = pi.with_name("mcp.json.pre-agents-sync")
    assert json.loads(backup.read_text())["mcpServers"]["pi-only"] == {"command": "/bin/pi-srv"}


def test_dry_run_reports_changes_and_writes_nothing(home):
    before = {p: p.read_bytes() for p in (home / ".claude.json", home / ".codex" / "config.toml")}
    r = run(home, "--dry-run")
    assert r.returncode == 0, r.stderr
    assert "[dry-run] claude: removed retired tl-inbox" in r.stdout
    assert "[dry-run] codex: added context7" in r.stdout
    assert {p: p.read_bytes() for p in before} == before
    assert not (home / ".agents").exists() and not (home / ".pi").exists()
    assert calls(home) == []


def test_invalid_source_exits_1_and_leaves_every_file_untouched(home):
    (home / ".agents").mkdir()
    (home / ".agents" / "mcp.json").write_text("{ not json")
    before = {p: p.read_bytes() for p in (home / ".claude.json", home / ".codex" / "config.toml")}
    r = run(home)
    assert r.returncode == 1
    assert "mcp.json" in r.stderr
    assert {p: p.read_bytes() for p in before} == before
    assert (home / ".agents" / "mcp.json").read_text() == "{ not json"
    assert calls(home) == []


def test_failed_claude_add_exits_1_and_is_retried_next_run(home):
    r = run(home, env_extra={"FAKE_CLAUDE_FAIL_ADD": "context7"})
    assert r.returncode == 1
    assert "claude: could not add context7: simulated failure" in r.stderr
    assert "claude: added context7" not in r.stdout
    assert "context7" not in claude(home)
    assert "context7" in codex(home)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "context7" in claude(home)
    assert r.stdout == "claude: added context7\n"


def test_a_claude_error_that_echoes_the_entry_never_prints_its_secrets(home):
    assert run(home).returncode == 0
    servers = source(home)
    name = next(n for n, e in servers.items() if any(v in json.dumps(e) for v in SECRETS))
    key = "headers" if "headers" in servers[name] else "env"
    servers[name] = {**servers[name], key: {**servers[name].get(key, {}), "X_CHANGED": "1"}}
    write_source(home, servers)
    r = run(home, env_extra={"FAKE_CLAUDE_FAIL_ECHO": name})
    assert r.returncode == 1
    assert f"claude: could not add {name}: Invalid configuration" in r.stderr
    for secret in SECRETS:
        assert secret not in r.stdout + r.stderr


def test_a_missing_claude_cli_is_one_error_and_changes_are_retried(home):
    missing = home.parent / "no-such-claude"
    cmd = [sys.executable, str(SYNC), "--home", str(home), "--claude-bin", str(missing)]
    r = subprocess.run(cmd, env=dict(os.environ, HOME=str(home)), capture_output=True, text=True, timeout=60)
    assert r.returncode == 1
    errors = [line for line in r.stderr.splitlines() if "error" in line]
    assert len(errors) == 1, r.stderr
    assert str(missing) in errors[0]
    assert "claude:" not in r.stdout
    assert "context7" in codex(home)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "claude: added context7" in r.stdout
    assert "context7" in claude(home)


def test_missing_source_with_state_rebuilds_it_without_deleting_anything(home):
    assert run(home).returncode == 0
    names = set(source(home))
    (home / ".agents" / "mcp.json").unlink()
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert set(source(home)) == names
    assert set(claude(home)) == names and set(codex(home)) == names


def test_first_run_prefers_the_copy_that_still_holds_its_secrets(home):
    # A rebuilt home: the store restored ~/.claude.json with the paperless-mcp
    # header dropped, and the fill put the token back into Codex only. The
    # first sync must import Codex's copy, not overwrite it with Claude's.
    doc = json.loads((home / ".claude.json").read_text())
    doc["mcpServers"]["paperless-mcp"] = {"type": "http", "url": "https://paperless.example/mcp"}
    (home / ".claude.json").write_text(json.dumps(doc, indent=2) + "\n")
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert "source: imported paperless-mcp from codex" in r.stdout
    assert source(home)["paperless-mcp"]["headers"] == {"Authorization": "Bearer fake-secret-paperless-token"}
    assert codex(home)["paperless-mcp"]["http_headers"] == {"Authorization": "Bearer fake-secret-paperless-token"}
    assert claude(home)["paperless-mcp"]["headers"] == {"Authorization": "Bearer fake-secret-paperless-token"}


def test_a_user_without_codex_gets_no_codex_config(home):
    shutil.rmtree(home / ".codex")
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert not (home / ".codex").exists()
    assert "context7" in claude(home)


def test_concurrent_run_waits_for_the_lock(home):
    (home / ".agents").mkdir()
    with open(home / ".agents" / ".mcp.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        proc = run(home, wait=False)
        time.sleep(1.5)
        assert proc.poll() is None
        assert not (home / ".agents" / "mcp.json").exists()
        assert calls(home) == []
    out, err = proc.communicate(timeout=60)
    assert proc.returncode == 0, err
    assert (home / ".agents" / "mcp.json").exists()


LEGACY_PLAYWRIGHT = {"type": "http", "url": "http://localhost:8933/mcp"}
TL_BROWSER = {"type": "stdio", "command": "/usr/local/bin/tl-browser"}


def legacy_playwright_home(home):
    """A home synced before tl-browser: the source, Claude and Codex all hold the
    old http entry for the per-user shared server, and Codex also has the
    `playwright-shared` entry for it. The playwright default is already seeded."""
    (home / ".agents").mkdir()
    shared = {"url": "http://localhost:8933/mcp"}
    (home / ".agents" / "mcp.json").write_text(json.dumps(
        {"mcpServers": {"playwright": LEGACY_PLAYWRIGHT, "playwright-shared": shared}}))
    (home / ".agents" / ".mcp-synced.json").write_text(json.dumps(
        {"version": 1, "claude": ["playwright", "playwright-shared"],
         "codex": ["playwright", "playwright-shared"], "seededDefaults": ["context7", "playwright"]}))
    (home / ".claude.json").write_text(json.dumps(
        {"mcpServers": {"playwright": LEGACY_PLAYWRIGHT, "playwright-shared": {"type": "http", **shared}}}))
    (home / ".codex" / "config.toml").write_text(
        '[mcp_servers.playwright-shared]\nurl = "http://localhost:8933/mcp"\n\n'
        '[mcp_servers.playwright]\nurl = "http://localhost:8933/mcp"\n')


def test_a_superseded_default_form_is_replaced_everywhere(home):
    legacy_playwright_home(home)
    r = run(home)
    assert r.returncode == 0, r.stderr
    assert source(home)["playwright"] == TL_BROWSER
    assert claude(home)["playwright"] == {**TL_BROWSER, "args": [], "env": {}}
    assert codex(home)["playwright"] == {"command": "/usr/local/bin/tl-browser"}
    for where in (source(home), claude(home), codex(home)):
        assert "playwright-shared" not in where
    assert r.stdout.splitlines()[:2] == ["source: removed retired playwright-shared",
                                         "source: replaced superseded playwright with the default"]
    assert "claude: updated playwright" in r.stdout and "codex: updated playwright" in r.stdout
    assert run(home).stdout == ""


def test_a_playwright_entry_the_user_chose_is_kept(home):
    assert run(home).returncode == 0
    servers = source(home)
    for own in ({"url": "https://browser.example/mcp"}, {"command": "/home/u/bin/my-browser"}):
        servers["playwright"] = own
        write_source(home, servers)
        r = run(home)
        assert r.returncode == 0, r.stderr
        assert "superseded" not in r.stdout
        assert source(home)["playwright"] == own
