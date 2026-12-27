#!/usr/bin/env python3
"""PreToolUse(Bash): before a mutating command, name the Services that depend on its target.

An agent about to restart dbaas, apply the vault stack or drain a node rarely
looks up who depends on what it is about to touch. This hook does it for the
agent: it reads the command, maps it to the Services it changes, and adds one
note with each Service's Dependents from the service graph (spec
specs/009-service-graph, requirements hook.*; ADR-0065).

  * **Only mutating verbs** (hook.triggers). Anything else exits before any
    network call, so a read-only command costs one parse and adds nothing.
  * **Inform only** (hook.inform-only). The output is additionalContext and
    never a permission decision. Any error exits 0 with no output.
  * **A cached graph** (hook.cache). The graph changes when CI applies or the
    nightly drift run refreshes it, so every fetch is conditional
    (If-None-Match) and the last good copy lives in the user's own cache.
    A fetch that fails or takes over 2 s falls back to that copy; with no
    copy the hook adds nothing.

Exit 0 always. Output is a PreToolUse additionalContext payload, or nothing.
"""
import json
import os
import re
import shlex
import sys
import threading
import time
from datetime import datetime, timezone

# Kept to what every call needs: this runs before each mutating command, and
# outcome.hook-fast allows it 200 ms including the interpreter's start. So no
# dataclasses or typing (about 15 ms), and http.client rather than
# urllib.request (about 25 ms); subprocess and tempfile load only when used.

DEFAULT_URL = "https://service-graph.viktorbarzin.me/v1/graph"
FETCH_LIMIT_S = 2.0
NODE_LOOKUP_LIMIT_S = 1.5
MAX_LISTED = 15

_SEPARATORS = frozenset(";&|()\n")
_WRAPPERS = frozenset({"sudo", "env", "timeout", "nice", "nohup", "time", "command",
                       "exec", "stdbuf", "ionice"})
# Wrapper options whose value is the next word: `sudo -u root`, `timeout -s KILL`.
_WRAPPER_VALUE_FLAGS = frozenset({"-u", "-g", "-s", "-k", "-n", "--user", "--group",
                                  "--signal", "--kill-after"})
_ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_DURATION = re.compile(r"^\d+(\.\d+)?[smhd]?$")
_HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

# kubectl and helm flags whose value is the next word. A flag outside this set
# is taken as boolean; at worst its value is read as a positional, which only
# matters if it lands where a verb is expected.
_VALUE_FLAGS = frozenset({
    "-n", "--namespace", "--context", "--kubeconfig", "--cluster", "--user", "-s",
    "--server", "--as", "--as-group", "--token", "-l", "--selector", "-o", "--output",
    "-f", "--filename", "--replicas", "--current-replicas", "--field-selector",
    "--timeout", "--grace-period", "-c", "--container", "--kube-context", "--values",
    "--version", "--set", "--set-string", "--set-file", "--repo", "-p", "--patch",
    "--type", "--pod-selector", "--chunk-size", "--description", "--post-renderer"})
_KUBECTL_MUTATING = frozenset({"delete", "scale", "drain", "cordon"})
# `homelab restart hold|release` acts on restart groups 2 and 3 unless it names
# namespaces (restart_model.go holdable); `homelab maintenance start|end` on
# each Deployment that maintenance-apps.yaml does not exclude.
# The last three are the four-group values from before 2026-12-27, which the
# CLI still reads until every namespace is relabelled (group.legacy-values).
_HELD_GROUPS = ("2-user-facing", "3-nice-to-have", "2-must-have", "3-user-facing", "4-nice-to-have")
_WIDE_VERBS = {("restart", "hold"): "stops", ("restart", "release"): "starts again",
               ("maintenance", "start"): "may move", ("maintenance", "end"): "moves back"}
_MAINTENANCE_LIST = "maintenance-apps.yaml"
_WHOLE_EXCLUDE = re.compile(r"^\s*-\s*\{\s*namespace:\s*\"?([A-Za-z0-9.-]+)\"?\s*,\s*reason:")
_HELM_MUTATING = frozenset({"install", "upgrade", "uninstall"})
_STACK_VERBS = frozenset({"apply", "destroy"})
_NAMESPACE_KINDS = frozenset({"ns", "namespace", "namespaces"})


