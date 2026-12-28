#!/usr/bin/env bash
# t3-cutover-user-service: move users' T3 from the system unit t3-serve@<user>
# to upstream's per-user service t3code.service, or back.
# Installed to /usr/local/bin/t3-cutover-user-service by playbooks/devvm.yml.
#
#   t3-cutover-user-service [--dry-run] <user>...
#   t3-cutover-user-service --rollback [--dry-run] <user>...
#
# Idempotent: a step already done is skipped, so a run cut short is finished
# by running it again. Users go one at a time; a user who fails stops the run.
# Runbook: docs/runbooks/t3-user-service.md.
#
# Cutover, per user:
#   1. preflight: the account lingers, has a port, a staged release of the
#      version /usr/bin/t3 runs (so the move changes no schema), and the
#      playbook's user@<uid> drop-in is in place
#   2. a fresh database backup (t3-backup-state <user>)
#   3. stop and disable t3-serve@<user>
#   4. ~/.t3/userdata and ~/.t3/runtime onto the T3 data volume, as bind
#      mounts with their fstab lines (the playbook declares the same lines)
#   5. the port drop-in, the user's ~/.local/bin/t3, `t3 service install`
#   6. wait until the port answers, then pair through t3-dispatch
# When no roster user is left on t3-serve@, the old timers stop and
# t3-update.timer starts.
#
# Rollback, per user: refused once the database has a migration newer than
# at cutover (the old server cannot read it) or while the launcher is
# mid-update. Otherwise `t3 service uninstall`, enable t3-serve@<user>, wait
# for the port and pairing. Data stays on the T3 data volume.
set -uo pipefail

LOG_TAG=t3-cutover
# shellcheck source=scripts/t3-user-service.sh
. "${T3_USER_SERVICE_LIB:-/usr/local/lib/t3-user-service.sh}"

STATE_DIR="${T3_CUTOVER_STATE_DIR:-/var/lib/t3-cutover}"
DATA_ROOT="${T3_DATA_ROOT:-/srv/t3-data}"
T3_SYSTEM_BIN="${T3_SYSTEM_BIN:-/usr/bin/t3}"
BACKUP_BIN="${T3_BACKUP_BIN:-/usr/local/bin/t3-backup-state}"
READY_TIMEOUT="${T3_CUTOVER_READY_TIMEOUT:-1800}"
DRY_RUN=0; ROLLBACK=0; USERS=()

usage() { echo "usage: t3-cutover-user-service [--rollback] [--dry-run] <user>..." >&2; exit 64; }

# do_ <description> <cmd...>: run, or say what would run.
do_() {
  local what="$1"; shift
  if [ "$DRY_RUN" = 1 ]; then LOG "[dry-run] would $what" >&2; return 0; fi
  LOG "$what" >&2; "$@"
}

fail() { LOG "FAILED for $1: $2"; return 1; }

