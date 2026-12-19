#!/usr/bin/env python3
"""
Stop hook: automatic learning extraction via haiku-as-judge.

After each reply, sends the turn's user message and the assistant's reply to a
cheap judge, Haiku through a bare `pi -p`, to detect corrections, preferences,
decisions, or facts worth storing. If learning events are detected, stores
them via the `homelab memory` CLI, the only sanctioned memory path on the
devvm (no direct HTTP, no local SQLite). One copy serves every harness
(agent-hooks/hooks.json) as a short sync Stop hook: it reads the exchange,
then hands the judge and the store to a worker it detaches (a double fork into
a session of its own, stdin, stdout and stderr on /dev/null, no other file
descriptor kept) and exits at once. An async hook does not survive `codex
exec`, which kills it when it exits (review of 2026-12-19).

The exchange comes from the hook input's last_user_message and
last_assistant_message when present (Pi sends both; newer Claude Code sends
the second). Codex (AGENT_HOOKS_HARNESS=codex) sends only the reply at Stop,
so this hook also runs at its UserPromptSubmit and saves the prompt in a
per-session file (0600) that Stop reads and removes; the Codex rollout file is
never read. Otherwise it is read from Claude Code's transcript_path: the last
real prompt the user typed (type "user", text content, not meta, not a
compaction summary, not a slash-command echo) and the assistant text after it.
A turn with no prompt of its own, or whose prompt was already judged in this
session, is skipped.

Only a person's words are judged. Skipped: a prompt T3 Code relayed from a
tool (it starts "[T3 Code:": another agent's brief, a thread send, a
scheduled task), a T3 triage run, every turn of a T3 delegated-task thread
(T3CODE_THREAD_ID), headless `claude -p` runs (CLAUDE_CODE_ENTRYPOINT
sdk-cli), and `codex exec` runs (the nearest codex process above the hook
has `exec` or its alias `e` among its arguments). The judge is also told to find nothing in a prompt that reads as
written by a program or another agent.

The judge is itself an agent run, so it carries AGENT_HOOKS_CHILD=1 and this
hook exits at once when it sees it. A Pi subagent child (PI_SUBAGENT_CHILD=1,
set by pi-subagents' background runner, which loads the user's extensions) is
skipped too: its "user message" is a task brief, not the person. Each
candidate is checked against `homelab memory recall` first; a near-duplicate
of a stored memory is skipped.

The exchange goes to the judge on stdin (Pi prepends piped stdin to the
prompt), never on argv: any user on the devvm can read another's argv with
ps, and the exchange can hold a pasted token. The judge signs in with the
user's own Claude subscription token: Pi reads ANTHROPIC_OAUTH_TOKEN, which is
set from CLAUDE_CODE_OAUTH_TOKEN or claude-auth-sync's claude-oauth.env when
absent. ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN and ANTHROPIC_BASE_URL are
removed, so the judge never bills an API key or goes to a proxy a Claude env
block named. A user's own Pi login (auth.json) still comes first in Pi. A
judge that fails is logged to ERRORS_LOG, without the exchange.

A recall that fails (a 504 or a timeout from the memory API, an unreadable
answer) stores nothing for that candidate and logs it to ERRORS_LOG without
the candidate's text: a store with no duplicate check writes duplicates.

ADR-0007: every stored Memory is bounded (1,400 chars) and self-contained;
oversize knowledge is split by the judge into a hub + part-of details, the
parts stored with `homelab memory store --link part-of:<hub id>`.
"""

import difflib
import hashlib
import io
import json
import logging
import os
import re
import shutil
import subprocess
import sys
from datetime import datetime, timezone

logger = logging.getLogger(__name__)

# ADR-0007: hard Memory content bound, in unicode CHARACTERS (not bytes) —
# derived from the recall hook's 8KB/5-results delivery budget so a ranked
# Memory always arrives whole. The server rejects oversize writes with a 422.
MEMORY_BOUND = 1400

