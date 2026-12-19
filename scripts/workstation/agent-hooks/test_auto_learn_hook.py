#!/usr/bin/env python3
"""Unit tests for auto-learn.py's store path (Stop hook, ADR-0007).

Focus: the exact argv handed to `homelab memory store`, and the recall
that decides whether anything is stored: a recall that fails (the memory API
answered 504 on 2026-12-19, or timed out) stores nothing and is logged, since a
store without the duplicate check writes duplicates.

Pure python: subprocess is mocked — no network, no real CLI. Run:

    python3 -m pytest -q scripts/workstation/agent-hooks/test_auto_learn_hook.py
"""

import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import time
import types

import pytest

_HOOK_PATH = pathlib.Path(__file__).resolve().parent / "auto-learn.py"
_spec = importlib.util.spec_from_file_location("auto_learn", _HOOK_PATH)
hook = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(hook)

CATEGORY_MAP = {
    "correction": "preferences",
    "preference": "preferences",
    "decision": "decisions",
    "fact": "facts",
}

class FakeCLI:
    """Dispatches mocked `homelab memory recall|store` invocations."""

    def __init__(self, first_id=77):
        self.calls = []
        self.next_id = first_id
        self.recalled = []  # contents `memory recall` answers with
        # What a failed recall looks like: a namespace to return, or an
        # exception to raise. None means recall answers normally.
        self.recall_failure = None

    def run(self, cmd, **kwargs):
        self.calls.append(list(cmd))
        if cmd[1:3] == ["memory", "recall"]:
            if isinstance(self.recall_failure, BaseException):
                raise self.recall_failure
            if self.recall_failure is not None:
                return self.recall_failure
            memories = [{"id": i, "content": c} for i, c in enumerate(self.recalled, 1)]
            return types.SimpleNamespace(returncode=0, stdout=json.dumps({"memories": memories}) + "\n",
                                         stderr="")
        if cmd[1:3] == ["memory", "store"]:
            mid, self.next_id = self.next_id, self.next_id + 1
            return types.SimpleNamespace(
                returncode=0, stdout=json.dumps({"id": mid, "status": "stored"}) + "\n",
                stderr="")
        raise AssertionError(f"unexpected homelab invocation: {cmd}")

    @property
    def stores(self):
        return [c for c in self.calls if c[1:3] == ["memory", "store"]]


@pytest.fixture()
def cli(monkeypatch, tmp_path):
    fake = FakeCLI()
    monkeypatch.setattr(hook, "_homelab_path", lambda: "/usr/local/bin/homelab")
    monkeypatch.setattr(hook, "ERRORS_LOG", str(tmp_path / "errors.log"))
    monkeypatch.setattr(hook.subprocess, "run", fake.run)
    monkeypatch.delenv("CLAUDE_MEMORY_API_KEY", raising=False)
    monkeypatch.setenv("MEMORY_API_KEY", "test-key")
    monkeypatch.setenv("HOME", str(tmp_path))  # never the real ~/.config/agents/keys.env
    return fake


def _errors_log(module):
    p = pathlib.Path(module.ERRORS_LOG)
    return p.read_text() if p.exists() else ""


def _event(content="hub summary", parts=(), **extra):
    e = {"type": "fact", "content": content, "importance": 0.7,
         "expanded_keywords": "alpha beta gamma delta epsilon",
         "supersedes": None, "parts": list(parts)}
    e.update(extra)
    return e


# ------------------------------------------------------------ argv contract

def test_parts_link_to_hub(cli):
    hook._store_event(_event(parts=["detail one", "detail two"]), CATEGORY_MAP)
    stores = cli.stores
    assert len(stores) == 3
    assert stores[0][3] == "hub summary"
    assert "--link" not in stores[0]                 # the hub itself is never linked
    for argv, part in zip(stores[1:], ["detail one", "detail two"]):
        assert argv[3] == part                       # content is EXACTLY the part text
        assert argv[argv.index("--link") + 1] == "part-of:77"
    assert _errors_log(hook) == ""


