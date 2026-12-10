#!/bin/sh
# Start actual-server with GoCardless consents that last up to 730 days.
#
# Actual asks GoCardless for max_access_valid_for_days (90) when it links a
# bank. UK banks also accept max_access_valid_for_days_reconfirmation (730) when
# the agreement sets "reconfirmation": true; the holder then reconfirms every 90
# days on a GoCardless page, which the bank-reconfirm CronJob does. Upstream
# issue: actualbudget/actual#9006 (closed, "needs votes").
#
# Two edits to the server bundle, applied at each start and skipped when
# already present (a container restart keeps its writable layer):
#   1. createRequisition asks for the reconfirmation maximum when the
#      institution lists reconfirmation_of_consent.
#   2. createAgreement sends reconfirmation: true when it asks for > 90 days.
# If GoCardless refuses, Actual's own fallback links with 90 days. If an
# upgrade moves the anchors, the server still starts unpatched and new links
# get 90 days; BankSyncConsentNotReconfirmable then fires after the next link.
#
# Usage: patch-actual.sh [app dir]   (default /app; then execs the server)
set -u
APP=${1:-/app}

for F in "$APP"/chunks/app-*.js "$APP"/node_modules/@actual-app/sync-server/build/chunks/app-*.js; do
  [ -f "$F" ] || continue
  if grep -q 'reconfirmation_of_consent") ? institution.max_access_valid_for_days_reconfirmation' "$F"; then
    echo "reconfirmation patch: already applied to $F"
    continue
  fi
  grep -q 'createRequisition' "$F" || continue
  sed -i \
    -e 's/accessValidForDays: institution\.max_access_valid_for_days,/accessValidForDays: institution.supported_features?.includes("reconfirmation_of_consent") ? institution.max_access_valid_for_days_reconfirmation : institution.max_access_valid_for_days,/' \
    -e 's/access_scope: accessScope$/access_scope: accessScope, ...(Number(accessValidForDays) > 90 ? { reconfirmation: true } : {})/' \
    "$F"
  if grep -q 'reconfirmation: true' "$F" && grep -q 'max_access_valid_for_days_reconfirmation' "$F"; then
    echo "reconfirmation patch: applied to $F"
  else
    echo "reconfirmation patch: ANCHORS NOT FOUND in $F; new bank links get 90-day consents"
  fi
done

[ "$#" -gt 0 ] && exit 0
cd "$APP" && exec node app.js
