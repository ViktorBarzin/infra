"""Which GitHub workflows a Forgejo push starts (docs/architecture/ci-cd.md, "ci-route").

Building is opt-in: only repos on the opt-in list (stacks/ci-route/repos.txt)
build at all. A listed repo builds build.yml on each push to its default
branch. A repo that needs anything else keeps `.ci-route.yml` at its root,
read at the pushed commit:

    workflows:
      android.yml:
        branches: [master]          # branch globs; default: the default branch
        tags: [v*]                  # tag globs; default: none
        paths: [android/**]         # start when any changed file matches
        paths-ignore: [docs/**]     # skip when every changed file matches
        hosted-only: true           # GitHub's runners only, never the homelab's

The file lists every workflow the repo builds. Globs follow Woodpecker's
(doublestar) rules, which the relay pipelines used: `*` stays inside one
folder, `**` crosses folders, `{a,b}` and `[0-9]` work, and a leading `!` is
a literal character. A push whose changed files are unknown (a new branch, or
more than 15 commits) builds.
"""

import dataclasses
import hashlib
import hmac
import re

import yaml

ZERO_SHA = "0" * 40
# GitHub's and Woodpecker's markers for "do not build this commit".
SKIP_MARKERS = ("[skip ci]", "[ci skip]", "[no ci]", "[skip actions]", "[actions skip]")
# Forgejo's push payload carries at most this many commits (PAYLOAD_COMMIT_LIMIT).
PAYLOAD_COMMIT_LIMIT = 15
WORKFLOW_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\.ya?ml$")
RULE_KEYS = {"branches", "tags", "paths", "paths-ignore", "hosted-only"}


class RulesError(ValueError):
    """A repo's .ci-route.yml cannot be read as rules."""


@dataclasses.dataclass(frozen=True)
class Rule:
    workflow: str
    branches: tuple | None = None  # None: the repo's default branch
    tags: tuple = ()
    paths: tuple = ()
    paths_ignore: tuple = ()
    hosted_only: bool = False


@dataclasses.dataclass(frozen=True)
class Push:
    repo: str  # Forgejo owner/name, lower case
    kind: str  # "branch" or "tag"
    name: str  # branch or tag name
    before: str
    after: str
    total_commits: int
    default_branch: str


@dataclasses.dataclass(frozen=True)
class Ignored:
    reason: str


@dataclasses.dataclass(frozen=True)
class Decision:
    workflow: str
    start: bool
    reason: str  # why it starts or not: "branch", "tag", "paths", ...
    hosted_only: bool = False


def signature_ok(secret, body, signature):
    """True when `signature` is the hex HMAC-SHA256 of `body` under `secret`."""
    if not secret or not signature:
        return False
    want = hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(want, signature.strip().lower())


def skip_ci(message):
    low = (message or "").lower()
    return any(m in low for m in SKIP_MARKERS)


def parse_push(payload):
    """A Forgejo push payload as a Push, or Ignored with the reason."""
    ref = payload.get("ref") or ""
    after = payload.get("after") or ""
    if after == ZERO_SHA or not after:
        return Ignored("deleted")
    if ref.startswith("refs/heads/"):
        kind, name = "branch", ref[len("refs/heads/"):]
    elif ref.startswith("refs/tags/"):
        kind, name = "tag", ref[len("refs/tags/"):]
    else:
        return Ignored("not-a-branch-or-tag")
    head = payload.get("head_commit") or {}
    if not head:
        head = next((c for c in payload.get("commits") or [] if c.get("id") == after), {})
    if skip_ci(head.get("message")):
        return Ignored("skip-ci")
    repo = payload.get("repository") or {}
    commits = payload.get("commits") or []
    return Push(
        repo=(repo.get("full_name") or "").lower(),
        kind=kind,
        name=name,
        before=payload.get("before") or ZERO_SHA,
        after=after,
        total_commits=int(payload.get("total_commits") or len(commits)),
        default_branch=repo.get("default_branch") or "master",
    )


def files_knowable(push):
    """Whether compare(before...after) gives every file the push changed."""
    return push.before != ZERO_SHA and push.total_commits <= PAYLOAD_COMMIT_LIMIT


def _glob_regex(pattern):
    out, i = [], 0
    segments = pattern.split("/")
    for n, seg in enumerate(segments):
        last = n == len(segments) - 1
        if seg == "**":
            out.append(".*" if last else "(?:[^/]*/)*")
            continue
        i, buf = 0, []
        while i < len(seg):
            c = seg[i]
            if c == "*":
                while i < len(seg) and seg[i] == "*":
                    i += 1
                buf.append("[^/]*")
                continue
            if c == "?":
                buf.append("[^/]")
            elif c == "[":
                j = seg.find("]", i + 1)
                if j == -1:
                    buf.append(re.escape(c))
                else:
                    body = seg[i + 1:j]
                    if body.startswith(("!", "^")):
                        body = "^" + body[1:]
                    buf.append(f"[{body}]")
                    i = j
            elif c == "{":
                j = seg.find("}", i + 1)
                if j == -1:
                    buf.append(re.escape(c))
                else:
                    alts = seg[i + 1:j].split(",")
                    buf.append("(?:" + "|".join(_glob_regex(a)[1:-1] for a in alts) + ")")
                    i = j
            else:
                buf.append(re.escape(c))
            i += 1
        out.append("".join(buf) + ("" if last else "/"))
    return "^" + "".join(out) + "$"


