"""Tests for render.py, which turns hooks.json into each harness's hook config.

The committed scripts/workstation/managed-settings.json carries the rendered
Claude block; test_committed_managed_settings_matches_the_manifest fails when
someone edits one without the other. Fix it with:

    python3 scripts/workstation/agent-hooks/render.py write-claude scripts/workstation/managed-settings.json
"""
import importlib.util
import json
import pathlib
import subprocess
import sys
import tomllib

import pytest

HERE = pathlib.Path(__file__).resolve().parent
RENDER = HERE / "render.py"
MANIFEST = HERE / "hooks.json"
MANAGED = HERE.parent / "managed-settings.json"

_spec = importlib.util.spec_from_file_location("render", RENDER)
render = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(render)


def run(*args, manifest=None):
    env = None
    if manifest is not None:
        env = {"AGENT_HOOKS_MANIFEST": str(manifest), "PATH": "/usr/bin:/bin"}
    return subprocess.run([sys.executable, str(RENDER), *args], capture_output=True,
                          text=True, timeout=30, env=env)


def hook(**over):
    h = {"name": "h", "event": "PreToolUse", "matcher": "Bash", "command": "python3 /x/h.py",
         "requires": "/x/h.py", "timeout": 5, "harnesses": {"claude": "hook"}}
    h.update(over)
    return {k: v for k, v in h.items() if v is not None}


def manifest(*hooks):
    return {"version": 1, "hooks": list(hooks)}


def write_manifest(tmp_path, data):
    p = tmp_path / "hooks.json"
    p.write_text(json.dumps(data))
    return p


# ------------------------------------------------------------- the guard

def test_guarded_command_exits_0_when_the_required_file_is_missing(tmp_path):
    missing = tmp_path / "gone.py"
    cmd = render.guarded(f"python3 {missing}", str(missing))
    assert cmd == f"[ -x {missing} ] || [ -f {missing} ] || exit 0; python3 {missing}"
    assert subprocess.run(["bash", "-c", cmd]).returncode == 0
    # Unguarded, the same command exits 2, which Claude reads as a block.
    assert subprocess.run(["bash", "-c", f"python3 {missing}"],
                          capture_output=True).returncode == 2


def test_guarded_command_runs_when_the_required_file_exists(tmp_path):
    script = tmp_path / "h.py"
    script.write_text("import sys; sys.exit(2)\n")
    r = subprocess.run(["bash", "-c", render.guarded(f"python3 {script}", str(script))])
    assert r.returncode == 2


def test_guard_quotes_a_path_with_spaces(tmp_path):
    odd = tmp_path / "a b.py"
    cmd = render.guarded("true", str(odd))
    assert f"'{odd}'" in cmd
    assert subprocess.run(["bash", "-c", cmd]).returncode == 0


# ------------------------------------------------------------- Claude

def test_claude_groups_by_event_and_matcher_in_manifest_order():
    data = manifest(
        hook(name="a"),
        hook(name="b", event="Stop", matcher=None, command="b", requires="/x/b"),
        hook(name="c", command="c", requires="/x/c"),
        hook(name="d", harnesses={"pi": "shell"}),
    )
    out = render.claude_hooks(render.validate(data))
    assert list(out) == ["PreToolUse", "Stop"]
    assert len(out["PreToolUse"]) == 1
    group = out["PreToolUse"][0]
    assert group["matcher"] == "Bash"
    assert [h["command"].rsplit("; ", 1)[1] for h in group["hooks"]] == ["python3 /x/h.py", "c"]
    assert "matcher" not in out["Stop"][0]


def test_claude_entry_fields():
    out = render.claude_hooks(render.validate(manifest(
        hook(name="a", event="Stop", matcher=None, timeout=120, **{"async": True}))))
    entry = out["Stop"][0]["hooks"][0]
    assert entry == {"type": "command",
                     "command": "[ -x /x/h.py ] || [ -f /x/h.py ] || exit 0; python3 /x/h.py",
                     "timeout": 120, "async": True}


