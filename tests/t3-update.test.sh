#!/usr/bin/env bash
# Unit tests for t3-update's decisions (scripts/t3-update.sh). No root: the
# library calls that reach a real user are replaced by stubs after sourcing.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export T3_USER_SERVICE_LIB="$HERE/scripts/t3-user-service.sh"
# shellcheck source=/dev/null
. "$HERE/scripts/t3-update.sh"

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1: got '$2' want '$3'"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
LOG() { echo "$*" >>"$TMP/log"; }
logline() { tail -n 1 "$TMP/log"; }

# --- behind ---
VERS=$'0.1.16\n0.1.17\n0.1.18\n0.1.19'
check "behind by two" "$(behind 0.1.17 <<<"$VERS")" 2
check "current" "$(behind 0.1.19 <<<"$VERS")" 0
check "nightly counts stable newer" "$(behind 0.1.17-nightly.20261218.6412 <<<"$VERS")" 3

# --- decide, with the live calls stubbed ---
INSTALLED=1; RUNNING=0.1.18; PENDING=0; BUSY=0
t3u_installed() { [ "$INSTALLED" = 1 ]; }
t3u_active_version() { echo "$RUNNING"; }
t3u_update_pending() { [ "$PENDING" = 1 ]; }
t3u_busy() { echo "active=$BUSY pending=0"; [ "$BUSY" != 0 ]; }
t3u_cli() { echo /bin/true; }
t3u_as() { echo x >>"$TMP/updates"; return 0; }
updates() { wc -l <"$TMP/updates" 2>/dev/null | tr -d " " || echo 0; }; : >"$TMP/updates"

decide wizard 0.1.19 "$VERS"
check "idle and behind updates" "$(updates)" 1
case "$(grep -c 'decision=updating active=0' "$TMP/log")" in 1) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: no updating line";; esac

RUNNING=0.1.19
decide wizard 0.1.19 "$VERS"
check "current does nothing" "$(updates)" 1
case "$(logline)" in *"behind=0 decision=current"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: current line: $(logline)";; esac

RUNNING=0.1.18; BUSY=2
decide wizard 0.1.19 "$VERS"
check "busy defers" "$(updates)" 1
case "$(logline)" in *"decision=deferred active=2"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: deferred line: $(logline)";; esac
check "deferral clock starts" "$([ -s "$STATE_DIR/wizard.deferred-since" ] && echo yes)" yes

echo $(( $(date +%s) - 90000 )) >"$STATE_DIR/wizard.deferred-since"
decide wizard 0.1.19 "$VERS"
check "busy past 24 h is forced" "$(updates)" 2
case "$(grep -c 'decision=updating forced' "$TMP/log")" in 1) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: no forced line";; esac
check "a done update clears the clock" "$([ -e "$STATE_DIR/wizard.deferred-since" ] && echo kept || echo cleared)" cleared

BUSY=0; PENDING=1
decide wizard 0.1.19 "$VERS"
check "never interrupt the launcher mid-update" "$(updates)" 2
case "$(logline)" in *"decision=pending"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: pending line: $(logline)";; esac

PENDING=0; INSTALLED=0; : >"$TMP/log"
decide emo 0.1.19 "$VERS"
check "a user on the system unit is skipped silently" "$(updates)$(wc -l <"$TMP/log" | tr -d ' ')" 20

# --- the busy gate's pending-request query against a fixture database ---
DB="$TMP/statev2.sqlite"
sqlite3 "$DB" "CREATE TABLE orchestration_v2_projection_runs(thread_id TEXT, status TEXT);
  CREATE TABLE orchestration_v2_projection_runtime_requests(thread_id TEXT, status TEXT);
  INSERT INTO orchestration_v2_projection_runs VALUES ('live','running'),('done','completed');
  INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('live','pending'),('done','pending'),('live','resolved');"
check "only requests on a live run count" "$(sqlite3 "$DB" "$PENDING_REQUESTS_SQL")" 1

echo "t3-update: pass=$pass fail=$fail"
[ "$fail" = 0 ]