# The judge: a bare Pi run on Haiku with nothing loaded but the prompt.
JUDGE_ARGV = ["pi", "-p", "--no-session", "--no-extensions", "--no-skills",
              "--no-context-files", "--no-prompt-templates", "--no-tools",
              "--model", "anthropic/claude-haiku-5-5", "--thinking", "off"]
# The judge's argv ends with this fixed instruction; the exchange is on stdin.
JUDGE_INSTRUCTION = "Answer as the memory extraction judge described above."
JUDGE_TIMEOUT_SECONDS = 60
# Set for the judge's run, so its own end never runs this hook again.
CHILD_ENV = "AGENT_HOOKS_CHILD"
# Set by pi-subagents' background runner in the process hosting a child session.
PI_SUBAGENT_CHILD_ENV = "PI_SUBAGENT_CHILD"
# Where claude-auth-sync writes the user's CLAUDE_CODE_OAUTH_TOKEN.
CLAUDE_OAUTH_ENV_FILE = os.path.expanduser("~/.config/claude-auth-sync/claude-oauth.env")
# Anthropic settings the judge must not inherit: a pay-per-use key, a bearer
# token, or a proxy URL copied from a Claude env block.
JUDGE_DROPPED_ENV = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL")
# A candidate this similar (difflib ratio, case and spacing folded) to a
# recalled memory is the same memory.
DUPLICATE_RATIO = 0.85
# How much of a Claude transcript's end is read for the last exchange. One
# turn's tool output can be large, so the prompt can sit well before the end.
TRANSCRIPT_TAIL_BYTES = 1_000_000
# User-role transcript text Claude Code writes itself, not the person.
NOT_TYPED_PREFIXES = ("<command-", "<local-command-", "<system-reminder>",
                      "<task-notification>", "<bash-input>", "<bash-stdout>",
                      "<bash-stderr>", "Caveat:")

# Prompts no person typed. T3 Code starts each message its tools send with
# this; T3's triage runs start from a playbook under this path.
AUTOMATED_PREFIXES = ("[T3 Code:",)
AUTOMATED_MARKERS = ("/.t3/userdata/triage/",)
# Claude Code's entrypoint for `claude -p`, a script's run, not a person's.
HEADLESS_ENTRYPOINTS = ("sdk-cli",)
# The T3 thread id of a delegated task: every prompt in it is an agent's.
DELEGATED_THREAD_PREFIX = "thread:delegated-task:"
# Codex's one-shot command and its alias: a script's or an agent's run.
CODEX_HEADLESS_COMMANDS = ("exec", "e")
# Codex's global options that take a value, so their value is not mistaken
# for the subcommand (codex --help, 0.179.0).
CODEX_VALUE_OPTIONS = ("-c", "--config", "-m", "--model", "-p", "--profile", "-s", "--sandbox",
                       "-a", "--ask-for-approval", "-C", "--cd", "-i", "--image", "--enable",
                       "--disable", "--local-provider")
# How a codex process shows in argv[0] or, under a node or shell wrapper,
# argv[1]: the native binary, /usr/bin/codex (codex.js) and the
# /usr/local/bin/codex wrapper.
CODEX_PROGRAMS = ("codex", "codex.js")
# Codex starts a hook as sh -c "...; python3 auto-learn.py", so its process
# is the hook's parent or grandparent; a few more levels allow for wrappers.
CODEX_ANCESTOR_DEPTH = 6

# Shared with the recall hook — one place to look when memory hooks misbehave.
ERRORS_LOG = os.path.expanduser("~/.claude/tmp/memory-recall-errors.log")
ERRORS_LOG_MAX_BYTES = 262_144  # ~256KB, then one rotation generation (.1)

