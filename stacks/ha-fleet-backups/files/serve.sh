#!/bin/sh
# One WebDAV front of the HA fleet backup store: serve.sh <sites|golden|all> <port>.
# The pod runs it three times, one container per path (main.tf); the test
# (tests/ha-fleet-backups) runs this same file.
#
# --baseurl makes PROPFIND hrefs carry the path Traefik routes on.
# --dir-cache-time 5s: with the default 5m, a file written through /all/
# stayed invisible on /golden/ for up to 5 minutes.
# rclone splits --auth-proxy on spaces into argv, and fleet_auth.py inherits
# this process's env (MASTER, ADMIN_PASSWORD, S3_*, REVOKED_LOGINS).
set -eu
mode="$1"
port="$2"
case "$mode" in
  sites | all) set -- ;;
  golden) set -- --read-only ;;
  *) echo "serve.sh: unknown mode $mode" >&2; exit 2 ;;
esac
exec /opt/rclone/rclone serve webdav \
  --addr ":$port" \
  --baseurl "/$mode/" \
  --dir-cache-time 5s \
  --auth-proxy "/usr/local/bin/python3 -I /scripts/fleet_auth.py $mode" \
  "$@"