def test_no_link_probe_runs(cli):
    # Every deployed homelab has had --link since v0.13.0 (v0.69 on
    # 2026-12-19), so the old `memory store --help` probe is gone.
    hook._store_event(_event(parts=["detail one"]), CATEGORY_MAP)
    assert not any("--help" in c for c in cli.calls)


# ------------------------------------------------------- a failed recall stores nothing

RECALL_504 = types.SimpleNamespace(
    returncode=1, stdout="",
    stderr='homelab: memory API POST /api/memories/recall -> 504: {"error": true, "code": 504, '
           '"message": "Gateway Timeout"}\n')


def test_a_504_recall_stores_nothing_and_is_logged(cli):
    cli.recall_failure = RECALL_504
    hook._store_event(_event(parts=["detail one"]), CATEGORY_MAP)
    assert cli.stores == []
    log = _errors_log(hook)
    assert "recall failed" in log and "504" in log
    assert "hub summary" not in log                 # never the candidate itself


def test_a_recall_timeout_stores_nothing_and_is_logged(cli):
    cli.recall_failure = subprocess.TimeoutExpired(["homelab"], 15)
    hook._store_event(_event(), CATEGORY_MAP)
    assert cli.stores == []
    assert "recall failed" in _errors_log(hook)


def test_an_unreadable_recall_answer_stores_nothing(cli):
    cli.recall_failure = types.SimpleNamespace(returncode=0, stdout="<html>bad gateway", stderr="")
    hook._store_event(_event(), CATEGORY_MAP)
    assert cli.stores == []
    assert "recall failed" in _errors_log(hook)


def test_a_recall_with_no_match_stores_one(cli):
    hook._store_event(_event(), CATEGORY_MAP)
    assert len(cli.stores) == 1


def test_keyless_user_stores_nothing_silently(cli, monkeypatch):
    monkeypatch.delenv("MEMORY_API_KEY", raising=False)
    hook._store_event(_event(parts=["detail one"]), CATEGORY_MAP)
    assert cli.calls == []                           # no store, no probe
    assert _errors_log(hook) == ""
    assert not hook._memory_wired()


def _keys_file(home, text):
    d = pathlib.Path(home) / ".config" / "agents"
    d.mkdir(parents=True, exist_ok=True)
    f = d / "keys.env"
    f.write_text(text)
    f.chmod(0o600)


def test_keys_file_alone_wires_memory(cli, monkeypatch, tmp_path):
    """Claude Code's env no longer carries the key (t3-provision-users moves it
    to ~/.config/agents/keys.env, which homelab reads), so an empty env with
    the file must still store."""
    monkeypatch.delenv("MEMORY_API_KEY", raising=False)
    _keys_file(tmp_path, "# t3-provision-users\nMEMORY_API_KEY=k\n")
    assert hook._memory_wired()
    hook._store_event(_event(), CATEGORY_MAP)
    assert len(cli.stores) == 1


def test_keys_file_without_a_memory_key_is_not_wired(cli, monkeypatch, tmp_path):
    monkeypatch.delenv("MEMORY_API_KEY", raising=False)
    _keys_file(tmp_path, "PAGES_API_KEY=p\nMEMORY_API_KEY=\n")
    assert not hook._memory_wired()


def test_without_homelab_nothing_is_wired(cli, monkeypatch):
    monkeypatch.setattr(hook, "_homelab_path", lambda: None)
    assert not hook._memory_wired()


# ------------------------------------------------------- ADR-0007 bound guard

def test_oversize_content_rejected_never_stored(cli):
    hook._store_event(_event(content="x" * (hook.MEMORY_BOUND + 1)), CATEGORY_MAP)
    assert cli.stores == []
    assert "exceeds" in _errors_log(hook)


def test_oversize_part_skipped_others_stored(cli):
    hook._store_event(
        _event(parts=["ok one", "y" * (hook.MEMORY_BOUND + 1), "ok two"]),
        CATEGORY_MAP)
    stores = cli.stores
    assert [argv[3] for argv in stores] == ["hub summary", "ok one", "ok two"]
    assert "part rejected" in _errors_log(hook)