def test_claude_events_follow_the_canonical_order():
    data = manifest(
        hook(name="pc", event="PreCompact", matcher=None),
        hook(name="st", event="Stop", matcher=None),
        hook(name="pre", event="PreToolUse"),
    )
    assert list(render.claude_hooks(render.validate(data))) == ["PreToolUse", "Stop", "PreCompact"]


def test_committed_managed_settings_matches_the_manifest():
    r = run("check-claude", str(MANAGED))
    assert r.returncode == 0, r.stdout + r.stderr


def test_committed_block_has_the_expected_hooks():
    hooks = json.loads(MANAGED.read_text())["hooks"]
    commands = [h["command"] for groups in hooks.values() for g in groups for h in g["hooks"]]
    for script in ("zsh-guard.py", "scan-guard.py", "rm-guard.py", "fixer-suggest.py",
                   "auto-learn.py", "pre-compact-backup.sh", "post-compact-recovery.sh",
                   "claude-presence/tag-agent", "claude-presence/heartbeat",
                   "claude-presence/release", "claude-tmux-state clear"):
        assert any(script in c for c in commands), script
    assert not any("codex budget" in c for c in commands)
    assert not any("~/.claude/hooks" in c or "/.claude/hooks/" in c for c in commands)
    auto = [h for g in hooks["Stop"] for h in g["hooks"] if "auto-learn" in h["command"]]
    assert auto[0]["async"] is True
    presence = [h for groups in hooks.values() for g in groups for h in g["hooks"]
                if "claude-presence" in h["command"]]
    assert {h["timeout"] for h in presence} == {3}


def test_every_rendered_claude_command_is_guarded():
    data = render.load_manifest(MANIFEST)
    for event, groups in render.claude_hooks(data).items():
        for g in groups:
            for h in g["hooks"]:
                assert h["command"].startswith("[ -x "), h["command"]


def test_check_claude_fails_on_drift(tmp_path):
    settings = json.loads(MANAGED.read_text())
    settings["hooks"]["Stop"][0]["hooks"][0]["timeout"] = 99
    p = tmp_path / "managed-settings.json"
    p.write_text(json.dumps(settings, indent=2))
    r = run("check-claude", str(p))
    assert r.returncode == 1
    assert "write-claude" in r.stderr


def test_write_claude_replaces_only_the_hooks_value(tmp_path):
    p = tmp_path / "s.json"
    original = ('{\n  "a": [1, 2],\n  "hooks": {"Old": []},\n'
                '  "z": { "keep": "this  spacing" }\n}\n')
    p.write_text(original)
    data = manifest(hook(name="a"))
    m = write_manifest(tmp_path, data)
    r = run("write-claude", str(p), manifest=m)
    assert r.returncode == 0, r.stderr
    text = p.read_text()
    assert text.startswith('{\n  "a": [1, 2],\n  "hooks": {\n    "PreToolUse": [\n')
    assert text.endswith('  },\n  "z": { "keep": "this  spacing" }\n}\n')
    assert list(json.loads(text)) == ["a", "hooks", "z"]
    assert json.loads(text)["hooks"] == render.claude_hooks(render.validate(data))
    assert run("check-claude", str(p), manifest=m).returncode == 0


def test_write_claude_twice_changes_nothing(tmp_path):
    p = tmp_path / "s.json"
    p.write_text(MANAGED.read_text())
    assert run("write-claude", str(p)).returncode == 0
    assert p.read_text() == MANAGED.read_text()


def test_write_claude_refuses_a_file_without_hooks(tmp_path):
    p = tmp_path / "s.json"
    p.write_text('{"a": 1}\n')
    r = run("write-claude", str(p))
    assert r.returncode == 1
    assert p.read_text() == '{"a": 1}\n'


