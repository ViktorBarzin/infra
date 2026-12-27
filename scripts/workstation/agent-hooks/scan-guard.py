#!/usr/bin/env python3
"""PreToolUse(Bash) guard for commands that load the disk etcd depends on.

The devvm's disk is a slice of one spinning drive on the Proxmox host, and that
drive also holds etcd. At 07:14 that day a subagent ran
`cd ~/.claude/projects; ls -t -- */*.jsonl | head -200 | xargs grep -l ...` six
times over 7.6 GB of transcripts, and etcd's WAL fsync p99 reached 8.2 s. In
the afternoon `find /` and `du` runs were among the ~80 sessions doing the same
to it. The session-reflection detector had already counted 39 transcript greps
by 2026-09-01, with `homelab claude-usage` named in every user's instructions,
so a written rule was not enough. A hook runs before the command does.

It blocks these shapes, with no override:

  1. grep, rg, ugrep, jq, cat, find, or `xargs grep`, across
     ~/.claude/projects: a glob, a directory, a recursive search, or a `cd`
     into it followed by any of those. One named file is allowed, because
     wrap-up and others read their own transcript.
  2. du or find rooted at /, ~, $HOME, /home or any user's home, or at all
     the children of one (~/*). find with -maxdepth 2 or less is allowed. du
     is not, because --max-depth only limits what it prints; it still reads
     every directory underneath. One command that walks three or more of
     BIG_TREES (/usr, /var/lib, /opt, ...) is blocked too.
  3. A recursive grep, rg or ls -R rooted at the same places.
  4. `docker run` or `podman run` of a Postgres server image (postgres,
     postgis, pgvector, timescaledb, cloudnative-pg). Its data lands in an
     anonymous volume on the same disk, and on 2026-12-11 such throwaway
     test databases made 45% of the devvm's fsyncs, about 2,000 per initdb.
     `devpg start` runs the same server with its data in RAM. A client run
     from the image (psql, pg_dump, --entrypoint) is allowed.
  5. The same readers, find, or `xargs grep` across T3's logs under
     ~/.t3/userdata/logs (612 MB on 2026-12-26). That evening an agent read
     them all to find a Codex timeout that Loki already held, from the
     t3-serve@<user> journals. One named file is allowed.

Each message names the indexed source that answers the question instead:
ClickHouse for agent sessions, Loki for logs, Prometheus for disk use.

  5. On the Synology NAS (an ssh to 192.168.1.13 or nas.viktorbarzin.lan):
     du, ncdu, a recursive grep or ls -R, or find deeper than -maxdepth 2,
     over /volume1, the whole box, or a relative path after a cd into
     /volume1. The DS218 holds 5.3 TiB on two spinning disks, and its runbook
     says never to walk it: on 2026-12-14 one agent's
     `find /volume1 -maxdepth 7 -iname ...` kept the disks busy for minutes
     and made Viktor ask what the NAS was doing. The remote command is
     checked as the NAS's shell will see it, including an ssh command or a
     path held in a variable and a `bash -c` string. A script sent on stdin
     (`ssh nas 'sudo bash -s' < x.sh`) is not visible to the hook.

~/.claude itself counts as the transcripts for a grep, rg, jq or cat, since
they sit under it; find there only lists names and keeps the rules above. A path
that reaches a command through a shell variable is followed too: a variable
set from tmux's @claude_transcript, or from a path under ~/.claude/projects,
stands for that file, dirname of it stands for the whole project directory,
and a `for` loop over a glob there stands for every file it matches. On
2026-10-12 a session ran `D=$(dirname "$T"); grep -rl ... "$D"` and read
29 MB before devvm-io-guard stopped it; the first version never saw the path.

For du, find, grep -r and ls -R the path is also followed through `for` loops,
nested or not, and plain X=value assignments: every value a variable can hold is
filled in. On 2026-12-26 /tmp/devvm-disk/scan.sh ran `sudo du -sxm "$c"` for
each child of 14 roots, six of them homes, and this hook allowed both the loop
and `bash scan.sh`. A script the command runs (bash x.sh, sh -c, source,
bash < x.sh, or ./x.sh with a shell's #! line or none) is read and checked the
same way, but only a regular file of at most SCRIPT_MAX that this user owns;
the message names the script, never its text.

Matching works on shell tokens, so the same words inside a quoted grep pattern,
a commit message or a heredoc body never trigger it. devvm-io-guard covers the
rest at run time, by watching the disk instead of the command text.

Exit codes: 0 = allow, 2 = block and return stderr to the agent; for Codex
(AGENT_HOOKS_HARNESS=codex) a block is a PreToolUse deny on stdout, exit 0.
"""
import json
import os
import re
import shlex
import stat
import sys

