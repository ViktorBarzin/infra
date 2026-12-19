#!/usr/bin/env python3
"""Remove the per-user copies of the agent hooks from ~/.claude/settings.json.

Until 2026-12 each user's settings.json carried hook entries pointing at copies
of the scripts in ~/.claude/hooks/ (written by the former wire-memory-hooks.py).
The same hooks now arrive machine-wide in /etc/claude-code/managed-settings.json,
rendered from agent-hooks/hooks.json, so a per-user entry would run each hook
twice. t3-provision-users.sh runs this in the same reconcile that installs the
managed hooks.

Removed: every hook whose command references .claude/hooks/<name> for the
scripts that moved, and the already-retired hooks (the claude-memory plugin,
unslop-check.py, homelab-memory-recall.py), whose missing scripts would exit 2,
which Claude reads as a block. Everything else stays: the user's own hooks,
`env` (the per-user MEMORY_API_KEY), and every other setting. Groups and events
left empty are dropped, and the "hooks" key when nothing is left in it.

Usage: unwire-user-hooks.py <home_dir>
Exit 0 when done or when there was nothing to do (silent then); 1 only on an
unreadable settings file, which is left as it is. Writes atomically, mode 600.
"""
import json
import os
import sys

MOVED = ("auto-learn.py", "pre-compact-backup.sh", "post-compact-recovery.sh", "zsh-guard.py",
         "scan-guard.py", "rm-guard.py", "fixer-suggest.py")
REFS = tuple(f".claude/hooks/{name}" for name in MOVED) + (
    "plugins/claude-memory/hooks/", ".claude/hooks/unslop-check.py",
    ".claude/hooks/homelab-memory-recall.py")


def is_per_user_copy(hook):
    command = hook.get("command", "") if isinstance(hook, dict) else ""
    return any(ref in (command or "") for ref in REFS)


def prune(hooks):
    """Return (pruned hooks object, number of entries removed)."""
    removed = 0
    out = {}
    for event, groups in hooks.items():
        kept_groups = []
        for g in groups or []:
            entries = g.get("hooks") or []
            kept = [h for h in entries if not is_per_user_copy(h)]
            removed += len(entries) - len(kept)
            if kept:
                kept_groups.append({**g, "hooks": kept})
            elif not entries:
                kept_groups.append(g)
        if kept_groups:
            out[event] = kept_groups
    return out, removed


def main(home):
    settings = os.path.join(home, ".claude", "settings.json")
    try:
        if not os.path.exists(settings) or os.path.getsize(settings) == 0:
            return 0
        with open(settings, encoding="utf-8") as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, OSError) as e:
        print(f"ERROR: cannot read {settings}: {e}", file=sys.stderr)
        return 1
    if not isinstance(data, dict) or not isinstance(data.get("hooks"), dict):
        return 0
    hooks, removed = prune(data["hooks"])
    if not removed:
        return 0
    if hooks:
        data["hooks"] = hooks
    else:
        del data["hooks"]
    tmp = settings + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        os.fchmod(fh.fileno(), 0o600)
        json.dump(data, fh, indent=2)
    os.replace(tmp, settings)
    print(f"unwired {removed} per-user hooks -> {settings}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print("usage: unwire-user-hooks.py <home_dir>", file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
