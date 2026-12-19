"""Tests for unwire-user-hooks.py: per-user copies of the managed hooks are pruned."""
import json
import os
import pathlib
import stat
import subprocess
import sys

SCRIPT = pathlib.Path(__file__).resolve().parent / "unwire-user-hooks.py"

MOVED = ("auto-learn.py", "pre-compact-backup.sh", "post-compact-recovery.sh", "zsh-guard.py",
         "scan-guard.py", "rm-guard.py", "fixer-suggest.py")


def run(home: pathlib.Path, stdin_script: bool = False) -> subprocess.CompletedProcess:
    if stdin_script:
        # How t3-provision-users.sh runs it: root feeds the file to a python
        # running as the user, so __file__ is not available.
        return subprocess.run([sys.executable, "-", str(home)], input=SCRIPT.read_text(),
                              capture_output=True, text=True)
    return subprocess.run([sys.executable, str(SCRIPT), str(home)], capture_output=True, text=True)


def settings_path(home: pathlib.Path) -> pathlib.Path:
    return home / ".claude" / "settings.json"


def write_settings(home: pathlib.Path, settings: dict) -> None:
    p = settings_path(home)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(settings, indent=2))
    p.chmod(0o600)


def read_settings(home: pathlib.Path) -> dict:
    return json.loads(settings_path(home).read_text())


def commands(settings: dict) -> list[str]:
    return [h["command"] for groups in settings.get("hooks", {}).values() for g in groups for h in g["hooks"]]


def legacy_settings(home: pathlib.Path) -> dict:
    """What wire-memory-hooks.py used to write, plus a hook of the user's own."""
    d = f"{home}/.claude/hooks"
    return {
        "env": {"MEMORY_API_KEY": "redacted-test-value"},
        "model": "x",
        "hooks": {
            "PreCompact": [{"hooks": [{"type": "command", "command": f"{d}/pre-compact-backup.sh", "timeout": 30}]}],
            "UserPromptSubmit": [
                {"hooks": [{"type": "command", "command": f"{d}/post-compact-recovery.sh", "timeout": 10}]},
                {"hooks": [{"type": "command", "command": "/usr/local/bin/my-own-hook"}]},
            ],
            "Stop": [{"hooks": [{"type": "command", "command": f"python3 {d}/auto-learn.py", "async": True}]}],
            "PreToolUse": [
                {"matcher": "Bash", "hooks": [{"type": "command", "command": f"python3 {d}/zsh-guard.py", "timeout": 5}]},
                {"matcher": "Bash", "hooks": [{"type": "command", "command": f"python3 {d}/scan-guard.py", "timeout": 5}]},
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": f"python3 {d}/rm-guard.py", "timeout": 5},
                    {"type": "command", "command": "python3 ~/.claude/hooks/mine.py"},
                ]},
            ],
            "PostToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": f"python3 {d}/fixer-suggest.py", "timeout": 5}]}],
        },
    }


def test_managed_hooks_are_removed_and_the_users_own_survive(tmp_path):
    write_settings(tmp_path, legacy_settings(tmp_path))
    r = run(tmp_path)
    assert r.returncode == 0, r.stderr
    after = read_settings(tmp_path)
    cmds = commands(after)
    assert not any(name in c for name in MOVED for c in cmds)
    assert sorted(cmds) == sorted(["/usr/local/bin/my-own-hook", "python3 ~/.claude/hooks/mine.py"])
    assert after["hooks"]["PreToolUse"] == [{"matcher": "Bash", "hooks": [
        {"type": "command", "command": "python3 ~/.claude/hooks/mine.py"}]}]
    assert set(after["hooks"]) == {"UserPromptSubmit", "PreToolUse"}


def test_env_and_other_settings_are_untouched(tmp_path):
    before = legacy_settings(tmp_path)
    write_settings(tmp_path, before)
    run(tmp_path)
    after = read_settings(tmp_path)
    assert after["env"] == before["env"]
    assert after["model"] == "x"
    assert list(after) == list(before)


def test_tilde_and_home_variable_spellings_are_removed(tmp_path):
    write_settings(tmp_path, {"hooks": {"Stop": [{"hooks": [
        {"type": "command", "command": "python3 ~/.claude/hooks/auto-learn.py"},
        {"type": "command", "command": "python3 $HOME/.claude/hooks/scan-guard.py"},
    ]}]}})
    run(tmp_path)
    assert "hooks" not in read_settings(tmp_path)


def test_retired_hooks_are_removed(tmp_path):
    write_settings(tmp_path, {"hooks": {"UserPromptSubmit": [{"hooks": [
        {"type": "command", "command": f"python3 {tmp_path}/.claude/hooks/homelab-memory-recall.py"},
        {"type": "command", "command": f"python3 {tmp_path}/.claude/hooks/unslop-check.py"},
        {"type": "command", "command": f"{tmp_path}/.claude/plugins/claude-memory/hooks/x.sh"},
    ]}]}})
    run(tmp_path)
    assert commands(read_settings(tmp_path)) == []


def test_managed_paths_are_not_mistaken_for_per_user_ones(tmp_path):
    managed = "python3 /usr/local/libexec/agent-hooks/scan-guard.py"
    write_settings(tmp_path, {"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": managed}]}]}})
    r = run(tmp_path)
    assert (r.returncode, r.stdout, r.stderr) == (0, "", "")
    assert commands(read_settings(tmp_path)) == [managed]


def test_nothing_to_do_is_silent_and_leaves_the_file_alone(tmp_path):
    write_settings(tmp_path, {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "x"}]}]}})
    p = settings_path(tmp_path)
    text, mtime = p.read_text(), p.stat().st_mtime_ns
    r = run(tmp_path)
    assert (r.returncode, r.stdout, r.stderr) == (0, "", "")
    assert p.read_text() == text
    assert p.stat().st_mtime_ns == mtime


def test_a_change_is_reported_once_and_a_second_run_is_silent(tmp_path):
    write_settings(tmp_path, legacy_settings(tmp_path))
    first = run(tmp_path)
    assert "7" in first.stdout and str(settings_path(tmp_path)) in first.stdout
    second = run(tmp_path)
    assert (second.returncode, second.stdout) == (0, "")


def test_mode_stays_600(tmp_path):
    write_settings(tmp_path, legacy_settings(tmp_path))
    run(tmp_path)
    assert stat.S_IMODE(os.stat(settings_path(tmp_path)).st_mode) == 0o600
    assert not list(settings_path(tmp_path).parent.glob("*.tmp"))


def test_missing_settings_is_a_quiet_no_op(tmp_path):
    r = run(tmp_path)
    assert (r.returncode, r.stdout, r.stderr) == (0, "", "")
    assert not settings_path(tmp_path).exists()


def test_unreadable_settings_exit_1_and_are_left_alone(tmp_path):
    p = settings_path(tmp_path)
    p.parent.mkdir(parents=True)
    p.write_text("{not json")
    r = run(tmp_path)
    assert r.returncode == 1
    assert p.read_text() == "{not json"


def test_runs_from_stdin_as_the_provisioner_does(tmp_path):
    write_settings(tmp_path, legacy_settings(tmp_path))
    r = run(tmp_path, stdin_script=True)
    assert r.returncode == 0, r.stderr
    assert not any("auto-learn.py" in c for c in commands(read_settings(tmp_path)))