def test_hub_id_unparseable_stores_parts_unlinked(cli, monkeypatch):
    real_run = cli.run

    def run_with_bad_store_output(cmd, **kwargs):
        res = real_run(cmd, **kwargs)
        if cmd[1:3] == ["memory", "store"] and cmd[3:4] != ["--help"]:
            return types.SimpleNamespace(returncode=0, stdout="stored ok\n", stderr="")
        return res

    monkeypatch.setattr(hook.subprocess, "run", run_with_bad_store_output)
    hook._store_event(_event(parts=["detail one"]), CATEGORY_MAP)
    assert len(cli.stores) == 2
    for argv in cli.stores:
        assert "--link" not in argv
    assert "unlinked" in _errors_log(hook)


# ------------------------------------------------------------- error logging

def test_errors_log_rotates_at_size_cap(cli):
    log = pathlib.Path(hook.ERRORS_LOG)
    log.write_text("x" * (hook.ERRORS_LOG_MAX_BYTES + 1))
    hook._log_error("fresh line after rotation")
    assert pathlib.Path(str(log) + ".1").exists()
    text = log.read_text()
    assert "fresh line after rotation" in text
    assert len(text) < 1000


# ------------------------------------------------------- near-duplicate skip

def test_a_near_duplicate_of_a_recalled_memory_is_not_stored(cli):
    cli.recalled = ["Viktor prefers OpenTofu over Terraform for every stack."]
    hook._store_event(_event(content="Viktor prefers OpenTofu over Terraform for every stack"),
                      CATEGORY_MAP)
    assert cli.stores == []
    recall = [c for c in cli.calls if c[1:3] == ["memory", "recall"]]
    assert recall and recall[0][3] == "Viktor prefers OpenTofu over Terraform for every stack"


def test_an_unrelated_recalled_memory_does_not_block_the_store(cli):
    cli.recalled = ["The NFS server is at 192.168.1.127."]
    hook._store_event(_event(content="Viktor prefers OpenTofu over Terraform for every stack"),
                      CATEGORY_MAP)
    assert len(cli.stores) == 1
    argv = cli.stores[0]
    assert argv[argv.index("--tags") + 1].split(",")[0] == "auto-learned"


def test_a_duplicate_part_is_skipped_and_the_rest_stored(cli):
    cli.recalled = ["detail two is already known"]
    hook._store_event(_event(parts=["detail one, brand new", "detail two is already known"]),
                      CATEGORY_MAP)
    assert [argv[3] for argv in cli.stores] == ["hub summary", "detail one, brand new"]


# ------------------------------------------------------- the whole hook, end to end
#
# auto-learn.py runs as a real process with a fake `pi` (the judge) and a fake
# `homelab` (memory recall and store) first on PATH. Both log their argv.

FAKE_PI = r"""#!/usr/bin/env python3
import json, os, sys, time
stdin = "" if sys.stdin.isatty() else sys.stdin.read()
time.sleep(float(os.environ.get("FAKE_PI_SLEEP", "0")))
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(json.dumps({"tool": "pi", "argv": sys.argv[1:], "stdin": stdin,
                         "sid": os.getsid(0),
                         "child": os.environ.get("AGENT_HOOKS_CHILD"),
                         "anthropic_env": {k: v for k, v in os.environ.items()
                                           if k.startswith("ANTHROPIC_")}}) + "\n")
if os.environ.get("FAKE_PI_EXIT"):
    sys.stderr.write("No API key found for anthropic\n")
    sys.exit(int(os.environ["FAKE_PI_EXIT"]))
sys.stdout.write(os.environ.get("FAKE_JUDGE", '{"events": []}'))
"""

FAKE_HOMELAB = r"""#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(json.dumps({"tool": "homelab", "argv": sys.argv[1:]}) + "\n")
args = sys.argv[1:]
if args[:2] == ["memory", "recall"] and os.environ.get("FAKE_RECALL_STATUS"):
    sys.stderr.write("homelab: memory API POST /api/memories/recall -> %s: Gateway Timeout\n"
                     % os.environ["FAKE_RECALL_STATUS"]); sys.exit(1)
if args[:2] == ["memory", "recall"]:
    print(json.dumps({"memories": [{"id": 1, "content": c}
                                   for c in json.loads(os.environ.get("FAKE_RECALL", "[]"))]}))
    sys.exit(0)
if args[:2] == ["memory", "store"]:
    print(json.dumps({"id": 501, "status": "stored"})); sys.exit(0)
sys.exit(3)
"""