PROJ = ".claude/projects"
T3_LOGS = ".t3/userdata/logs"
GLOB = re.compile(r"[*?\[]")
FILE_LIKE = re.compile(r"\.[A-Za-z0-9]{1,8}$")
HOME = os.path.expanduser("~")
WIDE = {"/", "~", "$HOME", "${HOME}", "/home", HOME}
# Any user's home is as big a walk as one's own.
A_HOME = re.compile(r"^/home/[^/*?\[]+$")
# Trees that are each fine to size on their own but not three at a time.
BIG_TREES = {"/usr", "/usr/lib", "/usr/local", "/usr/share", "/var",
             "/var/lib", "/var/log", "/var/backups", "/var/cache", "/var/tmp",
             "/opt", "/root", "/srv", "/etc", "/snap", "/tmp", "/mnt", "/boot"}
BREADTH = 3
# A last path component that stands for every child of the directory.
ALL_CHILDREN = {"*", ".*", ".[!.]*", ".[^.]*", ".??*"}

GREPS = {"grep", "egrep", "fgrep", "ugrep", "rg"}
READERS = GREPS | {"jq", "cat"}
# Short options that take a value, per tool, so the value is not read as a path.
VALUE_OPTS = {
    "grep": {"-e", "-f", "-m", "-A", "-B", "-C", "-d", "-D"},
    "ugrep": {"-e", "-f", "-m", "-A", "-B", "-C", "-d", "-D", "-g", "-t"},
    "rg": {"-e", "-f", "-m", "-A", "-B", "-C", "-g", "-t", "-T", "-M", "-j",
           "-E", "-r"},
    "jq": {"-f", "--indent", "--tab"},
}
JQ_TWO_ARGS = {"--arg", "--argjson", "--slurpfile", "--rawfile"}
WRAPPERS = {"sudo", "timeout", "nice", "ionice", "env", "command", "time",
            "nohup", "stdbuf", "exec"}
# Shell keywords that can sit in front of a command in the same segment.
KEYWORDS = {"do", "then", "else", "elif", "if", "while", "until", "!", "{", "}"}

TRANSCRIPT_MSG = (
    "{what}\n"
    "Transcripts under ~/.claude/projects are 7.6 GB on a disk shared with the\n"
    "Kubernetes control plane. Scanning them on 2026-10-11 pushed etcd fsync to\n"
    "8 s and set off false critical alerts. Every session of every user is\n"
    "already indexed in ClickHouse. Instead:\n"
    "  - search or count across sessions:  homelab claude-sessions sql \"SELECT ...\"\n"
    "    (run `homelab claude-sessions schema` first; Claude, Codex and Pi)\n"
    "  - one past session:  homelab claude-usage --session <id|name>\n"
    "  - or narrow it to one named .jsonl file, which is allowed.\n"
    "There is no override."
)
T3_LOGS_MSG = (
    "{what}\n"
    "T3's logs are 600 MB on a disk shared with the Kubernetes control plane,\n"
    "and they are already indexed. Instead:\n"
    "  - T3 server output and errors, every user:\n"
    "    homelab logs query '{{job=\"devvm-journal\", unit=~\"t3-serve@.*\"}} |= \"<text>\"' --since 24h\n"
    "  - what an agent said or ran in a thread:  homelab claude-sessions sql\n"
    "  - or tail or grep one named file there, which is allowed.\n"
    "There is no override."
)
WIDE_MSG = (
    "{what}\n"
    "Looking for a file by name? `plocate NAME` reads a nightly index of the\n"
    "whole box. A program: `command -v NAME` or `type -a NAME`.\n"
    "This walks a whole filesystem on a disk shared with the Kubernetes control\n"
    "plane; `find /` and `du` runs were part of the 2026-10-11 etcd stall.\n"
    "Instead, narrow the path to the directory you mean, or for find add\n"
    "-maxdepth 2. What fills or loads a disk is already in Prometheus:\n"
    "`homelab how \"find what fills the devvm disk\"` gives the queries. For logs\n"
    "use `homelab logs query`, and for past agent sessions\n"
    "`homelab claude-sessions sql`. There is no override."
)

