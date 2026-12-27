#!/usr/bin/env bash
# t3-watchdog.sh — minutely wedge watchdog for t3-serve@<user> (via t3-watchdog.timer).
#
# WHY: OOMPolicy=continue (the settled 2026-06-10 decision — a runaway agent child
# dies, the server survives) leaves a gap: the surviving main process is sometimes
# WOUNDED — it drops its HTTP listener (2026-07-08: ~2h listener-less zombie after
# two cgroup OOM kills) or livelocks with the port open (2026-07-02 class). The unit
# stays "active", so Restart=on-failure never fires. This watchdog probes each
# instance's local port and safe-restarts confirmed-wedged ones, loudly.
#
# GATES (all must hold): unit active; up >WD_GRACE_SECONDS (don't judge a booting
# instance); WD_FAILS_REQUIRED consecutive failed probes (ride out blips); fewer
# than WD_MAX_RESTARTS watchdog restarts in the trailing WD_WINDOW_SECONDS — at the
# cap it logs WATCHDOG-EXHAUSTED (-> critical Loki alert) and stands down.
# Skips the whole sweep while t3-autoupdate or t3-migrate-idle holds the shared
# update lock (take_update_lock, added after the 2026-09-28 race).
# DELIBERATELY NOT GATED on the idle/active-turn check (a dead port means every
# session is already broken) nor on /etc/t3-autoupdate.freeze (freeze is VERSION
# policy; this re-execs the already-installed binary). Design + rationale:
# docs/plans/2026-07-08-t3-watchdog-design.md. Runbook: docs/runbooks/t3-watchdog.md.
set -uo pipefail

LOG_TAG=t3-watchdog
# shellcheck source=scripts/t3-safe-restart.sh
. "${T3_SAFE_RESTART_LIB:-/usr/local/lib/t3-safe-restart.sh}"

WD_STATE_DIR="${T3_WD_STATE_DIR:-/run/t3-watchdog}"     # tmpfs: fresh counters after boot (deliberate)
# Startup grace: 600s, not the original 120s. A cold t3-serve@wizard binds its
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

# T3_PORT from env-file text on stdin (last assignment wins; tolerates quotes).
parse_port() {
  sed -n "s/^[[:space:]]*T3_PORT=[\"']\{0,1\}\([0-9][0-9]*\)[\"']\{0,1\}[[:space:]]*$/\1/p" | tail -1
}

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

