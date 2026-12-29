#!/usr/bin/env bash
# t3-watchdog.sh — minutely wedge watchdog for each user's T3 (t3code.service,
# the T3 user service), run by t3-watchdog.timer.
#
# WHY: OOMPolicy=continue (the settled 2026-06-10 decision — a runaway agent child
# dies, the server survives) leaves a gap: the surviving main process is sometimes
# WOUNDED — it drops its HTTP listener (2026-07-08: ~2h listener-less zombie after
# two cgroup OOM kills) or livelocks with the port open (2026-07-02 class). The unit
# stays "active", so Restart=on-failure never fires. This watchdog probes each
# user's local port and restarts confirmed-wedged services, loudly.
#
# GATES (all must hold): unit active; up >WD_GRACE_SECONDS (don't judge a booting
# instance); WD_FAILS_REQUIRED consecutive failed probes (ride out blips); fewer
# than WD_MAX_RESTARTS watchdog restarts in the trailing WD_WINDOW_SECONDS — at the
# cap it logs WATCHDOG-EXHAUSTED (-> critical Loki alert) and stands down.
# Skips a user whose launcher is mid-update, and the whole sweep while someone
# holds the maintenance lock (UPDATE_LOCK below).
# DELIBERATELY NOT GATED on the idle/active-turn check: a dead port means every
# session is already broken. Design + rationale:
# docs/plans/2026-07-08-t3-watchdog-design.md. Runbook: docs/runbooks/t3-watchdog.md.
set -uo pipefail

LOG_TAG=t3-watchdog
# shellcheck source=scripts/t3-user-service.sh
. "${T3_USER_SERVICE_LIB:-/usr/local/lib/t3-user-service.sh}"

# The maintenance lock. A person who stops or moves a user's T3 holds it
# (docs/runbooks/devvm-t3-data.md), and the sweep stands aside so it does not
# restart what they stopped; t3-prune-subagents checks it too. The path keeps
# the name of the updater that first held it.
UPDATE_LOCK="${T3_UPDATE_LOCK:-/run/t3-autoupdate.lock}"
WD_STATE_DIR="${T3_WD_STATE_DIR:-/run/t3-watchdog}"     # tmpfs: fresh counters after boot (deliberate)
# Startup grace: 600s, not the original 120s. A cold T3 server (wizard's) binds its
# port within ~25s but answers nothing until "V2 orchestration recovery" ends,
# and after an unclean stop that takes minutes. Start-to-"server is ready" over
# 2026-11-12..12-12 (Loki, devvm journal): wizard n=93 p50 36s p90 85s max 388s,
# five starts over 120s; emo n=74 p50 5s max 75s. All three watchdog restarts in
# that month (11-21, 12-02, 12-12, at uptime 127-133s) hit such a slow start, not
# a wedge: on 2026-12-12 the instance went ready 5s after the restart decision.
# The wedges this exists for come hours into a run, so a longer grace costs nothing.
WD_GRACE_SECONDS="${T3_WD_GRACE_SECONDS:-600}"
WD_FAILS_REQUIRED="${T3_WD_FAILS_REQUIRED:-3}"
WD_MAX_RESTARTS="${T3_WD_MAX_RESTARTS:-3}"
WD_WINDOW_SECONDS="${T3_WD_WINDOW_SECONDS:-1800}"
WD_PROBE_TIMEOUT="${T3_WD_PROBE_TIMEOUT:-10}"           # also what catches the livelock class

# Count ledger epochs (stdin, one per line) strictly inside (now-WINDOW, now].
restarts_in_window() {
  local now="$1" n=0 e
  while IFS= read -r e; do
    case "$e" in ''|*[!0-9]*) continue;; esac
    [ "$e" -gt $((now - WD_WINDOW_SECONDS)) ] && n=$((n+1))
  done
  echo "$n"
}

