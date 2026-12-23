"""Tests for session_viewer_client.py (spec 006: sources.devvm-claude,
sources.devvm-pi, sources.devvm-codex, sources.per-user-switch,
sources.never-blocks).

Run: cd scripts/workstation && python3 -m pytest test_session_viewer_client.py
"""

import io
import json
import os

import pytest

import session_viewer_client as svc

URL = "https://langfuse-ingest.viktorbarzin.me"
KEYS = svc.Keys(public_key="pk-lf-test", secret_key="sk-lf-test")


def _home(tmp_path, settings=None, pi=None, codex=None):
    (tmp_path / ".claude").mkdir()
    (tmp_path / ".pi" / "agent").mkdir(parents=True)
    if settings is not None:
        (tmp_path / ".claude" / "settings.json").write_text(json.dumps(settings))
    if pi is not None:
        (tmp_path / ".pi" / "agent" / "langfuse.json").write_text(json.dumps(pi))
    if codex is not None:
        (tmp_path / ".codex").mkdir()
        (tmp_path / ".codex" / "langfuse.json").write_text(json.dumps(codex))
    return str(tmp_path)


def _read(home, *parts):
    with open(os.path.join(home, *parts)) as f:
        return json.load(f)


def _mode(home, *parts):
    return os.stat(os.path.join(home, *parts)).st_mode & 0o777


def test_sources_devvm_claude_apply_writes_the_claude_key_file(tmp_path):
    # Read by /usr/local/libexec/langfuse/claude-hook, the managed hook.
    home = _home(tmp_path)
    svc.apply(home, "emo", URL, KEYS)
    assert _read(home, ".claude", "langfuse.json") == {
        "public_key": "pk-lf-test",
        "secret_key": "sk-lf-test",
        "base_url": URL,
        "user_id": "emo",
    }
    assert _mode(home, ".claude", "langfuse.json") == 0o600


def test_sources_devvm_claude_no_key_reaches_the_settings_env(tmp_path):
    # Claude Code exports settings.json env into every command an agent runs
    # (docs/architecture/multi-tenancy.md, agent-tool keys of 2026-12-19).
    home = _home(tmp_path, settings={"theme": "dark", "env": {"MCP_TIMEOUT": "1"}})
    svc.apply(home, "emo", URL, KEYS)
    s = _read(home, ".claude", "settings.json")
    assert s["theme"] == "dark"
    assert s["env"] == {"MCP_TIMEOUT": "1", "CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS": "5000"}
    assert "sk-lf-test" not in json.dumps(s) and "pk-lf-test" not in json.dumps(s)
    assert _mode(home, ".claude", "settings.json") == 0o600


def test_sources_never_blocks_sessionend_budget_is_at_most_5_seconds(tmp_path):
    # SessionEnd hooks share a 1.5 s budget unless this raises it; the
    # plugin's import alone takes about 1 s.
    home = _home(tmp_path)
    svc.apply(home, "emo", URL, KEYS)
    env = _read(home, ".claude", "settings.json")["env"]
    assert int(env["CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS"]) <= 5000


def test_sources_devvm_pi_apply_writes_the_pi_config(tmp_path):
    home = _home(tmp_path)
    svc.apply(home, "emo", URL, KEYS)
    assert _read(home, ".pi", "agent", "langfuse.json") == {
        "publicKey": "pk-lf-test",
        "secretKey": "sk-lf-test",
        "baseUrl": URL,
        "userId": "emo",
    }
    assert _mode(home, ".pi", "agent", "langfuse.json") == 0o600


def test_sources_devvm_codex_apply_writes_the_codex_config(tmp_path):
    # The plugin reads snake_case keys and stays off until enabled is true.
    # user_id is set because its default is the shared Codex login's email.
    home = _home(tmp_path)
    svc.apply(home, "emo", URL, KEYS)
    assert _read(home, ".codex", "langfuse.json") == {
        "enabled": True,
        "public_key": "pk-lf-test",
        "secret_key": "sk-lf-test",
        "base_url": URL,
        "user_id": "emo",
    }
    assert _mode(home, ".codex", "langfuse.json") == 0o600


def test_sources_per_user_switch_apply_is_idempotent(tmp_path):
    home = _home(tmp_path, settings={})
    svc.apply(home, "emo", URL, KEYS)
    paths = [(".claude", "settings.json"), (".claude", "langfuse.json"),
             (".pi", "agent", "langfuse.json"), (".codex", "langfuse.json")]
    before = {p: os.stat(os.path.join(home, *p)).st_mtime_ns for p in paths}
    svc.apply(home, "emo", URL, KEYS)
    assert {p: os.stat(os.path.join(home, *p)).st_mtime_ns for p in paths} == before