POSTGRES_MSG = (
    "{what}\n"
    "Its data would sit in a Docker volume on the devvm's disk, which it\n"
    "shares with etcd; one initdb there costs about 2,000 fsyncs. Use the\n"
    "same server with its data in RAM and fsync off:\n"
    "  export DATABASE_URL=$(devpg start)          # postgres:16, prints the URL\n"
    "  devpg start NAME --image postgis/postgis:16-3.4 --db app_test\n"
    "  devpg url | devpg stop | devpg list\n"
    "A Postgres client from the image (psql, pg_dump) is allowed. There is\n"
    "no override."
)

CONTAINER_TOOLS = {"docker", "podman"}
POSTGRES_IMAGES = {"postgres", "postgresql", "postgis", "pgvector",
                   "timescaledb", "timescaledb-ha"}
# docker run options that take no value. Any other option takes one, unless it
# is written --opt=value.
RUN_FLAGS = {"-d", "-i", "-t", "-P", "-q", "--detach", "--rm", "--interactive",
             "--tty", "--init", "--privileged", "--read-only", "--publish-all",
             "--quiet", "--sig-proxy", "--oom-kill-disable", "--no-healthcheck",
             "--disable-content-trust", "--help"}


NAS_MSG = (
    "{what}\n"
    "The Synology NAS keeps 5.3 TiB on two spinning disks; a walk of /volume1\n"
    "runs for many minutes and keeps the disks busy for the whole family.\n"
    "Use its pre-indexed sources (infra/docs/runbooks/synology-storage.md):\n"
    "  - fill:            df -h /volume1\n"
    "  - per share:       sudo btrfs qgroup show -prce --raw /volume1\n"
    "  - per folder, type, largest, oldest: the weekly Storage Analyzer report\n"
    "    under /volume1/Backup/Viki/synoreport/\n"
    "  - a name you know: ls the directory, or find with -maxdepth 2 or less.\n"
    "There is no override."
)

NAS_HOSTS = {"192.168.1.13", "nas.viktorbarzin.lan"}
# ssh options that take a value, so the value is not read as the destination.
SSH_VALUE_OPTS = set("BbcDEeFIiJLlmOoPpQRSWw")
SHELLS = {"sh", "bash", "ash", "zsh"}
ON_VOLUME = re.compile(r"^/(volume\d+|var/services)(/|$)")
LITERAL_ASSIGN = re.compile(
    r"(?<![\w$])([A-Za-z_]\w*)=(\"[^\"$`]*\"|'[^']*'|[^\s;&|$`\"']+)(?=[\s;&|]|$)")
SSH_ASSIGN = re.compile(r"(?<![\w$])([A-Za-z_]\w*)=([\"'])((?:\S*/)?ssh\s[^\"']*)\2")


def _ssh_vars(cmd):
    """Put the value of a variable that holds an ssh command in its place."""
    for m in SSH_ASSIGN.finditer(cmd):
        cmd = _ref(m.group(1)).sub(lambda _m, v=m.group(3): v, cmd)
    return cmd


def _ssh_target(args):
    """(host, remote command words) from the arguments after `ssh`."""
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            break
        if not a.startswith("-") or a == "-":
            break
        i += 1
        for k, ch in enumerate(a[1:]):
            if ch in SSH_VALUE_OPTS:
                if k == len(a) - 2:
                    i += 1   # the value is the next word
                break
    if i >= len(args):
        return None, []
    host = args[i].rsplit("@", 1)[-1].lower()
    return host, args[i + 1:]


def _nas_wide(path, cwd_volume):
    if path in ("/", "/*"):
        return True
    if ON_VOLUME.match(path):
        return True
    return cwd_volume and not path.startswith(("/", "~", "$"))