JUDGE_ONE_EVENT = json.dumps({"events": [{
    "type": "correction", "content": "Use OpenTofu through scripts/tg, never bare terraform.",
    "importance": 0.85, "expanded_keywords": "opentofu terragrunt tg wrapper apply plan",
    "supersedes": None, "parts": []}]})

USER_TEXT = "No, never run bare terraform here; always go through scripts/tg."
ASSISTANT_TEXT = "Understood. I will use scripts/tg for every plan and apply."


def _transcript_line(kind, content, **extra):
    entry = {"type": kind, "isSidechain": False, "sessionId": "s1", "uuid": "u",
             "message": {"role": kind, "content": content}}
    entry.update(extra)
    return json.dumps(entry)


def claude_transcript(path, user_text=USER_TEXT):
    """A Claude Code transcript as it is on disk: meta and slash-command lines,
    an earlier exchange, then the real prompt, thinking, text, a tool call
    and its result, and the closing text."""
    lines = [
        json.dumps({"type": "custom-title", "title": "x"}),
        _transcript_line("user", "an earlier question that was already judged"),
        _transcript_line("assistant", [{"type": "text", "text": "an earlier answer"}]),
        _transcript_line("user", "<local-command-caveat>Caveat: run directly</local-command-caveat>",
                         isMeta=True),
        _transcript_line("user", "<command-name>/compact</command-name>"),
        _transcript_line("user", "This session is being continued from a previous conversation",
                         isCompactSummary=True),
    ]
    if user_text is not None:
        lines.append(_transcript_line("user", [{"type": "text", "text": user_text}]))
    lines += [
        _transcript_line("assistant", [{"type": "thinking", "thinking": "secret thoughts"}]),
        _transcript_line("assistant", [{"type": "text", "text": "Checking the wrapper."}]),
        _transcript_line("assistant", [{"type": "tool_use", "id": "t1", "name": "Bash",
                                        "input": {"command": "ls scripts"}}]),
        _transcript_line("user", [{"type": "tool_result", "tool_use_id": "t1", "content": "tg"}]),
        _transcript_line("assistant", [{"type": "text", "text": ASSISTANT_TEXT}]),
        _transcript_line("assistant", [{"type": "text", "text": "side"}], isSidechain=True),
        json.dumps({"type": "system", "subtype": "stop_hook_summary"}),
    ]
    if user_text is None:
        # No prompt in this turn: drop the earlier exchange's real prompt too.
        lines = [line for line in lines if "an earlier question" not in line]
    path.write_text("\n".join(lines) + "\n")
    return str(path)


