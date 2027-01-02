#!/usr/bin/env python3
"""Keep one MCP server list per user and copy it to Claude, Codex and Pi.

The source is ~/.agents/mcp.json in Pi's mcp.json format, mode 600.
~/.pi/agent/mcp.json is a symlink to it. The user-scope mcpServers of
~/.claude.json (written through `claude mcp add-json|remove --scope user`,
the entry on stdin) and the [mcp_servers.*] tables of ~/.codex/config.toml
are generated copies.

Rules, in order, under flock ~/.agents/.mcp.lock:
  1. Names retired by mcp-policy.json are removed from all three places.
  2. A name in a harness that the last sync did not write there and that is
     not in the source is a new addition: it is imported into the source.
     With no state (first run, or the source file is gone) every harness
     server is imported, so nothing is lost. A name more than one harness
     has is then taken from the copy with the most literal header and env
     values: a rebuilt home's ~/.claude.json comes back from the session
     store with its secrets dropped, while the mcp-secrets fill may have put
     them back into Codex only.
  3. A source entry that matches a form the policy marks as superseded by a
     default (a url regex under `superseded`) is replaced with that default,
     so an entry written by an older setup moves to the new one.
  4. A policy default is added to the source once; a deleted default stays
     deleted.
  5. Every enabled source server is written to each harness that can express
     it. A name the last sync wrote that is no longer in the source, or is
     enabled:false there, is removed from the harness. A server a harness
     cannot express is skipped for that harness with a warning and is never
     removed anywhere because of the skip.
~/.agents/.mcp-synced.json records the names written to each harness and the
defaults already seeded.

Prints one line per change made and nothing when nothing changed; warnings go
to stderr. Exits 1 on error, leaving the file it failed on untouched; a Claude
change that failed is reported with claude's first stderr line and is retried
on the next run, and a missing claude CLI is one error for all of them.
"""
import argparse
import copy
import fcntl
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib

POLICY_FILE = pathlib.Path(__file__).resolve().parent / "mcp-policy.json"
LOCK_WAIT_SECONDS = 120
CLAUDE_TIMEOUT_SECONDS = 120
STATE_VERSION = 1

# Keys of a Codex [mcp_servers.NAME] table that the translator owns. Any other
# key (tools, startup_timeout_sec, ...) is Codex's own and is kept as is.
CODEX_KEYS = ("command", "args", "env", "env_vars", "cwd", "url", "bearer_token_env_var",
              "http_headers", "env_http_headers", "enabled")
CODEX_INLINE_TABLES = ("env", "http_headers", "env_http_headers")
ENV_NAME = r"[A-Za-z_][A-Za-z0-9_]*"
BEARER_FROM_ENV = re.compile(rf"Bearer \$\{{({ENV_NAME})\}}")
WHOLE_ENV_REF = re.compile(rf"\$\{{({ENV_NAME})\}}")
OP_VERBS = {"add": "added", "update": "updated", "remove": "removed", "remove retired": "removed retired"}


class SyncError(Exception):
    pass


def warn(message):
    print(f"mcp-sync: warning: {message}", file=sys.stderr)


# ---------------------------------------------------------------- files


def read_json(path, what):
    try:
        text = path.read_text()
    except FileNotFoundError:
        return None
    except OSError as e:
        raise SyncError(f"cannot read {path}: {e.strerror}") from e
    try:
        doc = json.loads(text)
    except json.JSONDecodeError as e:
        raise SyncError(f"{path} is not valid JSON (line {e.lineno}); fix it by hand") from e
    if not isinstance(doc, dict):
        raise SyncError(f"{path} must hold a JSON object ({what})")
    return doc


def servers_of(doc, path):
    servers = (doc or {}).get("mcpServers", {})
    if not isinstance(servers, dict) or not all(isinstance(v, dict) for v in servers.values()):
        raise SyncError(f"{path}: mcpServers must map names to objects")
    return servers