def _nas_check(cmd, depth=0):
    """Block message for a command the NAS's shell runs, or None."""
    try:
        segs = [_unwrap(s) for s in _segments(cmd)]
    except ValueError:
        return None
    cwd_volume = False
    for argv in (s for s in segs if s):
        name = os.path.basename(argv[0])
        args = argv[1:]
        if name == "cd":
            cwd_volume = bool(args) and _nas_wide(args[0], False)
            continue
        if name in SHELLS and depth < 3:
            for j, a in enumerate(args[:-1]):
                if re.match(r"^-[A-Za-z]*c$", a):
                    hit = _nas_check(args[j + 1], depth + 1)
                    if hit:
                        return hit
                    break
            continue
        what = None
        if name == "find":
            roots, maxdepth, _ = _find(args)
            if not (maxdepth is not None and maxdepth <= 2) and any(
                    _nas_wide(r, cwd_volume) for r in roots):
                what = "`find` over /volume1 on the NAS without -maxdepth 2 or less."
        elif name in ("du", "ncdu"):
            paths = [a for a in args if not a.startswith("-")] or ["."]
            if any(_nas_wide(p, cwd_volume) for p in paths):
                what = "`%s` over /volume1 on the NAS." % name
        elif name in GREPS:
            flags, paths = _reader_args(name, args)
            if _recursive(name, flags) and any(
                    _nas_wide(p, cwd_volume) for p in paths or ["."]):
                what = "a recursive `%s` over /volume1 on the NAS." % name
        elif name == "ls" and any(a == "--recursive" or re.match(r"^-[A-Za-z]*R", a)
                                  for a in args):
            paths = [a for a in args if not a.startswith("-")] or ["."]
            if any(_nas_wide(p, cwd_volume) for p in paths):
                what = "`ls -R` over /volume1 on the NAS."
        if what:
            return NAS_MSG.format(what="BLOCKED by scan-guard: " + what)
    return None


def _run_image(args):
    """(image, entrypoint given, command) from the arguments after `run`."""
    i, entrypoint = 0, False
    while i < len(args):
        a = args[i]
        if not a.startswith("-") or a == "-":
            return a, entrypoint, args[i + 1:]
        entrypoint = entrypoint or a.startswith("--entrypoint")
        if a in RUN_FLAGS or (a.startswith("--") and "=" in a):
            i += 1
        elif not a.startswith("--") and len(a) > 2:
            i += 1   # -dit, or a value written on, as in -eFOO=1
        else:
            i += 2
    return None, entrypoint, []


def _postgres_server(args):
    """True when `docker|podman <args>` starts a Postgres server."""
    if args[:2] == ["container", "run"]:
        args = args[2:]
    elif args[:1] == ["run"]:
        args = args[1:]
    else:
        return False
    image, entrypoint, command = _run_image(args)
    if not image or entrypoint:
        return False
    base = re.split(r"[:@]", image.rsplit("/", 1)[-1])[0]
    if base not in POSTGRES_IMAGES:
        return False
    return not command or command[0].startswith("-") or command[0] == "postgres"


