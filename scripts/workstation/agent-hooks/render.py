#!/usr/bin/env python3
"""Render hooks.json and org-policy.md into each harness's config.

hooks.json says which hook script runs on which event for which harness
(docs/plans/2026-12-18-shared-agent-hooks-and-mcp.md), and
scripts/workstation/org-policy.md is the org policy every harness reads
(docs/plans/2026-12-19-agent-setup-simplify.md). The renders are committed
under rendered/, and test_render.py fails when one differs from its sources:

  claude-hooks.json        Claude's hooks, as a managed-settings.d drop-in
  codex-hooks.json         Codex's hooks, as /etc/codex/hooks.json
  codex-requirements.toml  the policy as additional_developer_instructions,
                           and [features] hooks = true

Pi reads the hooks itself: agent-shell runs the pi="shell" hooks before every
command, pi-extension.js the pi="extension" ones on Pi's events.

Usage:
  render.py write [DIR]         write every render into DIR (default rendered/)
  render.py check [DIR]         exit 1 when DIR differs from the renders
  render.py claude              print the Claude hooks object (JSON)
  render.py check-claude PATH   exit 1 when PATH's "hooks" differs from the manifest
  render.py write-claude PATH   rewrite only PATH's "hooks" value, leaving the rest
                                of the file byte for byte
  render.py codex               print the Codex TOML tables (nothing when no codex hooks)
  render.py pi-shell            print the pi="shell" hooks (JSON list)
  render.py pi-extension        print the pi="extension" hooks (JSON list)

The manifest is hooks.json beside this file and the policy ../org-policy.md;
AGENT_HOOKS_MANIFEST and AGENT_HOOKS_POLICY override them.

Every native command is rendered behind a guard that exits 0 when the hook's
`requires` file is missing. Without it a missing `python3 x.py` exits 2, which
Claude reads as a block: a missing UserPromptSubmit hook once erased every
prompt of a session (devvm, 2026-06-22). Each command then exports
AGENT_HOOKS_HARNESS (claude or codex), as agent-shell and pi-extension.js do
with pi, so one hook script knows which harness called it.
"""
import json
import os
import shlex
import sys
import tomllib

EVENTS = ("PreToolUse", "PostToolUse", "Stop", "SubagentStop", "UserPromptSubmit",
          "SessionStart", "SessionEnd", "PreCompact")
TOOL_EVENTS = ("PreToolUse", "PostToolUse")
HARNESS_MODES = {"claude": ("hook",), "pi": ("shell", "extension"), "codex": ("hook", "pending")}
# The Pi events pi-extension.js maps (SubagentStop in a pi-subagents child
# session); agent-shell runs before a command only.
PI_EXTENSION_EVENTS = ("PostToolUse", "Stop", "SubagentStop", "UserPromptSubmit")
PI_SHELL_EVENTS = ("PreToolUse",)
HOOK_KEYS = {"name", "event", "matcher", "command", "requires", "timeout", "async",
             "harnesses", "when"}
WHEN_KEYS = {"piProvider"}
HERE = os.path.dirname(os.path.abspath(__file__))
RENDERED_FILES = ("claude-hooks.json", "codex-hooks.json", "codex-requirements.toml")
CODEX_HOOKS_DESCRIPTION = ("Rendered from infra scripts/workstation/agent-hooks/hooks.json by "
                           "render.py and installed by playbooks/devvm.yml.")
REQUIREMENTS_HEADER = (
    "# Rendered from infra scripts/workstation/org-policy.md by agent-hooks/render.py,\n"
    "# installed by playbooks/devvm.yml. Change the repo copy, not this file.\n")


class ManifestError(Exception):
    pass


def default_manifest_path():
    return os.environ.get("AGENT_HOOKS_MANIFEST") or os.path.join(HERE, "hooks.json")


def default_policy_path():
    return os.environ.get("AGENT_HOOKS_POLICY") or os.path.join(HERE, "..", "org-policy.md")


def load_manifest(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, json.JSONDecodeError) as e:
        raise ManifestError(f"cannot read manifest {path}: {e}") from e
    return validate(data)


def validate(data):
    """Return data when it is a valid version 1 manifest, else raise ManifestError."""
    if not isinstance(data, dict) or data.get("version") != 1:
        raise ManifestError("manifest version must be 1")
    hooks = data.get("hooks")
    if not isinstance(hooks, list):
        raise ManifestError("manifest hooks must be a list")
    seen = set()
    for h in hooks:
        _validate_hook(h, seen)
    return data