def atomic_write(path, text, mode):
    """Write text to path through a temporary file and a rename."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w") as f:
            os.fchmod(f.fileno(), mode)
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        pathlib.Path(tmp).unlink(missing_ok=True)
        raise


def json_text(doc):
    return json.dumps(doc, indent=2) + "\n"


def load_policy():
    doc = read_json(POLICY_FILE, "policy")
    if doc is None:
        raise SyncError(f"{POLICY_FILE} is missing")
    defaults, retired = doc.get("defaults", {}), doc.get("retired", [])
    superseded = doc.get("superseded", {})
    if not isinstance(defaults, dict) or not isinstance(retired, list) or not isinstance(superseded, dict):
        raise SyncError(f"{POLICY_FILE}: defaults and superseded must be objects and retired a list")
    patterns = {}
    for name, urls in superseded.items():
        if name not in defaults or not isinstance(urls, list):
            raise SyncError(f"{POLICY_FILE}: superseded.{name} must be a list and name a default")
        try:
            patterns[name] = [re.compile(url) for url in urls]
        except re.error as e:
            raise SyncError(f"{POLICY_FILE}: superseded.{name}: bad regex ({e})") from e
    return defaults, set(retired), patterns


def is_superseded(entry, patterns):
    """True for a url entry whose url fully matches one of patterns."""
    url = entry.get("url")
    return "command" not in entry and isinstance(url, str) and any(p.fullmatch(url) for p in patterns)


# ---------------------------------------------------------------- translators


def uncomputable(value):
    """True for a value only Pi computes: ${VAR} expansion or a !command."""
    return isinstance(value, str) and ("${" in value or value.startswith("!"))


def secret_weight(entry):
    """How many literal header and env values a source entry holds. The
    session store's redaction drops exactly these, so a copy with more of
    them is the one that kept its secrets."""
    return sum(1 for key in ("headers", "env") for value in (entry.get(key) or {}).values()
               if isinstance(value, str) and value and not uncomputable(value))


def source_to_claude(entry):
    """Return (Claude user-scope entry, None) or (None, why it is skipped)."""
    if entry.get("auth"):
        return None, "it uses Pi provider auth"
    if "command" in entry:
        env = dict(entry.get("env") or {})
        for key, value in env.items():
            if isinstance(value, str) and value.startswith("!"):
                return None, f"env {key} is a !command"
        return {"type": "stdio", "command": entry["command"], "args": list(entry.get("args") or []),
                "env": env}, None
    if "url" in entry:
        kind = entry.get("type") or "http"
        kind = "http" if kind == "streamable-http" else kind
        if kind not in ("http", "sse", "ws"):
            return None, f"type {kind} is unknown to Claude"
        out = {"type": kind, "url": entry["url"]}
        headers = dict(entry.get("headers") or {})
        for key, value in headers.items():
            if isinstance(value, str) and value.startswith("!"):
                return None, f"header {key} is a !command"
        if headers:
            out["headers"] = headers
        oauth = {k: v for k, v in (entry.get("oauth") or {}).items() if k in ("clientId", "callbackPort")}
        if oauth:
            out["oauth"] = oauth
        return out, None
    return None, "it has neither command nor url"


def normalize_claude(entry):
    if "command" in entry:
        return {"type": "stdio", "command": entry["command"], "args": list(entry.get("args") or []),
                "env": dict(entry.get("env") or {})}
    kind = entry.get("type") or "http"
    out = {"type": "http" if kind == "streamable-http" else kind, "url": entry.get("url"),
           "headers": dict(entry.get("headers") or {})}
    oauth = {k: v for k, v in (entry.get("oauth") or {}).items() if k in ("clientId", "callbackPort")}
    if oauth:
        out["oauth"] = oauth
    return out


def claude_to_source(entry):
    out = {}
    for key in ("type", "command", "args", "env", "url", "headers", "oauth"):
        if key in entry and entry[key] not in ([], {}, None):
            out[key] = copy.deepcopy(entry[key])
    return out


def source_to_codex(entry):
    """Return (Codex keys this sync owns, None) or (None, why it is skipped)."""
    if entry.get("auth"):
        return None, "it uses Pi provider auth"
    out = {}
    if "command" in entry:
        out["command"] = entry["command"]
        if entry.get("args"):
            out["args"] = list(entry["args"])
        env, env_vars = {}, []
        for key, value in (entry.get("env") or {}).items():
            if value == f"${{{key}}}":
                env_vars.append(key)
            elif uncomputable(value):
                return None, f"env {key} uses ${{...}} or a !command"
            else:
                env[key] = value
        if env:
            out["env"] = env
        if env_vars:
            out["env_vars"] = env_vars
        if entry.get("cwd"):
            out["cwd"] = entry["cwd"]
        return out, None
    if "url" in entry:
        kind = entry.get("type") or "http"
        if kind not in ("http", "streamable-http"):
            return None, f"Codex has no {kind} transport"
        out["url"] = entry["url"]
        literal, from_env = {}, {}
        for key, value in (entry.get("headers") or {}).items():
            bearer = BEARER_FROM_ENV.fullmatch(value) if isinstance(value, str) else None
            whole = WHOLE_ENV_REF.fullmatch(value) if isinstance(value, str) else None
            if bearer and key.lower() == "authorization":
                out["bearer_token_env_var"] = bearer.group(1)
            elif whole:
                from_env[key] = whole.group(1)
            elif uncomputable(value):
                return None, f"header {key} uses ${{...}} or a !command"
            else:
                literal[key] = value
        if literal:
            out["http_headers"] = literal
        if from_env:
            out["env_http_headers"] = from_env
        return out, None
    return None, "it has neither command nor url"


def normalize_codex(entry):
    return {k: entry[k] for k in CODEX_KEYS
            if k in entry and entry[k] not in ([], {}, None) and not (k == "enabled" and entry[k] is True)}


def codex_to_source(entry):
    out = {}
    if "command" in entry:
        out["command"] = entry["command"]
        if entry.get("args"):
            out["args"] = list(entry["args"])
        env = dict(entry.get("env") or {})
        for name in entry.get("env_vars") or []:
            if isinstance(name, str):
                env[name] = f"${{{name}}}"
        if env:
            out["env"] = env
        if entry.get("cwd"):
            out["cwd"] = entry["cwd"]
    if "url" in entry:
        out["url"] = entry["url"]
        headers = dict(entry.get("http_headers") or {})
        for header, name in (entry.get("env_http_headers") or {}).items():
            headers[header] = f"${{{name}}}"
        if entry.get("bearer_token_env_var"):
            headers["Authorization"] = f"Bearer ${{{entry['bearer_token_env_var']}}}"
        if headers:
            out["headers"] = headers
    if entry.get("enabled") is False:
        out["enabled"] = False
    return out


# ---------------------------------------------------------------- Codex TOML


def _scan_line(line, state):
    """Advance the multi-line string and bracket state over one TOML line."""
    i, n = 0, len(line)
    while i < n:
        if state["ml"]:
            quote = state["ml"]
            if quote == '"""' and line[i] == "\\":
                i += 2
                continue
            if line.startswith(quote, i):
                state["ml"] = None
                i += 3
                continue
            i += 1
            continue
        ch = line[i]
        if ch == "#":
            return
        if line.startswith('"""', i) or line.startswith("'''", i):
            state["ml"] = line[i:i + 3]
            i += 3
            continue
        if ch in "\"'":
            i += 1
            while i < n and line[i] != ch:
                i += 2 if ch == '"' and line[i] == "\\" else 1
            i += 1
            continue
        if ch in "[{":
            state["depth"] += 1
        elif ch in "]}":
            state["depth"] -= 1
        i += 1


