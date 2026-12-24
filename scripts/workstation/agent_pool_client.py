"""Point one devvm user's Claude Code and pi at the Pool, or back (spec 003).

  agent_pool_client.py apply HOME URL   key.delivery: Claude Code gets
      env.ANTHROPIC_BASE_URL and an apiKeyHelper that prints
      ~/.config/agent-pool/client-key; pi gets providers.anthropic.baseUrl
      and an anthropic key read from the same file. URL is the Pool or the
      user's Fallback proxy (fallback.clients); a later apply with the other
      one replaces the base URL and keeps the rest.
  agent_pool_client.py remove HOME URL...  switch.per-user off: takes out
      only what apply wrote, and gives pi back the sign-in it had before.
      pi's baseUrl goes when it is one of the URLs given, so the provisioner
      passes both the Pool and the Fallback proxy URL.

Run as the user (the provisioner uses runuser), so a planted symlink reaches
only what the user could reach. Claude Code reloads settings.json while it
runs, so a running session follows the switch on its next request, both ways.
The Client key file itself is written by the provisioner, not here.
"""

import json
import os
import sys

STATE_DIR = (".config", "agent-pool")
PREV_PI = "pi-anthropic.prev.json"


def _key_file(home):
    return os.path.join(home, *STATE_DIR, "client-key")


def _helper(home):
    return f"cat {_key_file(home)}"


def _pi_entry(home):
    # The Pool is an API-key sign-in, on which pi writes a 5-minute prompt
    # cache; ask for the 1-hour one, as Claude Code's managed settings do.
    return {
        "type": "api_key",
        "key": f"!cat {_key_file(home)}",
        "env": {"PI_CACHE_RETENTION": "long"},
    }


def _is_pool_entry(home, entry):
    # Any entry apply ever wrote, including one from before the env was added.
    return isinstance(entry, dict) and entry.get("key") == _pi_entry(home)["key"]


def _load(path):
    if not os.path.exists(path) or os.path.getsize(path) == 0:
        return None
    with open(path) as f:
        return json.load(f)


def _save(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def _paths(home):
    return (
        os.path.join(home, ".claude", "settings.json"),
        os.path.join(home, ".pi", "agent", "auth.json"),
        os.path.join(home, ".pi", "agent", "models.json"),
        os.path.join(home, *STATE_DIR, PREV_PI),
    )


def apply(home, url):
    settings_p, auth_p, models_p, prev_p = _paths(home)

    s = _load(settings_p) or {}
    want = dict(s)
    want["env"] = {**(s.get("env") or {}), "ANTHROPIC_BASE_URL": url}
    want["apiKeyHelper"] = _helper(home)
    if want != s:
        _save(settings_p, want)

    auth = _load(auth_p) or {}
    entry = _pi_entry(home)
    if auth.get("anthropic") != entry:
        if "anthropic" in auth and not _is_pool_entry(home, auth["anthropic"]):
            _save(prev_p, {"anthropic": auth["anthropic"]})
        auth["anthropic"] = entry
        _save(auth_p, auth)

    models = _load(models_p) or {}
    providers = models.setdefault("providers", {})
    if (providers.get("anthropic") or {}).get("baseUrl") != url:
        providers["anthropic"] = {**(providers.get("anthropic") or {}), "baseUrl": url}
        _save(models_p, models)


def remove(home, *urls):
    settings_p, auth_p, models_p, prev_p = _paths(home)

    s = _load(settings_p)
    if s is not None and s.get("apiKeyHelper") == _helper(home):
        del s["apiKeyHelper"]
        env = dict(s.get("env") or {})
        env.pop("ANTHROPIC_BASE_URL", None)
        if env:
            s["env"] = env
        else:
            s.pop("env", None)
        _save(settings_p, s)

    auth = _load(auth_p)
    if auth is not None and _is_pool_entry(home, auth.get("anthropic")):
        prev = _load(prev_p)
        if prev and "anthropic" in prev:
            auth["anthropic"] = prev["anthropic"]
        else:
            del auth["anthropic"]
        _save(auth_p, auth)
        if os.path.exists(prev_p):
            os.remove(prev_p)

    models = _load(models_p)
    anthropic = ((models or {}).get("providers") or {}).get("anthropic")
    if anthropic is not None and anthropic.get("baseUrl") in urls:
        rest = {k: v for k, v in anthropic.items() if k != "baseUrl"}
        if rest:
            models["providers"]["anthropic"] = rest
        else:
            del models["providers"]["anthropic"]
        _save(models_p, models)


def main(argv):
    if len(argv) == 4 and argv[1] == "apply":
        apply(argv[2], argv[3])
    elif len(argv) >= 4 and argv[1] == "remove":
        remove(argv[2], *argv[3:])
    else:
        sys.exit("usage: agent_pool_client.py apply HOME URL | remove HOME URL...")


if __name__ == "__main__":
    main(sys.argv)
