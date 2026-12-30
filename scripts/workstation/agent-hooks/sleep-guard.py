#!/usr/bin/env python3
"""PreToolUse(Bash) guard: no foreground waits longer than 60 s on a main
thread, or 540 s in a subagent.

Agents waited for background work by sleeping in the foreground, as in
`sleep 285; tail <task output>` or `timeout 580 bash -c 'until ...; do sleep
15; done'`, again and again. In the 30 days to 2026-12-27 single turns spent 46
to 137 minutes this way, and the harness refused another 306 `sleep N; cmd`
calls. Claude Code runs a command with run_in_background and notifies the agent
when it exits, so a wait needs no foreground time at all.

A subagent (the hook input has an agent_id) may wait up to 540 s, under the
Bash tool's 600 s maximum. With the 60 s limit subagents polled their own
background jobs instead, with many `sleep 30; tail log` calls: about 18,000 in
the 10 days to 2026-12-30, each re-reading some 180k tokens of context. One
long wait costs nothing extra, since a subagent's prompt cache lives an hour.

The hook adds up the seconds a command can sleep in the foreground and refuses
it when the total is over the limit, or has no bound:

  - `sleep N` counts N (units s, m, h, d; several arguments add up).
  - a `while` or `until` loop whose body sleeps has no bound;
  - a `for` loop multiplies its body by its item count (`a b c`, `{1..N}`,
    `$(seq ...)`); an item list it cannot count has no bound.
  - `timeout D cmd` caps cmd at D.
  - `bash -c '...'` and `$(...)` count what they run; a command ending in a
    lone `&` runs in the background and counts nothing.

A Bash call with run_in_background is always allowed, and so is a Monitor
call: Monitor runs its command in the background. Claude Code 2.1.358 runs
Bash-matched hooks for Monitor too and reports it as tool_name "Bash" with
only command and description, so the hook reads the call's real tool name from
the transcript, where Claude Code writes the tool_use before PreToolUse. Once
Claude Code reports Monitor under its own name, monitor_call() can go. A
command the parser cannot read is allowed: a guard bug must never block real
work.

Exit codes: 0 = allow, 2 = block and return stderr to Claude.
"""
import json
import math
import os
import pathlib
import re
import shlex
import sys

LIMIT = 60.0
SUBAGENT_LIMIT = 540.0
INF = math.inf
TRANSCRIPT_TAIL = 1 << 20                  # the tool_use is the newest line

MSG = """BLOCKED by sleep-guard: this command waits in the foreground {how}.
A foreground wait holds the turn and spends its time doing nothing. Instead:
  - start the work itself with run_in_background: true; you are told when it exits.
  - to wait for a condition, run with run_in_background: true
      timeout 1800 bash -c 'until <condition>; do sleep 5; done'
    or use the Monitor tool with the same loop.
  - in T3, hold the turn with t3_background_wait {{"taskIds": ["<id of the background command you just started>"]}}.
    Never pass a Workflow or agent id there.
A foreground wait of 60 s or less is fine."""

SUBAGENT_MSG = """BLOCKED by sleep-guard: this command waits in the foreground {how}.
You are a subagent: wait for your background job in ONE call of up to 540 s,
not in repeated sleep-and-tail polls. Every poll re-reads your whole context.
Run it in the foreground with the Bash tool's timeout set to 600000:
    timeout 540 bash -c 'until grep -q "^EXIT=" log; do sleep 5; done'; tail -n 40 log
If the job is still running when it returns, run the same one call again.
Start the job itself with run_in_background: true, or have it write EXIT=$? to
its log when it ends, so the wait has a condition to look for."""

WRAPPERS = {"command", "nohup", "exec", "time", "builtin"}
VALUE_WRAPPERS = {"nice": {"-n"}, "ionice": {"-c", "-n", "-p"},
                  "stdbuf": {"-i", "-o", "-e"}, "sudo": {"-u", "-g"}, "env": {"-u"}}