def test_claude_subcommand_prints_the_block():
    r = run("claude")
    assert r.returncode == 0
    assert json.loads(r.stdout) == json.loads(MANAGED.read_text())["hooks"]


# ------------------------------------------------------------- Codex

def test_codex_renders_only_codex_hook_entries():
    data = render.load_manifest(MANIFEST)
    parsed = tomllib.loads(render.codex_toml(data))
    assert parsed["features"]["hooks"] is True
    names = {e: [h["command"] for g in groups for h in g["hooks"]]
             for e, groups in parsed["hooks"].items()}
    assert set(names) == {"PostToolUse", "Stop", "SubagentStop", "UserPromptSubmit"}
    flat = " ".join(c for cs in names.values() for c in cs)
    assert "homelab codex budget gate" in " ".join(names["UserPromptSubmit"])
    assert len(names["Stop"]) == 2 and len(names["SubagentStop"]) == 2
    for pending in ("scan-guard", "rm-guard", "fixer-suggest", "auto-learn", "zsh-guard"):
        assert pending not in flat


def test_codex_hook_fields_and_guard():
    data = render.validate(manifest(hook(name="g", event="UserPromptSubmit", matcher=None,
                                         command='homelab "x" 2>/dev/null',
                                         requires="/usr/local/bin/homelab", timeout=10,
                                         harnesses={"codex": "hook"})))
    parsed = tomllib.loads(render.codex_toml(data))
    group = parsed["hooks"]["UserPromptSubmit"][0]
    assert "matcher" not in group
    assert group["hooks"][0] == {
        "type": "command",
        "command": ('exec 2>/dev/null; [ -x /usr/local/bin/homelab ] || '
                    '[ -f /usr/local/bin/homelab ] || exit 0; homelab "x" 2>/dev/null'),
        "timeout": 10,
        "onFailure": "continue",
    }


def test_codex_command_is_silent_and_exits_0_when_required_file_is_missing(tmp_path):
    data = render.validate(manifest(hook(name="g", event="Stop", matcher=None,
                                         command="echo oops >&2; exit 2",
                                         requires=str(tmp_path / "gone"),
                                         harnesses={"codex": "hook"})))
    cmd = tomllib.loads(render.codex_toml(data))["hooks"]["Stop"][0]["hooks"][0]["command"]
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    assert (r.returncode, r.stderr) == (0, "")
    (tmp_path / "gone").write_text("")
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    assert (r.returncode, r.stderr) == (2, "")


def test_codex_matcher_is_rendered_on_the_group():
    data = render.validate(manifest(hook(name="g", harnesses={"codex": "hook"})))
    parsed = tomllib.loads(render.codex_toml(data))
    assert parsed["hooks"]["PreToolUse"][0]["matcher"] == "Bash"


def test_codex_prints_nothing_without_codex_hooks():
    assert render.codex_toml(render.validate(manifest(hook()))) == ""


def test_codex_subcommand_output_parses_after_a_top_level_key():
    r = run("codex")
    assert r.returncode == 0, r.stderr
    parsed = tomllib.loads("additional_developer_instructions = '''\nx\n'''\n\n" + r.stdout)
    assert parsed["additional_developer_instructions"] == "x\n"
    assert parsed["hooks"]["UserPromptSubmit"][0]["hooks"][0]["onFailure"] == "continue"


def test_codex_escapes_quotes_and_backslashes():
    data = render.validate(manifest(hook(name="g", event="Stop", matcher=None,
                                         command='printf "%s\\n" \'a\'',
                                         harnesses={"codex": "hook"})))
    parsed = tomllib.loads(render.codex_toml(data))
    assert parsed["hooks"]["Stop"][0]["hooks"][0]["command"].endswith('printf "%s\\n" \'a\'')


# ------------------------------------------------------------- Pi

