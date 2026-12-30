#!/usr/bin/env python3
"""PreToolUse(Bash) guard: no `etcdctl watch` through `kubectl exec`.

A process that `kubectl exec` starts keeps running in the container after
kubectl ends: a local `timeout`, Ctrl-C or a closed agent session stops kubectl
only. The etcd image has no shell and no `timeout`, so the watch cannot be
bounded from inside either. On 2026-12-27 and 12-28 agents measuring etcd's
write mix ran `timeout 120 kubectl exec etcd-k8s-master -- etcdctl watch
--prefix / -w json` eight times; every watch kept running, nothing read its
output, and they held up to 5.7 GiB on k8s-master (NodeLowFreeMemory twice).
A known-issues entry did not stop the second day's three.

`homelab etcd watch --seconds N --prefix P` runs etcdctl's interactive watch,
which exits when the verb closes its stdin, so it cannot outlive the client.
This hook refuses every other way to start a watch through kubectl exec and
names the verb.

It reads the command as shell tokens and fills in variables set in the same
command (E='kubectl ... etcdctl ...', E=(kubectl ... etcdctl ...), then $E or
"${E[@]}"), as the agents of 12-27 and 12-28 wrote it. Heredoc bodies are read
as commands too, since a script written that way is run next, and so is a
script the command runs (bash x.sh, sh x.sh, source x.sh, ./x.sh) when it is a
regular file of at most SCRIPT_MAX that this user owns. A quoted grep pattern
or a commit message is one word and never triggers it. A command the parser
cannot read is allowed: a guard bug must never block real work.

Exit codes: 0 = allow, 2 = block and return stderr to the agent; for Codex
(AGENT_HOOKS_HARNESS=codex) a block is a PreToolUse deny on stdout, exit 0.
"""
import json
import os
import re
import shlex
import stat
import sys

SCRIPT_MAX = 256 * 1024
MAX_DEPTH = 3
SHELLS = {"bash", "sh", "dash", "zsh", "source", "."}
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)
VAR = re.compile(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)(?:\[[@*]\])?\}?$")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

MSG = """BLOCKED by etcd-exec-guard: {what}
A process started by `kubectl exec` keeps running in the container after
kubectl ends (a local timeout, Ctrl-C, a closed session), and the etcd image
has no shell or `timeout` to bound it inside. An `etcdctl watch` nobody reads
buffers every event: on 2026-12-27 and 12-28 eight of them held up to 5.7 GiB
on k8s-master. Instead:
  - events for a window:  homelab etcd watch --seconds 120 --prefix /
    (JSON lines on stdout; it ends etcdctl when it ends, however it ends)
  - write counts without a watch: `etcdctl endpoint status -w json` (raftIndex)
    at both ends of a window, or apiserver_request_total and
    etcd_request_duration_seconds_count by resource in Prometheus.
There is no override."""


def _strip_heredocs(cmd):
    """Split off heredoc bodies; return (command without them, bodies)."""
    lines, out, bodies, i = cmd.split("\n"), [], [], 0
    while i < len(lines):
        out.append(lines[i])
        m = HEREDOC.search(lines[i])
        i += 1
        if m:
            body = []
            while i < len(lines) and lines[i].strip() != m.group(2):
                body.append(lines[i])
                i += 1
            bodies.append("\n".join(body))
            i += 1
    return "\n".join(out), bodies


def _newlines_to_semicolons(cmd):
    """Unquoted newlines end a command; shlex would read them as spaces."""
    out, in_s, in_d, i = [], False, False, 0
    while i < len(cmd):
        c = cmd[i]
        if c == "\\" and not in_s and i + 1 < len(cmd):
            out.append(cmd[i:i + 2])
            i += 2
            continue
        if c == "'" and not in_d:
            in_s = not in_s
        elif c == '"' and not in_s:
            in_d = not in_d
        elif c == "\n" and not in_s and not in_d:
            c = "\n ; "
        out.append(c)
        i += 1
    return "".join(out)