def _header_path(line):
    try:
        obj = tomllib.loads(line)
    except tomllib.TOMLDecodeError as e:
        raise SyncError(f"cannot read the table header {line.strip()!r} of the Codex config") from e
    path = []
    while isinstance(obj, dict) and len(obj) == 1:
        key = next(iter(obj))
        path.append(key)
        obj = obj[key]
        if isinstance(obj, list):
            break
    return tuple(path)


def split_toml_blocks(text):
    """Split TOML text into blocks: [{"path": tuple|None, "lead": [...], "lines": [...]}].

    A block runs from its table header to the next one. The comment lines right
    above a header (no blank line between) are its "lead". Lines keep their
    line endings, so joining every block's lead and lines gives the text back.
    """
    blocks = [{"path": None, "lead": [], "lines": []}]
    state = {"ml": None, "depth": 0}
    for line in text.splitlines(keepends=True):
        if state["ml"] is None and state["depth"] == 0 and line.lstrip().startswith("["):
            prev = blocks[-1]["lines"]
            lead = []
            while prev and prev[-1].lstrip().startswith("#"):
                lead.insert(0, prev.pop())
            blocks.append({"path": _header_path(line), "lead": lead, "lines": [line]})
            continue
        blocks[-1]["lines"].append(line)
        _scan_line(line, state)
    return blocks


