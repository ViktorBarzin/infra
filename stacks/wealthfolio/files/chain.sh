#!/bin/sh
# The wealthfolio chain: one run of the pg-sync sidecar's crond (ADR-0034).
#
#   [prices] -> copy SQLite to Postgres -> net worth to ha-sofia
#
# Usage: chain.sh [prices]
#   prices: first fetch current prices into Wealthfolio and wait until
#           today's values use them (refresh_prices.py). The crontab passes
#           it on weekdays in market hours.
#
# A failed price refresh still copies and posts: Wealthfolio then
# recalculated on cached quotes, which is what it has. A failed copy stops
# the chain, so HA never gets a total older than the mirror says.
# net_worth_to_ha.py posts only when HA's copy differs.
# Only a run in which every step succeeded pushes the heartbeat that the
# WealthfolioChainStale alert watches.
set -u

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] wealthfolio-chain: $*"; }

# One run at a time; a run that finds the previous one still going skips.
exec 9>/tmp/wealthfolio-chain.lock
if ! flock -n 9; then
  log "previous run still going, skipped"
  exit 0
fi

log "start${1:+ ($1)}"
ok=1
if [ "${1:-}" = prices ]; then
  python3 /chain/refresh_prices.py || { ok=0; log "price refresh failed, copying what Wealthfolio has"; }
fi
/scripts/sync.sh || { log "copy failed, stopped"; exit 1; }
python3 /chain/net_worth_to_ha.py || { log "net worth to HA failed"; exit 1; }

if [ "$ok" = 1 ]; then
  printf 'wealthfolio_chain_last_success_timestamp_seconds %s\n' "$(date +%s)" |
    curl -sS --max-time 10 --data-binary @- "$PUSHGATEWAY_URL/metrics/job/wealthfolio-chain" ||
    log "heartbeat push failed"
fi
log "done"
[ "$ok" = 1 ]