class Targets:
    """What a command changes, before the graph is read."""

    def __init__(self) -> None:
        self.stacks: list[str] = []
        self.namespaces: list[str] = []
        self.nodes: list[str] = []
        # (subcommand, verb) of each `homelab restart|maintenance` trigger
        # whose namespaces are looked up live, keyed as in _WIDE_VERBS.
        self.wide: list[tuple[str, str]] = []

    def empty(self) -> bool:
        return not (self.stacks or self.namespaces or self.nodes or self.wide)


class Edge:
    __slots__ = ("src", "dst", "kinds", "via")

    def __init__(self, src: str, dst: str, kinds: tuple[str, ...], via: tuple[str, ...]) -> None:
        self.src, self.dst, self.kinds, self.via = src, dst, kinds, via


class Graph:
    __slots__ = ("edges", "stack_namespaces", "declared_at", "live_at", "generated_at")

    def __init__(self, edges: tuple[Edge, ...], stack_namespaces: dict[str, list[str]],
                 declared_at: str | None, live_at: str | None, generated_at: str | None) -> None:
        self.edges, self.stack_namespaces = edges, stack_namespaces
        self.declared_at, self.live_at, self.generated_at = declared_at, live_at, generated_at


# --------------------------------------------------------------------------- #
# The command.
# --------------------------------------------------------------------------- #
def _without_heredoc_bodies(command: str) -> str:
    """The command with every heredoc body removed: the body is data."""
    kept: list[str] = []
    end: str | None = None
    for line in command.split("\n"):
        if end is not None:
            if line.strip() == end:
                end = None
            continue
        kept.append(line)
        match = _HEREDOC.search(line)
        if match:
            end = match.group(2)
    return "\n".join(kept)


def _without_comments_and_continuations(text: str) -> str:
    """The text with each comment cut up to its newline and each unquoted
    backslash-newline removed, as the shell reads them.

    A comment starts only at an unquoted # that begins a word; shlex's own
    comment handling also cuts at a # inside a word and swallows the newline,
    which merges the next line into the commented command.
    """
    out: list[str] = []
    quote = ""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if quote == "'":
            quote = "" if c == "'" else quote
            out.append(c)
            i += 1
        elif c == "\\" and i + 1 < n:
            if text[i + 1] != "\n":
                out.append(text[i:i + 2])
            i += 2
        elif quote:
            quote = "" if c == '"' else quote
            out.append(c)
            i += 1
        elif c == "#" and (not out or out[-1] in (" ", "\t", "\r") or out[-1] in _SEPARATORS):
            end = text.find("\n", i)
            i = n if end < 0 else end
        else:
            quote = c if c in ("'", '"') else ""
            out.append(c)
            i += 1
    return "".join(out)


def simple_commands(command: str) -> list[list[str]]:
    """The words of each simple command, split at ; && || | & ( ) and newlines.

    Leading assignments and wrappers (`sudo`, `timeout 60`) are dropped, so the
    first word is the program. Raises ValueError on input shlex cannot parse.
    """
    lexer = shlex.shlex(_without_comments_and_continuations(_without_heredoc_bodies(command)),
                        posix=True, punctuation_chars="".join(sorted(_SEPARATORS)))
    lexer.commenters = ""
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    pieces: list[list[str]] = [[]]
    for token in lexer:
        if token and set(token) <= _SEPARATORS:
            pieces.append([])
        else:
            pieces[-1].append(token)
    result = []
    for words in pieces:
        while words and _ASSIGNMENT.match(words[0]):
            words = words[1:]
        while words and words[0] in _WRAPPERS:
            words = words[1:]
            while words and (words[0].startswith("-") or _ASSIGNMENT.match(words[0])
                             or _DURATION.match(words[0])):
                words = words[2:] if words[0] in _WRAPPER_VALUE_FLAGS else words[1:]
        if words:
            result.append(words)
    return result


def _positionals(words: list[str]) -> list[str]:
    out = []
    skip = False
    for word in words:
        if skip:
            skip = False
        elif word in _VALUE_FLAGS:
            skip = True
        elif not word.startswith("-"):
            out.append(word)
    return out