_glob_cache = {}


def _expand_braces(pattern):
    """{a/b,c}d -> [a/bd, cd]: doublestar lets an alternative hold a slash."""
    start = pattern.find("{")
    if start == -1:
        return [pattern]
    depth = 0
    for end in range(start, len(pattern)):
        if pattern[end] == "{":
            depth += 1
        elif pattern[end] == "}":
            depth -= 1
            if depth == 0:
                break
    else:
        return [pattern]
    parts, depth, cur = [], 0, ""
    for c in pattern[start + 1:end]:
        if c == "," and depth == 0:
            parts.append(cur)
            cur = ""
            continue
        depth += c == "{"
        depth -= c == "}"
        cur += c
    parts.append(cur)
    head, tail = pattern[:start], pattern[end + 1:]
    return [x for part in parts for x in _expand_braces(head + part + tail)]


def glob_match(pattern, path):
    rx = _glob_cache.get(pattern)
    if rx is None:
        rx = _glob_cache[pattern] = re.compile("|".join(f"(?:{_glob_regex(p)})" for p in _expand_braces(pattern)))
    return bool(rx.match(path))


def paths_match(rule, files):
    """Woodpecker's path rule: no files or unknown files pass; an ignore list
    skips only when every file matches it; an include list needs one match."""
    if not files:
        return True
    if rule.paths_ignore and all(any(glob_match(p, f) for p in rule.paths_ignore) for f in files):
        return False
    if rule.paths and not any(glob_match(p, f) for p in rule.paths for f in files):
        return False
    return True


def _strings(value, key, workflow):
    if value is None:
        return ()
    if isinstance(value, str):
        value = [value]
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        raise RulesError(f"{workflow}: {key} must be a list of strings")
    return tuple(value)


def parse_rules(text):
    """The rules of a repo's .ci-route.yml; None (no file) gives the default."""
    if text is None:
        return [Rule("build.yml")]
    try:
        doc = yaml.safe_load(text) or {}
    except yaml.YAMLError as e:
        raise RulesError(f"not YAML: {e}") from e
    if not isinstance(doc, dict) or set(doc) != {"workflows"} or not isinstance(doc["workflows"], dict):
        raise RulesError("the file must hold one key, workflows, mapping workflow files to rules")
    out = []
    for workflow, spec in doc["workflows"].items():
        if not isinstance(workflow, str) or not WORKFLOW_NAME.match(workflow):
            raise RulesError(f"{workflow!r} is not a workflow file name")
        spec = spec or {}
        if not isinstance(spec, dict):
            raise RulesError(f"{workflow}: rules must be a mapping")
        unknown = set(spec) - RULE_KEYS
        if unknown:
            raise RulesError(f"{workflow}: unknown keys {sorted(unknown)} (known: {sorted(RULE_KEYS)})")
        hosted_only = spec.get("hosted-only", False)
        if not isinstance(hosted_only, bool):
            raise RulesError(f"{workflow}: hosted-only must be true or false")
        out.append(Rule(
            workflow=workflow,
            branches=None if "branches" not in spec else _strings(spec["branches"], "branches", workflow),
            tags=_strings(spec.get("tags"), "tags", workflow),
            paths=_strings(spec.get("paths"), "paths", workflow),
            paths_ignore=_strings(spec.get("paths-ignore"), "paths-ignore", workflow),
            hosted_only=hosted_only,
        ))
    return out


def ref_matches(rule, kind, name, default_branch):
    if kind == "tag":
        return any(glob_match(t, name) for t in rule.tags)
    branches = (default_branch,) if rule.branches is None else rule.branches
    return any(glob_match(b, name) for b in branches)


def decide(push, rule_list, default_branch, files):
    """One Decision per rule. `files` is None when the changed files are unknown."""
    out = []
    for r in rule_list:
        if not ref_matches(r, push.kind, push.name, default_branch):
            out.append(Decision(r.workflow, False, push.kind, r.hosted_only))
        elif not paths_match(r, files):
            out.append(Decision(r.workflow, False, "paths", r.hosted_only))
        else:
            out.append(Decision(r.workflow, True, "unknown-files" if files is None else "match", r.hosted_only))
    return out


def parse_opt_in(text):
    """The opt-in list: one Forgejo owner/name per line, `#` comments."""
    out = set()
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            out.add(line.lower())
    return out


_GITHUB_REMOTE = re.compile(r"^https://github\.com/([^/]+)/([^/]+?)(?:\.git)?/?$")


def github_repo(mirrors):
    """owner/name of the one GitHub push mirror, or None."""
    found = []
    for m in mirrors or []:
        hit = _GITHUB_REMOTE.match(m.get("remote_address") or "")
        if hit:
            found.append(f"{hit.group(1)}/{hit.group(2)}")
    return found[0] if len(found) == 1 else None