def render_codex_server(name, server):
    try:
        import tomlkit
    except ImportError:
        raise SyncError("python3-tomlkit is not installed; Codex servers cannot be written") from None
    table = tomlkit.table()
    owned = [k for k in CODEX_KEYS if k in server]
    rest = [k for k in server if k not in CODEX_KEYS]
    tables = [k for k in rest if isinstance(server[k], dict)]
    for key in owned + [k for k in rest if k not in tables]:
        value = server[key]
        if key in CODEX_INLINE_TABLES:
            inline = tomlkit.inline_table()
            inline.update(value)
            value = inline
        table.add(key, value)
    for key in tables:
        table.add(key, server[key])
    outer = tomlkit.table(is_super_table=True)
    outer.add(name, table)
    doc = tomlkit.document()
    doc.add("mcp_servers", outer)
    return tomlkit.dumps(doc)


def _blank(line):
    return not line.strip()


def edit_codex_text(text, changes):
    """Apply changes {name: full server dict, or None to delete} to Codex TOML text.

    Only [mcp_servers.NAME...] blocks of changed names are touched. A changed
    server is re-rendered where its first block was; a new one goes after the
    last mcp_servers block, or at the end. The result is re-parsed and must
    differ from the input only in the changed servers.
    """
    old = tomllib.loads(text) if text else {}
    old_servers = old.get("mcp_servers", {})
    blocks = split_toml_blocks(text)
    server_blocks = {}
    for index, block in enumerate(blocks):
        path = block["path"]
        if path and len(path) >= 2 and path[0] == "mcp_servers":
            server_blocks.setdefault(path[1], []).append(index)
    for name in changes:
        if name in old_servers and name not in server_blocks:
            raise SyncError(f"Codex server {name} is not written as a [mcp_servers.{name}] table; "
                            "edit it by hand")
    new_names = [n for n, s in changes.items() if s is not None and n not in server_blocks]
    all_server_indexes = [i for indexes in server_blocks.values() for i in indexes]
    insert_after = max(all_server_indexes) if all_server_indexes else len(blocks) - 1

    out = []

    def emit_rendered(rendered, trailing, separate):
        if separate and out and not _blank(out[-1]):
            if not out[-1].endswith("\n"):
                out[-1] += "\n"
            out.append("\n")
        out.extend(rendered.splitlines(keepends=True))
        out.extend(trailing)

    for index, block in enumerate(blocks):
        path = block["path"]
        name = path[1] if path and len(path) >= 2 and path[0] == "mcp_servers" else None
        if name in changes:
            indexes = server_blocks[name]
            if index == indexes[0] and changes[name] is not None:
                last = blocks[indexes[-1]]["lines"]
                trailing = []
                for line in reversed(last):
                    if not _blank(line):
                        break
                    trailing.insert(0, line)
                out.extend(block["lead"])
                emit_rendered(render_codex_server(name, changes[name]), trailing, separate=False)
        else:
            out.extend(block["lead"])
            out.extend(block["lines"])
        if index == insert_after:
            for position, new_name in enumerate(new_names):
                more_follows = index < len(blocks) - 1 or position < len(new_names) - 1
                emit_rendered(render_codex_server(new_name, changes[new_name]),
                              ["\n"] if more_follows else [], separate=True)
    new_text = "".join(out)

    try:
        new = tomllib.loads(new_text)
    except tomllib.TOMLDecodeError as e:
        raise SyncError(f"the edited Codex config does not parse ({e}); nothing written") from e
    expected = dict(old_servers)
    for name, server in changes.items():
        if server is None:
            expected.pop(name, None)
        else:
            expected[name] = server
    rest_old = {k: v for k, v in old.items() if k != "mcp_servers"}
    rest_new = {k: v for k, v in new.items() if k != "mcp_servers"}
    if rest_old != rest_new or new.get("mcp_servers", {}) != expected:
        raise SyncError("the edited Codex config differs from the intended change; nothing written")
    return new_text


