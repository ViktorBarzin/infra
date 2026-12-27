#!/usr/bin/env bash
# t3-update: keep each user's T3 on the newest stable release, one user at a
# time, through upstream's own update path (`t3 update`). Run every 15 minutes
# by t3-update.timer. Installed to /usr/local/bin/t3-update.
#
# Why: our old updater (t3-autoupdate and t3-migrate-idle) restarted the
# system units itself and its 24 h forced restart killed running agents.
# Upstream's launcher records the update, snapshots the database, trial-starts
# the new release and restores the snapshot when the trial fails, but only for
# its own per-user service (docs/architecture/t3-user-service.md).
#
# Per user with t3code.service installed, each run logs one decision line:
#   user=<u> running=<v> latest=<v> behind=<n> decision=<what> [reason]
#   current   nothing to do
#   pending   the launcher is mid-update; never interrupt it
#   deferred  a turn is running or a request is pending (approval, question):
#             a restart would lose it, so wait, at most MAX_DEFER_SECONDS
#   updating  run `t3 update --yes` as the user; "forced" after the deferral cap
# behind= counts the stable releases newer than the running one; the
# T3ServerBehind Loki alert fires when it stays above 1 for 24 h.
set -uo pipefail

LOG_TAG=t3-update
# shellcheck source=scripts/t3-user-service.sh
. "${T3_USER_SERVICE_LIB:-/usr/local/lib/t3-user-service.sh}"

STATE_DIR="${T3_UPDATE_STATE_DIR:-/var/lib/t3-update}"
MAX_DEFER_SECONDS="${T3_UPDATE_MAX_DEFER_SECONDS:-86400}"
QUIET_SECONDS="${T3_UPDATE_QUIET_SECONDS:-900}"
LOCK="${T3_UPDATE_LOCK:-/run/t3-update.lock}"
UPDATE_TIMEOUT="${T3_UPDATE_TIMEOUT:-3600}"
DRY_RUN="${T3_DRY_RUN:-0}"

# The stable releases, oldest first. npm's `latest` dist-tag is the stable
# channel `t3 update` follows (the same source t3-autoupdate used).
stable_versions() {
  if [ -n "${T3_UPDATE_VERSIONS:-}" ]; then tr ' ' '\n' <<<"$T3_UPDATE_VERSIONS"; return; fi
  npm view t3 versions --json 2>/dev/null | jq -r '.[]' 2>/dev/null | grep -vE -- '-' | sort -V
}
latest_stable() {
  if [ -n "${T3_UPDATE_LATEST:-}" ]; then echo "$T3_UPDATE_LATEST"; return; fi
  npm view t3@latest version 2>/dev/null | tail -n 1 | tr -d '[:space:]'
}
# behind <running> <stable list on stdin>: how many are newer than running.
# A prerelease (0.1.17-nightly...) is older than its own stable 0.1.17.
behind() {
  local running="$1" base n=0 v
  base="${running%%-*}"
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    if [ "$base" != "$running" ] && [ "$v" = "$base" ]; then n=$((n+1)); continue; fi
    [ "$v" != "$base" ] || continue
    [ "$(printf '%s\n%s\n' "$base" "$v" | sort -V | tail -n 1)" = "$v" ] && n=$((n+1))
  done
  echo "$n"
}

# Users with the user service: the OS users t3-dispatch serves.
service_users() {
  awk -F= '!/^[[:space:]]*#/&&NF==2{gsub(/[[:space:]]/,"",$2);print $2}' "$T3_USER_MAP" 2>/dev/null | sort -u
}

defer_file() { printf '%s/%s.deferred-since\n' "$STATE_DIR" "$1"; }

# decide <user> <latest> <stable list>: one user's decision, logged.
decide() {
  local u="$1" latest="$2" versions="$3" running n busy since age now f cli rc out
  t3u_installed "$u" || return 0
  running="$(t3u_active_version "$u")"
  n="$(behind "$running" <<<"$versions")"
  f="$(defer_file "$u")"
  local head="user=$u running=${running:-?} latest=$latest behind=$n"
  if t3u_update_pending "$u"; then LOG "$head decision=pending"; return 0; fi
  if [ "$running" = "$latest" ] || [ "$n" = 0 ]; then
    rm -f "$f"; LOG "$head decision=current"; return 0
  fi
  now="$(date +%s)"
  if busy="$(t3u_busy "$u")"; then
    [ -s "$f" ] || echo "$now" >"$f"
    since="$(tr -dc '0-9' <"$f")"; age=$(( now - ${since:-$now} ))
    if [ "$age" -lt "$MAX_DEFER_SECONDS" ]; then
      LOG "$head decision=deferred $busy deferred_for=${age}s"; return 0
    fi
    LOG "$head decision=updating forced $busy deferred_for=${age}s"
  else
    LOG "$head decision=updating $busy"
  fi
  [ "$DRY_RUN" = 1 ] && { LOG "user=$u DRY_RUN: would run t3 update --yes --channel stable"; return 0; }
  cli="$(t3u_cli "$u")"
  [ -n "$cli" ] || { LOG "user=$u result=failed reason=no-t3-cli"; return 1; }
  # Through ~/.local/bin/t3 when it exists, so `t3 update` repoints that launcher.
  out="$(t3u_as "$u" timeout "$UPDATE_TIMEOUT" "$cli" update --yes --channel stable \
    --base-dir "$(t3u_home "$u")/.t3" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then
    rm -f "$f"; LOG "user=$u result=ok now=$(t3u_active_version "$u")"
  else
    LOG "user=$u result=failed rc=$rc output=$(tail -n 3 <<<"$out" | tr '\n' '|')"
  fi
  return "$rc"
}

main() {
  install -d -m 0755 "$STATE_DIR"
  exec 8>>"$LOCK"
  flock -n 8 || { LOG "skipping: another t3-update run holds $LOCK"; return 0; }
  local latest versions u rc=0
  latest="$(latest_stable)"
  [ -n "$latest" ] || { LOG "cannot read the newest stable t3 release; skipping this run"; return 0; }
  versions="$(stable_versions)"
  [ -n "$versions" ] || versions="$latest"
  for u in $(service_users); do
    decide "$u" "$latest" "$versions" || rc=1
  done
  return "$rc"
}

# main-guard: run only when executed, not when sourced (tests source this file).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then main "$@"; fi
