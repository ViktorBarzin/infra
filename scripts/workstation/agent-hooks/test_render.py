"""Tests for render.py, which turns hooks.json and org-policy.md into each
harness's config.

The committed files under rendered/ are render.py's output; the drift tests
fail when someone edits a source without its render. Fix them with:

    python3 scripts/workstation/agent-hooks/render.py write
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
POLICY = HERE.parent / "org-policy.md"
RENDERED = HERE / "rendered"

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
                     "command": ("[ -x /x/h.py ] || [ -f /x/h.py ] || exit 0; "
                                 "export AGENT_HOOKS_HARNESS=claude; python3 /x/h.py"),
                     "timeout": 120, "async": True}


def test_claude_events_follow_the_canonical_order():
    data = manifest(
        hook(name="pc", event="PreCompact", matcher=None),
        hook(name="st", event="Stop", matcher=None),
        hook(name="pre", event="PreToolUse"),
    )
    assert list(render.claude_hooks(render.validate(data))) == ["PreToolUse", "Stop", "PreCompact"]


def test_every_rendered_claude_command_is_guarded():
    data = render.load_manifest(MANIFEST)
    for event, groups in render.claude_hooks(data).items():
        for g in groups:
            for h in g["hooks"]:
                assert h["command"].startswith("[ -x "), h["command"]


# ------------------------------------------------------------- Codex

def test_codex_renders_only_codex_hook_entries():
    data = render.load_manifest(MANIFEST)
    parsed = tomllib.loads(render.codex_toml(data))
    assert parsed["features"]["hooks"] is True
    names = {e: [h["command"] for g in groups for h in g["hooks"]]
             for e, groups in parsed["hooks"].items()}
    assert set(names) == {"PreToolUse", "PostToolUse", "Stop", "SubagentStop", "UserPromptSubmit"}
    flat = " ".join(c for cs in names.values() for c in cs)
    assert "homelab codex budget gate" in " ".join(names["UserPromptSubmit"])
    assert "auto-learn.py" in " ".join(names["UserPromptSubmit"])   # saves the prompt
    assert len(names["Stop"]) == 3 and len(names["SubagentStop"]) == 2
    for script in ("scan-guard", "rm-guard"):
        assert script in " ".join(names["PreToolUse"])
    assert "fixer-suggest" in " ".join(names["PostToolUse"])
    # Claude-only: zsh-guard, presence tag-agent, claude-tmux-state.
    for claude_only in ("zsh-guard", "tag-agent", "claude-tmux-state"):
        assert claude_only not in flat


def test_codex_async_hook_renders_async_in_both_files():
    data = render.validate(manifest(hook(name="a", event="Stop", matcher=None,
                                         harnesses={"codex": "hook"}, **{"async": True})))
    [entry] = render.codex_hooks(data)["Stop"][0]["hooks"]
    assert entry["async"] is True
    parsed = tomllib.loads(render.codex_toml(data))
    assert parsed["hooks"]["Stop"][0]["hooks"][0]["async"] is True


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
                    '[ -f /usr/local/bin/homelab ] || exit 0; '
                    'export AGENT_HOOKS_HARNESS=codex; homelab "x" 2>/dev/null'),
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
    r = run("pi-shell", manifest=write_manifest(tmp_path, bad))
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


# ------------------------------------------------------------- the harness

@pytest.mark.parametrize("harness", ["claude", "codex"])
def test_rendered_command_tells_the_hook_its_harness(tmp_path, harness):
    """Pi's agent-shell and pi-extension.js set AGENT_HOOKS_HARNESS=pi; the
    Claude and Codex renders set it too, so a guard knows who called it."""
    script = tmp_path / "h.sh"
    script.write_text('echo "$AGENT_HOOKS_HARNESS"\n')
    data = render.validate(manifest(hook(name="h", event="Stop", matcher=None,
                                         command=f"sh {script}", requires=str(script),
                                         harnesses={harness: "hook"})))
    if harness == "claude":
        cmd = render.claude_hooks(data)["Stop"][0]["hooks"][0]["command"]
    else:
        cmd = render.codex_hooks(data)["Stop"][0]["hooks"][0]["command"]
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True,
                       env={"PATH": "/usr/bin:/bin", "AGENT_HOOKS_HARNESS": "pi"})
    assert r.stdout.strip() == harness


# ------------------------------------------------------------- the org policy

def test_managed_settings_hold_neither_the_policy_nor_the_hooks():
    """org-policy.md and hooks.json are the sources; the playbook installs
    their renders beside managed-settings.json, or inline in its fallback."""
    settings = json.loads(MANAGED.read_text(encoding="utf-8"))
    assert "claudeMd" not in settings
    assert "hooks" not in settings


def test_org_policy_is_not_empty_and_ends_in_one_newline():
    text = POLICY.read_text(encoding="utf-8")
    assert text.strip()
    assert text.endswith("\n") and not text.endswith("\n\n")


def test_policy_toml_round_trips():
    text = "line 'one'\n\nline \"two\" \\ three\n"
    parsed = tomllib.loads(render.policy_toml(text))
    assert parsed == {"additional_developer_instructions": text}


def test_policy_toml_refuses_three_single_quotes():
    with pytest.raises(render.ManifestError, match="'''"):
        render.policy_toml("a ''' b\n")


def test_policy_toml_refuses_an_empty_policy():
    with pytest.raises(render.ManifestError, match="empty"):
        render.policy_toml("\n")


# ------------------------------------------------------------- rendered files

def renders():
    return render.renders(render.load_manifest(MANIFEST), POLICY.read_text(encoding="utf-8"),
                          json.loads(MANAGED.read_text(encoding="utf-8")))


def test_rendered_dir_holds_exactly_the_renders():
    assert sorted(p.name for p in RENDERED.iterdir()) == sorted(renders())


@pytest.mark.parametrize("name", sorted(render.RENDERED_FILES))
def test_committed_render_matches_its_sources(name):
    assert (RENDERED / name).read_text(encoding="utf-8") == renders()[name], (
        "run: python3 scripts/workstation/agent-hooks/render.py write")


def test_check_passes_on_the_committed_renders():
    r = run("check")
    assert r.returncode == 0, r.stderr


def test_check_fails_on_drift_and_write_repairs_it(tmp_path):
    out = tmp_path / "rendered"
    assert run("write", str(out)).returncode == 0
    assert run("check", str(out)).returncode == 0
    (out / "claude-hooks.json").write_text("{}\n")
    r = run("check", str(out))
    assert r.returncode == 1
    assert "claude-hooks.json" in r.stderr and "render.py write" in r.stderr
    (out / "stray.json").write_text("{}\n")
    assert run("write", str(out)).returncode == 0
    assert run("check", str(out)).returncode == 1
    assert "stray.json" in run("check", str(out)).stderr


def test_committed_claude_hooks_name_every_claude_hook():
    hooks = json.loads((RENDERED / "claude-hooks.json").read_text())["hooks"]
    commands = [h["command"] for groups in hooks.values() for g in groups for h in g["hooks"]]
    for script in ("zsh-guard.py", "scan-guard.py", "rm-guard.py", "fixer-suggest.py",
                   "auto-learn.py", "claude-presence/tag-agent", "claude-presence/heartbeat",
                   "claude-presence/release", "claude-tmux-state clear"):
        assert any(script in c for c in commands), script
    assert not any("~/.claude/hooks" in c or "/.claude/hooks/" in c for c in commands)
    auto = [h for g in hooks["Stop"] for h in g["hooks"] if "auto-learn" in h["command"]]
    assert auto[0]["async"] is True
    presence = [h for groups in hooks.values() for g in groups for h in g["hooks"]
                if "claude-presence" in h["command"]]
    assert {h["timeout"] for h in presence} == {3}


def test_claude_drop_in_is_only_the_hooks_block():
    data = json.loads((RENDERED / "claude-hooks.json").read_text())
    assert list(data) == ["hooks"]
    assert data["hooks"] == render.claude_hooks(render.load_manifest(MANIFEST))


def test_codex_hooks_file_has_only_codex_hook_entries():
    data = json.loads((RENDERED / "codex-hooks.json").read_text())
    assert set(data) == {"description", "hooks"}
    commands = [(e, h["command"]) for e, groups in data["hooks"].items()
                for g in groups for h in g["hooks"]]
    manifest_data = render.load_manifest(MANIFEST)
    want = [h for h in manifest_data["hooks"] if h["harnesses"].get("codex") == "hook"]
    assert len(commands) == len(want)
    for h in manifest_data["hooks"]:
        hit = [c for e, c in commands if e == h["event"] and c.endswith("; " + h["command"])]
        assert len(hit) == (1 if h in want else 0), h["name"]
    for groups in data["hooks"].values():
        for g in groups:
            for h in g["hooks"]:
                assert h["command"].startswith("exec 2>/dev/null; [ -x ")
                assert "export AGENT_HOOKS_HARNESS=codex; " in h["command"]
                assert h["onFailure"] == "continue"


def test_claude_drop_in_has_no_codex_only_hook():
    data = json.loads((RENDERED / "claude-hooks.json").read_text())
    flat = " ".join(h["command"] for gs in data["hooks"].values() for g in gs for h in g["hooks"])
    assert "codex budget" not in flat
    assert "AGENT_HOOKS_HARNESS=codex" not in flat


def test_codex_requirements_carries_the_policy_and_pins_hooks_on():
    parsed = tomllib.loads((RENDERED / "codex-requirements.toml").read_text())
    assert parsed["additional_developer_instructions"] == POLICY.read_text(encoding="utf-8")
    assert parsed["features"] == {"hooks": True}
    assert "hooks" not in parsed


def test_codex_hooks_and_the_old_toml_tables_list_the_same_hooks():
    data = render.load_manifest(MANIFEST)
    from_json = json.loads((RENDERED / "codex-hooks.json").read_text())["hooks"]
    from_toml = tomllib.loads(render.codex_toml(data))["hooks"]
    assert from_json == from_toml


# ------------------------------------------------------------- inline fallback

def test_inline_claude_settings_are_the_managed_settings_plus_policy_and_hooks():
    """devvm_managed_dropins: false installs this as managed-settings.json."""
    inline = json.loads((RENDERED / "claude-managed-settings-inline.json").read_text())
    base = json.loads(MANAGED.read_text(encoding="utf-8"))
    assert inline["claudeMd"] == POLICY.read_text(encoding="utf-8")
    assert inline["hooks"] == json.loads((RENDERED / "claude-hooks.json").read_text())["hooks"]
    assert {k: v for k, v in inline.items() if k not in ("claudeMd", "hooks")} == base


def test_inline_codex_requirements_carry_policy_and_the_same_hooks():
    parsed = tomllib.loads((RENDERED / "codex-requirements-inline.toml").read_text())
    assert parsed["additional_developer_instructions"] == POLICY.read_text(encoding="utf-8")
    assert parsed["features"] == {"hooks": True}
    assert parsed["hooks"] == json.loads((RENDERED / "codex-hooks.json").read_text())["hooks"]


def test_renders_refuse_a_base_that_already_holds_policy_or_hooks():
    data = render.validate(manifest(hook()))
    for key in ("claudeMd", "hooks"):
        with pytest.raises(render.ManifestError, match=key):
            render.renders(data, "policy\n", {key: "x"})


def test_codex_toml_after_the_policy_parses_as_one_document():
    data = render.load_manifest(MANIFEST)
    parsed = tomllib.loads(render.policy_toml("x\n") + "\n" + render.codex_toml(data))
    assert parsed["additional_developer_instructions"] == "x\n"
    assert parsed["hooks"]["UserPromptSubmit"][0]["hooks"][0]["onFailure"] == "continue"


def test_the_compaction_pair_is_retired():
    """It called the memory API with curl and injected the user's newest
    memories, not the session's; without an env key it fell back to a June
    memory.db (plan P3)."""
    names = {h["name"] for h in render.load_manifest(MANIFEST)["hooks"]}
    assert not names & {"pre-compact-backup", "post-compact-recovery"}
    assert not (HERE / "pre-compact-backup.sh").exists()
    assert not (HERE / "post-compact-recovery.sh").exists()