def _tokens(cmd):
    lex = shlex.shlex(_newlines_to_semicolons(cmd), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    return list(lex)


def _segments(tokens):
    """Simple commands, with NAME=(a b c) arrays kept whole as NAME=\\0a\\0b."""
    segs, cur, i = [], [], 0
    while i < len(tokens):
        tok = tokens[i]
        if tok.endswith("=") and ASSIGN.match(tok) and i + 1 < len(tokens) \
                and tokens[i + 1] == "(":
            j = i + 2
            items = []
            # The closing paren can come fused with what follows, as `);`.
            while j < len(tokens) and not (tokens[j].startswith(")")
                                           and set(tokens[j]) <= set("();<>|&")):
                items.append(tokens[j])
                j += 1
            cur.append(tok + "\0" + "\0".join(items))
            if j < len(tokens) and tokens[j] != ")":
                segs.append(cur)
                cur = []
            i = j + 1
            continue
        if tok and all(ch in "();<>|&" for ch in tok):
            if cur:
                segs.append(cur)
            cur = []
        else:
            cur.append(tok)
        i += 1
    if cur:
        segs.append(cur)
    return segs


def _values(segs):
    """Every NAME=value and NAME=(array) in the command, as token lists."""
    vals = {}
    for seg in segs:
        for tok in seg:
            m = ASSIGN.match(tok)
            if not m:
                break
            v = m.group(2)
            if v.startswith("\0"):
                vals[m.group(1)] = [x for x in v.split("\0") if x]
            else:
                try:
                    vals[m.group(1)] = shlex.split(v)
                except ValueError:
                    vals[m.group(1)] = v.split()
    return vals


def _expand(seg, vals):
    out = []
    for tok in seg:
        m = VAR.match(tok)
        out.extend(vals[m.group(1)] if m and m.group(1) in vals else [tok])
    return out


def _starts_watch(argv):
    """kubectl ... exec ... etcdctl ... watch, in that order."""
    names = [os.path.basename(t) for t in argv]
    try:
        k = names.index("kubectl")
        e = names.index("exec", k + 1)
        c = names.index("etcdctl", e + 1)
    except ValueError:
        return False
    return "watch" in names[c + 1:]


def _script(path, cwd):
    """The text of a script the command runs, or None."""
    path = os.path.expanduser(path)
    if not os.path.isabs(path):
        path = os.path.join(cwd or os.getcwd(), path)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() \
                or st.st_size > SCRIPT_MAX:
            return None
        return os.read(fd, SCRIPT_MAX).decode("utf-8", "replace")
    finally:
        os.close(fd)


def _scripts_run(seg):
    """Paths of scripts a simple command runs."""
    words = [t for t in seg if not ASSIGN.match(t)]
    if not words:
        return []
    head = os.path.basename(words[0])
    if head in SHELLS:
        rest = [w for w in words[1:] if not w.startswith("-")]
        if "-c" in words[1:]:
            return []
        return rest[:1]
    if words[0].startswith(("./", "/", "~/")) and not words[0].endswith((".py", ".go")):
        return [words[0]]
    return []


def check(cmd, cwd=None, depth=0):
    """A block message, or None to allow."""
    if depth > MAX_DEPTH:
        return None
    body, heredocs = _strip_heredocs(cmd)
    for h in heredocs:
        hit = check(h, cwd, depth + 1)
        if hit:
            return hit
    try:
        segs = _segments(_tokens(body))
    except ValueError:
        return None
    vals = _values(segs)
    for seg in segs:
        argv = _expand(seg, vals)
        if _starts_watch(argv):
            what = "`etcdctl watch` through `kubectl exec`." if depth == 0 else \
                "a script or heredoc here runs `etcdctl watch` through `kubectl exec`."
            return MSG.format(what=what)
        # bash -c '<script>' is read as a command of its own.
        names = [os.path.basename(t) for t in argv]
        if "-c" in argv and names and names[0] in SHELLS:
            i = argv.index("-c")
            if i + 1 < len(argv):
                hit = check(argv[i + 1], cwd, depth + 1)
                if hit:
                    return hit
        for path in _scripts_run(seg):
            text = _script(path, cwd)
            if text and check(text, cwd, depth + 1):
                return MSG.format(what="the script %s runs `etcdctl watch` "
                                  "through `kubectl exec`." % path)
    return None


def block(hit):
    if os.environ.get("AGENT_HOOKS_HARNESS") == "codex":
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": hit,
        }}))
        sys.exit(0)
    print(hit, file=sys.stderr)
    sys.exit(2)


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:
        sys.exit(0)
    if str(payload.get("tool_name") or "").lower() != "bash":
        sys.exit(0)
    cmd = (payload.get("tool_input") or {}).get("command", "")
    if not cmd:
        sys.exit(0)
    cwd = payload.get("cwd")
    try:
        hit = check(cmd, cwd=cwd if isinstance(cwd, str) and cwd else None)
    except Exception:
        sys.exit(0)                       # a guard bug must never block real work
    if hit:
        block(hit)
    sys.exit(0)


if __name__ == "__main__":
    main()