def test_pi_shell_lists_the_guards():
    r = run("pi-shell")
    assert r.returncode == 0
    assert [h["name"] for h in json.loads(r.stdout)] == ["scan-guard", "rm-guard"]


def test_pi_extension_lists_its_hooks_with_when():
    r = run("pi-extension")
    assert r.returncode == 0
    hooks = {h["name"]: h for h in json.loads(r.stdout)}
    assert set(hooks) == {"fixer-suggest", "presence-heartbeat", "presence-release",
                          "auto-learn", "codex-budget-turn-end", "codex-budget-gate",
                          "presence-release-subagent", "codex-budget-turn-end-subagent"}
    assert hooks["codex-budget-gate"]["when"] == {"piProvider": "openai-codex"}
    assert hooks["codex-budget-turn-end-subagent"]["when"] == {"piProvider": "openai-codex"}
    assert hooks["auto-learn"]["async"] is True


def test_pi_subagent_stop_is_an_extension_event():
    data = manifest(hook(name="a", event="SubagentStop", matcher=None, harnesses={"pi": "extension"}))
    assert render.validate(data)


def test_presence_tag_agent_is_the_last_claude_pre_tool_use_bash_hook():
    """Claude Code keeps only the last PreToolUse hook's updatedInput, so the
    hook that rewrites last must carry every rewrite: tag-agent applies
    zsh-guard's rewrite under its own (presence-tag-agent), and must come
    after zsh-guard, or zsh-guard's input would drop tag-agent's export and
    timeout cap."""
    groups = render.claude_hooks(render.load_manifest(MANIFEST))["PreToolUse"]
    bash = [h["command"] for g in groups if g.get("matcher") == "Bash" for h in g["hooks"]]
    assert "zsh-guard.py" in bash[0]
    assert "claude-presence/tag-agent" in bash[-1]


# ------------------------------------------------------------- validation

@pytest.mark.parametrize("bad,why", [
    ({"version": 2, "hooks": []}, "version"),
    (manifest(hook(event="Nope")), "event"),
    (manifest(hook(harnesses={"claude": "shell"})), "claude"),
    (manifest(hook(harnesses={"pi": "hook"})), "pi"),
    (manifest(hook(harnesses={"codex": "extension"})), "codex"),
    (manifest(hook(harnesses={"other": "hook"})), "harness"),
    (manifest(hook(event="Stop", matcher=None, harnesses={"pi": "shell"})), "shell"),
    (manifest(hook(event="SessionEnd", matcher=None, harnesses={"pi": "extension"})), "extension"),
    (manifest(hook(event="Stop", matcher="Bash")), "matcher"),
    (manifest(hook(requires="")), "requires"),
    (manifest(hook(requires="relative/path")), "requires"),
    (manifest(hook(command="")), "command"),
    (manifest(hook(timeout=0)), "timeout"),
    (manifest(hook(), hook()), "duplicate"),
    (manifest(hook(when={"piProvider": "x"})), "piProvider"),
    (manifest(hook(when={"other": "x"}, harnesses={"pi": "extension"}, event="Stop", matcher=None)), "when"),
    (manifest(hook(**{"async": "yes"})), "async"),
    (manifest(hook(extra=1)), "extra"),
])
def test_bad_manifests_are_rejected(bad, why, tmp_path):
    with pytest.raises(render.ManifestError, match=why):
        render.validate(bad)
    r = run("claude", manifest=write_manifest(tmp_path, bad))
    assert r.returncode == 1
    assert why in r.stderr


def test_false_or_absent_harness_means_not_rendered():
    data = render.validate(manifest(hook(harnesses={"claude": False, "pi": "shell"})))
    assert render.claude_hooks(data) == {}
    assert [h["name"] for h in render.pi_hooks(data, "shell")] == ["h"]


def test_committed_manifest_is_valid():
    render.load_manifest(MANIFEST)


def test_unknown_subcommand_exits_nonzero():
    assert run("bogus").returncode != 0
