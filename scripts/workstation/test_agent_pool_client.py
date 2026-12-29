"""Tests for agent_pool_client.py (spec 003: key.delivery, switch.per-user).

Run: cd scripts/workstation && python3 -m pytest test_agent_pool_client.py
"""

import json
import os

import agent_pool_client as apc

URL = "https://ai.viktorbarzin.me"


def _home(tmp_path, settings=None, pi_auth=None, pi_models=None):
    (tmp_path / ".claude").mkdir()
    (tmp_path / ".pi" / "agent").mkdir(parents=True)
    if settings is not None:
        (tmp_path / ".claude" / "settings.json").write_text(json.dumps(settings))
    if pi_auth is not None:
        (tmp_path / ".pi" / "agent" / "auth.json").write_text(json.dumps(pi_auth))
    if pi_models is not None:
        (tmp_path / ".pi" / "agent" / "models.json").write_text(json.dumps(pi_models))
    return str(tmp_path)


def _read(home, *parts):
    with open(os.path.join(home, *parts)) as f:
        return json.load(f)


def test_key_delivery_points_claude_code_at_the_pool(tmp_path):
    home = _home(tmp_path, settings={"theme": "dark", "env": {"MCP_TIMEOUT": "1"}})
    apc.apply(home, URL)
    s = _read(home, ".claude", "settings.json")
    assert s["theme"] == "dark"
    assert s["env"] == {"MCP_TIMEOUT": "1", "ANTHROPIC_BASE_URL": URL}
    assert s["apiKeyHelper"] == f"cat {home}/.config/agent-pool/client-key"
    assert os.stat(os.path.join(home, ".claude", "settings.json")).st_mode & 0o777 == 0o600


def test_key_delivery_points_pi_at_the_pool(tmp_path):
    old = {"type": "api_key", "key": "!sed -n 's/^X=//p' f"}
    home = _home(tmp_path, pi_auth={"anthropic": old, "other": {"type": "api_key", "key": "k"}},
                 pi_models={"providers": {"openai-codex": {"apiKey": "x"}}})
    apc.apply(home, URL)
    auth = _read(home, ".pi", "agent", "auth.json")
    assert auth["anthropic"] == {"type": "api_key", "key": f"!cat {home}/.config/agent-pool/client-key",
                                 "env": {"PI_CACHE_RETENTION": "long"}}
    assert auth["other"] == {"type": "api_key", "key": "k"}
    models = _read(home, ".pi", "agent", "models.json")
    assert models["providers"]["anthropic"] == {"baseUrl": URL}
    assert models["providers"]["openai-codex"] == {"apiKey": "x"}


def test_apply_is_idempotent(tmp_path):
    home = _home(tmp_path, settings={}, pi_auth={}, pi_models={})
    apc.apply(home, URL)
    first = [_read(home, ".claude", "settings.json"), _read(home, ".pi", "agent", "auth.json")]
    apc.apply(home, URL)
    assert [_read(home, ".claude", "settings.json"), _read(home, ".pi", "agent", "auth.json")] == first


def test_switch_per_user_off_restores_the_old_sign_in(tmp_path):
    old = {"type": "api_key", "key": "!sed -n 's/^X=//p' f"}
    home = _home(tmp_path, settings={"theme": "dark", "env": {"MCP_TIMEOUT": "1"}},
                 pi_auth={"anthropic": old}, pi_models={"providers": {"openai-codex": {"apiKey": "x"}}})
    apc.apply(home, URL)
    apc.apply(home, URL)  # a second apply must not save the Pool entry as "old"
    apc.remove(home, URL)
    assert _read(home, ".claude", "settings.json") == {"theme": "dark", "env": {"MCP_TIMEOUT": "1"}}
    assert _read(home, ".pi", "agent", "auth.json") == {"anthropic": old}
    assert _read(home, ".pi", "agent", "models.json") == {"providers": {"openai-codex": {"apiKey": "x"}}}


def test_switch_off_with_no_old_pi_sign_in_drops_the_entry(tmp_path):
    home = _home(tmp_path, settings={}, pi_auth={}, pi_models={})
    apc.apply(home, URL)
    apc.remove(home, URL)
    assert _read(home, ".pi", "agent", "auth.json") == {}
    assert _read(home, ".claude", "settings.json") == {}