# ---------------------------------------------------------------- the sync


def reconcile(label, current, servers, tied_before, retired, translate, normalize, warnings):
    """Plan one harness. Returns ([(op, name, entry)], names tied to the source)."""
    ops, tied = [], set()
    for name, entry in servers.items():
        if entry.get("enabled") is False:
            continue
        desired, problem = translate(entry)
        if problem:
            warnings.append(f"{label}: skipped {name}: {problem}")
            if name in current:
                tied.add(name)
            continue
        tied.add(name)
        if name not in current:
            ops.append(("add", name, desired))
        elif normalize(current[name]) != normalize(desired):
            ops.append(("update", name, desired))
    for name in current:
        if name in tied:
            continue
        if name in retired:
            ops.append(("remove retired", name, None))
        elif name in tied_before or name in servers:
            ops.append(("remove", name, None))
    return ops, tied


class Paths:
    def __init__(self, home, codex_config):
        self.home = home
        self.agents = home / ".agents"
        self.source = self.agents / "mcp.json"
        self.lock = self.agents / ".mcp.lock"
        self.state = self.agents / ".mcp-synced.json"
        self.pi = home / ".pi" / "agent" / "mcp.json"
        self.claude = home / ".claude.json"
        self.codex = pathlib.Path(codex_config) if codex_config else home / ".codex" / "config.toml"


def read_codex(path):
    try:
        text = path.read_text()
    except FileNotFoundError:
        return "", {}
    except OSError as e:
        raise SyncError(f"cannot read {path}: {e.strerror}") from e
    try:
        servers = tomllib.loads(text).get("mcp_servers", {})
    except tomllib.TOMLDecodeError as e:
        raise SyncError(f"{path} is not valid TOML ({e}); fix it by hand") from e
    return text, servers


def read_pi(paths):
    """Return (pi file doc or None, True when it is already the link to the source)."""
    if paths.pi.is_symlink() and paths.pi.resolve() == paths.source.resolve():
        return None, True
    if not paths.pi.exists():
        return None, False
    return read_json(paths.pi, "Pi MCP config") or {}, False


def lock(paths):
    paths.agents.mkdir(parents=True, exist_ok=True)
    handle = open(paths.lock, "a")
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    while True:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return handle
        except BlockingIOError:
            if time.monotonic() > deadline:
                handle.close()
                raise SyncError(f"another sync has held {paths.lock} for {LOCK_WAIT_SECONDS}s") from None
            time.sleep(0.2)


