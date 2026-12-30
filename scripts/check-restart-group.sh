#!/usr/bin/env bash
# ADR-0066: every pod template names its PriorityClass in Terraform, taken from
# the one entry of local.restart_groups its namespace picked (root
# terragrunt.hcl generates the map into each stack's tiers.tf). A pod created
# while Kyverno is down, as at every cold start, then still gets its class.
#
# Run from the repo root; prints file:line for each problem and exits 1:
#   (a) a "restart-group" label written as a string literal;
#   (b) priority_class_name / priorityClassName set to a string literal other
#       than a system-* class;
#   (c) a Deployment, StatefulSet, DaemonSet or CronJob resource with no
#       priority_class_name, unless its namespace is kube-system or its
#       resource line carries '# restart-group-lint: ignore <reason>'.
# Jobs (kubernetes_job, _v1) are left to Kyverno: their template is immutable.
#
#   bash scripts/check-restart-group.sh        test: scripts/check-restart-group.test.sh
set -euo pipefail
exec python3 -I - "$@" <<'PY'
import os
import re
import subprocess
import sys

WORKLOADS = {
    "kubernetes_deployment", "kubernetes_deployment_v1",
    "kubernetes_stateful_set", "kubernetes_stateful_set_v1",
    "kubernetes_daemonset", "kubernetes_daemon_set_v1",
    "kubernetes_cron_job_v1",
}
IGNORE = re.compile(r"#\s*restart-group-lint:\s*ignore\s+\S")
FIX_CLASS = "take the class from local.restart_groups.<entry>.class (only system-* classes may be literals)"


def files():
    """Tracked and new .tf files under stacks/ and modules/; generated tiers.tf excluded."""
    if os.path.exists(".git"):
        out = subprocess.run(
            ["git", "ls-files", "-co", "--exclude-standard", "--", "stacks/*.tf", "modules/*.tf"],
            check=True, capture_output=True, text=True).stdout.split("\n")
    else:
        out = []
        for top in ("stacks", "modules"):
            for d, dirs, fs in os.walk(top):
                dirs[:] = sorted(x for x in dirs if not x.startswith("."))
                out += [os.path.join(d, f) for f in fs if f.endswith(".tf")]
    return sorted(f for f in out if f.endswith(".tf") and os.path.basename(f) != "tiers.tf" and os.path.isfile(f))


def scan(src):
    """Return (code, nostr): src with comments and heredoc bodies blanked, and
    the same with string contents blanked too. Newlines and offsets are kept,
    so line numbers and brace positions match src."""
    code, nostr = list(src), list(src)
    n, i = len(src), 0
    stack = ["code"]  # code | str | interp:<depth>

    def blank(a, b, both=True):
        for k in range(a, b):
            if src[k] != "\n":
                nostr[k] = " "
                if both:
                    code[k] = " "

    while i < n:
        mode, c = stack[-1], src[i]
        if mode == "str":
            if c == "\\":
                blank(i, min(i + 2, n), both=False)
                i += 2
            elif c == '"':
                stack.pop()
                i += 1
            elif src.startswith("${", i) or src.startswith("%{", i):
                blank(i, i + 2, both=False)
                stack.append("interp:1")
                i += 2
            else:
                blank(i, i + 1, both=False)
                i += 1
            continue
        in_interp = mode.startswith("interp")
        if c == "#" or src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        elif c == '"':
            stack.append("str")
            i += 1
        elif m := re.compile(r"<<-?\s*([A-Za-z_][A-Za-z0-9_]*)[ \t]*\n").match(src, i):
            end = re.compile(r"^[ \t]*" + re.escape(m.group(1)) + r"[ \t]*$", re.M).search(src, m.end())
            j = n if end is None else end.start()
            blank(m.end(), j)
            i = j if end is None else end.end()
        elif in_interp and c in "{}":
            depth = int(mode.split(":")[1]) + (1 if c == "{" else -1)
            stack[-1] = "interp:%d" % depth
            if depth == 0:
                stack.pop()
            blank(i, i + 1, both=False)
            i += 1
        else:
            if in_interp:
                blank(i, i + 1, both=False)
            i += 1
    return "".join(code), "".join(nostr)


def line_of(text, pos):
    return text.count("\n", 0, pos) + 1


def check(path):
    src = open(path, encoding="utf-8").read()
    code, nostr = scan(src)
    lines = src.split("\n")
    out = []
    # (a) label literal
    for m in re.finditer(r'"restart-group"\s*=\s*\[?\s*"', code):
        out.append((line_of(code, m.start()), '"restart-group" label is a literal; merge local.restart_groups.<entry>.ns_labels instead'))
    # (b) class literal
    for m in re.finditer(r'\b(priority_class_name|priorityClassName)\s*[=:]\s*"([^"\n]*)"', code):
        val = m.group(2)
        if val.startswith("system-") or "${" in val:
            continue
        out.append((line_of(code, m.start()), '%s is the literal "%s"; %s' % (m.group(1), val, FIX_CLASS)))
    # (c) workload without a class
    ks_locals = set(re.findall(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"kube-system"\s*$', code, re.M))
    for m in re.finditer(r'^resource\s+"([a-z0-9_]+)"\s+"([^"]+)"\s*\{', code, re.M):
        rtype, rname = m.group(1), m.group(2)
        if rtype not in WORKLOADS:
            continue
        depth, j = 0, m.end() - 1
        while j < len(nostr):
            if nostr[j] == "{":
                depth += 1
            elif nostr[j] == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        body = code[m.end():j]
        ln = line_of(code, m.start())
        if re.search(r"\bpriority_class_name\s*=", body) or IGNORE.search(lines[ln - 1]):
            continue
        ns = re.search(r"\bnamespace\s*=\s*(\S+)", body)
        if ns and (ns.group(1) == '"kube-system"' or re.fullmatch(r"(local|var)\.(\w+)", ns.group(1)) and ns.group(1).split(".")[1] in ks_locals):
            continue
        out.append((ln, "%s.%s has no priority_class_name; set it from local.restart_groups.<entry>.class, or add '# restart-group-lint: ignore <reason>' to this line" % (rtype, rname)))
    return ["%s:%d: %s" % (path, ln, msg) for ln, msg in sorted(out)]


problems = [p for f in files() for p in check(f)]
for p in problems:
    print(p)
if problems:
    print("%d problems: pod templates name their PriorityClass from local.restart_groups (ADR-0066)" % len(problems))
    sys.exit(1)
PY