def _validate_hook(h, seen):
    if not isinstance(h, dict):
        raise ManifestError("each hook must be an object")
    name = h.get("name")
    if not isinstance(name, str) or not name:
        raise ManifestError("each hook needs a name")
    where = f"hook {name}"
    unknown = set(h) - HOOK_KEYS
    if unknown:
        raise ManifestError(f"{where}: unknown keys {sorted(unknown)}")
    if name in seen:
        raise ManifestError(f"{where}: duplicate name")
    seen.add(name)
    event = h.get("event")
    if event not in EVENTS:
        raise ManifestError(f"{where}: event {event!r} is not one of {EVENTS}")
    if "matcher" in h and (event not in TOOL_EVENTS or not isinstance(h["matcher"], str)):
        raise ManifestError(f"{where}: a matcher is a string, on {TOOL_EVENTS} only")
    if not isinstance(h.get("command"), str) or not h["command"].strip():
        raise ManifestError(f"{where}: command must be a non-empty string")
    requires = h.get("requires")
    if not isinstance(requires, str) or not requires.startswith("/"):
        raise ManifestError(f"{where}: requires must be an absolute path")
    timeout = h.get("timeout")
    if not isinstance(timeout, int) or isinstance(timeout, bool) or timeout < 1:
        raise ManifestError(f"{where}: timeout must be a positive whole number of seconds")
    if "async" in h and not isinstance(h["async"], bool):
        raise ManifestError(f"{where}: async must be true or false")
    harnesses = h.get("harnesses")
    if not isinstance(harnesses, dict):
        raise ManifestError(f"{where}: harnesses must be an object")
    for harness, mode in harnesses.items():
        if harness not in HARNESS_MODES:
            raise ManifestError(f"{where}: unknown harness {harness!r}")
        if mode is not False and mode not in HARNESS_MODES[harness]:
            raise ManifestError(f"{where}: {harness} must be one of {HARNESS_MODES[harness]} or false")
    pi = harnesses.get("pi")
    if pi == "shell" and event not in PI_SHELL_EVENTS:
        raise ManifestError(f"{where}: pi shell hooks run before a command, on {PI_SHELL_EVENTS} only")
    if pi == "extension" and event not in PI_EXTENSION_EVENTS:
        raise ManifestError(f"{where}: pi extension hooks map {PI_EXTENSION_EVENTS} only")
    if "when" in h:
        when = h["when"]
        if not isinstance(when, dict) or set(when) - WHEN_KEYS:
            raise ManifestError(f"{where}: when takes only {sorted(WHEN_KEYS)}")
        if "piProvider" in when and (pi != "extension" or not isinstance(when["piProvider"], str)):
            raise ManifestError(f"{where}: when.piProvider is a string, for pi extension hooks only")


def _for(data, harness, mode):
    return [h for h in data["hooks"] if h["harnesses"].get(harness) == mode]


def guarded(command, requires):
    """The command behind a guard: exit 0 when the requires file is missing."""
    req = shlex.quote(requires)
    return f"[ -x {req} ] || [ -f {req} ] || exit 0; {command}"


def native(h, harness):
    """A hook's rendered command: guarded, then naming its harness."""
    return guarded(f"export AGENT_HOOKS_HARNESS={harness}; {h['command']}", h["requires"])


def _grouped(hooks):
    """{event: [(matcher, [hook, ...]), ...]} in canonical event order, groups
    and hooks in manifest order."""
    out = {}
    for event in EVENTS:
        groups = {}
        for h in hooks:
            if h["event"] == event:
                groups.setdefault(h.get("matcher"), []).append(h)
        if groups:
            out[event] = list(groups.items())
    return out


def claude_hooks(data):
    out = {}
    for event, groups in _grouped(_for(data, "claude", "hook")).items():
        rendered = []
        for matcher, hooks in groups:
            group = {}
            if matcher is not None:
                group["matcher"] = matcher
            group["hooks"] = []
            for h in hooks:
                entry = {"type": "command", "command": native(h, "claude"),
                         "timeout": h["timeout"]}
                if h.get("async"):
                    entry["async"] = True
                group["hooks"].append(entry)
            rendered.append(group)
        out[event] = rendered
    return out


def _toml_string(s):
    # A JSON string with ASCII escapes is a valid TOML basic string.
    return json.dumps(s, ensure_ascii=True)


def codex_hooks(data):
    """The Codex hooks object for codex="hook" entries: {event: [group, ...]}.

    onFailure is "continue" so a crashed hook never blocks a prompt. Each
    command starts with `exec 2>/dev/null`: Codex reads exit 2 with text on
    stderr as a deliberate block, and a crash (a Go panic exits 2) must not
    look like one.
    """
    out = {}
    for event, groups in _grouped(_for(data, "codex", "hook")).items():
        rendered = []
        for matcher, hooks in groups:
            group = {}
            if matcher is not None:
                group["matcher"] = matcher
            group["hooks"] = [{"type": "command",
                               "command": "exec 2>/dev/null; " + native(h, "codex"),
                               "timeout": h["timeout"],
                               "onFailure": "continue"} for h in hooks]
            rendered.append(group)
        out[event] = rendered
    return out


def codex_toml(data):
    """The same Codex hooks as requirements.toml tables, or "".

    features.hooks is pinned on because Codex drops every non-builtin hook,
    managed ones included, when a user turns the feature off.
    """
    hooks = codex_hooks(data)
    if not hooks:
        return ""
    out = ["# Rendered from infra scripts/workstation/agent-hooks/hooks.json by render.py.",
           "[features]", "hooks = true"]
    for event, groups in hooks.items():
        for group in groups:
            out += ["", f"[[hooks.{event}]]"]
            if "matcher" in group:
                out.append(f"matcher = {_toml_string(group['matcher'])}")
            for h in group["hooks"]:
                out += [f"[[hooks.{event}.hooks]]",
                        'type = "command"',
                        f"command = {_toml_string(h['command'])}",
                        f"timeout = {h['timeout']}",
                        'onFailure = "continue"']
    text = "\n".join(out) + "\n"
    # Never hand out a file Codex would fail to parse, or one that says less.
    parsed = tomllib.loads(text)
    if parsed["features"]["hooks"] is not True or parsed["hooks"] != hooks:
        raise ManifestError("rendered Codex TOML does not round-trip")
    return text