def test_remove_leaves_a_users_own_gateway_alone(tmp_path):
    mine = {"env": {"ANTHROPIC_BASE_URL": "https://my.gateway"}, "apiKeyHelper": "my-helper"}
    home = _home(tmp_path, settings=mine)
    apc.remove(home, URL)
    assert _read(home, ".claude", "settings.json") == mine


def test_remove_leaves_a_users_own_pi_base_url_alone(tmp_path):
    models = {"providers": {"anthropic": {"baseUrl": "https://my.gateway"}}}
    home = _home(tmp_path, pi_models=models)
    apc.remove(home, URL)
    assert _read(home, ".pi", "agent", "models.json") == models


def test_missing_files_are_created_on_apply_and_ignored_on_remove(tmp_path):
    home = _home(tmp_path)
    apc.remove(home, URL)
    assert not os.path.exists(os.path.join(home, ".claude", "settings.json"))
    apc.apply(home, URL)
    assert _read(home, ".claude", "settings.json")["env"]["ANTHROPIC_BASE_URL"] == URL


def test_cache_one_hour_pi_asks_for_the_long_cache(tmp_path):
    # Claude Code and pi pick a 5-minute cache on API-key sign-in; the Pool is
    # one, so pi asks for the 1-hour cache itself (lobby spec 002 cache.one-hour).
    home = _home(tmp_path, pi_auth={})
    apc.apply(home, URL)
    assert _read(home, ".pi", "agent", "auth.json")["anthropic"]["env"] == {"PI_CACHE_RETENTION": "long"}


def test_apply_over_an_older_pool_entry_keeps_the_real_old_sign_in(tmp_path):
    old = {"type": "api_key", "key": "!sed -n 's/^X=//p' f"}
    home = _home(tmp_path, pi_auth={"anthropic": old})
    apc.apply(home, URL)
    auth_p = os.path.join(home, ".pi", "agent", "auth.json")
    auth = _read(home, ".pi", "agent", "auth.json")
    del auth["anthropic"]["env"]  # the entry an earlier apply wrote
    with open(auth_p, "w") as f:
        json.dump(auth, f)
    apc.apply(home, URL)
    assert _read(home, ".pi", "agent", "auth.json")["anthropic"]["env"] == {"PI_CACHE_RETENTION": "long"}
    apc.remove(home, URL)
    assert _read(home, ".pi", "agent", "auth.json") == {"anthropic": old}


LOCAL = "http://127.0.0.1:28001"  # the user's Fallback proxy (fallback.clients)


def test_apply_with_the_fallback_proxy_replaces_the_pool_url(tmp_path):
    old = {"type": "api_key", "key": "!sed -n 's/^X=//p' f"}
    home = _home(tmp_path, settings={"env": {"MCP_TIMEOUT": "1"}}, pi_auth={"anthropic": old},
                 pi_models={"providers": {"anthropic": {"models": ["m"]}}})
    apc.apply(home, URL)
    apc.apply(home, LOCAL)
    s = _read(home, ".claude", "settings.json")
    assert s["env"] == {"MCP_TIMEOUT": "1", "ANTHROPIC_BASE_URL": LOCAL}
    assert s["apiKeyHelper"] == f"cat {home}/.config/agent-pool/client-key"
    assert _read(home, ".pi", "agent", "models.json")["providers"]["anthropic"] == {"models": ["m"], "baseUrl": LOCAL}
    # The move keeps the Client key entry and the saved old sign-in.
    apc.remove(home, URL, LOCAL)
    assert _read(home, ".pi", "agent", "auth.json") == {"anthropic": old}


def test_switch_off_takes_out_the_fallback_proxy_url(tmp_path):
    home = _home(tmp_path, settings={"theme": "dark"}, pi_auth={},
                 pi_models={"providers": {"openai-codex": {"apiKey": "x"}}})
    apc.apply(home, LOCAL)
    apc.remove(home, URL, LOCAL)
    assert _read(home, ".claude", "settings.json") == {"theme": "dark"}
    assert _read(home, ".pi", "agent", "models.json") == {"providers": {"openai-codex": {"apiKey": "x"}}}
    assert _read(home, ".pi", "agent", "auth.json") == {}


def test_switch_off_from_the_cli_takes_every_url_given(tmp_path):
    home = _home(tmp_path, pi_models={})
    apc.apply(home, LOCAL)
    apc.main(["agent_pool_client.py", "remove", home, URL, LOCAL])
    assert _read(home, ".pi", "agent", "models.json") == {"providers": {}}
