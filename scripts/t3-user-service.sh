#!/usr/bin/env bash
# t3-user-service.sh: SOURCED library (not executed). Installed to
# /usr/local/lib/t3-user-service.sh by playbooks/devvm.yml.
#
# Each user's T3 runs as upstream's per-user service: `t3 service install`
# writes ~/.config/systemd/user/t3code.service, run by the user's own systemd
# (user@<uid>.service) through T3's __service-launcher, which updates, snapshots
# the database, trial-starts and rolls back by itself
# (docs/architecture/t3-user-service.md). Before 2026-12-28 T3 ran as the
# system unit t3-serve@<user>; a user whose t3code.service is installed is on
# the user service, any other user is not.
#
# Used by t3-update, t3-cutover-user-service, t3-watchdog, t3-provision-users,
# t3-restore-state and t3-safe-restart. Callers may set LOG_TAG before sourcing.

: "${LOG_TAG:=t3-user-service}"
: "${T3_HOME_BASE:=/home}"
: "${T3_SERVE_ENV_DIR:=/etc/t3-serve}"
: "${T3_DISPATCH:=127.0.0.1:3780}"
: "${T3_DISPATCH_TABLE:=/etc/t3-serve/dispatch.json}"
: "${T3_DISPATCH_ENV:=/etc/t3-dispatch.env}"
: "${T3_USER_MAP:=/etc/ttyd-user-map}"
: "${T3_DOMAIN:=viktorbarzin.me}"
# The default for a user who is on neither service yet: "system" or "user".
# playbooks/devvm.yml writes it from devvm_t3_service.
: "${T3_SERVICE_MODE_FILE:=/etc/t3-serve/service-mode}"
T3U_UNIT=t3code.service

# Session cookie in a Set-Cookie line under either name t3-dispatch accepts.
T3U_SESSION_COOKIE_RE='^set-cookie:[[:space:]]*t3_session(_[0-9a-f]{12})?='

LOG() { logger -t "$LOG_TAG" -- "$*" 2>/dev/null; echo "$LOG_TAG: $*"; }

t3u_home() { printf '%s/%s\n' "$T3_HOME_BASE" "$1"; }
t3u_unit_file() { printf '%s/.config/systemd/user/%s\n' "$(t3u_home "$1")" "$T3U_UNIT"; }
# The drop-in only this box writes: the port. The settings every user shares
# are in /etc/systemd/user/t3code.service.d/40-devvm.conf (the playbook's).
t3u_dropin_file() { printf '%s/.config/systemd/user/%s.d/50-devvm-port.conf\n' "$(t3u_home "$1")" "$T3U_UNIT"; }
t3u_installed() { [ -f "$(t3u_unit_file "$1")" ]; }
t3u_default_mode() {
  local m; m="$(tr -d '[:space:]' <"$T3_SERVICE_MODE_FILE" 2>/dev/null)"
  [ "$m" = user ] && echo user || echo system
}

# t3u_as <user> <cmd...>: run as the user with their systemd user bus, so
# `systemctl --user` and `t3 service` reach their own manager. From the
# user's home: `t3 service install` creates its working directory, and the
# caller's (another user's checkout) is not theirs to write.
t3u_as() {
  local u="$1" uid home; shift
  uid="$(id -u "$u")" || return 1
  home="$(t3u_home "$u")"
  (cd "$home" && runuser -u "$u" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@")
}
# t3u_ctl <user> <systemctl args...>: the user's manager, from root.
t3u_ctl() { local u="$1"; shift; systemctl --user -M "$u@" "$@"; }

# The user's own t3 CLI: the launcher `t3 install` wrote, else the newest
# release staged in their runtime. Never /usr/bin/t3, which belongs to the
# system units and is frozen once nobody runs them.
t3u_cli() {
  local h; h="$(t3u_home "$1")"
  if [ -x "$h/.local/bin/t3" ]; then printf '%s\n' "$h/.local/bin/t3"; return 0; fi
  t3u_staged "$1" ""
}
# t3u_staged <user> <version|"">: a staged release's executable; "" = newest.
t3u_staged() {
  local h v; h="$(t3u_home "$1")"; v="$2"
  if [ -n "$v" ]; then
    [ -x "$h/.t3/runtime/versions/$v/t3" ] && printf '%s\n' "$h/.t3/runtime/versions/$v/t3"
    return
  fi
  find "$h/.t3/runtime/versions" -mindepth 2 -maxdepth 2 -name t3 -type f 2>/dev/null | sort -V | tail -n 1
}

# T3_PORT from the user's /etc/t3-serve/<user>.env (the roster's sticky port).
t3u_port() {
  sed -n "s/^[[:space:]]*T3_PORT=[\"']\{0,1\}\([0-9][0-9]*\)[\"']\{0,1\}[[:space:]]*$/\1/p" \
    "$T3_SERVE_ENV_DIR/$1.env" 2>/dev/null | tail -n 1
}

# The launcher's state (~/.t3/runtime/service-state.json).
t3u_state() { cat "$(t3u_home "$1")/.t3/runtime/service-state.json" 2>/dev/null; }
t3u_active_version() { t3u_state "$1" | jq -r '.activeVersion // empty' 2>/dev/null; }
# An update the launcher has not finished: a trial start, or a restart it has
# queued. Nothing else may restart the service then.
t3u_update_pending() {
  [ "$(t3u_state "$1" | jq -r '.update.status // empty' 2>/dev/null)" = pending ] && return 0
  [ -e "$(t3u_home "$1")/.t3/runtime/.restart-pending" ]
}

# write_port_dropin <user> <port>: the per-user drop-in, written as the user
# into their own systemd config. `t3 service install` writes only
# t3code.service, so it never touches this file. Our settings stay out of
# ~/.t3/service.env: the launcher reads that file last and it would override
# them. Echoes "changed" when it wrote a new file.
t3u_write_dropin() {
  local u="$1" port="$2" f content
  case "$port" in ''|*[!0-9]*) LOG "no port for $u; drop-in not written"; return 1;; esac
  f="$(t3u_dropin_file "$u")"
  content="# Managed by t3-provision-users and t3-cutover-user-service (infra repo,
# scripts/t3-user-service.sh). Local edits are overwritten.
# The port t3-dispatch sends this user to (roster.yaml t3_port).
[Service]
Environment=T3CODE_PORT=$port
Environment=T3_PORT=$port
"
  if [ "$(cat "$f" 2>/dev/null)" = "$(printf '%s' "$content")" ]; then return 0; fi
  runuser -u "$u" -- install -d -m 0755 "$(dirname "$f")" || return 1
  printf '%s' "$content" | runuser -u "$u" -- sh -c 'umask 022; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' _ "$f" || return 1
  echo changed
}