def policy_toml(policy):
    """The org policy as Codex's additional_developer_instructions, one TOML key."""
    text = policy.rstrip("\n")
    if not text.strip():
        raise ManifestError("the org policy is empty")
    if "'''" in text:
        raise ManifestError("the org policy holds ''', which a TOML literal string cannot")
    out = "additional_developer_instructions = '''\n" + text + "\n'''\n"
    if tomllib.loads(out) != {"additional_developer_instructions": text + "\n"}:
        raise ManifestError("rendered policy TOML does not round-trip")
    return out


def _json(value):
    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


def renders(data, policy):
    """{file name: text} of every committed render."""
    return {
        "claude-hooks.json": _json({"hooks": claude_hooks(data)}),
        "codex-hooks.json": _json({"description": CODEX_HOOKS_DESCRIPTION,
                                   "hooks": codex_hooks(data)}),
        "codex-requirements.toml": (REQUIREMENTS_HEADER + policy_toml(policy)
                                    + "\n[features]\nhooks = true\n"),
    }


def _load_renders():
    with open(default_policy_path(), encoding="utf-8") as fh:
        policy = fh.read()
    return renders(load_manifest(default_manifest_path()), policy)


def write_renders(out_dir):
    os.makedirs(out_dir, exist_ok=True)
    for name, text in _load_renders().items():
        path = os.path.join(out_dir, name)
        try:
            with open(path, encoding="utf-8") as fh:
                if fh.read() == text:
                    continue
        except OSError:
            pass
        with open(path + ".tmp", "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(path + ".tmp", path)


def check_renders(out_dir):
    want = _load_renders()
    bad = []
    for name, text in want.items():
        try:
            with open(os.path.join(out_dir, name), encoding="utf-8") as fh:
                if fh.read() == text:
                    continue
        except OSError:
            pass
        bad.append(name)
    try:
        bad += sorted(set(os.listdir(out_dir)) - set(want))
    except OSError:
        pass
    for name in bad:
        print(f"{os.path.join(out_dir, name)}: differs from its sources; run render.py write",
              file=sys.stderr)
    return 1 if bad else 0


def pi_hooks(data, mode):
    return _for(data, "pi", mode)


def _hooks_value_span(text):
    """(start, end) of the top-level "hooks" value in a JSON object text."""
    dec = json.JSONDecoder()
    ws = " \t\r\n"
    i = len(text) - len(text.lstrip(ws))
    if text[i:i + 1] != "{":
        raise ManifestError("settings file is not a JSON object")
    i += 1
    while True:
        while text[i] in ws:
            i += 1
        if text[i] == "}":
            raise ManifestError('settings file has no top-level "hooks" key')
        key, i = dec.raw_decode(text, i)
        while text[i] in ws:
            i += 1
        i += 1  # the colon
        while text[i] in ws:
            i += 1
        start = i
        _, i = dec.raw_decode(text, i)
        if key == "hooks":
            return start, i
        while text[i] in ws:
            i += 1
        if text[i] == ",":
            i += 1


def write_claude(path, data):
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    start, end = _hooks_value_span(text)
    block = json.dumps(claude_hooks(data), indent=2, ensure_ascii=False).replace("\n", "\n  ")
    new = text[:start] + block + text[end:]
    json.loads(new)
    if new != text:
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(new)
        os.replace(tmp, path)


def check_claude(path, data):
    with open(path, encoding="utf-8") as fh:
        current = json.load(fh).get("hooks")
    if current != claude_hooks(data):
        print(f"{path}: hooks block differs from hooks.json; run render.py write-claude {path}",
              file=sys.stderr)
        return 1
    return 0


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    verb, args = argv[0], argv[1:]
    try:
        if verb in ("write", "check") and len(args) <= 1:
            out_dir = args[0] if args else os.path.join(HERE, "rendered")
            if verb == "check":
                return check_renders(out_dir)
            write_renders(out_dir)
            return 0
        data = load_manifest(default_manifest_path())
        if verb == "claude" and not args:
            print(json.dumps(claude_hooks(data), indent=2))
        elif verb == "check-claude" and len(args) == 1:
            return check_claude(args[0], data)
        elif verb == "write-claude" and len(args) == 1:
            write_claude(args[0], data)
        elif verb == "codex" and not args:
            sys.stdout.write(codex_toml(data))
        elif verb in ("pi-shell", "pi-extension") and not args:
            print(json.dumps(pi_hooks(data, verb[3:]), indent=2))
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (ManifestError, OSError, json.JSONDecodeError) as e:
        print(f"render.py: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
