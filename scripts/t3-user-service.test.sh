#!/bin/bash
# Tests for scripts/t3-user-service.sh's staged-release lookup. Callers run
# under `set -euo pipefail` and assign `bin="$(t3u_staged ...)"`, so a lookup
# that finds nothing must print nothing and succeed; on 2026-12-29 a nonzero
# status there stopped t3-provision-users at the first new user's T3 install.
# Run: bash scripts/t3-user-service.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
check() { # <name> <command...>
  local name=$1
  shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}

# Runs the lookup the way t3-provision-users does: strict mode, assignment.
lookup() { # <version|""> -> prints "survived:<result>"
  T3_HOME_BASE="$WORK/home" bash -c '
    set -euo pipefail
    source "$1"
    bin="$(t3u_staged newuser "$2")"
    printf "survived:%s\n" "$bin"
  ' _ "$HERE/t3-user-service.sh" "$1"
}

mkdir -p "$WORK/home/newuser"
check "newest: no runtime dir prints nothing and succeeds" \
  test "$(lookup "")" = "survived:"
check "pinned: missing version prints nothing and succeeds" \
  test "$(lookup "1.2.3")" = "survived:"

mkdir -p "$WORK/home/newuser/.t3/runtime/versions/1.2.3" "$WORK/home/newuser/.t3/runtime/versions/1.10.0"
for v in 1.2.3 1.10.0; do
  printf '#!/bin/sh\n' >"$WORK/home/newuser/.t3/runtime/versions/$v/t3"
  chmod +x "$WORK/home/newuser/.t3/runtime/versions/$v/t3"
done
check "newest: picks the highest version" \
  test "$(lookup "")" = "survived:$WORK/home/newuser/.t3/runtime/versions/1.10.0/t3"
check "pinned: finds that version" \
  test "$(lookup "1.2.3")" = "survived:$WORK/home/newuser/.t3/runtime/versions/1.2.3/t3"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