wait_ready() {
  local u="$1" deadline start
  start="$(date +%s)"; deadline=$(( start + READY_TIMEOUT ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if t3u_answers "$u"; then LOG "$u answers on port $(t3u_port "$u") after $(( $(date +%s) - start ))s"; return 0; fi
    sleep 5
  done
  return 1
}

check_pairing() {
  local u="$1"
  for _ in 1 2 3 4 5 6; do
    if t3u_verify_pairing "$u"; then LOG "$u pairs through t3-dispatch"; return 0; fi
    sleep 10
  done
  return 1
}

# move_onto_volume <user> <name>: ~/.t3/<name> becomes a bind mount of
# <volume>/<user>[/runtime]. userdata keeps all of its data; runtime keeps
# only the release the cutover installs (staged releases are 0.5 GB each,
# and the old service-state.json named a release from November).
move_onto_volume() {
  local u="$1" name="$2" v="${3:-}" dir src line stamp
  dir="$(t3u_home "$u")/.t3/$name"
  if [ "$name" = userdata ]; then src="$DATA_ROOT/$u"; else src="$DATA_ROOT/$u/runtime"; fi
  line="$src $dir none bind,nofail,x-systemd.requires-mounts-for=$DATA_ROOT 0 0"
  if findmnt -rno TARGET "$dir" >/dev/null 2>&1; then
    grep -qxF "$line" /etc/fstab || do_ "add the fstab line for $dir" sh -c 'printf "%s\n" "$1" >>/etc/fstab' _ "$line"
    return 0
  fi
  mountpoint -q "$DATA_ROOT" || { fail "$u" "$DATA_ROOT is not mounted"; return 1; }
  stamp="$(date +%Y%m%d)"
  if [ "$name" = userdata ]; then
    do_ "copy $u's T3 data to $src" rsync -aHAX --numeric-ids "$dir/" "$src/" || return 1
    if [ "$DRY_RUN" = 0 ] && [ -f "$dir/statev2.sqlite" ]; then
      cmp -s "$dir/statev2.sqlite" "$src/statev2.sqlite" || { fail "$u" "the copied statev2.sqlite differs"; return 1; }
    fi
  else
    do_ "stage $u's T3 $v on $src" sh -c 'install -d -o "$1" -g "$1" -m 0755 "$2" "$2/versions" &&
      rsync -aHAX --numeric-ids "$3/versions/$4/" "$2/versions/$4/" && chown "$1:" "$2"' _ "$u" "$src" "$dir" "$v" || return 1
  fi
  do_ "keep the old $dir as $dir.pre-move-$stamp" mv "$dir" "$dir.pre-move-$stamp" || return 1
  do_ "create the mount point $dir" install -d -o "$u" -g "$u" -m 0700 "$dir" || return 1
  do_ "bind $src on $dir" mount --bind "$src" "$dir" || return 1
  grep -qxF "$line" /etc/fstab || do_ "add the fstab line for $dir" sh -c 'printf "%s\n" "$1" >>/etc/fstab' _ "$line"
}

# set_timers: the old updater while any roster user is on t3-serve@, t3-update
# once none is. The playbook's devvm_t3_service says the same once committed.
set_timers() {
  local u any_system=0
  for u in $(awk -F= '!/^[[:space:]]*#/&&NF==2{gsub(/[[:space:]]/,"",$2);print $2}' "$T3_USER_MAP" | sort -u); do
    t3u_installed "$u" || any_system=1
  done
  if [ "$any_system" = 0 ]; then
    do_ "stop the old updater timers and start t3-update.timer" sh -c \
      'systemctl disable --now t3-migrate-idle.timer >/dev/null 2>&1; systemctl enable --now t3-update.timer >/dev/null && echo user >"$1"' _ "$T3_SERVICE_MODE_FILE"
    LOG "every T3 user is on the user service. Make it declarative: set devvm_t3_service: user in playbooks/devvm.yml and land it (docs/runbooks/t3-user-service.md)."
  else
    do_ "keep the old updater timers for the users still on t3-serve@" sh -c \
      'systemctl enable --now t3-migrate-idle.timer >/dev/null 2>&1; echo system >"$1"' _ "$T3_SERVICE_MODE_FILE"
  fi
}

cutover() {
  local u="$1" uid port v bin schema
  LOG "== cutover $u"
  uid="$(id -u "$u" 2>/dev/null)" || { fail "$u" "no such user"; return 1; }
  [ "$(loginctl show-user "$u" -p Linger --value 2>/dev/null)" = yes ] || { fail "$u" "linger is off (loginctl enable-linger $u)"; return 1; }
  port="$(t3u_port "$u")"; [ -n "$port" ] || { fail "$u" "no T3_PORT in $T3_SERVE_ENV_DIR/$u.env"; return 1; }
  [ -f "/etc/systemd/system/user@$uid.service.d/zz-devvm-t3.conf" ] || { fail "$u" "the playbook's user@$uid drop-in is missing; apply playbooks/devvm.yml first"; return 1; }
  [ -f /etc/systemd/user/t3code.service.d/40-devvm.conf ] || { fail "$u" "the playbook's t3code drop-in is missing; apply playbooks/devvm.yml first"; return 1; }

  if t3u_installed "$u" && t3u_ctl "$u" is-active --quiet "$T3U_UNIT"; then
    LOG "$u is already on the user service"
  else
    v="$("$T3_SYSTEM_BIN" --version 2>/dev/null | awk '{print $NF}' | sed 's/^v//')"
    [ -n "$v" ] || { fail "$u" "cannot read the version of $T3_SYSTEM_BIN"; return 1; }
    bin="$(t3u_staged "$u" "$v")"
    if [ -z "$bin" ]; then
      do_ "stage t3 $v for $u" t3u_as "$u" "$T3_SYSTEM_BIN" update --yes --base-dir "$(t3u_home "$u")/.t3" "$v" >/dev/null </dev/null || true
      bin="$(t3u_staged "$u" "$v")"
      [ -n "$bin" ] || [ "$DRY_RUN" = 1 ] || { fail "$u" "no staged t3 $v in ~/.t3/runtime/versions"; return 1; }
    fi
    schema="$(t3u_schema "$u")"
    install -d -m 0700 "$STATE_DIR"
    if [ "$DRY_RUN" = 0 ] && [ ! -s "$STATE_DIR/$u.schema" ]; then echo "${schema:-0}" >"$STATE_DIR/$u.schema"; fi
    LOG "$u: t3 $v, database migration ${schema:-none}, port $port"

    do_ "back up $u's T3 database" "$BACKUP_BIN" "$u" || { fail "$u" "the backup failed; nothing was changed"; return 1; }
    do_ "stop and disable t3-serve@$u" systemctl disable --quiet --now "t3-serve@$u.service"
    [ "$DRY_RUN" = 1 ] || systemctl reset-failed "t3-serve@$u.service" >/dev/null 2>&1

    move_onto_volume "$u" userdata || return 1
    move_onto_volume "$u" runtime "$v" || return 1
    if [ "$DRY_RUN" = 0 ]; then
      bin="$(t3u_staged "$u" "$v")"
      [ -n "$bin" ] || { fail "$u" "t3 $v is not in the moved runtime"; return 1; }
    fi

    if [ "$DRY_RUN" = 1 ]; then
      LOG "[dry-run] would write $(t3u_dropin_file "$u") (port $port), run 't3 install' and 't3 service install' as $u"
    else
      t3u_write_dropin "$u" "$port" >/dev/null || { fail "$u" "could not write the drop-in"; return 1; }
      t3u_manager_oom "$u"
      t3u_install_cli "$u" "$bin" || { fail "$u" "'t3 install' failed"; return 1; }
      LOG "installing the user service for $u"
      t3u_as "$u" "$(t3u_cli "$u")" service install --base-dir "$(t3u_home "$u")/.t3" || { fail "$u" "'t3 service install' failed"; return 1; }
    fi
  fi
  [ "$DRY_RUN" = 1 ] && return 0
  # The old database is read cold from the HDD; read it once in order first.
  timeout 900 cat "$(t3u_db "$u")" >/dev/null 2>&1 || true
  wait_ready "$u" || { fail "$u" "port $port did not answer within ${READY_TIMEOUT}s (journal: systemctl --user -M $u@ status $T3U_UNIT; log: ~/.t3/userdata/logs/boot-service.log)"; return 1; }
  check_pairing "$u" || { fail "$u" "pairing through t3-dispatch failed"; return 1; }
  LOG "$u: done. t3code.service $(t3u_ctl "$u" is-active "$T3U_UNIT"), t3 $(t3u_active_version "$u"), port $port"
}

rollback() {
  local u="$1" was now
  LOG "== rollback $u"
  id "$u" >/dev/null 2>&1 || { fail "$u" "no such user"; return 1; }
  if t3u_installed "$u"; then
    t3u_update_pending "$u" && { fail "$u" "the launcher is mid-update; wait for it and run this again"; return 1; }
    was="$(cat "$STATE_DIR/$u.schema" 2>/dev/null)"; now="$(t3u_schema "$u")"
    [ -n "$was" ] || { fail "$u" "no schema record from the cutover in $STATE_DIR/$u.schema"; return 1; }
    if [ "${now:-0}" -gt "$was" ]; then
      fail "$u" "the database has migration $now, newer than $was at cutover: t3-serve@ ($("$T3_SYSTEM_BIN" --version 2>/dev/null)) cannot read it. Stay on the user service, or restore the cutover backup (t3-restore-state) and lose the threads since."
      return 1
    fi
    do_ "uninstall the user service of $u" t3u_as "$u" "$(t3u_cli "$u")" service uninstall --base-dir "$(t3u_home "$u")/.t3" || { fail "$u" "'t3 service uninstall' failed"; return 1; }
    [ "$DRY_RUN" = 1 ] || rm -f "$(t3u_dropin_file "$u")"
  fi
  do_ "enable and start t3-serve@$u" systemctl enable --now "t3-serve@$u.service" || return 1
  [ "$DRY_RUN" = 1 ] && return 0
  wait_ready "$u" || { fail "$u" "t3-serve@$u did not answer"; return 1; }
  check_pairing "$u" || { fail "$u" "pairing through t3-dispatch failed"; return 1; }
  LOG "$u: rolled back to t3-serve@$u"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --rollback) ROLLBACK=1 ;;
      -*) usage ;;
      *) USERS+=("$1") ;;
    esac
    shift
  done
  [ "${#USERS[@]}" -gt 0 ] || usage
  [ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
  exec 7>>/run/t3-cutover.lock
  flock -n 7 || { echo "another t3-cutover-user-service is running" >&2; exit 1; }
  # Keep the old updater, idle migrator and watchdog away while units move.
  # The idle migrator's overnight passes (01:00-05:40) can hold the lock for
  # a whole database backup, so stop its timer first (set_timers starts it
  # again while any user stays on t3-serve@) and wait for a running pass.
  [ "$DRY_RUN" = 1 ] || systemctl stop t3-migrate-idle.timer >/dev/null 2>&1
  exec 9>>/run/t3-autoupdate.lock
  if ! flock -n 9; then
    LOG "waiting up to 1 h for t3-autoupdate, t3-migrate-idle or t3-watchdog to release /run/t3-autoupdate.lock"
    flock -w 3600 9 || { echo "/run/t3-autoupdate.lock is still held" >&2; exit 1; }
  fi
  local u rc=0
  for u in "${USERS[@]}"; do
    if [ "$ROLLBACK" = 1 ]; then rollback "$u" || { rc=1; break; }
    else cutover "$u" || { rc=1; break; }; fi
  done
  set_timers
  LOG "finished (rc=$rc)"
  return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then main "$@"; fi
