#!/usr/bin/env bash
# t3-active-threads <user>: print the top-level T3 threads of <user> that have
# a live run, one id per line; nothing when none. The query is t3-update's busy
# gate (ACTIVE_THREADS_SQL in t3-user-service.sh), read as the owner, read-only.
# Exits non-zero when the database cannot be read, so callers fail closed.
#
# Installed on a T3 Linked environment by playbooks/tasks/physical-node-agent.yml.
# `homelab precision off` and the maintenance window's end run it over ssh to
# tell whether an agent is still working on the Precision (ADR-0071).
set -euo pipefail
u="${1:?usage: t3-active-threads <user>}"
# shellcheck source=scripts/t3-user-service.sh
. /usr/local/lib/t3-user-service.sh
id -u "$u" >/dev/null
db="$(t3u_db "$u")"
# No database yet: this T3 never ran, so nothing runs.
[ -f "$db" ] || exit 0
runuser -u "$u" -- sqlite3 -batch -noheader "file:$db?mode=ro" "$ACTIVE_THREADS_SQL"