def sync(paths, dry_run, claude_bin):
    say = (lambda line: print(f"[dry-run] {line}")) if dry_run else print
    defaults, retired, superseded = load_policy()

    source_doc = read_json(paths.source, "MCP source")
    servers_of(source_doc, paths.source)
    pi_doc, pi_linked = read_pi(paths)
    pi_servers = servers_of(pi_doc, paths.pi)
    claude_doc = read_json(paths.claude, "Claude config")
    claude_current = servers_of(claude_doc, paths.claude)
    codex_text, codex_current = read_codex(paths.codex)
    state = read_json(paths.state, "sync state") or {}

    # Without the source, the names in the state say nothing: import everything.
    trust_state = source_doc is not None and bool(state)
    tied_claude = set(state.get("claude", [])) if trust_state else set()
    tied_codex = set(state.get("codex", [])) if trust_state else set()
    seeded = set(state.get("seededDefaults", []))

    new_doc = copy.deepcopy(source_doc) if source_doc is not None else {}
    for key, value in (pi_doc or {}).items():
        if key != "mcpServers":
            new_doc.setdefault(key, value)
    servers = new_doc.setdefault("mcpServers", {})
    for name in sorted(retired & set(servers)):
        del servers[name]
        say(f"source: removed retired {name}")
    imports = [("pi", pi_servers, set(), copy.deepcopy),
               ("claude", claude_current, tied_claude, claude_to_source),
               ("codex", codex_current, tied_codex, codex_to_source)]
    candidates = {}
    for label, current, tied, to_source in imports:
        for name, entry in current.items():
            if name in retired or name in tied or name in servers:
                continue
            candidates.setdefault(name, []).append((label, to_source(entry)))
    for name, found in candidates.items():
        # max keeps the first of equals, so pi, then claude, then codex.
        label, entry = max(found, key=lambda c: secret_weight(c[1])) if not trust_state else found[0]
        servers[name] = entry
        say(f"source: imported {name} from {label}")
    for name, patterns in superseded.items():
        if name in servers and is_superseded(servers[name], patterns):
            servers[name] = copy.deepcopy(defaults[name])
            say(f"source: replaced superseded {name} with the default")
    for name, entry in defaults.items():
        if name in seeded:
            continue
        if name not in servers:
            servers[name] = copy.deepcopy(entry)
            say(f"source: added default {name}")
        seeded.add(name)

    warnings = []
    claude_ops, claude_tied = reconcile("claude", claude_current, servers, tied_claude, retired,
                                        source_to_claude, normalize_claude, warnings)
    if paths.codex.parent.is_dir():
        codex_ops, codex_tied = reconcile("codex", codex_current, servers, tied_codex, retired,
                                          source_to_codex, normalize_codex, warnings)
    else:  # a user who never ran Codex gets no ~/.codex made for them
        codex_ops, codex_tied = [], tied_codex
    for message in warnings:
        warn(message)

    codex_changes = {}
    for op, name, desired in codex_ops:
        if desired is None:
            codex_changes[name] = None
        else:
            kept = {k: v for k, v in codex_current.get(name, {}).items() if k not in CODEX_KEYS}
            codex_changes[name] = {**desired, **kept}
    new_codex_text = edit_codex_text(codex_text, codex_changes) if codex_changes else codex_text

    # Writes: source first, so an import is never lost to a later failure.
    errors = []
    source_changed = source_doc != new_doc
    if source_changed and not dry_run:
        atomic_write(paths.source, json_text(new_doc), 0o600)
    elif paths.source.exists() and (paths.source.stat().st_mode & 0o777) != 0o600:
        say("source: set mode 600")
        if not dry_run:
            paths.source.chmod(0o600)

    if not pi_linked:
        if pi_doc is not None and paths.pi.exists():
            backup = paths.pi.with_name("mcp.json.pre-agents-sync")
            say(f"pi: kept the old {paths.pi.name} as {backup.name}")
            if not dry_run:
                shutil.copy2(paths.pi, backup)
        say("pi: linked ~/.pi/agent/mcp.json to ~/.agents/mcp.json")
        if not dry_run:
            paths.pi.parent.mkdir(parents=True, exist_ok=True)
            tmp = paths.pi.with_name(".mcp.json.link")
            tmp.unlink(missing_ok=True)
            tmp.symlink_to(paths.source)
            os.replace(tmp, paths.pi)

    for op, name, _ in codex_ops:
        say(f"codex: {OP_VERBS[op]} {name}")
    if codex_changes and not dry_run:
        mode = paths.codex.stat().st_mode & 0o777 if paths.codex.exists() else 0o600
        try:
            atomic_write(paths.codex.resolve(), new_codex_text, mode)
        except OSError as e:
            errors.append(f"codex: cannot write {paths.codex}: {e.strerror}")
            codex_tied = tied_codex

    claude_tied = set(claude_tied)
    claude_cli = shutil.which(claude_bin) if claude_ops and not dry_run else None
    if claude_ops and not dry_run and not claude_cli:
        errors.append(f"claude: the claude CLI ({claude_bin}) is not installed; "
                      f"{len(claude_ops)} change(s) to ~/.claude.json wait for the next run")
    for op, name, desired in claude_ops:
        if dry_run:
            say(f"claude: {OP_VERBS[op]} {name}")
            continue
        failed = None
        if not claude_cli:
            failed, why = ("add" if desired is not None else "remove"), ""
        elif op != "add":
            ok, why = run_claude(claude_cli, paths.home, ["mcp", "remove", "--scope", "user", name])
            failed = None if ok else "remove"
        if not failed and desired is not None:
            ok, why = run_claude(claude_cli, paths.home, ["mcp", "add-json", "--scope", "user", name, "-"],
                                 json.dumps(desired))
            failed = None if ok else "add"
        if not failed:
            say(f"claude: {OP_VERBS[op]} {name}")
            continue
        if claude_cli:
            why = scrub(why, desired)
            errors.append(f"claude: could not {failed} {name}" + (f": {why}" if why else ""))
        if failed == "add":
            claude_tied.discard(name)
        elif desired is None:
            claude_tied.add(name)

    new_state = {"version": STATE_VERSION, "claude": sorted(claude_tied), "codex": sorted(codex_tied),
                 "seededDefaults": sorted(seeded)}
    if not dry_run and new_state != state:
        atomic_write(paths.state, json_text(new_state), 0o600)
    for message in errors:
        print(f"mcp-sync: error: {message}", file=sys.stderr)
    return 1 if errors else 0