def _strip_heredocs(cmd):
    """Blank out heredoc bodies; their contents are data, not commands."""
    lines = cmd.split("\n")
    out, i = [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", line)
        if m:
            delim = m.group(2)
            i += 1
            while i < len(lines) and lines[i].strip() != delim:
                i += 1
        i += 1
    return "\n".join(out)


def _newlines_to_semicolons(cmd):
    """Unquoted newlines separate commands; shlex would treat them as spaces.
    The `;` goes after the newline, so a `#` comment ends at its own line
    instead of swallowing the rest of a multi-line command."""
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


def _segments(cmd, stdin=None):
    """Split into simple commands, dropping redirections and their targets.
    A list passed as `stdin` gets, per command, the file after its `<`."""
    lex = shlex.shlex(_newlines_to_semicolons(_strip_heredocs(cmd)),
                      posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    segs, cur, skip, src = [], [], False, None
    for tok in lex:
        if skip:
            if skip == "<":
                src = tok
            skip = False
            continue
        if tok and all(ch in "();<>|&" for ch in tok):
            if "<" in tok or ">" in tok:
                # Every redirection has a target. For >& and <& it is a
                # descriptor (2>&1 lexes as 2, >&, 1), which is not a path.
                skip = tok if tok == "<" else True
                if cur and cur[-1].isdigit():
                    cur.pop()     # the fd number in 2>/dev/null
                continue
            if cur:
                segs.append(cur)
                if stdin is not None:
                    stdin.append(src)
            cur, src = [], None
            continue
        cur.append(tok)
    if cur:
        segs.append(cur)
        if stdin is not None:
            stdin.append(src)
    return segs


def _unwrap(argv):
    """Drop leading keywords, NAME=value assignments and wrappers like sudo."""
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok in KEYWORDS or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            i += 1
            continue
        name = os.path.basename(tok)
        if name not in WRAPPERS:
            break
        i += 1
        while i < len(argv) and argv[i].startswith("-"):
            opt = argv[i]
            i += 1
            if name == "sudo" and opt in ("-u", "-g", "-C", "-D", "-h", "-p"):
                i += 1
            elif name == "nice" and opt == "-n":
                i += 1
            elif name == "ionice" and opt in ("-c", "-n", "-p"):
                i += 1
        if name == "timeout" and i < len(argv):
            i += 1   # the duration
    return argv[i:]


def _norm(path):
    """The directory a path walks: `D/*` and `D/.[!.]*` walk all of D."""
    path = path.rstrip("/") or "/"
    head, sep, last = path.rpartition("/")
    if last in ALL_CHILDREN:
        path = (head.rstrip("/") or "/") if sep else "."
    return path


CLAUDE_ROOT = re.compile(r"^(~|\$HOME|\$\{HOME\}|/home/[^/]+|%s)/\.claude$"
                         % re.escape(HOME))
# Stand-ins for a variable that holds one transcript, or a directory of them.
# The name shows up in the block message, so it says which variable it was.
VAR_FILE = "~/" + PROJ + "/from-var-{}/transcript.jsonl"
VAR_DIR = "~/" + PROJ + "/from-var-{}"
ASSIGN = re.compile(
    r"(?<![\w$])([A-Za-z_]\w*)="
    r"(\$\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)"
    r"|\"[^\"]*\"|'[^']*'|[^\s;&|]+)")
FOR_LOOP = re.compile(r"\bfor\s+([A-Za-z_]\w*)\s+in\s+([^;\n]*?)\s*[;\n]\s*do\b")


def _ref(var):
    return re.compile(r"\$\{?%s\}?(?!\w)" % re.escape(var))


def _resolve_vars(cmd):
    """Replace variables that hold transcript paths with a stand-in path."""
    taint = {}

    def subst(text):
        for var, kind in taint.items():
            stand_in = (VAR_FILE if kind == "file" else VAR_DIR).format(var)
            text = _ref(var).sub(lambda _m: stand_in, text)
        return text

    for _ in range(2):   # a second pass catches D=$(dirname "$T") chains
        for m in ASSIGN.finditer(cmd):
            var, value = m.group(1), subst(m.group(2))
            bare = value.strip("\"'")
            if "@claude_transcript" in value:
                taint[var] = "dir" if "dirname" in value else "file"
            elif value.startswith("$(") and re.match(r"^\$\(\s*dirname\b", value) \
                    and PROJ in value:
                taint[var] = "dir"
            elif PROJ in bare and bare.startswith(("~", "/", "$HOME", "${HOME}")) \
                    and not re.search(r"\s", bare):
                taint[var] = "file" if FILE_LIKE.search(bare.rstrip("/")) else "dir"
        for m in FOR_LOOP.finditer(cmd):
            items = subst(m.group(2))
            if PROJ in items and GLOB.search(items):
                taint[m.group(1)] = "dir"
    return subst(cmd) if taint else cmd


def _claude_root(path):
    return bool(CLAUDE_ROOT.match(_norm(path)))


def _is_wide(path, cwd_wide):
    norm = _norm(path)
    if cwd_wide and norm == ".":
        return True
    return norm in WIDE or bool(A_HOME.match(norm))


# Shell variables a walk's path may come from: `for X in ...; do` loops, nested
# or not, and X=value assignments whose value is not a command substitution.
VALUE_ASSIGN = re.compile(
    r"(?<![\w$])([A-Za-z_]\w*)=(\"[^\"`]*\"|'[^']*'|[^\s;&|`\"'()]+)(?=[\s;&|)]|$)")
VAR_REF = re.compile(r"\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))")
EXPAND_MAX = 1024


def _shell_values(cmd):
    """{variable: the words it can hold} for loops and plain assignments.
    The words stay unexpanded; _expand follows one variable into the next."""
    text = _strip_heredocs(cmd)
    values = {}
    for m in VALUE_ASSIGN.finditer(text):
        value = m.group(2)
        if "$(" in value:
            continue
        values.setdefault(m.group(1), []).append(value.strip("\"'"))
    for m in FOR_LOOP.finditer(text):
        items = m.group(2)
        if "$(" in items or "`" in items or "{" in items.replace("${", ""):
            continue   # generated at run time: not known here
        try:
            words = shlex.split(items)
        except ValueError:
            continue
        values.setdefault(m.group(1), []).extend(words)
    return values


def _expand(path, values):
    """Every path a word can become once its known variables are filled in."""
    out = [path]
    for _ in range(8):
        nxt, changed = [], False
        for word in out:
            m = next((m for m in VAR_REF.finditer(word)
                      if (m.group(1) or m.group(2)) in values), None)
            if not m:
                nxt.append(word)
                continue
            changed = True
            var = m.group(1) or m.group(2)
            for v in values[var]:
                if any((r.group(1) or r.group(2)) == var
                       for r in VAR_REF.finditer(v)):
                    continue   # X=$X/sub would grow forever
                nxt.append(word[:m.start()] + v + word[m.end():])
        out = list(dict.fromkeys(nxt))[:EXPAND_MAX]
        if not changed:
            break
    return out


def _wide_walk(name, paths, cwd_wide, values, trees):
    """Block message when a walker's path is a whole filesystem, after its
    variables are filled in. Adds the big trees it covers to `trees`."""
    for p in paths:
        for cand in _expand(p, values):
            if _is_wide(cand, cwd_wide):
                where = p if cand == p else "%s, which can be %s here," % (p, cand)
                return where
            if _norm(cand) in BIG_TREES:
                trees.add(_norm(cand))
    return None


SCRIPT_MAX = 64 * 1024
SHELL_NAMES = SHELLS | {"dash"}


def _abs(path, base):
    path = os.path.expanduser(path)
    return os.path.normpath(os.path.join(base or os.getcwd(), path))


def _script_text(path, base):
    """The text of a script file the command runs, or None when it is not one
    to read: missing, not a regular file (a FIFO or device would hang or have
    side effects), not owned by this user, over SCRIPT_MAX, or binary. A
    symlink is followed, then the file opened is checked to be the one that
    was stat'ed."""
    if path.startswith("$") or not path:
        return None
    real = os.path.realpath(_abs(path, base))
    if real.startswith(("/proc/", "/sys/", "/dev/")):
        return None
    try:
        st = os.stat(real)
        if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid()
                or st.st_size > SCRIPT_MAX):
            return None
        fd = os.open(real, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                     | os.O_NOCTTY)
    except OSError:
        return None
    try:
        fst = os.fstat(fd)
        if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
            return None
        data = b""
        while len(data) <= SCRIPT_MAX:
            chunk = os.read(fd, SCRIPT_MAX + 1 - len(data))
            if not chunk:
                break
            data += chunk
    except OSError:
        return None
    finally:
        os.close(fd)
    if len(data) > SCRIPT_MAX or b"\0" in data:
        return None
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def _runs_in_a_shell(text):
    """A file run by path is shell code when it has no #! line or a shell's."""
    if not text.startswith("#!"):
        return True
    words = text[2:].split("\n", 1)[0].split()
    if words and os.path.basename(words[0]) == "env":
        words = [w for w in words[1:] if not w.startswith("-") and "=" not in w]
    return bool(words) and os.path.basename(words[0]) in SHELL_NAMES


def _shell_args(args):
    """("inline", text) for `sh -c TEXT`, ("file", path) for `sh FILE`, or
    (None, None) when the shell reads stdin."""
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            break
        if a in ("-o", "+o", "-O", "+O"):
            i += 2
            continue
        if a[:1] in ("-", "+") and len(a) > 1:
            if not a.startswith("--") and a.startswith("-") and "c" in a[1:]:
                return ("inline", args[i + 1]) if i + 1 < len(args) else (None, None)
            if not a.startswith("--") and "s" in a[1:]:
                return None, None
            i += 1
            continue
        break
    return ("file", args[i]) if i < len(args) else (None, None)


def _script_hit(path, base, depth, direct):
    """Block message for running the script at `path`, or None. The message
    names the script and the kind of scan, never the script's own text."""
    text = _script_text(path, base)
    if text is None or (direct and not _runs_in_a_shell(text)):
        return None
    hit = check(text, cwd=base, depth=depth + 1)
    if not hit:
        return None
    first, _, advice = hit.partition("\n")
    kind = re.search(r"`(\w+)", first)
    return ("BLOCKED by scan-guard: the script %s runs a scan this hook "
            "blocks%s.\n%s" % (_abs(path, base),
                                " (`%s`)" % kind.group(1) if kind else "", advice))


def _in_projects(path, cwd_projects, claude_root=False):
    if claude_root and _claude_root(path):
        return True
    return _in_tree(path, PROJ, cwd_projects)


def _in_tree(path, tree, cwd_in):
    """`path` lies under `tree`, by name or relative to a cwd inside it."""
    if tree in path:
        return True
    return cwd_in and not path.startswith(("/", "~", "$"))


def _too_broad(path):
    """A glob or a directory reads many files; a named file reads one."""
    return bool(GLOB.search(path)) or not FILE_LIKE.search(path.rstrip("/"))


def _reader_args(name, args):
    """(flags, paths) for a grep-family, jq or cat invocation."""
    flags, positional, pattern_given = [], [], False
    value_opts = VALUE_OPTS.get("grep" if name in ("egrep", "fgrep") else name,
                                set())
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            positional.extend(args[i + 1:])
            break
        if name == "jq" and a in JQ_TWO_ARGS:
            i += 3
            continue
        if a.startswith("-") and a != "-":
            flags.append(a)
            if a in value_opts:
                if a in ("-e", "-f") and name != "jq":
                    pattern_given = True
                i += 2
                continue
            if a.startswith(("--regexp=", "--file=")):
                pattern_given = True
            i += 1
            continue
        positional.append(a)
        i += 1
    if name == "cat":
        return flags, positional
    if name == "jq" or not pattern_given:
        positional = positional[1:]   # the pattern, or jq's filter
    return flags, positional


def _recursive(name, flags):
    if name == "rg":
        return True
    return any(f in ("--recursive", "--dereference-recursive")
               or re.match(r"^-[A-Za-z]*[rR]", f) for f in flags
               if not f.startswith("--") or f.startswith("--recursive")
               or f.startswith("--dereference-recursive"))


def _find(args):
    """(roots, maxdepth or None, has_exec)."""
    i = 0
    while i < len(args) and args[i] in ("-H", "-L", "-P"):
        i += 1
    roots = []
    while i < len(args) and not args[i].startswith(("-", "(", "!")):
        roots.append(args[i])
        i += 1
    maxdepth = None
    for j, a in enumerate(args):
        if a == "-maxdepth" and j + 1 < len(args):
            try:
                maxdepth = int(args[j + 1])
            except ValueError:
                pass
    has_exec = any(a in ("-exec", "-execdir", "-ok", "-okdir") for a in args)
    return roots or ["."], maxdepth, has_exec


def check(cmd, cwd=None, depth=0):
    """Return the block message for a command, or None to allow it.
    `cwd` is the session's directory, for a script named by a relative path;
    `depth` counts scripts and `sh -c` strings entered so far."""
    cmd = _ssh_vars(_resolve_vars(cmd))
    values = _shell_values(cmd)
    trees = set()
    base = cwd
    literals = {m.group(1): m.group(2).strip("\"'")
                for m in LITERAL_ASSIGN.finditer(cmd)}
    stdin = []
    try:
        segs = [_unwrap(s) for s in _segments(cmd, stdin)]
    except ValueError:
        return None   # unbalanced quotes: not ours to judge
    stdin = {id(s): f for s, f in zip(segs, stdin) if s and f}
    segs = [s for s in segs if s]

    touches = False
    for s in segs:
        if any(PROJ in t and not re.search(r"\s", t) for t in s[1:]):
            if os.path.basename(s[0]) not in GREPS:
                touches = True
            else:
                touches = touches or any(PROJ in p for p in _reader_args(
                    os.path.basename(s[0]), s[1:])[1])

    t3_touches = any(T3_LOGS in t and not re.search(r"\s", t)
                     for s in segs for t in s[1:])
    cwd_projects = False
    cwd_t3 = T3_LOGS in (base or os.getcwd())
    cwd_wide = _is_wide(base or os.getcwd(), False)
    for argv in segs:
        name = os.path.basename(argv[0])
        args = argv[1:]

        if name == "cd":
            target = args[0] if args else "~"
            cwd_projects = PROJ in target or _claude_root(target)
            cwd_t3 = T3_LOGS in target
            cwd_wide = _is_wide(target, False)
            target = os.path.expanduser(target)
            if not target.startswith("$"):
                base = _abs(target, base)
            continue

        if depth < 3:
            if name in SHELL_NAMES:
                kind, arg = _shell_args(args)
                if kind is None and id(argv) in stdin:
                    kind, arg = "file", stdin[id(argv)]
                if kind == "inline":
                    hit = check(arg, cwd=base, depth=depth + 1)
                elif kind == "file":
                    hit = _script_hit(arg, base, depth, direct=False)
                else:
                    hit = None
                if hit:
                    return hit
                continue
            if name in ("source", ".") and args:
                hit = _script_hit(args[0], base, depth, direct=False)
                if hit:
                    return hit
                continue
            if "/" in argv[0]:
                hit = _script_hit(argv[0], base, depth, direct=True)
                if hit:
                    return hit

        if name == "ssh":
            host, remote = _ssh_target(args)
            if host in NAS_HOSTS and remote:
                remote_cmd = " ".join(remote)
                for var, value in literals.items():
                    remote_cmd = _ref(var).sub(lambda _m, v=value: v, remote_cmd)
                hit = _nas_check(remote_cmd)
                if hit:
                    return hit
            continue

        if name in CONTAINER_TOOLS:
            if _postgres_server(args):
                return POSTGRES_MSG.format(
                    what="BLOCKED by scan-guard: a Postgres server in `%s run`."
                         % name)
            continue

        if name == "xargs":
            sub = [os.path.basename(a) for a in args]
            if (touches or cwd_projects) and any(a in READERS for a in sub):
                return TRANSCRIPT_MSG.format(
                    what="BLOCKED by scan-guard: xargs feeding transcripts "
                         "under ~/.claude/projects to a reader.")
            if (t3_touches or cwd_t3) and any(a in READERS for a in sub):
                return T3_LOGS_MSG.format(
                    what="BLOCKED by scan-guard: xargs feeding T3 logs "
                         "under ~/.t3/userdata/logs to a reader.")
            continue

        if name in READERS:
            flags, paths = _reader_args(name, args)
            recursive = name in GREPS and _recursive(name, flags)
            if not paths and recursive and (cwd_projects or cwd_t3 or cwd_wide):
                paths = ["."]
            for p in paths:
                if (_in_projects(p, cwd_projects, claude_root=True)
                        and (_too_broad(p) or recursive)):
                    return TRANSCRIPT_MSG.format(
                        what="BLOCKED by scan-guard: `%s` over %s reads many "
                             "transcripts." % (name, p))
                if (_in_tree(p, T3_LOGS, cwd_t3)
                        and (_too_broad(p) or recursive)):
                    return T3_LOGS_MSG.format(
                        what="BLOCKED by scan-guard: `%s` over %s reads many "
                             "T3 logs." % (name, p))
            where = recursive and _wide_walk(name, paths, cwd_wide, values, trees)
            if where:
                return WIDE_MSG.format(
                    what="BLOCKED by scan-guard: a recursive `%s` from %s."
                         % (name, where.rstrip(",")))
            continue

        if name == "find":
            roots, maxdepth, has_exec = _find(args)
            shallow = maxdepth is not None and maxdepth <= 2
            for r in roots:
                if _in_projects(r, cwd_projects) and (has_exec or not shallow):
                    return TRANSCRIPT_MSG.format(
                        what="BLOCKED by scan-guard: `find` across "
                             "~/.claude/projects.")
                if _in_tree(r, T3_LOGS, cwd_t3) and (has_exec or not shallow):
                    return T3_LOGS_MSG.format(
                        what="BLOCKED by scan-guard: `find` across "
                             "~/.t3/userdata/logs.")
            where = not shallow and _wide_walk(name, roots, cwd_wide, values, trees)
            if where:
                return WIDE_MSG.format(
                    what="BLOCKED by scan-guard: `find` over %s without "
                         "-maxdepth 2 or less." % where.rstrip(","))
            continue

        if name == "du":
            paths = [a for a in args if not a.startswith("-")] or ["."]
            where = _wide_walk(name, paths, cwd_wide, values, trees)
            if where:
                return WIDE_MSG.format(
                    what="BLOCKED by scan-guard: `du` over %s reads every "
                         "directory under it, whatever --max-depth says." % where)
            continue

        if name == "ls":
            if any(a == "--recursive" or re.match(r"^-[A-Za-z]*R", a)
                   for a in args):
                paths = [a for a in args if not a.startswith("-")] or ["."]
                if _wide_walk(name, paths, cwd_wide, values, trees):
                    return WIDE_MSG.format(
                        what="BLOCKED by scan-guard: `ls -R` over a whole "
                             "filesystem.")
    if len(trees) >= BREADTH:
        return WIDE_MSG.format(
            what="BLOCKED by scan-guard: one command walks %d system trees "
                 "(%s); together they are most of the disk."
                 % (len(trees), ", ".join(sorted(trees))))
    return None


def block(hit):
    """Block the command: exit 2 with the reason on stderr, or for Codex, whose
    rendered hook command sends stderr to /dev/null so a crash never reads as
    a block, a PreToolUse deny on stdout with exit 0."""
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
        sys.exit(0)                       # never break the session on bad input
    # "Bash" from Claude and agent-shell, "bash" from Pi's own tool events.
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
    if not hit:
        sys.exit(0)
    block(hit)


if __name__ == "__main__":
    main()
