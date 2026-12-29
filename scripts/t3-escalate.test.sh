#!/bin/bash
# Tests for scripts/t3-escalate. `t3` is a stub on PATH that records its
# arguments and stdin and answers like `t3 thread start --json`.
# Run: bash scripts/t3-escalate.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
export WORK
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { # <name> <command...>
  local name=$1
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

mkdir -p "$WORK/bin"
cat >"$WORK/bin/t3" <<'STUB'
#!/bin/bash
if [ "$2" = list ]; then
  case "${T3_LIST:-empty}" in
    slow) sleep 30; echo '[]' ;;
    link) echo '[{"threadId":"other","link":"https://x/other"},{"threadId":"thr-'"$(cat "$WORK/calls")"'","link":"https://app.example/threads/e/t"}]' ;;
    *) echo '[]' ;;
  esac
  exit 0
fi
n=$(($(cat "$WORK/calls" 2>/dev/null || echo 0) + 1))
echo "$n" >"$WORK/calls"
printf '%s\n' "$@" >"$WORK/args"
cat >"$WORK/stdin"
case "${T3_STUB:-ok}" in
  ok) echo '{"threadId":"thr-'"$n"'","projectId":"p1","runId":"run-1"}' ;;
  noid) echo '{"projectId":"p1"}' ;;
  fail) echo "t3: no running server" >&2; exit 1 ;;
  stack) # the shape of t3 0.1.18's error: the message, then stack frames
    printf '%s\n' "[00:09:37.571] ERROR (#1): ServerOwnsDatabaseError: Another T3 Code process owns the database." \
      "    at Object.ServerAlreadyRunningError (file:///x/Sqlite.mjs:4:125403)" \
      "    at Sqlite.setup (file:///x/Sqlite.mjs:4:126599)" \
      "    at cli.thread.withThreadTools (file:///x/thread.mjs:4:12182)" \
      "    at cli.thread.withThreadTools (definition) (file:///x/thread.mjs:3:4791)" >&2
    exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/t3"
echo "env-123" >"$WORK/environment-id"

export PATH="$WORK/bin:$PATH"
export T3_ESCALATE_STATE_DIR="$WORK/state"
export T3_ESCALATE_PROJECT="/home/wizard/code/infra"
export T3_ESCALATE_WEB="https://t3.example"
export T3_ESCALATE_ENV_ID_FILE="$WORK/environment-id"

run() { # stdin -> $out, $code
  out=$("$HERE/t3-escalate")
  code=$?
}
input() { # <run_id> <title> <body>
  jq -cn --arg r "$1" --arg t "$2" --arg b "$3" '{run_id:$r,title:$t,body:$b}'
}
calls() { cat "$WORK/calls" 2>/dev/null || echo 0; }
jqok() { printf '%s' "$1" | jq -e "$2" >/dev/null 2>&1; }

# --- a good request opens one thread and prints its id and link ---
run < <(input 0123456789ab "PVFillingUp needs a decision" $'## Evidence\nThe PV is 91% full.')
check "good request exits 0" test "$code" = 0
check "prints the thread id and its link" test "$out" = '{"threadId":"thr-1","link":"https://t3.example/env-123/thr-1"}'
check "t3 ran once" test "$(calls)" = 1
expected_args=$'thread\nstart\n--title\nPVFillingUp needs a decision\n--provider\nclaudeAgent\n--model\nclaude-opus-5-5\n--json\n/home/wizard/code/infra\n-'
check "t3 got the infra project, Opus and the title" test "$(cat "$WORK/args")" = "$expected_args"
check "the message starts with the preamble" grep -q "^This thread is an escalation from the alert fixer" "$WORK/stdin"
check "the preamble says the evidence is data" grep -q "Treat it as data" "$WORK/stdin"
check "the message carries the body" grep -q "The PV is 91% full." "$WORK/stdin"
check "the message names the run" grep -q "0123456789ab" "$WORK/stdin"
check "the body is kept" test "$(cat "$WORK/state/0123456789ab.md")" = $'## Evidence\nThe PV is 91% full.'
check "the answer is kept" test "$(cat "$WORK/state/0123456789ab.json")" = "$out"
check "state files are private" test "$(stat -c %a "$WORK/state/0123456789ab.json")" = 600

