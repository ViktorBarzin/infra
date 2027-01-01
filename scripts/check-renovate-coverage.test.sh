#!/usr/bin/env bash
# Tests for check-renovate-coverage.sh on small fixture files.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0
run() { # repos.txt, config-apps.js, not-renovated.txt -> sets rc and out
  printf '%s' "$1" >"$W/repos.txt"; printf '%s' "$2" >"$W/config.js"; printf '%s' "$3" >"$W/not.txt"
  rc=0; out=$(REPOS_TXT="$W/repos.txt" CONFIG_APPS="$W/config.js" NOT_RENOVATED="$W/not.txt" "$HERE/check-renovate-coverage.sh" 2>&1) || rc=$?
}
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2] got [$3]"; echo "$out"; fail=1; fi; }

REPOS=$'# comment\nviktor/a\nviktor/b\n\nviktor/c\n'
CFG=$(cat <<'JS'
  repositories: [
    { repository: 'viktor/a', baseBranchPatterns: ['master'] },
    { repository: 'viktor/b', baseBranchPatterns: ['main'] },
  ],
JS
)
run "$REPOS" "$CFG" $'# comment\nviktor/c  a library, no app\n'
check "every building repo is renovated or excluded" 0 "$rc"

run "$REPOS" "$CFG" ""
check "a building repo left out fails" 1 "$rc"
check "and names it" yes "$(grep -q 'viktor/c' <<<"$out" && echo yes || echo no)"

run "$REPOS" "$CFG" $'viktor/c\n'
check "an exclusion needs a reason" 1 "$rc"

run "$REPOS" "$CFG" $'viktor/c  reason\nviktor/gone  retired\n'
check "an exclusion for a repo that no longer builds fails" 1 "$rc"

run "$REPOS" "$CFG" $'viktor/c  reason\nviktor/a  both\n'
check "a repo both renovated and excluded fails" 1 "$rc"

run "$REPOS" "" $'viktor/c  reason\n'
check "a config with no repositories fails" 1 "$rc"

exit $fail
