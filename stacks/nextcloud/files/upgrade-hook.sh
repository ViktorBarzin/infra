#!/bin/sh
# Finishes an image upgrade that stopped halfway, on the next container start.
#
# The image entrypoint copies the new version.php into /var/www/html before it
# runs `occ upgrade`, and it runs `occ upgrade` only while version.php is older
# than the image. When the container stops during `occ upgrade` (a probe kill,
# a rollout, a node drain, a failed migration), the next start sees no upgrade
# to do and Apache answers 503 "maintenance mode" behind a Ready pod: 22 hours
# on 2026-05-26. A second `occ upgrade` does finish the migration, but
# Nextcloud keeps the maintenance flag it finds at the start of an upgrade
# (lib/private/Updater.php), and the stopped run had set it: 20.5 hours on
# 2026-08-15.
#
# The chart mounts this one file as three entrypoint hooks; the folder name says
# which one runs:
#   pre-upgrade      the entrypoint is about to run `occ upgrade`: write the
#                    marker with the maintenance flag as it is now
#   post-upgrade     `occ upgrade` succeeded: finish
#   before-starting  every start, before Apache: a marker left here means the
#                    last upgrade never reached post-upgrade, so finish it.
#                    With no marker, an upgrade still due is an app-only one
#                    (the entrypoint upgrades only when the core is newer):
#                    an app's code is newer than its installed_version, as
#                    when a new eurooffice image is mounted (main.tf
#                    local.connector_image). Nextcloud answers "update needed"
#                    to every request until it runs, so record the
#                    maintenance flag as pre-upgrade does, then finish.
# finish: run `occ upgrade` if one is still due, put the maintenance flag back
# to what it was before the upgrade, remove the marker. A failure exits non-zero,
# so the entrypoint stops, the container restarts and tries again.
#
# Test: sh stacks/nextcloud/files/upgrade-hook_test.sh
set -eu

marker=/var/www/html/config/.upgrade-in-progress

occ() { php /var/www/html/occ "$@"; }

finish() {
  status=$(occ status --output=json)
  case $status in
    *'"needsDbUpgrade":true'*) occ upgrade ;;
  esac
  if [ "$(cat "$marker")" = off ]; then
    occ maintenance:mode --off
  fi
  rm -f "$marker"
}

# A marker already here belongs to an upgrade that never finished, and it
# holds the flag from before that one: keep it. Otherwise record "off" only
# when Nextcloud says so; an unreadable status counts as "on", so a deliberate
# maintenance window is never ended by this hook.
record() {
  if [ ! -e "$marker" ]; then
    case $1 in
      *'"maintenance":false'*) echo off ;;
      *) echo on ;;
    esac > "$marker"
  fi
}

case $(basename "$(dirname "$0")") in
  pre-upgrade)
    status=$(occ status --output=json) || status=
    record "$status"
    ;;
  post-upgrade)
    finish
    ;;
  before-starting)
    if [ -e "$marker" ]; then
      echo "upgrade-hook: the last upgrade did not finish, finishing it now"
      finish
    else
      status=$(occ status --output=json)
      case $status in
        *'"needsDbUpgrade":true'*)
          echo "upgrade-hook: an app upgrade is due, running it now"
          record "$status"
          finish
          ;;
      esac
    fi
    ;;
  *)
    echo "upgrade-hook: unknown hook folder for $0" >&2
    exit 1
    ;;
esac
