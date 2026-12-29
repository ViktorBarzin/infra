#!/bin/sh
# Print AdGuard Home's query log, for a reader on the Flint itself:
#
#   sofia-agh-querylog                  the newest 1000 lookups
#   sofia-agh-querylog 'limit=500&older_than=2026-12-26T09:00:00Z'
#
# The argument is the query string of AGH's GET /control/querylog; the answer
# is its JSON ({"data": [...], "oldest": "<RFC 3339>"}, newest first; each
# entry has time, client, question.name, question.type, status, reason,
# upstream, elapsedMs). The log lives in AGH's memory only (5000 lookups,
# sofia-agh.yaml), so read it more often than that fills.
#
# GL runs AGH with --glinet, so its API takes no password, only GL's session
# cookie Admin-Token=<token>. AGH accepts the token when /tmp/gl_token_<token>
# exists and its first 4 bytes, a Unix time in native (little-endian) byte
# order, are less than an hour old. This makes such a token, uses it for one
# request and deletes it.
# Installed by scripts/sofia-flint/provision.sh as /usr/bin/sofia-agh-querylog.
set -eu
umask 077
token=sofia-agh-$(cat /proc/sys/kernel/random/uuid)
file=/tmp/gl_token_$token
trap 'rm -f "$file"' EXIT
t=$(date +%s)
printf '%b' "$(printf '\\0%03o\\0%03o\\0%03o\\0%03o' $((t & 255)) $((t >> 8 & 255)) $((t >> 16 & 255)) $((t >> 24 & 255)))" >"$file"
curl -fsS --max-time 30 -b "Admin-Token=$token" "http://127.0.0.1:3000/control/querylog?${1:-limit=1000}"