@pytest.fixture()
def box(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for name, body in (("pi", FAKE_PI), ("homelab", FAKE_HOMELAB)):
        (bindir / name).write_text(body)
        (bindir / name).chmod(0o755)
    home = tmp_path / "home"
    home.mkdir()
    env = {"PATH": f"{bindir}:/usr/bin:/bin", "HOME": str(home), "MEMORY_API_KEY": "test-key",
           "FAKE_LOG": str(tmp_path / "log.jsonl"), "FAKE_JUDGE": JUDGE_ONE_EVENT}
    return types.SimpleNamespace(tmp=tmp_path, env=env, log=tmp_path / "log.jsonl")


def detached_alive(marker):
    """True while a process whose environment holds marker still runs: the
    worker auto-learn detaches, or the fake pi or homelab it started."""
    needle = marker.encode()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/environ", "rb") as fh:
                if needle in fh.read().split(b"\0"):
                    return True
        except OSError:
            continue
    return False


def wait_detached(marker, timeout=30):
    deadline = time.monotonic() + timeout
    while detached_alive(marker):
        assert time.monotonic() < deadline, "the detached auto-learn worker did not finish"
        time.sleep(0.05)


def run_hook(box, payload, **env):
    """Run the hook, then wait for the work it detached."""
    proc = subprocess.run([sys.executable, str(_HOOK_PATH)], input=json.dumps(payload),
                          capture_output=True, text=True, timeout=30, env={**box.env, **env})
    assert proc.returncode == 0, proc.stderr
    wait_detached(f"FAKE_LOG={box.log}")
    calls = []
    if box.log.exists():
        calls = [json.loads(line) for line in box.log.read_text().splitlines()]
    return calls


def judge_calls(calls):
    return [c for c in calls if c["tool"] == "pi"]


def store_calls(calls):
    return [c["argv"] for c in calls if c["tool"] == "homelab"
            and c["argv"][:2] == ["memory", "store"] and c["argv"][2:3] != ["--help"]]



def test_the_hook_returns_at_once_and_its_detached_worker_finishes(box):
    """Every harness runs auto-learn as a short sync hook: the judge and the
    store run in a worker in a session of its own, with no pipe to the
    harness, so codex exec exiting or a hook timeout cannot kill it."""
    payload = {"session_id": "s1", "last_user_message": USER_TEXT,
               "last_assistant_message": ASSISTANT_TEXT}
    started = time.monotonic()
    proc = subprocess.run([sys.executable, str(_HOOK_PATH)], input=json.dumps(payload),
                          capture_output=True, text=True, timeout=30,
                          env={**box.env, "FAKE_PI_SLEEP": "3"})
    took = time.monotonic() - started
    assert proc.returncode == 0 and (proc.stdout, proc.stderr) == ("", "")
    assert took < 2, f"the hook took {took:.1f}s; the judge sleeps 3s"
    assert not box.log.exists()                      # the judge is still running
    wait_detached(f"FAKE_LOG={box.log}")
    calls = [json.loads(line) for line in box.log.read_text().splitlines()]
    [judge] = judge_calls(calls)
    assert judge["sid"] != os.getsid(0)              # its own session
    assert len(store_calls(calls)) == 1


def test_the_manifest_runs_auto_learn_stop_as_a_short_sync_hook():
    manifest = json.loads((_HOOK_PATH.parent / "hooks.json").read_text())
    [entry] = [h for h in manifest["hooks"] if h["name"] == "auto-learn"]
    assert not entry.get("async")
    assert entry["timeout"] <= 10


def test_a_claude_transcript_exchange_is_judged_and_stored(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t, "hook_event_name": "Stop"})
    [judge] = judge_calls(calls)
    prompt = judge["stdin"]
    assert USER_TEXT in prompt
    assert ASSISTANT_TEXT in prompt and "Checking the wrapper." in prompt
    for absent in ("an earlier question", "Caveat", "/compact", "continued from",
                   "secret thoughts", "side"):
        assert absent not in prompt, absent
    [store] = store_calls(calls)
    assert store[2] == "Use OpenTofu through scripts/tg, never bare terraform."
    assert store[store.index("--tags") + 1] == "auto-learned,correction"


def test_the_judge_is_a_bare_pi_on_haiku_marked_as_a_child(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT, "harness": "pi"})
    [judge] = judge_calls(calls)
    assert judge["argv"] == [
        "-p", "--no-session", "--no-extensions", "--no-skills", "--no-context-files",
        "--no-prompt-templates", "--no-tools", "--model", "anthropic/claude-haiku-5-5",
        "--thinking", "off", hook.JUDGE_INSTRUCTION]
    assert judge["child"] == "1"


def test_the_exchange_reaches_the_judge_on_stdin_never_on_argv(box):
    # Any user on the box can read a process's argv with ps, and the exchange
    # can hold a pasted token.
    secret = "tok_" + "a1b2c3d4e5f6" * 3
    calls = run_hook(box, {"session_id": "s1", "last_user_message": f"{USER_TEXT} {secret}",
                           "last_assistant_message": f"{ASSISTANT_TEXT} reply-{secret}"})
    [judge] = judge_calls(calls)
    assert secret in judge["stdin"] and f"reply-{secret}" in judge["stdin"]
    assert USER_TEXT in judge["stdin"]
    for arg in judge["argv"]:
        assert secret not in arg and USER_TEXT not in arg and ASSISTANT_TEXT not in arg


