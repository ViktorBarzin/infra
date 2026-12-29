#!/bin/bash
# Entrypoint of the long-lived infra Renovate pod (stacks/renovate, Deployment
# renovate, 2026-12-29). Every RUN_EVERY_HOURS hours at minute RUN_AT_MINUTE
# (UTC; the hours must divide 24) it starts run-renovate.sh, which keeps the
# gates, the deadline and the Pushgateway metrics. Defaults 3 and 47 are the
# slots of the CronJob this replaced, 47 */3 * * *.
#
# Why a loop and not a CronJob: each Job pod mounted renovate-cache with a
# cold page cache, so a full run read about 62k blocks from the SAS mirror
# (docs/research/2026-12-29-r730-host-io/sas.md, row 6). This pod keeps the
# volume mounted, and the page cache it fills stays charged to its cgroup
# between runs. A new pod (image bump, node drain) starts cold once.
#
# The next slot is computed from the clock, so a restart never shifts the
# cadence and never starts a run at once. Arguments are passed to
# run-renovate.sh, and through it to renovate.
set -uo pipefail

period=$(( ${RUN_EVERY_HOURS:-3} * 3600 ))
offset=$(( ${RUN_AT_MINUTE:-47} * 60 ))
here=$(dirname "$0")

# The pod stops at once while it waits: sleep runs in the background, so the
# trap fires without waiting it out. During a run the trap waits for the run
# (bash defers traps until the foreground command ends), up to the pod's
# grace period.
trap 'exit 0' TERM INT

while :; do
  now=$(date +%s)
  next=$(( (now - offset) / period * period + period + offset ))
  echo "renovate-loop: next run at $(date -u -d "@$next" +%Y-%m-%dT%H:%M:%SZ)"
  sleep $(( next - now )) &
  wait $!
  "$here/run-renovate.sh" "$@"
done