def _namespace_flags(words: list[str]) -> list[str]:
    """Every --namespace value: `homelab restart` takes the flag repeated."""
    out = []
    for i, word in enumerate(words):
        if word == "--namespace" and i + 1 < len(words):
            out.append(words[i + 1])
        elif word.startswith("--namespace="):
            out.append(word.split("=", 1)[1])
    return out


def _namespace_flag(words: list[str]) -> str | None:
    for i, word in enumerate(words):
        if word in ("-n", "--namespace") and i + 1 < len(words):
            return words[i + 1]
        if word.startswith("--namespace="):
            return word.split("=", 1)[1]
        if word.startswith("-n") and not word.startswith("--") and len(word) > 2:
            return word[2:]
    return None


def _stack_from(positional: list[str], cwd: str) -> str | None:
    """The stack a tf or tg verb names, else the stacks/<name> directory it runs in."""
    for word in positional:
        if "=" not in word:
            return os.path.basename(word.rstrip("/")) or None
    parts = os.path.normpath(cwd).split(os.sep)
    if "stacks" in parts:
        i = len(parts) - 1 - parts[::-1].index("stacks")
        if i + 1 < len(parts):
            return parts[i + 1]
    return None


def find_targets(command: str, cwd: str) -> Targets:
    """Map a command to what it changes, by hook.triggers and hook.targets."""
    targets = Targets()
    for words in simple_commands(command):
        program = os.path.basename(words[0])
        args = words[1:]
        if "--help" in args or "-h" in args:
            continue
        pos = _positionals(args)
        if program == "cd":
            if len(pos) == 1 and pos[0] != "-":
                cwd = os.path.join(cwd, os.path.expanduser(pos[0]))
        elif program == "kubectl" and pos:
            mutating = pos[0] in _KUBECTL_MUTATING or pos[:2] == ["rollout", "restart"]
            if not mutating:
                continue
            if pos[0] in ("drain", "cordon"):
                targets.nodes += pos[1:2]
                continue
            namespace = _namespace_flag(args)
            if namespace:
                targets.namespaces.append(namespace)
            if pos[0] == "delete" and len(pos) > 1 and pos[1] in _NAMESPACE_KINDS:
                targets.namespaces += pos[2:]
            for word in pos[1:]:
                kind, _, name = word.partition("/")
                if kind in _NAMESPACE_KINDS and name:
                    targets.namespaces.append(name)
        elif program == "helm" and pos and pos[0] in _HELM_MUTATING:
            namespace = _namespace_flag(args)
            if namespace:
                targets.namespaces.append(namespace)
        elif program == "homelab" and pos[:1] == ["tf"] and pos[1:2] and pos[1] in _STACK_VERBS:
            stack = _stack_from(pos[2:], cwd)
            if stack:
                targets.stacks.append(stack)
        elif program == "tg" and pos and pos[0] in _STACK_VERBS:
            stack = _stack_from(pos[1:], cwd)
            if stack:
                targets.stacks.append(stack)
        elif program == "homelab" and tuple(pos[:2]) in _WIDE_VERBS and "--dry-run" not in args:
            named = _namespace_flags(args) if pos[0] == "restart" else []
            if named:
                targets.namespaces += named
            else:
                targets.wide.append((pos[0], pos[1]))
    return targets