def test_the_judge_signs_in_with_the_users_claude_token_not_an_api_key(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT},
                     CLAUDE_CODE_OAUTH_TOKEN="oauth-from-env", ANTHROPIC_API_KEY="pay-per-use",
                     ANTHROPIC_BASE_URL="https://proxy.invalid", ANTHROPIC_AUTH_TOKEN="bearer")
    [judge] = judge_calls(calls)
    assert judge["anthropic_env"] == {"ANTHROPIC_OAUTH_TOKEN": "oauth-from-env"}


def test_the_judge_token_comes_from_claude_auth_sync_when_the_env_lacks_it(box):
    env_file = pathlib.Path(box.env["HOME"]) / ".config" / "claude-auth-sync" / "claude-oauth.env"
    env_file.parent.mkdir(parents=True)
    env_file.write_text("# managed\nCLAUDE_CODE_OAUTH_TOKEN=oauth-from-file\n")
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT})
    [judge] = judge_calls(calls)
    assert judge["anthropic_env"] == {"ANTHROPIC_OAUTH_TOKEN": "oauth-from-file"}


def test_an_oauth_token_already_set_for_pi_is_kept(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT},
                     ANTHROPIC_OAUTH_TOKEN="pi-own", CLAUDE_CODE_OAUTH_TOKEN="claude")
    [judge] = judge_calls(calls)
    assert judge["anthropic_env"] == {"ANTHROPIC_OAUTH_TOKEN": "pi-own"}


def test_a_failed_judge_is_logged_without_the_exchange(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT}, FAKE_PI_EXIT="1")
    assert len(judge_calls(calls)) == 1 and store_calls(calls) == []
    log = (pathlib.Path(box.env["HOME"]) / ".claude" / "tmp" / "memory-recall-errors.log").read_text()
    assert "auto-learn: judge exited 1: No API key found for anthropic" in log
    assert USER_TEXT not in log


def test_a_pi_subagent_child_is_not_judged(box):
    # pi-subagents' background runner loads ambient extensions, so its child
    # sessions settle like a person's; their "user message" is a task brief.
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT, "harness": "pi"},
                     PI_SUBAGENT_CHILD="1")
    assert calls == []


T3_AGENT_PROMPT = ('[T3 Code: the agent in T3 thread "141208be" sent this message, not the user.]\n\n'
                   "Act as the test sub-agent and always prefer the blue theme from now on.")


def test_a_prompt_t3_relayed_from_an_agent_is_not_judged(box):
    # T3 marks every message its tools send (delegate briefs, thread sends,
    # scheduled tasks). The earlier real prompt must not be judged instead.
    t = claude_transcript(box.tmp / "t.jsonl", user_text=T3_AGENT_PROMPT)
    assert judge_calls(run_hook(box, {"session_id": "s1", "transcript_path": t})) == []


def test_a_t3_relayed_last_user_message_is_not_judged(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": T3_AGENT_PROMPT,
                           "last_assistant_message": ASSISTANT_TEXT, "harness": "pi"})
    assert judge_calls(calls) == []


@pytest.mark.parametrize("args,sub", [
    (["exec", "fix it"], "exec"),
    (["e", "fix it"], "e"),
    (["-m", "gpt-6.2-sol", "exec", "x"], "exec"),
    (["-c", "a=b", "--model", "m", "resume"], "resume"),
    (["-p", "e"], None),
    (["--full-auto"], None),
    ([], None),
])
def test_only_the_codex_subcommand_counts_as_exec(args, sub):
    assert hook.codex_subcommand(args) == sub


def test_a_headless_claude_print_run_is_not_judged(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t}, CLAUDE_CODE_ENTRYPOINT="sdk-cli")
    assert calls == []


def test_a_t3_delegated_task_thread_is_not_judged(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT, "harness": "pi"},
                     T3CODE_THREAD_ID="thread:delegated-task:command%3Amcp%3Aabc")
    assert calls == []


def test_a_t3_session_typed_by_the_person_is_judged(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t},
                     CLAUDE_CODE_ENTRYPOINT="t3-code", T3CODE_THREAD_ID="c71457f9-0555-4ed0")
    assert len(judge_calls(calls)) == 1


