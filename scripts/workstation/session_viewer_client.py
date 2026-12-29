"""Switch one devvm user's sessions into the Session viewer, or out (spec 006).

  session_viewer_client.py apply HOME USER URL   reads the user's Langfuse
      project keys from stdin (public key, then secret key, one per line)
      and writes them where each recorder reads them:
        Claude Code  ~/.claude/langfuse.json, read by the managed hook
                     /usr/local/libexec/langfuse/claude-hook, which hands the
                     keys to the langfuse-observability plugin's hook script
        pi           ~/.pi/agent/langfuse.json, read by
                     @langfuse/pi-observability-plugin
        Codex        ~/.codex/langfuse.json, read by the managed Stop hook
                     of @langfuse/codex-observability-plugin
      and raises Claude Code's SessionEnd hook budget in ~/.claude/settings.json
      env. No key goes in that env: Claude Code exports it into every command
      an agent runs.
  session_viewer_client.py remove HOME URL       sources.per-user-switch off:
      takes out only what apply wrote, recognised by URL.
  session_viewer_client.py applied HOME URL      exits 0 when apply's Claude
      Code key file is in place, 1 when not.

Run as the user (the provisioner uses runuser), so a planted symlink reaches
only what the user could reach. Keys come on stdin because argv is readable by
every user on the box. Every file is written whole and 0600. The home ingest
never stores a langfuse.json (cli/claude_sessions_home.go).
"""

import json
import os
import sys
from dataclasses import dataclass

# sources.never-blocks: SessionEnd hooks share a 1.5 s budget unless this
# raises it, and the plugin's import alone takes about 1 s. The managed hook's
# own timeout of 5 s caps each run.
SESSIONEND_BUDGET = ("CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS", "5000")


@dataclass(frozen=True)
class Keys:
    public_key: str
    secret_key: str


def _claude_config(user, url, keys):
    return {"public_key": keys.public_key, "secret_key": keys.secret_key, "base_url": url, "user_id": user}


def _pi_config(user, url, keys):
    return {"publicKey": keys.public_key, "secretKey": keys.secret_key, "baseUrl": url, "userId": user}


def _codex_config(user, url, keys):
    # user_id: without it the plugin names the shared Codex login's email.
    return {
        "enabled": True,
        "public_key": keys.public_key,
        "secret_key": keys.secret_key,
        "base_url": url,
        "user_id": user,
    }


def _paths(home):
    return (
        os.path.join(home, ".claude", "settings.json"),
        os.path.join(home, ".claude", "langfuse.json"),
        os.path.join(home, ".pi", "agent", "langfuse.json"),
        os.path.join(home, ".codex", "langfuse.json"),
    )


def _load(path):
    if not os.path.exists(path) or os.path.getsize(path) == 0:
        return None
    with open(path) as f:
        return json.load(f)


def _save(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def _save_if_changed(path, data):
    if _load(path) != data:
        _save(path, data)


def apply(home, user, url, keys):
    settings_p, claude_p, pi_p, codex_p = _paths(home)
    _save_if_changed(claude_p, _claude_config(user, url, keys))
    s = _load(settings_p) or {}
    want = dict(s)
    want["env"] = {**(s.get("env") or {}), SESSIONEND_BUDGET[0]: SESSIONEND_BUDGET[1]}
    if want != s:
        _save(settings_p, want)
    _save_if_changed(pi_p, _pi_config(user, url, keys))
    _save_if_changed(codex_p, _codex_config(user, url, keys))


def _ours(config, url_key, url):
    return isinstance(config, dict) and config.get(url_key) == url


def remove(home, url):
    settings_p, claude_p, pi_p, codex_p = _paths(home)
    # The budget is recognised by the key file beside it, so it goes first.
    if _ours(_load(claude_p), "base_url", url):
        s = _load(settings_p)
        env = dict((s or {}).get("env") or {})
        if env.get(SESSIONEND_BUDGET[0]) == SESSIONEND_BUDGET[1]:
            del env[SESSIONEND_BUDGET[0]]
            if env:
                s["env"] = env
            else:
                s.pop("env", None)
            _save(settings_p, s)
    for path, url_key in ((claude_p, "base_url"), (pi_p, "baseUrl"), (codex_p, "base_url")):
        if _ours(_load(path), url_key, url):
            os.remove(path)


def applied(home, url):
    config = _load(_paths(home)[1])
    return _ours(config, "base_url", url) and bool(config.get("secret_key"))


def _keys_from_stdin():
    lines = sys.stdin.read().splitlines()
    public_key, secret_key = (lines + ["", ""])[:2]
    if not public_key.strip() or not secret_key.strip():
        sys.exit("session_viewer_client.py apply: stdin must carry the public key, then the secret key")
    return Keys(public_key.strip(), secret_key.strip())


def main(argv):
    if len(argv) == 5 and argv[1] == "apply":
        apply(argv[2], argv[3], argv[4], _keys_from_stdin())
    elif len(argv) == 4 and argv[1] == "remove":
        remove(argv[2], argv[3])
    elif len(argv) == 4 and argv[1] == "applied":
        sys.exit(0 if applied(argv[2], argv[3]) else 1)
    else:
        sys.exit("usage: session_viewer_client.py apply HOME USER URL | remove HOME URL | applied HOME URL")


if __name__ == "__main__":
    main(sys.argv)