def scrub(text, entry):
    """text with every value of entry blanked: claude may echo the entry it
    refused, and an entry holds tokens in its env, headers, args or url."""
    secrets = set()

    def collect(value):
        if isinstance(value, dict):
            for key, item in value.items():
                if key != "type":
                    collect(item)
        elif isinstance(value, list):
            for item in value:
                collect(item)
        elif isinstance(value, str):
            secrets.add(value)
            secrets.update(part for part in value.split() if len(part) >= 8)

    collect(entry)
    for secret in sorted(secrets, key=len, reverse=True):
        if len(secret) >= 4:
            text = text.replace(secret, "***")
    return text


def run_claude(claude_bin, home, argv, stdin=""):
    """Run the claude CLI as this user. Arguments carry names only, never values.

    Returns (ok, the first line claude printed on stderr, or why it did not run).
    """
    env = dict(os.environ, HOME=str(home))
    try:
        result = subprocess.run([claude_bin, *argv], input=stdin, env=env, capture_output=True, text=True,
                                timeout=CLAUDE_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        return False, f"timed out after {CLAUDE_TIMEOUT_SECONDS}s"
    except OSError as e:
        return False, e.strerror or str(e)
    lines = [line for line in result.stderr.splitlines() if line.strip()]
    return result.returncode == 0, (lines[0].strip()[:200] if lines else "")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--home", default=os.environ.get("HOME"), help="the user's home (default: $HOME)")
    parser.add_argument("--dry-run", action="store_true", help="print the changes, write nothing")
    parser.add_argument("--claude-bin", default="claude", help="the claude CLI (default: claude on PATH)")
    parser.add_argument("--codex-config", help="Codex config (default: HOME/.codex/config.toml)")
    args = parser.parse_args(argv)
    if not args.home:
        parser.error("--home is required when HOME is unset")
    paths = Paths(pathlib.Path(args.home), args.codex_config)
    try:
        if args.dry_run:
            return sync(paths, True, args.claude_bin)
        with lock(paths):
            return sync(paths, False, args.claude_bin)
    except SyncError as e:
        print(f"mcp-sync: error: {e}", file=sys.stderr)
        return 1
    except OSError as e:
        print(f"mcp-sync: error: {e.filename}: {e.strerror}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