def _kubectl_words(args: list[str], limit: float) -> list[str]:
    """The words kubectl prints; nothing if it fails or is slow."""
    import subprocess

    try:
        proc = subprocess.run(["kubectl", *args], capture_output=True, text=True,
                              timeout=max(limit, 0.01), stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        return []
    return proc.stdout.split() if proc.returncode == 0 else []


def node_namespaces(node: str, limit: float) -> list[str]:
    """Namespaces with pods on ``node``; nothing if kubectl fails or is slow."""
    return _kubectl_words(["get", "pods", "-A", "--field-selector", f"spec.nodeName={node}",
                           "-o", "jsonpath={.items[*].metadata.namespace}"], limit)


def held_namespaces(limit: float) -> list[str]:
    """Namespaces a full `homelab restart hold` holds: groups 2 and 3, never p-*."""
    names = _kubectl_words(["get", "namespaces", "-l", f"restart-group in ({','.join(_HELD_GROUPS)})",
                            "-o", "jsonpath={.items[*].metadata.name}"], limit)
    return [n for n in names if not n.startswith("p-")]


def _maintenance_list(cwd: str) -> str | None:
    """maintenance-apps.yaml from the infra checkout around cwd, else ~/code."""
    candidates = []
    directory = os.path.abspath(cwd)
    while True:
        candidates.append(os.path.join(directory, _MAINTENANCE_LIST))
        parent = os.path.dirname(directory)
        if parent == directory:
            break
        directory = parent
    home = os.path.expanduser("~")
    candidates += [os.path.join(home, "code", "infra", _MAINTENANCE_LIST),
                   os.path.join(home, "code", _MAINTENANCE_LIST)]
    for path in candidates:
        try:
            with open(path) as fh:
                text = fh.read()
        except OSError:
            continue
        if not text.lstrip("\x00").startswith("GITCRYPT"):
            return text
    return None


def moved_namespaces(cwd: str, limit: float) -> list[str]:
    """Namespaces with a Deployment that maintenance-apps.yaml does not exclude
    whole. `homelab maintenance check` applies the move rules on top, so this is
    the most a window moves. Nothing when the list cannot be read."""
    text = _maintenance_list(cwd)
    if text is None:
        return []
    excluded, in_exclude = set(), False
    for line in text.split("\n"):
        if line and not line[0].isspace() and not line.startswith("#"):
            in_exclude = line.startswith("exclude:")
        elif in_exclude and (match := _WHOLE_EXCLUDE.match(line)):
            excluded.add(match.group(1))
    names = _kubectl_words(["get", "deployments", "-A", "-o",
                            "jsonpath={.items[*].metadata.namespace}"], limit)
    return [n for n in names if n not in excluded]


# --------------------------------------------------------------------------- #
# The graph.
# --------------------------------------------------------------------------- #
def _str_list(value: object) -> tuple[str, ...]:
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        raise ValueError("expected a list of strings")
    return tuple(value)


def _opt_str(value: object) -> str | None:
    if value is not None and not isinstance(value, str):
        raise ValueError("expected a string or null")
    return value


def parse_graph(body: object) -> Graph:
    """The GET /v1/graph body (contracts/graph.example.json), checked."""
    if not isinstance(body, dict):
        raise ValueError("graph is not an object")
    raw_edges = body.get("edges")
    if not isinstance(raw_edges, list):
        raise ValueError("edges is not a list")
    edges = []
    for e in raw_edges:
        if not isinstance(e, dict) or not isinstance(e.get("src"), str) or not isinstance(e.get("dst"), str):
            raise ValueError("bad edge")
        edges.append(Edge(e["src"], e["dst"], _str_list(e.get("kinds")), _str_list(e.get("via", []))))
    raw_owned = body.get("stack_namespaces", {})
    if not isinstance(raw_owned, dict):
        raise ValueError("stack_namespaces is not an object")
    owned = {str(k): list(_str_list(v)) for k, v in raw_owned.items()}
    return Graph(tuple(edges), owned, _opt_str(body.get("declared_at")),
                 _opt_str(body.get("live_at")), _opt_str(body.get("generated_at")))


def cache_path() -> str:
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    return os.path.join(base, "agent-hooks", "service-graph.json")


class Saved:
    """The last good graph body, its ETag and when it was last confirmed."""
    __slots__ = ("etag", "saved_at", "body")

    def __init__(self, etag: str, saved_at: float, body: object) -> None:
        self.etag, self.saved_at, self.body = etag, saved_at, body


def read_cache(path: str) -> Saved | None:
    try:
        with open(path) as fh:
            data = json.load(fh)
        etag, saved_at = data["etag"], data["saved_at"]
        if not isinstance(etag, str) or not isinstance(saved_at, (int, float)):
            return None
        parse_graph(data["graph"])
        return Saved(etag, float(saved_at), data["graph"])
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write_cache(path: str, saved: Saved) -> None:
    """Replace the copy atomically, readable only by its owner."""
    import tempfile

    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".service-graph.")
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump({"etag": saved.etag, "saved_at": saved.saved_at, "graph": saved.body}, fh)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def fetch(url: str, path: str, cached: Saved | None) -> Saved | None:
    """GET the graph with If-None-Match; save and return the current copy.

    None when the fetch fails. A 304 refreshes the copy's saved time.
    """
    import http.client
    from urllib.parse import urlsplit

    parts = urlsplit(url)
    connection_class = http.client.HTTPSConnection if parts.scheme == "https" else http.client.HTTPConnection
    headers = {"If-None-Match": cached.etag} if cached else {}
    try:
        connection = connection_class(parts.netloc, timeout=FETCH_LIMIT_S)
        try:
            target = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
            connection.request("GET", target, headers=headers)
            response = connection.getresponse()
            if response.status == 304 and cached is not None:
                saved = Saved(cached.etag, time.time(), cached.body)
            elif response.status == 200:
                body = json.loads(response.read())
                parse_graph(body)
                saved = Saved(response.getheader("ETag") or "", time.time(), body)
            else:
                return None
        finally:
            connection.close()
    except (OSError, ValueError, http.client.HTTPException):
        return None
    try:
        write_cache(path, saved)
    except OSError:
        pass  # a copy we cannot save still answers this command
    return saved