main() {
  mkdir -p "$WD_STATE_DIR"
  local unit u port code rc fails now started uptime recent reason
  # Stand aside while t3-autoupdate or t3-migrate-idle holds the shared lock: the
  # npm install makes healthy serves answer 404 for minutes, and a restart or
  # rollback from here would race theirs (2026-09-28). Fail counters are left
  # alone, so the install window is not counted as a wedge.
  if ! take_update_lock 0; then
    LOG "skipping sweep: a t3 update or idle migration holds $UPDATE_LOCK"; return 0
  fi
  # safe_restart_unit contract: $target (version moved to — here: what's installed,
  # used in backup filenames/logs) and $last_good (its rollback target — equal to
  # installed outside a mid-update window, making rollback a no-op reinstall).
  target="$(ver)"
  [ -n "$target" ] || { LOG "cannot read t3 version — skipping sweep"; return 0; }
  last_good="$(tr -d '[:space:]' <"$LAST_GOOD_FILE" 2>/dev/null)"
  [ -n "$last_good" ] || last_good="$target"

  local kind
  # Each user's T3: the running t3-serve@ system units, and t3code.service of
  # every user on the user service (t3-user-service.sh).
  while read -r kind u; do
    [ -n "$u" ] || continue
    if [ "$kind" = user ]; then
      unit="$T3U_UNIT"
      # The launcher is trial-starting an update or has a restart queued: a
      # dead port is expected, and a restart here would cut its rollback short.
      if t3u_update_pending "$u"; then rm -f "$WD_STATE_DIR/$u.fails"; continue; fi
      port="$(t3u_port "$u")"
    else
      unit="t3-serve@$u.service"; port=""
      [ -r "/etc/t3-serve/$u.env" ] && port="$(parse_port <"/etc/t3-serve/$u.env")"
    fi
    [ -n "$port" ] || { LOG "no T3_PORT for $u in /etc/t3-serve/$u.env — skipping (provisioning problem, not a wedge)"; continue; }

    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$WD_PROBE_TIMEOUT" "http://127.0.0.1:$port/" 2>/dev/null)"; rc=$?
    if [ "$code" = "200" ]; then rm -f "$WD_STATE_DIR/$u.fails"; continue; fi

    fails="$(cat "$WD_STATE_DIR/$u.fails" 2>/dev/null || echo 0)"
    case "$fails" in ''|*[!0-9]*) fails=0;; esac
    fails=$((fails+1)); printf '%s\n' "$fails" >"$WD_STATE_DIR/$u.fails"
    case "$rc" in 7) reason="connection-refused";; 28) reason="timeout";; *) reason="http=$code(curl=$rc)";; esac

    now="$(date +%s)"
    started="$(date -d "$(unit_ctl "$kind" "$u" show -p ActiveEnterTimestamp --value "$unit" 2>/dev/null)" +%s 2>/dev/null || echo '')"
    if [ -n "$started" ]; then uptime=$((now - started)); else uptime=""; fi
    if [ -f "$WD_STATE_DIR/$u.restarts" ]; then
      recent="$(restarts_in_window "$now" <"$WD_STATE_DIR/$u.restarts")"
    else
      recent=0
    fi
    LOG "probe FAILED for $u's $unit (port=$port reason=$reason consecutive=$fails uptime=${uptime:-?}s recent_restarts=$recent)"

    gate_should_restart "$(unit_ctl "$kind" "$u" is-active "$unit" 2>/dev/null)" "$uptime" "$fails" "$recent"
    case $? in
      0) : ;;
      2) LOG "WATCHDOG-EXHAUSTED: $u's $unit still unhealthy but hit the flap cap ($WD_MAX_RESTARTS restarts/${WD_WINDOW_SECONDS}s) — standing down, human needed"; continue ;;
      *) continue ;;
    esac

    printf '%s\n' "$now" >>"$WD_STATE_DIR/$u.restarts"   # cap counts ATTEMPTS
    if [ "$kind" = user ]; then
      # The user service has no rollback here: its launcher snapshots and rolls
      # back updates itself, and a plain restart re-runs the release it chose.
      if unit_ctl user "$u" restart "$unit"; then
        LOG "WATCHDOG: restarted $u's $unit (reason=$reason)"
      else
        LOG "WATCHDOG: restart of $u's $unit FAILED (reason=$reason)"
      fi
    else
      if ! backup_user "$u" >/dev/null; then
        # Unlike t3-migrate-idle (healthy instance, waiting is free) we proceed:
        # the instance is DOWN; recovery-restore degrades to an older snapshot.
        LOG "WARN: pre-restart backup FAILED for $u — proceeding anyway (instance is down)"
      fi
      if safe_restart_unit "$unit" "$u"; then
        LOG "WATCHDOG: restarted $unit (reason=$reason) — recovered, pairing verified"
      else
        LOG "WATCHDOG: restart of $unit FAILED verification — safe_restart_unit ran recovery (DB restore + freeze); see its log lines"
      fi
    fi
    rm -f "$WD_STATE_DIR/$u.fails"   # fresh process gets a clean slate + grace window
  done < <(instances)
}

# instances: "system <user>" per running t3-serve@ unit, "user <user>" per
# user whose t3code.service is installed and active.
instances() {
  systemctl list-units --type=service --state=running --no-legend 't3-serve@*' 2>/dev/null \
    | awk '{print $1}' | sed -n 's/^t3-serve@\(.*\)\.service$/system \1/p'
  local u
  for u in $(osusers); do
    t3u_installed "$u" && t3u_ctl "$u" is-active --quiet "$T3U_UNIT" 2>/dev/null && echo "user $u"
  done
}

# unit_ctl <system|user> <user> <systemctl args...>
unit_ctl() {
  local kind="$1" u="$2"; shift 2
  if [ "$kind" = user ]; then t3u_ctl "$u" "$@"; else systemctl "$@"; fi
}

# main-guard: run only when executed, not when sourced (tests source this file).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then main "$@"; fi