JUDGE_PROMPT = """You are a memory extraction judge. Analyze this exchange between a user and an AI assistant.

USER MESSAGE:
{user_message}

ASSISTANT RESPONSE:
{assistant_response}

Your job: determine if any of these learning events occurred:
1. USER CORRECTION — user corrected the assistant's mistake or misunderstanding
2. PREFERENCE — user stated a preference, habit, or "I like/prefer/want" statement
3. DECISION — a decision was reached about how to do something
4. FACT — user shared a durable fact about themselves, their team, tools, or environment

If ANY learning event occurred, return JSON:
{{"events": [{{"type": "correction|preference|decision|fact", "content": "concise fact to remember (one sentence)", "importance": 0.7, "expanded_keywords": "space-separated semantically related search terms for recall (minimum 5 words)", "supersedes": null, "parts": []}}]}}

If NO learning event occurred, return:
{{"events": []}}

Rules:
- Only extract DURABLE facts, not transient task details
- Corrections are highest value (0.8-0.9)
- Be conservative — false negatives are better than false positives
- If the USER MESSAGE was written by a program or another AI agent rather than typed by the person (a task brief, delegated instructions, a scheduled or automated prompt, a notification), return {{"events": []}}
- Every "content" (and every string in "parts") MUST be at most 1,400 characters and SELF-CONTAINED: understandable entirely on its own, with no reliance on other entries or unstated session context. Never "part N of M" fragments; never text that begins mid-sentence. Oversize candidates are rejected, not truncated.
- Knowledge too large for one 1,400-character memory: split it as a WRITING act — put a short self-contained hub summary in "content" and each self-contained detail as its own string in "parts" (each at most 1,400 characters). Parts are stored linked part-of the hub. Otherwise leave "parts" empty.
- "expanded_keywords" should include synonyms, related concepts, and adjacent topics that would help find this memory later
- "supersedes" should be a search query to find the old outdated memory, or null
- Return ONLY valid JSON, no other text"""


def _log_error(reason):
    """Append one timestamped line to the shared errors log; never raise.

    Bounded like the recall hook's: past ERRORS_LOG_MAX_BYTES the log rotates
    once to `.1` (worst case ~2x the cap on disk).
    """
    try:
        os.makedirs(os.path.dirname(ERRORS_LOG), exist_ok=True)
        try:
            if os.path.getsize(ERRORS_LOG) > ERRORS_LOG_MAX_BYTES:
                os.replace(ERRORS_LOG, ERRORS_LOG + ".1")
        except OSError:
            pass  # no log yet, or a concurrent rotation won the race
        stamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
        with open(ERRORS_LOG, "a", encoding="utf-8") as fh:
            fh.write(f"{stamp} {' '.join(str(reason).split())}\n")
    except Exception:
        pass


def _homelab_path():
    """Absolute path of the homelab CLI, or None when absent from this box."""
    path = shutil.which("homelab") or "/usr/local/bin/homelab"
    return path if os.path.exists(path) else None


def _store_via_homelab_cli(content, category, tags, importance, expanded_keywords, link=None):
    """Store one memory via the homelab CLI — the only sanctioned memory path on
    the devvm (no direct HTTP, no local SQLite). The CLI defaults the API URL and
    reads MEMORY_API_KEY from the environment or ~/.config/agents/keys.env; with
    neither (a user without a minted key) this no-ops silently.

    Returns the new memory id when parseable from the CLI's response JSON
    (needed to link part-of details to their hub), else None."""
    homelab = _homelab_path()
    if homelab is None or not _has_memory_key():
        return None
    cmd = [
        homelab, "memory", "store", content,
        "--category", category,
        "--tags", tags,
        "--importance", str(importance),
    ]
    if expanded_keywords:
        # CLI wants comma-separated keywords; the judge emits space-separated terms.
        keywords = ",".join(expanded_keywords.replace(",", " ").split())
        if keywords:
            cmd += ["--keywords", keywords]
    if link:
        cmd += ["--link", link]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=15, env=os.environ)
    if res.returncode != 0:
        _log_error(f"auto-learn: store failed: {(res.stderr or res.stdout or '').strip()[:300]}")
        return None
    try:
        # `store` prints the API response JSON first; with --link, "linked ->"
        # lines follow on their own lines.
        return json.loads((res.stdout or "").strip().splitlines()[0]).get("id")
    except Exception:
        return None


MEMORY_KEY_NAMES = ("CLAUDE_MEMORY_API_KEY", "MEMORY_API_KEY")