def test_sources_per_user_switch_apply_takes_new_keys(tmp_path):
    home = _home(tmp_path)
    svc.apply(home, "emo", URL, KEYS)
    svc.apply(home, "emo", URL, svc.Keys(public_key="pk-lf-new", secret_key="sk-lf-new"))
    assert _read(home, ".claude", "langfuse.json")["secret_key"] == "sk-lf-new"
    assert _read(home, ".pi", "agent", "langfuse.json")["secretKey"] == "sk-lf-new"
    assert _read(home, ".codex", "langfuse.json")["secret_key"] == "sk-lf-new"


def test_sources_per_user_switch_remove_takes_out_only_what_apply_wrote(tmp_path):
    home = _home(tmp_path, settings={"theme": "dark", "env": {"MCP_TIMEOUT": "1"}})
    svc.apply(home, "emo", URL, KEYS)
    svc.remove(home, URL)
    assert _read(home, ".claude", "settings.json") == {"theme": "dark", "env": {"MCP_TIMEOUT": "1"}}
    assert not os.path.exists(os.path.join(home, ".claude", "langfuse.json"))
    assert not os.path.exists(os.path.join(home, ".pi", "agent", "langfuse.json"))
    assert not os.path.exists(os.path.join(home, ".codex", "langfuse.json"))


def test_sources_per_user_switch_remove_drops_an_env_block_it_emptied(tmp_path):
    home = _home(tmp_path, settings={"theme": "dark"})
    svc.apply(home, "emo", URL, KEYS)
    svc.remove(home, URL)
    assert _read(home, ".claude", "settings.json") == {"theme": "dark"}


def test_sources_per_user_switch_remove_leaves_a_users_own_langfuse_setup(tmp_path):
    own_env = {"LANGFUSE_PUBLIC_KEY": "pk-own", "LANGFUSE_SECRET_KEY": "sk-own",
               "LANGFUSE_BASE_URL": "https://cloud.langfuse.com",
               "CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS": "5000"}
    own_claude = {"public_key": "pk-own", "secret_key": "sk-own", "base_url": "https://cloud.langfuse.com"}
    own_pi = {"publicKey": "pk-own", "secretKey": "sk-own", "baseUrl": "https://cloud.langfuse.com"}
    own_codex = {"enabled": True, "public_key": "pk-own", "secret_key": "sk-own"}
    home = _home(tmp_path, settings={"env": own_env}, pi=own_pi, codex=own_codex)
    (tmp_path / ".claude" / "langfuse.json").write_text(json.dumps(own_claude))
    svc.remove(home, URL)
    assert _read(home, ".claude", "settings.json") == {"env": own_env}
    assert _read(home, ".claude", "langfuse.json") == own_claude
    assert _read(home, ".pi", "agent", "langfuse.json") == own_pi
    assert _read(home, ".codex", "langfuse.json") == own_codex


def test_sources_per_user_switch_remove_on_a_user_never_switched_on(tmp_path):
    home = _home(tmp_path)
    svc.remove(home, URL)
    assert not os.path.exists(os.path.join(home, ".claude", "settings.json"))
    assert not os.path.exists(os.path.join(home, ".codex"))


def test_sources_per_user_switch_applied_reports_the_switch(tmp_path):
    home = _home(tmp_path)
    assert svc.applied(home, URL) is False
    svc.apply(home, "emo", URL, KEYS)
    assert svc.applied(home, URL) is True
    svc.remove(home, URL)
    assert svc.applied(home, URL) is False


def test_sources_per_user_switch_keys_come_on_stdin_not_argv(tmp_path, monkeypatch):
    # argv is readable by every user on the box through /proc.
    home = _home(tmp_path)
    monkeypatch.setattr("sys.stdin", io.StringIO("pk-lf-test\nsk-lf-test\n"))
    svc.main(["session_viewer_client.py", "apply", home, "emo", URL])
    assert _read(home, ".codex", "langfuse.json")["secret_key"] == "sk-lf-test"


def test_sources_per_user_switch_apply_refuses_empty_keys(tmp_path, monkeypatch):
    home = _home(tmp_path)
    monkeypatch.setattr("sys.stdin", io.StringIO("pk-lf-test\n\n"))
    with pytest.raises(SystemExit):
        svc.main(["session_viewer_client.py", "apply", home, "emo", URL])
    assert not os.path.exists(os.path.join(home, ".codex", "langfuse.json"))