# t3u_manager_oom <user>: give the user's running manager the OOM score its
# drop-in sets (zz-devvm-t3.conf, 0). systemd applies OOMScoreAdjust only when
# the manager starts, managers start at login and stay up, and a manager at
# 100 cannot start T3 below 100. Writing the configured value into /proc is
# what `t3 service protect` does for the same reason.
t3u_manager_oom() {
  local unit pid want
  unit="user@$(id -u "$1").service"
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null)"
  want="$(systemctl show -p OOMScoreAdjust --value "$unit" 2>/dev/null)"
  case "$pid:$want" in 0:*|:*|*:) return 0;; esac
  [ "$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)" = "$want" ] || echo "$want" >"/proc/$pid/oom_score_adj"
}

# t3u_install_cli <user> <t3 executable>: `t3 install` puts the user's own
# ~/.local/bin/t3 launcher in, pointing at that release; `t3 update` repoints it.
t3u_install_cli() {
  local u="$1" bin="$2"
  [ -x "$(t3u_home "$u")/.local/bin/t3" ] && return 0
  t3u_as "$u" "$bin" install >/dev/null 2>&1
}

# t3u_answers <user>: does the user's T3 answer on its own port?
t3u_answers() {
  local port; port="$(t3u_port "$1")"; [ -n "$port" ] || return 1
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time "${T3U_PROBE_TIMEOUT:-5}" "http://127.0.0.1:$port/" 2>/dev/null)" = 200 ]
}

# authentik username for an OS user (first match in the user map).
t3u_ak_for() {
  awk -F= -v u="$1" '!/^[[:space:]]*#/&&NF==2{gsub(/[[:space:]]/,"",$1);gsub(/[[:space:]]/,"",$2);if($2==u){print $1;exit}}' "$T3_USER_MAP" 2>/dev/null
}

# t3u_verify_pairing <user>: mint, exchange and cookie through the real
# t3-dispatch, on the user's own host with the proxy secret, as Traefik sends
# it. The secret goes to curl on stdin, never on a command line.
t3u_verify_pairing() {
  local u="$1" ak host secret out
  ak="$(t3u_ak_for "$u")"; [ -n "$ak" ] || { LOG "no authentik mapping for $u in $T3_USER_MAP"; return 1; }
  host="$(jq -r --arg ak "$ak" '.[$ak].host // empty' "$T3_DISPATCH_TABLE" 2>/dev/null)"
  [ -n "$host" ] || { LOG "no T3 host for $u in $T3_DISPATCH_TABLE"; return 1; }
  secret="$(sed -n 's/^TL_PROXY_SECRET=//p' "$T3_DISPATCH_ENV" 2>/dev/null | tail -n 1)"
  out="$(printf 'X-TL-Proxy-Secret: %s\n' "$secret" | curl -s -i --max-time 15 -H @- \
    -H "Host: $host.$T3_DOMAIN" -H "X-authentik-username: $ak" -H 'Sec-Fetch-Dest: document' \
    "http://$T3_DISPATCH/" 2>/dev/null)"
  printf '%s' "$out" | grep -qiE "$T3U_SESSION_COOKIE_RE"
}