def _has_memory_key():
    """True when homelab will find a memory key: in the environment, or as a
    non-empty NAME=value line of ~/.config/agents/keys.env, where
    t3-provision-users writes it (2026-12-19; before, it was in the env block
    of ~/.claude/settings.json). homelab checks the file's mode itself."""
    if any(os.environ.get(n) for n in MEMORY_KEY_NAMES):
        return True
    try:
        with open(os.path.join(os.path.expanduser("~"), ".config", "agents", "keys.env"),
                  encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except (OSError, ValueError):
        return False
    for line in lines:
        name, _, value = line.strip().partition("=")
        if name in MEMORY_KEY_NAMES and value:
            return True
    return False


def _memory_wired():
    """True iff this box can store at all: the CLI present and a memory key it
    will find. Both absences are documented steady states (multi-tenancy.md),
    so callers skip SILENTLY — never one error-log line per event, forever."""
    return _homelab_path() is not None and _has_memory_key()


def _fold(text):
    return " ".join(re.sub(r"[^\w\s]", " ", text.lower()).split())


def _recall_verdict(content):
    """"duplicate" when `homelab memory recall` returns a memory nearly
    identical to content, "new" when it answers with none, "failed" when it
    cannot answer: a non-zero exit (the API's 503 or 504), a timeout, or JSON it
    cannot read. A failed recall is logged, without content, and the caller
    stores nothing: storing without the check writes duplicates."""
    homelab = _homelab_path()
    if homelab is None:
        return "failed"
    try:
        res = subprocess.run(
            [homelab, "memory", "recall", content, "--limit", "5", "--json"],
            capture_output=True, text=True, timeout=15, env=os.environ,
        )
    except subprocess.TimeoutExpired:
        _log_error("auto-learn: recall failed: timed out after 15s; nothing stored")
        return "failed"
    except OSError as e:
        _log_error(f"auto-learn: recall failed: {e}; nothing stored")
        return "failed"
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip().splitlines()
        _log_error(f"auto-learn: recall failed: exit {res.returncode}: "
                   f"{(detail[-1] if detail else '')[:300]}; nothing stored")
        return "failed"
    try:
        answer = json.loads(res.stdout or "")
        memories = answer.get("memories") or []
    except (json.JSONDecodeError, AttributeError):
        _log_error("auto-learn: recall failed: unreadable answer; nothing stored")
        return "failed"
    want = _fold(content)
    for m in memories:
        have = _fold(str((m or {}).get("content") or "") if isinstance(m, dict) else "")
        if have and difflib.SequenceMatcher(None, want, have).ratio() >= DUPLICATE_RATIO:
            return "duplicate"
    return "new"


def _store_event(event, category_map):
    """Store one judge event: guard the ADR-0007 bound, store the content (the
    hub when "parts" are present), then store each part linked part-of the hub."""
    if not _memory_wired():
        return
    content = (event.get("content") or "").strip()
    if not content:
        return
    event_type = event.get("type", "fact")
    importance = max(0.0, min(1.0, float(event.get("importance", 0.7))))
    category = category_map.get(event_type, "facts")
    tags = f"auto-learned,{event_type}"
    expanded_keywords = event.get("expanded_keywords", "")

    # ADR-0007 guard: reject oversize candidates — NEVER mechanically truncate
    # (mechanical chopping is exactly the fragment pollution the ADR bans).
    if len(content) > MEMORY_BOUND:
        _log_error(
            f"auto-learn: candidate rejected — {len(content)} chars exceeds the "
            f"{MEMORY_BOUND}-char Memory bound; skipped, judge must split into hub + part-of details"
        )
        return

    if _recall_verdict(content) != "new":
        return
    parts = [p.strip() for p in (event.get("parts") or []) if isinstance(p, str) and p.strip()]
    hub_id = _store_via_homelab_cli(content, category, tags, importance, expanded_keywords)

    # Parts are linked part-of the hub when its id is known. They are
    # self-contained by the judge contract, so without an id they are stored
    # unlinked: only the graph edge is lost, never the knowledge.
    link_ok = bool(hub_id)
    if parts and not hub_id:
        _log_error("auto-learn: hub id unparseable; storing parts unlinked")
    for part in parts:
        if len(part) > MEMORY_BOUND:
            _log_error(
                f"auto-learn: part rejected — {len(part)} chars exceeds the "
                f"{MEMORY_BOUND}-char Memory bound; skipped, never truncated"
            )
            continue
        if _recall_verdict(part) != "new":
            continue
        link = f"part-of:{hub_id}" if link_ok else None
        _store_via_homelab_cli(part, category, tags, importance, expanded_keywords, link=link)


def _block_text(content):
    """The text of a message's content: a string, or the text blocks of a list."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(b.get("text", "") for b in content
                         if isinstance(b, dict) and b.get("type") == "text" and b.get("text"))
    return ""


def _typed_user_text(entry):
    """The prompt text of a Claude transcript line the person typed, else ""."""
    if entry.get("type") != "user" or entry.get("isMeta") or entry.get("isSidechain") \
            or entry.get("isCompactSummary") or entry.get("isVisibleInTranscriptOnly"):
        return ""
    message = entry.get("message") or {}
    if message.get("role") != "user":
        return ""
    text = _block_text(message.get("content")).strip()
    return "" if text.startswith(NOT_TYPED_PREFIXES) else text


def automated(text):
    """True for a prompt a tool or another agent wrote, not the person."""
    text = text.lstrip()
    return text.startswith(AUTOMATED_PREFIXES) or any(m in text[:1000] for m in AUTOMATED_MARKERS)


def _cmdline(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            return [a.decode("utf-8", "replace") for a in fh.read().split(b"\0") if a]
    except OSError:
        return []


def _parent(pid):
    try:
        with open(f"/proc/{pid}/stat", encoding="utf-8") as fh:
            return int(fh.read().rpartition(")")[2].split()[1])
    except (OSError, ValueError, IndexError):
        return 0


def codex_args():
    """The arguments of the nearest codex process above this hook, or None."""
    pid = os.getppid()
    for _ in range(CODEX_ANCESTOR_DEPTH):
        if pid <= 1:
            return None
        argv = _cmdline(pid)
        for i, arg in enumerate(argv[:2]):
            if os.path.basename(arg) in CODEX_PROGRAMS:
                return argv[i + 1:]
        pid = _parent(pid)
    return None


def codex_subcommand(args):
    """The subcommand in codex's arguments (the first word that is neither an
    option nor an option's value), or None for the interactive TUI."""
    skip = False
    for arg in args:
        if skip:
            skip = False
        elif arg in CODEX_VALUE_OPTIONS:
            skip = True
        elif not arg.startswith("-"):
            return arg
    return None


def not_a_person():
    """True when this whole session is run by a program, not a person."""
    if os.environ.get("CLAUDE_CODE_ENTRYPOINT", "") in HEADLESS_ENTRYPOINTS:
        return True
    if os.environ.get("T3CODE_THREAD_ID", "").startswith(DELEGATED_THREAD_PREFIX):
        return True
    if os.environ.get("AGENT_HOOKS_HARNESS") == "codex":
        args = codex_args()
        return args is not None and codex_subcommand(args) in CODEX_HEADLESS_COMMANDS
    return False


def read_claude_transcript(path):
    """(last typed user prompt, assistant text after it) from a Claude Code
    transcript; ("", "") when the tail holds no typed prompt."""
    with open(path, "rb") as f:
        f.seek(0, io.SEEK_END)
        f.seek(max(0, f.tell() - TRANSCRIPT_TAIL_BYTES))
        tail = f.read().decode("utf-8", errors="replace")
    user, replies = "", []
    for line in tail.split("\n"):
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(entry, dict):
            continue
        if entry.get("type") == "user" and not entry.get("isSidechain") \
                and automated(_block_text((entry.get("message") or {}).get("content"))):
            user, replies = "", []  # this turn's prompt came from a tool
            continue
        typed = _typed_user_text(entry)
        if typed:
            user, replies = typed, []
        elif entry.get("type") == "assistant" and not entry.get("isSidechain") and user:
            text = _block_text((entry.get("message") or {}).get("content")).strip()
            if text:
                replies.append(text)
    return user, "\n".join(replies)


def _state_dir():
    return os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"),
                        "agent-hooks", "auto-learn")


