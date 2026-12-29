#!/usr/bin/env python3
"""Move a repo's GitHub push triggers to ci-route's rules.

For each .github/workflows/*.yml with an `on.push` trigger:
- the push trigger goes; workflow_dispatch gains the input `runner`;
- each `runs-on: ubuntu-*` job reads `${{ inputs.runner || 'ubuntu-*' }}`;
- the push's branches, tags, paths and paths-ignore, with their comments,
  become the workflow's rule in .ci-route.yml (format in rules.py), which
  ci-route reads at each pushed commit. When the only rule is build.yml on
  the default branch, ci-route's default, no file is written.

The repo builds once it is listed in stacks/ci-route/repos.txt
(docs/runbooks/ci-route.md, "Add a repo"). infra and cloud-builder keep
their push triggers and are never migrated.

Usage: migrate.py <repo dir> [--check] [--default-branch master]
"""

import argparse
import dataclasses
import json
import pathlib
import re
import sys

import yaml

RULES_FILE = ".ci-route.yml"
RUNNER_INPUT = [
    "      runner:",
    "        description: Runner label. ci-route sets it (infra ci/route).",
    "        type: string",
    "        default: ubuntu-latest",
]
EVENT_DEPENDENT = re.compile(r"github\.event\.(before|head_commit|commits|compare)")


@dataclasses.dataclass
class Trigger:
    branches: list
    tags: list
    paths: list
    paths_ignore: list
    comments: list


def _indent(line):
    return len(line) - len(line.lstrip(" "))


def _block_end(lines, start, indent):
    """Index after the block that starts at lines[start] with this indent."""
    i = start + 1
    while i < len(lines) and (not lines[i].strip() or _indent(lines[i]) > indent):
        i += 1
    return i


def migrate_workflow(text):
    """Return (new text, Trigger), or (text, None) when there is no push trigger."""
    doc = yaml.safe_load(text)
    if not isinstance(doc, dict):
        return text, None
    on = doc.get(True, doc.get("on"))
    if not isinstance(on, dict) or "push" not in on:
        if on == "push" or (isinstance(on, list) and "push" in on):
            raise ValueError("write `on:` as a block before migrating")
        return text, None
    push = on["push"] or {}
    for key in ("branches-ignore", "tags-ignore"):
        if key in push:
            raise ValueError(f"push.{key} has no ci-route form; move it by hand")

    lines = text.split("\n")
    on_at = next(i for i, l in enumerate(lines) if re.match(r"^on:\s*(#.*)?$", l))
    on_end = _block_end(lines, on_at, 0)
    push_at = next(i for i in range(on_at + 1, on_end) if re.match(r"^  push:", lines[i]))
    push_end = _block_end(lines, push_at, 2)
    while push_end > push_at + 1 and not lines[push_end - 1].strip():
        push_end -= 1
    comments = [l.strip() for l in lines[push_at + 1 : push_end] if l.strip().startswith("#")]
    trigger = Trigger(
        branches=list(push.get("branches", [])),
        tags=list(push.get("tags", [])),
        paths=list(push.get("paths", [])),
        paths_ignore=list(push.get("paths-ignore", [])),
        comments=comments,
    )
    del lines[push_at:push_end]
    on_end -= push_end - push_at

    wd = next((i for i in range(on_at + 1, on_end) if re.match(r"^  workflow_dispatch:", lines[i])), None)
    if wd is None:
        lines[on_at + 1 : on_at + 1] = ["  workflow_dispatch:", "    inputs:", *RUNNER_INPUT]
    else:
        wd_end = _block_end(lines, wd, 2)
        inputs = next((i for i in range(wd + 1, wd_end) if re.match(r"^    inputs:", lines[i])), None)
        if inputs is None:
            lines[wd] = "  workflow_dispatch:"
            lines[wd + 1 : wd + 1] = ["    inputs:", *RUNNER_INPUT]
        else:
            lines[inputs + 1 : inputs + 1] = RUNNER_INPUT

    new = "\n".join(lines)
    # A push now arrives as a workflow_dispatch from ci-route.
    new = re.sub(r"github\.event_name\s*==\s*'push'", "github.event_name == 'workflow_dispatch'", new)
    new = re.sub(
        r"^(\s+runs-on:\s*)(ubuntu-[\w.-]+)\s*$",
        lambda m: f"{m.group(1)}${{{{ inputs.runner || '{m.group(2)}' }}}}",
        new,
        flags=re.M,
    )
    return new, trigger


