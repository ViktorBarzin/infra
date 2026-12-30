#!/bin/bash
# netsec-technitium (a Loop task in the netsec-agh pod, stacks/netsec, every
# 6 hours): copies new rows of Technitium's Postgres query log into
# netsec.technitium with
# technitium_pull.sql, then pushes its freshness to Pushgateway for
# NetsecTechnitiumStale. The 90 days that existed on 2026-11-11 were
# backfilled once as the ClickHouse admin (docs/runbooks/network-ids.md,
# "Technitium query log"); this job only follows the tail.
#
# Every 6 hours since 2026-12-27 (every 15 minutes before; Viktor, R730
# disk-operations plan). Postgres keeps one day (maxLogDays=1 in
# stacks/technitium), so a run must copy everything since the last one: it
# copies CHUNK rows at a time and goes on while a window comes back full.
# Measured 2026-12-07..27: 0.25-0.6 M Technitium rows a day, at most 36,614
# in one hour, except 2026-12-16 with 6.6 M (2.2 M at 01:00 and 2.6 M at
# 02:00 UTC, a PTR flood) and 5.9 M in its worst 6 hours.
set -euo pipefail

OVERLAP=20000   # rows re-checked below the newest copied dlid: about an hour
CHUNK=500000    # rows per INSERT; about 68 MB uncompressed at ~135 B a row
MAX_ROUNDS=16   # 8 M rows a run, over the 5.9 M of the busiest 6 hours. A run
                # writes at most ~1.1 GB, under netsec_writer's 4 GB hourly
                # quota, which Vector shares. A bigger backlog continues on the
                # next run.

ch() { clickhouse-client --host "$CH_HOST" --user netsec_writer --password "$NETSEC_WRITER_PASSWORD" "$@"; }

# Wait out a ClickHouse restart before the first query. ClickHouse runs as one
# Recreate replica, and a config change or node drain takes it away for about
# two minutes (8 times in 14 days to 2026-12-10). The CronJob's two retries
# come seconds apart and all fell inside one such restart on 2026-12-10 15:15,
# raising CronJobFailingRepeatedly. Up to 240 s here.
for _ in $(seq 24); do
  ch --connect_timeout 5 -q "SELECT 1" >/dev/null 2>&1 && break
  sleep 10
done

total=0
for round in $(seq "$MAX_ROUNDS"); do
  wm=$(ch -q "SELECT max(dlid) FROM netsec.technitium")
  if [ "$wm" = 0 ]; then
    echo "netsec.technitium is empty: run the backfill in docs/runbooks/network-ids.md first"
    exit 1
  fi
  lo=$(( wm > OVERLAP ? wm - OVERLAP : 0 ))
  hi=$(( wm + CHUNK ))

  ch --param_pw="$PG_PASSWORD" --param_lo="$lo" --param_hi="$hi" --queries-file /scripts/technitium_pull.sql

  read -r newest_dlid newest_ts copied <<<"$(ch --format TSV -q "SELECT max(dlid), toUnixTimestamp(max(ts)), countIf(dlid > $wm) FROM netsec.technitium WHERE dlid > $lo")"
  total=$(( total + copied ))
  echo "round $round: copied=$copied newest_dlid=$newest_dlid newest_ts=$newest_ts"
  # A window that ends short of hi reached the tail (rows from the last minute
  # wait for the next run). 1,000 allows for gaps in the dlid sequence.
  if [ $(( newest_dlid + 1000 )) -lt "$hi" ]; then
    break
  fi
done
echo "copied=$total in $round round(s)"

# No "# TYPE" lines, as in claude-sessions' backup.sh.
cat > /tmp/metrics <<METRICS
netsec_technitium_pull_last_success_timestamp $(date -u +%s)
netsec_technitium_newest_row_timestamp $newest_ts
netsec_technitium_rows_copied $total
METRICS
wget -qO- --post-file=/tmp/metrics "$PUSHGATEWAY/metrics/job/netsec-technitium" >/dev/null
