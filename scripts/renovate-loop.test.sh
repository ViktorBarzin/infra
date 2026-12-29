#!/bin/bash
# Tests for stacks/renovate/files/renovate-loop.sh (the long-lived infra
# Renovate pod's entrypoint). Fake `date` and `sleep` on PATH pin the clock
# and record each wait; a fake run-renovate.sh beside the loop records each
# run and stops the loop on the second one.
# Run: bash scripts/renovate-loop.test.sh   (needs bash; no cluster access)
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/opt"
cp "$ROOT/stacks/renovate/files/renovate-loop.sh" "$WORK/opt/"
REAL_DATE=$(command -v date)

cat >"$WORK/bin/date" <<EOF
#!/bin/bash
if [ "\$1" = "+%s" ]; then echo "\$FAKE_NOW"; else exec "$REAL_DATE" "\$@"; fi
EOF
cat >"$WORK/bin/sleep" <<'EOF'
#!/bin/bash
echo "$1" >>"$WORK_DIR/sleeps"
EOF
cat >"$WORK/opt/run-renovate.sh" <<'EOF'
#!/bin/bash
echo "RUN $*" >>"$WORK_DIR/runs"
[ "$(wc -l <"$WORK_DIR/runs")" -ge 2 ] && kill -TERM "$PPID"
exit 0
EOF
chmod +x "$WORK/bin/date" "$WORK/bin/sleep" "$WORK/opt/run-renovate.sh"

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

# first_wait <now UTC> [env...] -> the first sleep, in seconds, after the
# loop starts at <now>.
first_wait() {
  local now=$1; shift
  : >"$WORK/sleeps"; : >"$WORK/runs"
  env "$@" WORK_DIR="$WORK" FAKE_NOW="$("$REAL_DATE" -u -d "$now" +%s)" PATH="$WORK/bin:$PATH" \
    timeout 20 bash "$WORK/opt/renovate-loop.sh" >"$WORK/out" 2>&1
  head -1 "$WORK/sleeps"
}

# 1. The default slots are those of the old CronJob, 47 */3 * * * (UTC).
check() { # <want> <now> [env...]
  local want=$1 now=$2; shift 2
  local got; got=$(first_wait "$now" "$@")
  [ "$got" = "$want" ] && pass "at $now $*: waits $got s" || fail "at $now $*: waits '$got' s, want $want"
}
check 9300 "2026-12-29T16:12:00Z"   # next slot 18:47
check 10800 "2026-12-29T18:47:00Z"  # on a slot: the next one, not now
check 1 "2026-12-29T18:46:59Z"
check 3420 "2026-12-29T23:50:00Z"   # 00:47 the next day
check 300 "2026-12-29T16:12:00Z" RUN_EVERY_HOURS=1 RUN_AT_MINUTE=17
grep -q "next run at 2026-12-29T18:47:00Z" <(first_wait "2026-12-29T16:12:00Z"; cat "$WORK/out") &&
  pass "logs the next run time" || fail "no next-run line: $(cat "$WORK/out")"

# 2. Every slot runs run-renovate.sh with the loop's arguments.
: >"$WORK/sleeps"; : >"$WORK/runs"
WORK_DIR="$WORK" FAKE_NOW=0 PATH="$WORK/bin:$PATH" timeout 20 bash "$WORK/opt/renovate-loop.sh" --dry-run=full >/dev/null 2>&1
rc=$?
[ "$(grep -c '^RUN --dry-run=full$' "$WORK/runs")" = 2 ] && pass "runs each slot with the arguments" || fail "runs: $(cat "$WORK/runs")"
[ "$rc" = 0 ] && pass "SIGTERM after a run: exit 0" || fail "SIGTERM after a run: exit $rc"

# 3. SIGTERM while waiting for a slot ends the loop at once (the pod stops
#    without waiting out its grace period).
WORK_DIR="$WORK" PATH="$PATH" bash "$WORK/opt/renovate-loop.sh" >/dev/null 2>&1 &
loop=$!
"$REAL_DATE" +%s >"$WORK/t0"
for _ in $(seq 20); do [ -n "$(pgrep -P "$loop" sleep)" ] && break; command sleep 0.1; done
kill -TERM "$loop"
for _ in $(seq 30); do kill -0 "$loop" 2>/dev/null || break; command sleep 0.1; done
if kill -0 "$loop" 2>/dev/null; then
  fail "SIGTERM while waiting: still running after 3 s"; kill -KILL "$loop"
else
  wait "$loop"; rc=$?
  [ "$rc" = 0 ] && pass "SIGTERM while waiting: exits at once with 0" || fail "SIGTERM while waiting: exit $rc"
fi

echo
[ "$fails" = 0 ] && { echo "all passed"; exit 0; } || { echo "$fails failed"; exit 1; }