def _rule(trigger):
    """The rule lines of one workflow's push trigger, for .ci-route.yml."""
    branches, tags = trigger.branches, trigger.tags
    if not branches and not tags:
        # A bare `push:` ran on every branch and every tag.
        branches, tags = ["**"], ["**"]
    # Branches are always written: `[]` is a tag-only workflow, and the
    # default (the repo's default branch) need not be the branch GitHub had.
    lines = [f"branches: {json.dumps(branches)}"]
    for key, value in (("tags", tags), ("paths", trigger.paths), ("paths-ignore", trigger.paths_ignore)):
        if value:
            lines.append(f"{key}: {json.dumps(value)}")
    return lines


def rules_file(triggers, default_branch="master"):
    """The .ci-route.yml text for {workflow file name: Trigger}, or None when
    ci-route's default (build.yml on each push to the default branch) is the
    whole of it."""
    only = triggers.get("build.yml")
    if (len(triggers) == 1 and only and only.branches == [default_branch]
            and not (only.tags or only.paths or only.paths_ignore)):
        return None
    out = [
        "# Which GitHub workflows a push to this repo starts. ci-route reads this",
        '# file at the pushed commit (infra docs/architecture/ci-cd.md, "ci-route";',
        "# format in infra ci/route/rules.py). Generated by infra ci/route/migrate.py",
        "# from the workflows' push triggers. A new workflow gets a rule here, not",
        "# an on.push.",
        "workflows:",
    ]
    for name, trigger in sorted(triggers.items()):
        out += [f"  {c}" for c in trigger.comments]
        out.append(f"  {name}:")
        out += [f"    {line}" for line in _rule(trigger)]
    return "\n".join(out) + "\n"


def migrate_repo(root, check=False, default_branch="master"):
    """Returns ({workflow: Trigger}, warnings, whether .ci-route.yml is written)."""
    root = pathlib.Path(root)
    if root.name in ("infra", "cloud-builder"):
        raise SystemExit(f"{root.name} keeps its GitHub push triggers")
    triggers, new_texts, warnings = {}, {}, []
    for wf in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        text = wf.read_text()
        new, trigger = migrate_workflow(text)
        if trigger is None:
            continue
        if EVENT_DEPENDENT.search(text):
            warnings.append(f"{wf.name}: reads github.event.* of a push; check it under workflow_dispatch")
        for p in trigger.paths + trigger.paths_ignore:
            if p.startswith("!"):
                warnings.append(f"{wf.name}: {p} excludes on GitHub but is a literal name to ci-route; rewrite the rule by hand")
        triggers[wf.name] = trigger
        new_texts[wf] = new
    rules = rules_file(triggers, default_branch) if triggers else None
    target = root / RULES_FILE
    if rules and target.exists():
        raise SystemExit(f"{target} exists already; add the rules to it by hand")
    if not check:
        for wf, new in new_texts.items():
            wf.write_text(new)
        if rules:
            target.write_text(rules)
    return triggers, warnings, rules is not None


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("repo")
    p.add_argument("--check", action="store_true", help="report only; change no file")
    p.add_argument("--default-branch", default="master", help="the repo's default branch (default: master)")
    a = p.parse_args(argv)
    triggers, warnings, wrote = migrate_repo(a.repo, a.check, a.default_branch)
    for name in sorted(triggers):
        print(f"migrate: {name}")
    for w in warnings:
        print(f"migrate: WARNING {w}")
    if not triggers:
        print("migrate: no workflow has a push trigger; nothing to move")
    elif wrote:
        print(f"migrate: rules in {RULES_FILE}")
    else:
        print(f"migrate: build.yml on {a.default_branch} is ci-route's default; no {RULES_FILE}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
