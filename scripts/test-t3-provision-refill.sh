#!/usr/bin/env bash
# Checks refill_store_holes, the t3-provision-users.sh step that runs
# `homelab claude-sessions refill` once per box to send the transcript lines
# the session store is missing (infra#394): only where the box ingests, only
# until a run succeeds, and a failure is a warning that leaves the next pass
# to try again.
#
# Run: bash scripts/test-t3-provision-refill.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract refill_store_holes)"
declare -F refill_store_holes >/dev/null || { echo "FAIL: refill_store_holes not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
log() { echo "[t3-provision] $*" >> "$tmp/log"; }
export CALLS="$tmp/calls"
cat > "$tmp/homelab" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$FAKE_OUTCOME" in
  ok) echo "claude-sessions-refill user=wizard session=0f23 agent=\"\" path=0f23.jsonl bytes=10-20 (10) status=filled lines=2"
      echo "claude-sessions-refill holes=1 filled=1 skipped=0 lines=2 bytes=10 dry_run=false" ;;
  fail) echo "listing the holes of wizard: clickhouse 503" >&2; exit 1 ;;
esac
STUB
chmod +x "$tmp/homelab"
export HOMELAB_BIN="$tmp/homelab"
CLAUDE_SESSIONS_REFILLED="$tmp/refilled"
CLAUDE_SESSIONS_INGEST_ENV="$tmp/ingest.env"
DRY_RUN=0
export FAKE_OUTCOME

FAKE_OUTCOME=ok; : > "$tmp/log"; : > "$CALLS"
refill_store_holes
eq "a box that does not ingest runs nothing" "" "$(cat "$CALLS")"
eq "and writes no marker" "no" "$([[ -e $tmp/refilled ]] && echo yes || echo no)"

touch "$tmp/ingest.env"
FAKE_OUTCOME=fail; : > "$tmp/log"
refill_store_holes; rc=$?
eq "the call" "claude-sessions refill" "$(tail -n 1 "$CALLS")"
eq "a failure is a warning" "[t3-provision] WARN: session store refill failed: listing the holes of wizard: clickhouse 503" "$(cat "$tmp/log")"
eq "a failure does not stop the run" 0 "$rc"
eq "a failure writes no marker" "no" "$([[ -e $tmp/refilled ]] && echo yes || echo no)"

FAKE_OUTCOME=ok; : > "$tmp/log"
refill_store_holes
eq "a run logs every line" 2 "$(wc -l < "$tmp/log")"
eq "the marker keeps the output" "claude-sessions-refill holes=1 filled=1 skipped=0 lines=2 bytes=10 dry_run=false" "$(tail -n 1 "$tmp/refilled")"

: > "$CALLS"
refill_store_holes
eq "after the marker it runs no more" "" "$(cat "$CALLS")"

rm -f "$tmp/refilled"; DRY_RUN=1; : > "$CALLS"
out="$(refill_store_holes)"
eq "dry run calls nothing" "" "$(cat "$CALLS")"
eq "dry run says what it would do" "[dry-run] refill the session store's holes from the live transcripts" "$out"

echo "refill: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