# --------------------------------------------------------------------------- #
# The note.
# --------------------------------------------------------------------------- #
def parse_time(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def _span(seconds: float) -> str:
    minutes = max(int(seconds // 60), 0)
    days, rest = divmod(minutes, 24 * 60)
    hours, mins = divmod(rest, 60)
    if days:
        return f"{days}d {hours}h"
    if hours:
        return f"{hours}h {mins}m"
    return f"{mins}m"


def graph_age(graph: dict[str, object], now: datetime) -> str:
    """Time since the newer of declared_at and live_at, else generated_at."""
    stamps = [v for k in ("declared_at", "live_at") if isinstance(v := graph.get(k), str)]
    if not stamps and isinstance(g := graph.get("generated_at"), str):
        stamps = [g]
    if not stamps:
        return "unknown"
    newest = max(parse_time(s) for s in stamps)
    return _span((now - newest).total_seconds())


def _plural(n: int, one: str, many: str) -> str:
    return f"{n} {one if n == 1 else many}"


def section(graph: Graph, target: str) -> str | None:
    """One target's Dependents, or None when it has none (US1 scenario 5)."""
    # Most evidence first, so the cut at MAX_LISTED drops the weakest links.
    direct = sorted((e for e in graph.edges if e.dst == target and e.src != target),
                    key=lambda e: (-len(e.kinds), e.src))
    if not direct:
        return None
    direct_names = {e.src for e in direct}
    second = {e.src for e in graph.edges if e.dst in direct_names} - direct_names - {target}
    lines = [f"{target} has {_plural(len(direct), 'direct Dependent', 'direct Dependents')}:"]
    for e in direct[:MAX_LISTED]:
        via = f" (via {', '.join(e.via)})" if e.via else ""
        lines.append(f"- {e.src}: {', '.join(e.kinds)}{via}")
    if len(direct) > MAX_LISTED:
        lines.append(f"- and {len(direct) - MAX_LISTED} more")
    depend = "Service depends" if len(second) == 1 else "Services depend"
    lines.append(f"{len(second)} more {depend} on those (second hop).")
    return "\n".join(lines)


def wide_section(graph: Graph, command: str, verb: str, scope: str, members: list[str]) -> str | None:
    """The Services outside ``members`` that depend on them, for a command that
    acts on a whole set of namespaces; None when nothing outside depends on it."""
    inside = set(members)
    on: dict[str, list[str]] = {}
    kinds: dict[str, list[str]] = {}
    for e in graph.edges:
        if e.dst in inside and e.src not in inside:
            on.setdefault(e.src, []).append(e.dst)
            kinds[e.src] = _unique(kinds.get(e.src, []) + list(e.kinds))
    if not on:
        return None
    outside = sorted(on, key=lambda src: (-len(on[src]), src))
    second = {e.src for e in graph.edges if e.dst in on} - set(on) - inside
    names = sorted(inside)
    shown = ", ".join(names[:MAX_LISTED]) + (f" and {len(names) - MAX_LISTED} more" if len(names) > MAX_LISTED else "")
    lines = [f"`{command}` {verb} {_plural(len(names), 'namespace', 'namespaces')} ({scope}): {shown}.",
             f"{_plural(len(outside), 'Service', 'Services')} outside them depend on them:"]
    for src in outside[:MAX_LISTED]:
        lines.append(f"- {src}: {', '.join(kinds[src])} (on {', '.join(sorted(on[src]))})")
    if len(outside) > MAX_LISTED:
        lines.append(f"- and {len(outside) - MAX_LISTED} more")
    depend = "Service depends" if len(second) == 1 else "Services depend"
    lines.append(f"{len(second)} more {depend} on those (second hop).")
    return "\n".join(lines)


def build_note(graph: Graph, services: list[str], stale_for: float | None, now: datetime,
               wide: tuple[str | None, ...] = ()) -> str | None:
    sections = [s for s in (section(graph, svc) for svc in services) if s]
    sections += [s for s in wide if s]
    if not sections:
        return None
    age = graph_age({"declared_at": graph.declared_at, "live_at": graph.live_at,
                     "generated_at": graph.generated_at}, now)
    tail = [f"Graph age: {age} (declared {graph.declared_at or 'never'}, "
            f"live {graph.live_at or 'never'})."]
    if stale_for is not None:
        tail.append(f"The graph endpoint did not answer; this is the copy saved {_span(stale_for)} ago.")
    tail.append("More: homelab edges --dependents <service> --hops 2")
    head = "Blast radius of this command, from the service graph (for information; the command runs):"
    return "\n\n".join([head, *sections, "\n".join(tail)])


def _unique(items: list[str]) -> list[str]:
    return list(dict.fromkeys(items))


def _unique_pairs(items: list[tuple[str, str]]) -> list[tuple[str, str]]:
    return list(dict.fromkeys(items))


def main() -> int:
    started = time.monotonic()
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or str(payload.get("tool_name") or "").lower() != "bash":
        return 0
    tool_input = payload.get("tool_input")
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str) or not command:
        return 0
    cwd = payload.get("cwd")
    targets = find_targets(command, cwd if isinstance(cwd, str) else os.getcwd())
    if targets.empty():
        return 0

    path = cache_path()
    cached = read_cache(path)
    url = os.environ.get("SERVICE_GRAPH_URL") or DEFAULT_URL
    result: list[Saved | None] = []
    worker = threading.Thread(target=lambda: result.append(fetch(url, path, cached)), daemon=True)
    worker.start()

    def lookup_limit() -> float:
        return min(NODE_LOOKUP_LIMIT_S, FETCH_LIMIT_S - (time.monotonic() - started))

    namespaces = list(targets.namespaces)
    for node in targets.nodes:
        namespaces += node_namespaces(node, lookup_limit())
    where = cwd if isinstance(cwd, str) else os.getcwd()
    wide_sets = []
    for sub, verb in _unique_pairs(targets.wide):
        if sub == "restart":
            members, scope = held_namespaces(lookup_limit()), "restart groups 2 and 3"
        else:
            members = moved_namespaces(where, lookup_limit())
            scope = ("each namespace with a Deployment that maintenance-apps.yaml does not "
                     "exclude; `homelab maintenance check` gives the exact set")
        if members:
            wide_sets.append((f"homelab {sub} {verb}", _WIDE_VERBS[(sub, verb)], scope, _unique(members)))

    worker.join(max(FETCH_LIMIT_S - (time.monotonic() - started), 0))
    fresh = result[0] if result else None
    saved = fresh or cached
    if saved is None:
        return 0
    stale_for = None if fresh else time.time() - saved.saved_at
    graph = parse_graph(saved.body)

    services: list[str] = []
    for stack in targets.stacks:
        services += graph.stack_namespaces.get(stack, [stack])
    services += namespaces
    wide = tuple(wide_section(graph, *w) for w in wide_sets)
    note = build_note(graph, _unique(services), stale_for, datetime.now(timezone.utc), wide)
    if note is None:
        return 0
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                             "additionalContext": note}}))
    return 0


if __name__ == "__main__":
    try:
        code = main()
    except Exception:
        # Inform only: never stand between the agent and its command.
        code = 0
    sys.exit(code)