SHELLS = {"sh", "bash", "zsh", "dash"}
TIMEOUT_VALUE_OPTS = {"-k", "-s", "--kill-after", "--signal"}
SEPARATORS = {";", "\n", "&&", "||", "|", "|&", "&", ";;"}
UNIT = {"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400}
DURATION = re.compile(r"^(\d+(?:\.\d*)?|\.\d+)([smhd]?)$")
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
PUNCT = re.compile(r"&&|\|\||;;|\|&|>>|>&|<&|&>|<<|[()<>;|&\n]")


class Unreadable(Exception):
    pass


def _strip_heredocs(cmd):
    """Drop heredoc bodies: they are data, not commands."""
    lines, out, i = cmd.split("\n"), [], 0
    while i < len(lines):
        out.append(lines[i])
        m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", lines[i])
        i += 1
        if m:
            while i < len(lines) and lines[i].strip() != m.group(2):
                i += 1
            i += 1
    return "\n".join(out)


def tokens(cmd):
    cmd = _strip_heredocs(cmd).replace("\\\n", " ")
    lex = shlex.shlex(cmd, posix=True, punctuation_chars="();<>|&\n")
    lex.whitespace = " \t\r"
    lex.wordchars += "{}$,[]:%@^+!"          # keep {1..9} and ${X} one word
    out = []
    try:
        for tok in lex:
            if tok and set(tok) <= set("();<>|&\n"):
                out.extend(PUNCT.findall(tok))
            else:
                out.append(tok)
    except ValueError as e:                # unbalanced quotes
        raise Unreadable(str(e))
    return out


def duration(word):
    if word in ("inf", "infinity"):
        return INF
    m = DURATION.match(word)
    return float(m.group(1)) * UNIT[m.group(2)] if m else None


class Parser:
    def __init__(self, toks):
        self.t, self.i = toks, 0

    def peek(self):
        return self.t[self.i] if self.i < len(self.t) else None

    def take(self, want=None):
        tok = self.peek()
        if tok is None or (want is not None and tok != want):
            raise Unreadable(f"expected {want!r}, got {tok!r}")
        self.i += 1
        return tok

    def skip_newlines(self):
        while self.peek() in (";", "\n"):
            self.i += 1

    def skip_arith(self):
        """Skip a balanced ( ... ) run starting at the current '('."""
        depth = 0
        while True:
            tok = self.take()
            depth += tok == "("
            depth -= tok == ")"
            if depth == 0:
                return

    def parse_list(self, stops):
        """Seconds a list of statements waits, up to a stop word."""
        total = 0.0
        while True:
            self.skip_newlines()
            tok = self.peek()
            if tok is None or tok in stops:
                return total
            start = self.i
            wait = self.parse_pipeline(stops)
            if self.i == start:
                raise Unreadable(f"stray {tok!r}")
            if self.peek() == "&":
                self.i += 1
                wait = 0.0                 # runs in the background
            elif self.peek() in ("&&", "||"):
                self.i += 1
            total += wait

    def parse_pipeline(self, stops):
        wait = self.parse_command(stops)
        while self.peek() in ("|", "|&"):
            self.i += 1
            wait += self.parse_command(stops)
        return wait

    def parse_command(self, stops):
        tok = self.peek()
        if tok in ("while", "until"):
            self.i += 1
            cond = self.parse_list({"do"})
            self.take("do")
            body = self.parse_list({"done"})
            self.take("done")
            return INF if cond + body > 0 else 0.0
        if tok == "for":
            self.i += 1
            count = self.for_count()
            self.skip_newlines()
            self.take("do")
            body = self.parse_list({"done"})
            self.take("done")
            if body == 0:
                return 0.0
            return INF if count is None else count * body
        if tok == "if":
            self.i += 1
            total = self.parse_list({"then"})
            self.take("then")
            branches = [self.parse_list({"elif", "else", "fi"})]
            while self.peek() in ("elif", "else"):
                if self.take() == "elif":
                    total += self.parse_list({"then"})
                    self.take("then")
                branches.append(self.parse_list({"elif", "else", "fi"}))
            self.take("fi")
            return total + max(branches)
        if tok == "case":
            while self.take() != "esac":
                pass
            return 0.0
        if tok == "{":
            self.i += 1
            wait = self.parse_list({"}"})
            self.take("}")
            return wait
        if tok == "(":
            if self.i + 1 < len(self.t) and self.t[self.i + 1] == "(":
                self.skip_arith()          # (( arithmetic ))
                return 0.0
            self.i += 1
            wait = self.parse_list({")"})
            self.take(")")
            return wait
        return self.simple(stops)

    def for_count(self):
        if self.peek() == "(":
            self.skip_arith()              # for (( ...; ...; ... ))
            return None
        self.take()                        # the loop variable
        self.skip_newlines()
        if self.peek() != "in":
            return None                    # for x; do: the positional args
        self.take("in")
        words = []
        while self.peek() not in (";", "\n", "do", None):
            if self.peek() == "$":
                self.take()
                if self.peek() != "(":
                    return None
                self.take("(")
                inner = []
                while self.peek() != ")":
                    inner.append(self.take())
                self.take(")")
                words.append(("subst", inner))
            else:
                words.append(("word", self.take()))
        count = 0
        for kind, w in words:
            if kind == "subst":
                n = _seq_count(w)
                if n is None:
                    return None
                count += n
            elif re.search(r"[*?$`]", w):
                return None
            else:
                m = re.fullmatch(r"\{(-?\d+)\.\.(-?\d+)(?:\.\.(-?\d+))?\}", w)
                if m:
                    a, b = int(m.group(1)), int(m.group(2))
                    step = abs(int(m.group(3) or 1)) or 1
                    count += abs(b - a) // step + 1
                else:
                    count += 1
        return count

    def simple(self, stops):
        """One simple command; returns the seconds it sleeps."""
        argv, nested = [], 0.0
        while True:
            tok = self.peek()
            if tok is None or tok in SEPARATORS or tok == ")":
                break
            if not argv and tok in stops:
                break
            if tok == "(":                  # $( ... ), <( ... ), >( ... )
                if argv and argv[-1].endswith("$") and self.i + 1 < len(self.t) \
                        and self.t[self.i + 1] == "(":
                    self.skip_arith()      # $(( arithmetic ))
                    continue
                self.i += 1
                nested += self.parse_list({")"})
                self.take(")")
                continue
            argv.append(self.take())
        return nested + command_wait(argv)


def _seq_count(words):
    if not words or words[0] != "seq":
        return None
    nums = []
    for w in words[1:]:
        if w.startswith("-") and not re.fullmatch(r"-\d+(\.\d+)?", w):
            continue                       # seq -w, -s ...
        try:
            nums.append(float(w))
        except ValueError:
            return None
    if len(nums) == 1:
        first, step, last = 1.0, 1.0, nums[0]
    elif len(nums) == 2:
        first, step, last = nums[0], 1.0, nums[1]
    elif len(nums) == 3:
        first, step, last = nums
    else:
        return None
    if step == 0:
        return None
    return max(0, int((last - first) / step) + 1)


def command_wait(argv):
    """Seconds one simple command's argv sleeps in the foreground."""
    argv = [a for a in argv if a not in ("<", ">", ">>", ">&", "<&", "&>", "<<")]
    i = 0
    while i < len(argv) and ASSIGN.match(argv[i]):
        i += 1
    while i < len(argv):
        name = argv[i].rsplit("/", 1)[-1]
        if name in WRAPPERS:
            i += 1
        elif name in VALUE_WRAPPERS:
            i += 1
            while i < len(argv) and (argv[i].startswith("-") or ASSIGN.match(argv[i])):
                i += 2 if argv[i] in VALUE_WRAPPERS[name] else 1
        else:
            break
    if i >= len(argv):
        return 0.0
    name, args = argv[i].rsplit("/", 1)[-1], argv[i + 1:]
    if name == "sleep":
        total = 0.0
        for a in args:
            d = duration(a)
            if d is not None:
                total += d
        return total
    if name == "timeout":
        j = 0
        while j < len(args) and args[j].startswith("-"):
            j += 1 if "=" in args[j] or args[j] not in TIMEOUT_VALUE_OPTS else 2
        if j >= len(args):
            return 0.0
        bound = duration(args[j])
        inner = command_wait(args[j + 1:])
        return inner if bound is None else min(bound, inner)
    if name in SHELLS:
        for j, a in enumerate(args):
            if re.fullmatch(r"-[a-z]*c[a-z]*", a) and j + 1 < len(args):
                return wait_of(args[j + 1])
    return 0.0


def wait_of(cmd):
    p = Parser(tokens(cmd))
    wait = p.parse_list(set())
    if p.peek() is not None:
        raise Unreadable(f"stray {p.peek()!r}")
    return wait


def check(cmd, subagent=False):
    """Return the block message for cmd, or None to allow it."""
    try:
        wait = wait_of(cmd)
    except (Unreadable, RecursionError):
        return None
    limit, msg = (SUBAGENT_LIMIT, SUBAGENT_MSG) if subagent else (LIMIT, MSG)
    if wait <= limit:
        return None
    how = "with no bound" if wait == INF else f"for up to {wait:g} s, more than {limit:g} s"
    return msg.format(how=how)


def _transcripts(payload):
    """The transcript files that can hold this call's tool_use."""
    main = payload.get("transcript_path")
    if not main:
        return []
    agent = payload.get("agent_id")
    if not agent:
        return [pathlib.Path(main)]
    sub = pathlib.Path(main).with_suffix("") / "subagents"
    direct = sub / f"agent-{agent}.jsonl"
    return [direct] if direct.exists() else sorted(sub.glob(f"**/agent-{agent}.jsonl"))


def monitor_call(payload):
    """True when this Bash-matched call is really the Monitor tool."""
    tool_use_id = payload.get("tool_use_id")
    if not tool_use_id:
        return False
    for path in _transcripts(payload):
        try:
            with open(path, "rb") as f:
                f.seek(max(0, os.fstat(f.fileno()).st_size - TRANSCRIPT_TAIL))
                tail = f.read().decode("utf-8", "replace")
        except OSError:
            continue
        for line in reversed(tail.splitlines()):
            if tool_use_id not in line:
                continue
            try:
                content = json.loads(line)["message"]["content"]
            except (ValueError, KeyError, TypeError):
                continue
            for block in content if isinstance(content, list) else []:
                if isinstance(block, dict) and block.get("id") == tool_use_id:
                    return block.get("name") == "Monitor"
    return False


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:
        sys.exit(0)
    if payload.get("tool_name") != "Bash":
        sys.exit(0)
    tool_input = payload.get("tool_input") or {}
    if tool_input.get("run_in_background"):
        sys.exit(0)
    cmd = tool_input.get("command") or ""
    try:
        msg = check(cmd, subagent=bool(payload.get("agent_id")))
        if msg and monitor_call(payload):
            msg = None
    except Exception:
        sys.exit(0)                        # a guard bug must never block real work
    if msg:
        print(msg, file=sys.stderr)
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