# gate_should_restart <active_state> <uptime_s> <fails> <restarts_in_window>
# rc 0 = restart now; rc 1 = hold off; rc 2 = still wedged but at the flap cap.
# Unparseable input -> rc 1 (fail closed: do nothing rather than restart blind).
gate_should_restart() {
  local active="$1" uptime="$2" fails="$3" recent="$4"
  [ "$active" = "active" ] || return 1
  case "$uptime" in ''|*[!0-9]*) return 1;; esac
  [ "$uptime" -gt "$WD_GRACE_SECONDS" ] || return 1
  case "$fails" in ''|*[!0-9]*) return 1;; esac
  [ "$fails" -ge "$WD_FAILS_REQUIRED" ] || return 1
  case "$recent" in ''|*[!0-9]*) return 1;; esac
  [ "$recent" -lt "$WD_MAX_RESTARTS" ] || return 2
  return 0
}

# take_update_lock: take the maintenance lock without waiting, held on fd 9
# until exit. Non-zero when someone else holds it.
take_update_lock() {
  exec 9>>"$UPDATE_LOCK" || return 1
  flock -n 9
}

main() {
  mkdir -p "$WD_STATE_DIR"
  local u port code rc fails now started uptime recent reason
  if ! take_update_lock; then
    LOG "skipping sweep: $UPDATE_LOCK is held (T3 maintenance in progress)"; return 0
  fi

  for u in $(t3u_users); do
    t3u_installed "$u" || continue
    t3u_ctl "$u" is-active --quiet "$T3U_UNIT" 2>/dev/null || continue
    # The launcher is trial-starting an update or has a restart queued: a
    # dead port is expected, and a restart here would cut its rollback short.
    if t3u_update_pending "$u"; then rm -f "$WD_STATE_DIR/$u.fails"; continue; fi
    port="$(t3u_port "$u")"
    [ -n "$port" ] || { LOG "no T3_PORT for $u in $T3_SERVE_ENV_DIR/$u.env — skipping (provisioning problem, not a wedge)"; continue; }

    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$WD_PROBE_TIMEOUT" "http://127.0.0.1:$port/" 2>/dev/null)"; rc=$?
    if [ "$code" = "200" ]; then rm -f "$WD_STATE_DIR/$u.fails"; continue; fi

    fails="$(cat "$WD_STATE_DIR/$u.fails" 2>/dev/null || echo 0)"
    case "$fails" in ''|*[!0-9]*) fails=0;; esac
    fails=$((fails+1)); printf '%s\n' "$fails" >"$WD_STATE_DIR/$u.fails"
    case "$rc" in 7) reason="connection-refused";; 28) reason="timeout";; *) reason="http=$code(curl=$rc)";; esac

    now="$(date +%s)"
    started="$(date -d "$(t3u_ctl "$u" show -p ActiveEnterTimestamp --value "$T3U_UNIT" 2>/dev/null)" +%s 2>/dev/null || echo '')"
    if [ -n "$started" ]; then uptime=$((now - started)); else uptime=""; fi
    if [ -f "$WD_STATE_DIR/$u.restarts" ]; then
      recent="$(restarts_in_window "$now" <"$WD_STATE_DIR/$u.restarts")"
    else
      recent=0
    fi
    LOG "probe FAILED for $u's $T3U_UNIT (port=$port reason=$reason consecutive=$fails uptime=${uptime:-?}s recent_restarts=$recent)"

    gate_should_restart "$(t3u_ctl "$u" is-active "$T3U_UNIT" 2>/dev/null)" "$uptime" "$fails" "$recent"
    case $? in
      0) : ;;
      2) LOG "WATCHDOG-EXHAUSTED: $u's $T3U_UNIT still unhealthy but hit the flap cap ($WD_MAX_RESTARTS restarts/${WD_WINDOW_SECONDS}s) — standing down, human needed"; continue ;;
      *) continue ;;
    esac

    printf '%s\n' "$now" >>"$WD_STATE_DIR/$u.restarts"   # cap counts ATTEMPTS
    # No rollback here: the launcher snapshots and rolls back updates itself,
    # and a plain restart re-runs the release it chose.
    if t3u_ctl "$u" restart "$T3U_UNIT"; then
      LOG "WATCHDOG: restarted $u's $T3U_UNIT (reason=$reason)"
    else
      LOG "WATCHDOG: restart of $u's $T3U_UNIT FAILED (reason=$reason)"
    fi
    rm -f "$WD_STATE_DIR/$u.fails"   # fresh process gets a clean slate + grace window
  done
}

# main-guard: run only when executed, not when sourced (tests source this file).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then main "$@"; fi
