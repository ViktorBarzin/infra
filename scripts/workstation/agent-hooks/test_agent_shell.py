"""Tests for agent-shell, the shellPath Pi runs every shell command through.

Pi calls its shellPath like bash: `<shellPath> -c <command>` (pi-coding-agent
dist/utils/shell.js, getBashShellConfig), with PI_SESSION_ID in the
environment. agent-shell runs the manifest's pi="shell" hooks first, then the
command in its own systemd scope. The hooks here are small fake scripts named
by a fixture manifest (AGENT_HOOKS_MANIFEST), and systemd-run is a fake that
records its argv.
"""
import json
import os
import pathlib
import subprocess
import sys
import time

import pytest

HERE = pathlib.Path(__file__).resolve().parent
AGENT_SHELL = HERE / "agent-shell"


class Box:
    def __init__(self, tmp):
        self.tmp = tmp
        self.bin = tmp / "bin"
        self.bin.mkdir()
        self.run_dir = tmp / "run"
        self.run_dir.mkdir()
        self.hooks = []
        self.manifest = tmp / "hooks.json"
        self.env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(tmp),
            "AGENT_HOOKS_MANIFEST": str(self.manifest),
            "XDG_RUNTIME_DIR": str(tmp / "no-user-bus"),
            "PI_SESSION_ID": "019b2c1e-pi-session",
            "SHELL": "/bin/false",  # a login shell that tells nothing
        }
        self.write_manifest()

    def hook_script(self, name, body, harnesses=None, timeout=5, requires=None):
        path = self.tmp / f"{name}.sh"
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)
        self.hooks.append({
            "name": name, "event": "PreToolUse", "matcher": "Bash", "command": str(path),
            "requires": str(requires or path), "timeout": timeout,
            "harnesses": harnesses or {"claude": "hook", "pi": "shell"},
        })
        self.write_manifest()
        return path

    def write_manifest(self):
        self.manifest.write_text(json.dumps({"version": 1, "hooks": self.hooks}))

    def user_bus(self):
        """A user bus and an agent-scope that logs its argv, then runs the command."""
        (self.run_dir / "bus").write_text("")
        self.env["XDG_RUNTIME_DIR"] = str(self.run_dir)
        sr = self.bin / "agent-scope"
        sr.write_text('#!/bin/bash\necho "$*" >> "$SR_LOG"\nshift 2\nexec "$@"\n')
        sr.chmod(0o755)
        self.env["SR_LOG"] = str(self.tmp / "sr.log")
        return self.tmp / "sr.log"

    def run(self, *args, cwd=None, **env):
        return subprocess.run([str(AGENT_SHELL), *args], capture_output=True, text=True,
                              timeout=60, env={**self.env, **env}, cwd=cwd or self.tmp)


@pytest.fixture()
def box(tmp_path):
    return Box(tmp_path)


def ran(box):
    return (box.tmp / "ran").exists()


TOUCH = "touch ran; echo out; echo err >&2"


# --------------------------------------------------------------- decisions

def test_exit_2_blocks_the_command_with_the_reason(box):
    box.hook_script("guard", 'cat >/dev/null; echo "BLOCKED by guard: no" >&2; exit 2')
    r = box.run("-c", TOUCH)
    assert r.returncode == 2
    assert "BLOCKED by guard: no" in r.stderr
    assert r.stdout == ""
    assert not ran(box)