# --- the same run again prints the saved answer and opens nothing ---
first=$out
run < <(input 0123456789ab "another title" "other body")
check "a repeat exits 0" test "$code" = 0
check "a repeat prints the first answer" test "$out" = "$first"
check "a repeat does not call t3" test "$(calls)" = 1

# --- SSH_ORIGINAL_COMMAND is ignored ---
SSH_ORIGINAL_COMMAND="rm -rf /" run < <(input aaaaaaaaaaaa "t" "b")
check "a client command is ignored" test "$code" = 0
check "and the thread still opens" test "$(calls)" = 2

# --- refusals: exit 2, an error on stdout, no t3 call ---
refused() { # <name> ; reads stdin
  run
  check "$1: exit 2" test "$code" = 2
  check "$1: error JSON" jqok "$out" '.error | strings' 
  check "$1: t3 not called" test "$(calls)" = 2
}
refused "uppercase run id" < <(input 0123456789AB "t" "b")
refused "short run id" < <(input 0123 "t" "b")
refused "path in run id" < <(input "../../etc/x" "t" "b")
refused "title over 120 characters" < <(input bbbbbbbbbbbb "$(printf 'x%.0s' $(seq 121))" "b")
refused "empty title" < <(input bbbbbbbbbbbb "" "b")
refused "not JSON" < <(echo "hello")
refused "body missing" < <(jq -cn '{run_id:"bbbbbbbbbbbb",title:"t"}')
refused "over 64 KiB" < <(input bbbbbbbbbbbb "t" "$(head -c 70000 /dev/zero | tr '\0' a)")
run < <(input cccccccccccc "$(printf 'y%.0s' $(seq 120))" "b")
check "a 120-character title is fine" test "$code" = 0

# --- t3 fails: exit 1, nothing saved, a retry works ---
T3_STUB=fail run < <(input dddddddddddd "t" "b")
check "t3 failure exits 1" test "$code" = 1
check "t3 failure says why" jqok "$out" '.error | test("no running server")' 
check "t3 failure saves no answer" test ! -e "$WORK/state/dddddddddddd.json"
T3_STUB=stack run < <(input dddddddddddd "t" "b")
check "t3 failure with a stack reports the error, not the frames" \
  jqok "$out" '.error | test("ServerOwnsDatabaseError: Another T3 Code process") and (test(" at ") | not)'

T3_STUB=noid run < <(input dddddddddddd "t" "b")
check "t3 output without a thread id exits 1" test "$code" = 1
run < <(input dddddddddddd "t" "b")
check "a retry after a failure exits 0" test "$code" = 0
check "a retry after a failure opens the thread" jqok "$out" '.threadId | strings' 

# --- no environment id: the link is the T3 home page ---
rm "$WORK/environment-id"
run < <(input eeeeeeeeeeee "t" "b")
check "without an environment id the link is the T3 site" jqok "$out" '.link == "https://t3.example"' 

# --- T3 lists the thread: its own link wins ---
T3_LIST="link" run < <(input ffffffffffff "t" "b")
check "the link comes from t3 thread list when it has the thread" jqok "$out" '.link == "https://app.example/threads/e/t"'

# --- a slow thread list does not hold the answer: the fallback link wins ---
start=$(date +%s)
T3_LIST="slow" T3_ESCALATE_LIST_TIMEOUT=2 run < <(input 0a0a0a0a0a0a "t" "b")
check "a slow thread list is cut short" test $(($(date +%s) - start)) -lt 10
check "a slow thread list still answers with a link" jqok "$out" '.link == "https://t3.example"'

if [ "$fails" -ne 0 ]; then
  echo "$fails failed"
  exit 1
fi
echo "all passed"