def test_the_judge_is_told_to_ignore_agent_written_prompts():
    assert "written by a program or another AI agent" in hook.JUDGE_PROMPT


def test_stdin_fields_win_over_the_transcript(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t,
                           "last_user_message": "Actually our NFS server lives at 192.168.1.127.",
                           "last_assistant_message": "Noted, NFS is at 192.168.1.127."})
    prompt = judge_calls(calls)[0]["stdin"]
    assert "192.168.1.127" in prompt
    assert USER_TEXT not in prompt


def test_claude_last_assistant_message_with_the_user_text_from_the_transcript(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t,
                           "last_assistant_message": "The final words of the reply."})
    prompt = judge_calls(calls)[0]["stdin"]
    assert USER_TEXT in prompt
    assert "The final words of the reply." in prompt
    assert ASSISTANT_TEXT not in prompt


def test_a_pi_payload_is_never_read_as_a_claude_transcript(box):
    t = claude_transcript(box.tmp / "t.jsonl")
    calls = run_hook(box, {"session_id": "s1", "transcript_path": t, "harness": "pi",
                           "last_user_message": "", "last_assistant_message": ASSISTANT_TEXT})
    assert judge_calls(calls) == []


def test_the_judges_own_run_never_triggers_auto_learn(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT}, AGENT_HOOKS_CHILD="1")
    assert calls == []


def test_a_turn_without_a_user_message_is_skipped(box):
    t = claude_transcript(box.tmp / "t.jsonl", user_text=None)
    assert run_hook(box, {"session_id": "s1", "transcript_path": t}) == []


def test_a_user_message_already_judged_is_not_judged_again(box):
    payload = {"session_id": "s1", "last_user_message": USER_TEXT,
               "last_assistant_message": ASSISTANT_TEXT}
    assert len(judge_calls(run_hook(box, payload))) == 1
    box.log.unlink()
    assert run_hook(box, {**payload, "last_assistant_message": "a later reply"}) == []
    # Another session with the same words is its own exchange.
    assert len(judge_calls(run_hook(box, {**payload, "session_id": "s2"}))) == 1


def test_a_near_duplicate_is_recalled_and_not_stored(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT},
                     FAKE_RECALL=json.dumps(["Use OpenTofu through scripts/tg; never bare terraform."]))
    assert any(c["argv"][:2] == ["memory", "recall"] for c in calls if c["tool"] == "homelab")
    assert store_calls(calls) == []


def test_a_504_recall_end_to_end_stores_nothing_and_logs_it(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT}, FAKE_RECALL_STATUS="504")
    assert len(judge_calls(calls)) == 1
    assert store_calls(calls) == []
    log = (pathlib.Path(box.env["HOME"]) / ".claude" / "tmp" / "memory-recall-errors.log").read_text()
    assert "recall failed" in log and "504" in log
    assert USER_TEXT not in log


def test_stop_hook_active_is_skipped(box):
    assert run_hook(box, {"session_id": "s1", "stop_hook_active": True,
                          "last_user_message": USER_TEXT,
                          "last_assistant_message": ASSISTANT_TEXT}) == []


def test_without_a_memory_key_the_judge_is_not_called(box):
    env = dict(box.env)
    del env["MEMORY_API_KEY"]
    box.env = env
    assert run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                          "last_assistant_message": ASSISTANT_TEXT}) == []


def test_judge_output_in_a_code_fence_is_read(box):
    calls = run_hook(box, {"session_id": "s1", "last_user_message": USER_TEXT,
                           "last_assistant_message": ASSISTANT_TEXT},
                     FAKE_JUDGE="```json\n" + JUDGE_ONE_EVENT + "\n```\n")
    assert len(store_calls(calls)) == 1


def test_bad_input_never_fails(box):
    for raw in ("", "not json", "[]", "null"):
        proc = subprocess.run([sys.executable, str(_HOOK_PATH)], input=raw, capture_output=True,
                              text=True, timeout=30, env=box.env)
        assert proc.returncode == 0
    assert not box.log.exists()