def test_a_deny_decision_blocks_the_command(box):
    box.hook_script("guard", "cat >/dev/null; " + "echo '" + json.dumps({
        "hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                               "permissionDecisionReason": "denied: use devpg"}}) + "'")
    r = box.run("-c", TOUCH)
    assert r.returncode == 2
    assert "denied: use devpg" in r.stderr
    assert not ran(box)


def test_an_allow_lets_the_command_run_with_its_own_output_and_status(box):
    box.hook_script("guard", "cat >/dev/null; exit 0")
    r = box.run("-c", TOUCH + "; exit 7")
    assert (r.returncode, r.stdout, r.stderr) == (7, "out\n", "err\n")
    assert ran(box)


def test_an_allow_decision_json_lets_the_command_run(box):
    box.hook_script("guard", "cat >/dev/null; echo '{\"hookSpecificOutput\": "
                             "{\"permissionDecision\": \"allow\"}}'")
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


def test_a_crashing_hook_lets_the_command_run(box):
    box.hook_script("guard", "cat >/dev/null; echo 'Traceback: boom' >&2; exit 1")
    r = box.run("-c", TOUCH)
    assert r.returncode == 0
    assert "Traceback" not in r.stderr
    assert ran(box)


def test_a_missing_hook_lets_the_command_run(box):
    script = box.hook_script("guard", "exit 2")
    script.unlink()
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


def test_a_missing_required_file_skips_the_hook(box):
    box.hook_script("guard", "cat >/dev/null; exit 2", requires=box.tmp / "not-installed.py")
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


def test_a_hook_that_times_out_lets_the_command_run(box):
    box.hook_script("guard", "sleep 30; exit 2", timeout=1)
    start = time.monotonic()
    r = box.run("-c", TOUCH)
    assert r.returncode == 0
    assert ran(box)
    assert time.monotonic() - start < 10


def test_one_blocking_hook_among_allowing_ones_blocks(box):
    box.hook_script("a", "cat >/dev/null; exit 0")
    box.hook_script("b", 'cat >/dev/null; echo "BLOCKED by b" >&2; exit 2')
    r = box.run("-c", TOUCH)
    assert r.returncode == 2
    assert "BLOCKED by b" in r.stderr
    assert not ran(box)


def test_only_pi_shell_hooks_run(box):
    for name, harnesses in (("claude-only", {"claude": "hook"}),
                            ("pi-ext", {"pi": "extension"}),
                            ("off", {"pi": False})):
        box.hook_script(name, "cat >/dev/null; echo BLOCKED >&2; exit 2", harnesses=harnesses)
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


def test_an_unreadable_manifest_lets_the_command_run(box):
    box.manifest.write_text("{not json")
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


def test_a_missing_manifest_lets_the_command_run(box):
    box.manifest.unlink()
    assert box.run("-c", TOUCH).returncode == 0
    assert ran(box)


# --------------------------------------------------------------- the payload

def test_the_hook_gets_a_claude_format_pre_tool_use_payload(box):
    box.hook_script("rec", f'cat > {box.tmp}/payload.json')
    work = box.tmp / "work"
    work.mkdir()
    box.run("-c", "echo hi", cwd=work)
    payload = json.loads((box.tmp / "payload.json").read_text())
    assert payload == {"session_id": "019b2c1e-pi-session", "hook_event_name": "PreToolUse",
                       "tool_name": "Bash", "tool_input": {"command": "echo hi"},
                       "cwd": str(work), "harness": "pi"}
    # The presence hooks take the first "session_id" in the raw text.
    assert (box.tmp / "payload.json").read_text().startswith('{"session_id"')


def test_without_a_pi_session_the_session_id_is_empty(box):
    box.hook_script("rec", f'cat > {box.tmp}/payload.json')
    env = dict(box.env)
    del env["PI_SESSION_ID"]
    box.env = env
    box.run("-c", "true")
    assert json.loads((box.tmp / "payload.json").read_text())["session_id"] == ""


def test_the_real_guards_block_and_allow_through_agent_shell(box):
    for name in ("scan-guard", "rm-guard"):
        script = HERE / f"{name}.py"
        box.hooks.append({"name": name, "event": "PreToolUse", "matcher": "Bash",
                          "command": f"{sys.executable} {script}", "requires": str(script),
                          "timeout": 10, "harnesses": {"pi": "shell"}})
    box.write_manifest()
    r = box.run("-c", "du -sh ~")
    assert r.returncode == 2 and "BLOCKED by scan-guard" in r.stderr
    r = box.run("-c", "rm -rf $X/$Y")
    assert r.returncode == 2 and "rm-guard" in r.stderr
    r = box.run("-c", "echo fine")
    assert (r.returncode, r.stdout) == (0, "fine\n")


# --------------------------------------------------------------- how Pi calls it

def test_it_is_bash(box):
    r = box.run("-c", 'a=(x y z); [[ ${#a[@]} -eq 3 ]] && echo "$BASH_VERSION" | cut -c1')
    assert r.returncode == 0 and r.stdout.strip().isdigit()


def test_a_command_prefix_on_its_own_line_runs(box):
    # Pi's shellCommandPrefix is prepended with a newline.
    r = box.run("-c", "export GREETING=hi\necho $GREETING")
    assert r.stdout == "hi\n"


def test_extra_arguments_become_positional_parameters(box):
    r = box.run("-c", 'echo "$0 $1 $2"', "name", "one", "two")
    assert r.stdout == "name one two\n"


def test_stdin_mode_passes_through_to_bash(box):
    r = subprocess.run([str(AGENT_SHELL), "-s"], input="echo from-stdin\n", capture_output=True,
                       text=True, timeout=30, env=box.env)
    assert r.stdout == "from-stdin\n"


def test_pi_get_shell_config_accepts_it():
    """Pi's own resolver turns shellPath=agent-shell into `agent-shell -c`."""
    shell_js = pathlib.Path(
        "/usr/lib/node_modules/@earendil-works/pi-coding-agent/dist/utils/shell.js")
    if not shell_js.exists():
        pytest.skip("pi is not installed here")
    script = (f"import {{ getShellConfig }} from {json.dumps(str(shell_js))};"
              f"console.log(JSON.stringify(getShellConfig({json.dumps(str(AGENT_SHELL))})));")
    r = subprocess.run(["node", "--input-type=module", "-e", script], capture_output=True,
                       text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout) == {"shell": str(AGENT_SHELL), "args": ["-c"]}


# --------------------------------------------------------------- the scope

def test_with_a_user_bus_the_command_runs_in_its_sessions_scope(box):
    # One scope per Pi session keeps the page cache its commands read in a live
    # cgroup (agent-scope); the scope is held by the pi process, our parent.
    log = box.user_bus()
    r = box.run("-c", "echo scoped")
    assert r.stdout == "scoped\n"
    assert log.read_text().strip() == f"pi-019b2c1e-pi-session {os.getpid()} /bin/bash -c echo scoped"


def test_two_commands_of_one_session_ask_for_the_same_scope(box):
    log = box.user_bus()
    box.run("-c", "true")
    box.run("-c", "true")
    box.run("-c", "true", PI_SESSION_ID="other")
    names = [line.split()[0] for line in log.read_text().splitlines()]
    assert names == ["pi-019b2c1e-pi-session", "pi-019b2c1e-pi-session", "pi-other"]


def test_without_a_pi_session_the_command_gets_a_scope_of_its_own(box):
    log = box.user_bus()
    box.run("-c", "true", PI_SESSION_ID="")
    assert log.read_text().startswith(f" {os.getpid()} /bin/bash -c true")


def test_the_scope_passes_the_exit_status_back(box):
    box.user_bus()
    assert box.run("-c", "exit 5").returncode == 5


def test_without_a_user_bus_the_command_still_runs_unscoped(box):
    log = box.user_bus()
    box.env["XDG_RUNTIME_DIR"] = str(box.tmp / "elsewhere")
    r = box.run("-c", "echo plain")
    assert r.stdout == "plain\n"
    assert not log.exists()


def test_a_blocked_command_never_reaches_agent_scope(box):
    log = box.user_bus()
    box.hook_script("guard", "cat >/dev/null; exit 2")
    assert box.run("-c", TOUCH).returncode == 2
    assert not log.exists()


def test_hooks_do_not_leak_into_the_commands_environment(box):
    box.hook_script("guard", "cat >/dev/null; exit 0")
    r = box.run("-c", 'echo "${AGENT_HOOKS_HARNESS:-unset}"')
    assert r.stdout == "unset\n"


# --------------------------------------------------------------- the agent-tool keys
# t3-provision-users writes each user's agent-tool keys (MEMORY_API_KEY,
# PAGES_API_KEY) to ~/.config/agents/keys.env, mode 0600. homelab reads that
# file itself; agent-shell also exports it into Pi's commands, as
# claude-command-scope does for Claude Code's, so a skill that checks
# $PAGES_API_KEY still finds it. A variable already set wins.

# --------------------------------------------------------- login environment

def fake_login_shell(box, body):
    shell = box.tmp / "login-shell"
    shell.write_text("#!/bin/bash\necho \"$*\" >> \"$HOME/login-shell.log\"\n" + body + "\n")
    shell.chmod(0o755)
    box.env["SHELL"] = str(shell)
    return box.tmp / "login-shell.log"


LOGIN_VARS = ('VAULT_ADDR=https://vault.example PATH=/usr/bin:/home/u/.cargo/bin '
              'EDITOR=vim ANTHROPIC_API_KEY=sk-pay OPENAI_BASE_URL=http://proxy env -0')


def test_the_login_shells_variables_reach_the_command(box):
    log = fake_login_shell(box, LOGIN_VARS)
    r = box.run("-c", 'echo "$VAULT_ADDR|$PATH|$EDITOR|${ANTHROPIC_API_KEY:-none}|${OPENAI_BASE_URL:-none}"',
                EDITOR="nano")
    assert r.returncode == 0, r.stderr
    vault, path, editor, key, proxy = r.stdout.strip().split("|")
    assert vault == "https://vault.example"
    assert path == f"{box.bin}:/usr/bin:/bin:/home/u/.cargo/bin"  # Pi's PATH first
    assert editor == "nano"  # a variable Pi has wins
    assert (key, proxy) == ("none", "none")
    assert log.read_text().splitlines() == ["-l -c env -0"]


def test_the_login_environment_is_cached_until_a_startup_file_changes(box):
    log = fake_login_shell(box, LOGIN_VARS)
    for _ in range(3):
        assert box.run("-c", "true").returncode == 0
    assert len(log.read_text().splitlines()) == 1
    cache = box.tmp / ".cache" / "agent-hooks" / "login-env-v2.json"
    assert oct(cache.stat().st_mode & 0o777) == "0o600"
    (box.tmp / ".zshenv").write_text("export X=1\n")
    assert box.run("-c", "true").returncode == 0
    assert len(log.read_text().splitlines()) == 2


def test_only_what_the_startup_files_set_is_kept(box):
    # The login shell must not see the session's own variables, or a cached
    # session id or token would come back in a later session.
    fake_login_shell(box, "env -0")
    assert box.run("-c", "true", FOO_INHERITED="stale-session").returncode == 0
    r = box.run("-c", 'echo "${FOO_INHERITED:-none}|${PI_SESSION_ID:-none}"', PI_SESSION_ID="")
    assert r.stdout.strip() == "none|none"


def test_a_hanging_login_shell_still_lets_the_command_run(box):
    fake_login_shell(box, "sleep 30 & sleep 30")
    started = time.monotonic()
    r = box.run("-c", "echo ran")
    assert r.returncode == 0 and r.stdout.strip() == "ran"
    assert time.monotonic() - started < 15


def test_without_xdg_runtime_dir_the_scope_still_happens(box):
    if not pathlib.Path(f"/run/user/{os.getuid()}/bus").exists():
        pytest.skip("no user manager for this uid")
    log = box.user_bus()
    del box.env["XDG_RUNTIME_DIR"]
    r = box.run("-c", "echo $XDG_RUNTIME_DIR")
    assert r.returncode == 0, r.stderr
    assert log.exists()
    assert r.stdout.strip() == f"/run/user/{os.getuid()}"


def write_keys(box, text, mode=0o600):
    d = box.tmp / ".config" / "agents"
    d.mkdir(parents=True, exist_ok=True)
    f = d / "keys.env"
    f.write_text(text)
    f.chmod(mode)
    return f


def test_the_keys_file_reaches_the_command(box):
    write_keys(box, "# written by t3-provision-users\nMEMORY_API_KEY=mem-k\nPAGES_API_KEY=pages-k\n")
    r = box.run("-c", 'echo "$MEMORY_API_KEY $PAGES_API_KEY"')
    assert r.stdout == "mem-k pages-k\n"


def test_only_the_agent_tool_key_names_are_exported(box):
    """keys.env could hold any name; a nested pi, claude or codex must not get
    ANTHROPIC_API_KEY or a *_BASE_URL from it."""
    write_keys(box, "ANTHROPIC_API_KEY=leak\nANTHROPIC_BASE_URL=http://x\nOPENAI_API_KEY=o\n"
                    "MEMORY_API_KEY=mk\nMEMORY_API_URL=mu\nPAGES_API_KEY=pk\nPAGES_API_URL=pu\n")
    r = box.run("-c", 'echo "${ANTHROPIC_API_KEY:-unset} ${ANTHROPIC_BASE_URL:-unset} '
                      '${OPENAI_API_KEY:-unset} $MEMORY_API_KEY $MEMORY_API_URL $PAGES_API_KEY $PAGES_API_URL"',
                ANTHROPIC_API_KEY="", ANTHROPIC_BASE_URL="", OPENAI_API_KEY="")
    assert r.stdout == "unset unset unset mk mu pk pu\n"


def test_a_variable_already_set_wins_over_the_keys_file(box):
    write_keys(box, "MEMORY_API_KEY=from-file\n")
    r = box.run("-c", 'echo "$MEMORY_API_KEY"', MEMORY_API_KEY="from-env")
    assert r.stdout == "from-env\n"


def test_a_keys_file_others_can_read_is_not_used(box):
    write_keys(box, "MEMORY_API_KEY=mem-k\n", mode=0o644)
    r = box.run("-c", 'echo "${MEMORY_API_KEY:-unset}"')
    assert (r.returncode, r.stdout) == (0, "unset\n")


@pytest.mark.parametrize("line", ["lower=x", "=x", "junk", "1ABC=x"])
def test_lines_that_are_not_assignments_are_skipped(box, line):
    write_keys(box, f"{line}\nPAGES_API_KEY=a=b\n")
    r = box.run("-c", 'echo "$PAGES_API_KEY"')
    assert (r.returncode, r.stdout) == (0, "a=b\n")


def test_the_claude_settings_env_block_is_not_read_any_more(box):
    (box.tmp / ".claude").mkdir()
    (box.tmp / ".claude" / "settings.json").write_text(json.dumps({"env": {"MEMORY_API_KEY": "old"}}))
    r = box.run("-c", 'echo "${MEMORY_API_KEY:-unset}"')
    assert r.stdout == "unset\n"


def test_the_keys_file_also_reaches_a_scoped_command(box):
    box.user_bus()
    write_keys(box, "MEMORY_API_KEY=mem-k\n")
    assert box.run("-c", 'echo "$MEMORY_API_KEY"').stdout == "mem-k\n"


def test_without_a_keys_file_the_command_runs(box):
    r = box.run("-c", 'echo "${MEMORY_API_KEY:-unset}"')
    assert (r.returncode, r.stdout) == (0, "unset\n")


def test_the_hooks_do_not_get_the_keys(box):
    write_keys(box, "MEMORY_API_KEY=mem-k\n")
    out = box.tmp / "hook-env"
    box.hook_script("guard", f'cat >/dev/null; echo "${{MEMORY_API_KEY:-unset}}" > {out}; exit 0')
    assert box.run("-c", "true").returncode == 0
    assert out.read_text() == "unset\n"


# --------------------------------------------------------------- the session presence uses
# Each harness's shell wrapper exports AGENT_SESSION_ID for the commands it
# runs, and presence reads it first, so the innermost harness owns a claim: a
# claude started from Pi's bash gets its own id from claude-command-scope, and
# a Pi started from a Claude shell gets Pi's id from here.

def test_the_command_gets_the_pi_session_as_agent_session_id(box):
    r = box.run("-c", 'echo "$AGENT_SESSION_ID"', AGENT_SESSION_ID="outer-claude-session")
    assert r.stdout == "019b2c1e-pi-session\n"


def test_without_a_pi_session_an_inherited_agent_session_id_is_dropped(box):
    env = dict(box.env)
    del env["PI_SESSION_ID"]
    box.env = env
    r = box.run("-c", 'echo "${AGENT_SESSION_ID:-unset}"', AGENT_SESSION_ID="outer-claude-session")
    assert r.stdout == "unset\n"


def test_it_starts_quickly_without_hooks(box):
    start = time.monotonic()
    for _ in range(5):
        box.run("-c", "true")
    assert (time.monotonic() - start) / 5 < 1.0