def _codex_prompt_path(session_id):
    """Where a Codex session's prompt waits for its Stop, or None for an id
    that is not a plain name."""
    if not isinstance(session_id, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", session_id) \
            or session_id.startswith("."):
        return None
    return os.path.join(_state_dir(), session_id + ".codex-prompt")


def save_codex_prompt(hook_input):
    """Codex UserPromptSubmit: keep the prompt and its turn for the Stop that
    judges it. Codex's Stop carries only the reply, and its rollout transcript
    is no stable interface (decision D7). Mode 0600, since a prompt can hold a
    pasted token; Stop removes the file. A relayed prompt is not kept."""
    prompt = hook_input.get("prompt")
    path = _codex_prompt_path(hook_input.get("session_id"))
    if not isinstance(prompt, str) or path is None or automated(prompt):
        return
    turn = hook_input.get("turn_id")
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump({"turn_id": turn if isinstance(turn, str) else None, "prompt": prompt}, fh)
    os.replace(path + ".tmp", path)


def take_codex_prompt(hook_input):
    """The prompt saved for this Codex turn, removing the file; "" when there
    is none or it belongs to another turn."""
    path = _codex_prompt_path(hook_input.get("session_id"))
    if path is None:
        return ""
    try:
        with open(path, encoding="utf-8") as fh:
            saved = json.load(fh)
    except (OSError, ValueError):
        return ""
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    if not isinstance(saved, dict) or not isinstance(saved.get("prompt"), str):
        return ""
    turn, saved_turn = hook_input.get("turn_id"), saved.get("turn_id")
    if isinstance(turn, str) and isinstance(saved_turn, str) and turn != saved_turn:
        return ""
    return saved["prompt"]


def last_exchange(hook_input, harness=None):
    """(user message, assistant reply) of the turn that just ended."""
    if harness == "codex":
        assistant = hook_input.get("last_assistant_message")
        user = take_codex_prompt(hook_input)
        return ("" if automated(user) else user), (assistant if isinstance(assistant, str) else "")
    user = hook_input.get("last_user_message")
    assistant = hook_input.get("last_assistant_message")
    user = user if isinstance(user, str) else ""
    assistant = assistant if isinstance(assistant, str) else ""
    transcript = hook_input.get("transcript_path")
    # Pi's transcript is its own format; Pi sends both fields itself.
    if hook_input.get("harness") != "pi" and (not user or not assistant) \
            and isinstance(transcript, str) and os.path.isfile(transcript):
        try:
            t_user, t_assistant = read_claude_transcript(transcript)
        except OSError:
            t_user, t_assistant = "", ""
        user = user or t_user
        assistant = assistant or t_assistant
    return ("" if automated(user) else user), assistant


def _first_judging(session_id, user_message):
    """True the first time this session's prompt is seen; records it."""
    if not isinstance(session_id, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", session_id):
        return True
    state_dir = _state_dir()
    path = os.path.join(state_dir, session_id)
    digest = hashlib.sha256(user_message.encode("utf-8", errors="replace")).hexdigest()
    try:
        with open(path, encoding="utf-8") as fh:
            if fh.read().strip() == digest:
                return False
    except OSError:
        pass
    try:
        os.makedirs(state_dir, exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(digest + "\n")
    except OSError:
        pass
    return True


def _claude_oauth_token():
    """The user's Claude subscription token: CLAUDE_CODE_OAUTH_TOKEN from the
    environment, else from claude-auth-sync's env file; "" when neither."""
    token = os.environ.get("CLAUDE_CODE_OAUTH_TOKEN", "")
    if token:
        return token
    try:
        with open(CLAUDE_OAUTH_ENV_FILE, encoding="utf-8") as fh:
            for line in fh:
                key, sep, value = line.strip().removeprefix("export ").partition("=")
                if sep and key.strip() == "CLAUDE_CODE_OAUTH_TOKEN":
                    return value.strip().strip("'\"")
    except OSError:
        pass
    return ""


def _judge_env():
    """The environment of the judge's Pi run."""
    env = {k: v for k, v in os.environ.items() if k not in JUDGE_DROPPED_ENV}
    env[CHILD_ENV] = "1"
    if not env.get("ANTHROPIC_OAUTH_TOKEN"):
        token = _claude_oauth_token()
        if token:
            env["ANTHROPIC_OAUTH_TOKEN"] = token
    return env


def _judge(user_message, assistant_response):
    """The judge's events, or [] on any failure (logged, without the exchange)."""
    pi = shutil.which("pi")
    if not pi:
        _log_error("auto-learn: judge not run: pi is not on PATH")
        return []
    prompt = JUDGE_PROMPT.format(
        user_message=user_message[:2000],
        assistant_response=assistant_response[-1500:],
    )
    try:
        result = subprocess.run(
            [pi, *JUDGE_ARGV[1:], JUDGE_INSTRUCTION],
            input=prompt, capture_output=True, text=True, timeout=JUDGE_TIMEOUT_SECONDS,
            env=_judge_env(),
        )
    except subprocess.TimeoutExpired:
        _log_error(f"auto-learn: judge timed out after {JUDGE_TIMEOUT_SECONDS}s")
        return []
    except OSError as e:
        _log_error(f"auto-learn: judge could not start: {e}")
        return []
    if result.returncode != 0:
        detail = (result.stderr or "").strip().splitlines()
        _log_error(f"auto-learn: judge exited {result.returncode}: {(detail[-1] if detail else '')[:300]}")
        return []
    text = result.stdout.strip()
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end < start:
        _log_error("auto-learn: judge answered without JSON")
        return []
    try:
        events = json.loads(text[start:end + 1]).get("events", [])
    except (json.JSONDecodeError, AttributeError):
        _log_error("auto-learn: judge answered with unreadable JSON")
        return []
    return [e for e in events if isinstance(e, dict)] if isinstance(events, list) else []


def detach():
    """Start the worker: True in the worker, False in the hook, which then
    returns. The worker is the grandchild in a session of its own, so a
    harness that kills the hook or its process group misses it, and it keeps
    no pipe to the harness, which would otherwise wait for it. When fork
    fails, the hook does the work itself."""
    sys.stdout.flush()
    sys.stderr.flush()
    try:
        pid = os.fork()
    except OSError:
        return True
    if pid:
        os.waitpid(pid, 0)
        return False
    try:
        os.setsid()
        if os.fork():
            os._exit(0)
        null = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(null, fd)
        os.closerange(3, os.sysconf("SC_OPEN_MAX"))
    except Exception:
        os._exit(0)
    return True


def judge_and_store(user_message, assistant_response):
    category_map = {
        "correction": "preferences",
        "preference": "preferences",
        "decision": "decisions",
        "fact": "facts",
    }
    for event in _judge(user_message, assistant_response):
        try:
            _store_event(event, category_map)
        except Exception:
            pass  # one bad event never stops the rest


def main() -> None:
    if os.environ.get(CHILD_ENV) == "1" or os.environ.get(PI_SUBAGENT_CHILD_ENV) == "1":
        return
    if not_a_person():
        return
    try:
        hook_input = json.load(sys.stdin)
    except (json.JSONDecodeError, EOFError, UnicodeDecodeError):
        return
    if not isinstance(hook_input, dict) or hook_input.get("stop_hook_active", False):
        return
    if not _memory_wired():
        return
    harness = os.environ.get("AGENT_HOOKS_HARNESS")
    if hook_input.get("hook_event_name") == "UserPromptSubmit":
        if harness == "codex":
            save_codex_prompt(hook_input)
        return

    user_message, assistant_response = last_exchange(hook_input, harness)
    if len(user_message.strip()) < 10:
        return
    if not _first_judging(hook_input.get("session_id"), user_message):
        return
    if not detach():
        return
    try:
        judge_and_store(user_message, assistant_response)
    except Exception as e:
        _log_error(f"auto-learn: {type(e).__name__}: {e}")
    os._exit(0)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        _log_error(f"auto-learn: {type(e).__name__}: {e}")