# ---- the busy gate (moved here from t3-migrate-idle.sh on 2026-12-27) ------
# Shared by t3-migrate-idle (the system units) and t3-update (the user
# service): a restart now would stop work a person is waiting on.

# Top-level threads with a live run: what a restart interrupts. Child threads
# (thread:subagent:*, thread:delegated-task:*, ...) are left out because their
# parent restarts them. "waiting" covers a thread whose turn ended but whose
# monitors, background commands or workflows still run in the agent process.
ACTIVE_THREADS_SQL="SELECT DISTINCT thread_id FROM orchestration_v2_projection_runs
  WHERE status IN ('queued','preparing','starting','running','waiting')
    AND thread_id NOT LIKE 'thread:%' ORDER BY thread_id;"

# Approvals and questions a live run is waiting on. A restart loses them, and
# the agent asks again or repeats its tool call. A pending request on a thread
# with no live run is a leftover (one from 2026-11-21 was still pending on
# 2026-12-27), and counting it would hold every update for 24 h.
PENDING_REQUESTS_SQL="SELECT count(*) FROM orchestration_v2_projection_runtime_requests r
  WHERE r.status = 'pending' AND EXISTS (SELECT 1 FROM orchestration_v2_projection_runs x
    WHERE x.thread_id = r.thread_id
      AND x.status IN ('queued','preparing','starting','running','waiting'));"

# active_threads_query <db path or file: URI>: one thread id per line; nothing
# for a DB without the v2 tables.
active_threads_query() { sqlite3 -batch -noheader "$1" "$ACTIVE_THREADS_SQL" 2>/dev/null; }

# gate_query <db>: "<active_turns>|<idle_seconds>". idle_seconds is empty when
# there are no rows. Normalizes ISO 'T'/'Z' for julianday. active_turns adds
# the v2 threads with a live run (statev2.sqlite since 0.1.0) to the v1
# sessions table, which v2 no longer keeps current.
gate_query() {
  local db="$1" row v2
  row="$(sqlite3 -batch -noheader -separator '|' "$db" \
    "SELECT
       (SELECT count(*) FROM projection_thread_sessions WHERE active_turn_id IS NOT NULL),
       CAST((julianday('now') - julianday(replace(replace(max(updated_at),'T',' '),'Z',''))) * 86400 AS INT)
     FROM projection_thread_sessions;")" || return 1
  v2="$(active_threads_query "$db" | grep -c .)"
  printf '%s|%s\n' "$(( ${row%%|*} + v2 ))" "${row#*|}"
}

# gate_is_safe <active_turns> <idle_seconds>: fail closed. QUIET_SECONDS is
# the required quiet time (default 900).
gate_is_safe() {
  local active="$1" idle="$2"
  case "$active" in ''|*[!0-9]*) return 1;; esac     # unparseable/empty active -> unsafe
  [ "$active" -eq 0 ] || return 1                     # a turn is running -> unsafe
  [ -z "$idle" ] && return 0                          # no threads at all -> safe
  case "$idle" in ''|*[!0-9-]*) return 1;; esac       # non-numeric -> unsafe
  [ "$idle" -ge "${QUIET_SECONDS:-900}" ]             # negative or < quiet -> unsafe
}

# t3u_db <user>: the database the user's T3 uses.
t3u_db() {
  local d; d="$(t3u_home "$1")/.t3/userdata"
  if [ -f "$d/statev2.sqlite" ]; then printf '%s\n' "$d/statev2.sqlite"; else printf '%s\n' "$d/state.sqlite"; fi
}

# t3u_busy <user>: echoes "active=<n> pending=<n>" and returns 0 when a
# restart now would stop work: a running turn, or a pending approval or
# question. Read as the owner, read-only. An unreadable database counts as busy.
t3u_busy() {
  local u="$1" db row pending
  db="$(t3u_db "$u")"
  [ -f "$db" ] || { echo "active=0 pending=0"; return 1; }
  row="$(runuser -u "$u" -- bash -c "$(declare -f gate_query active_threads_query); ACTIVE_THREADS_SQL=\"\$1\"; gate_query \"\$2\"" _ "$ACTIVE_THREADS_SQL" "file:$db?mode=ro" 2>/dev/null)" \
    || { echo "active=? pending=?"; return 0; }
  pending="$(runuser -u "$u" -- sqlite3 -batch -noheader "file:$db?mode=ro" "$PENDING_REQUESTS_SQL" 2>/dev/null)"
  case "$pending" in ''|*[!0-9]*) pending=0;; esac
  echo "active=${row%%|*} pending=$pending"
  gate_is_safe "${row%%|*}" "${row##*|}" || return 0
  [ "$pending" -gt 0 ]
}

# t3u_schema <user>: the newest database migration the user's T3 has run.
t3u_schema() {
  local db; db="$(t3u_db "$1")"; [ -f "$db" ] || return 1
  runuser -u "$1" -- sqlite3 -batch -noheader "file:$db?mode=ro" \
    "SELECT max(migration_id) FROM effect_sql_migrations;" 2>/dev/null
}
