#!/usr/bin/env bash
# Checks the scripts of the technitium Loop (stacks/technitium/modules/technitium,
# every `<name>_script` local that loop.tf puts in the technitium-loop
# ConfigMap): each renders to a shell script that `sh -n` accepts and that has
# no `$$`. `$$` is Kubernetes' escape for `$` in a container command; these
# scripts were CronJob commands until 2026-12-30, and copied into a ConfigMap
# unchanged every `$$(...)` became the shell's PID followed by a syntax error.
# Rendering follows OpenTofu for these heredocs: <<- strips the common
# indentation, `$${` is a literal `${`, and a `${var.*}` or `${local.*}` is
# replaced by a placeholder. Needs python3 and sh.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/stacks/technitium/modules/technitium"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0

python3 - "$SRC" "$T" <<'PY' || exit 1
import os, re, sys, textwrap
src, out = sys.argv[1], sys.argv[2]
n = 0
for p in sorted(os.listdir(src)):
    if not p.endswith(".tf"):
        continue
    s = open(os.path.join(src, p)).read()
    for m in re.finditer(r"^  (\w+_script) = <<-EOT\n(.*?)\n *EOT\n", s, re.S | re.M):
        body = textwrap.dedent(m.group(2))
        body = re.sub(r"(?<!\$)\$\{(var|local)\.[^}]*\}", "placeholder", body).replace("$${", "${")
        open(os.path.join(out, m.group(1) + ".sh"), "w").write(body + "\n")
        n += 1
if n < 7:
    sys.exit(f"found {n} *_script locals, expected at least 7")
PY

for f in "$T"/*.sh; do
  name=$(basename "$f" .sh)
  if err=$(sh -n "$f" 2>&1); then echo "ok   $name parses"; else echo "FAIL $name: $err"; fails=$((fails + 1)); fi
  if grep -n '[$][$]' "$f" >/dev/null; then
    echo "FAIL $name has \$\$ (Kubernetes' escape, the PID in a script): $(grep -n '[$][$]' "$f" | head -1)"
    fails=$((fails + 1))
  fi
done

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
