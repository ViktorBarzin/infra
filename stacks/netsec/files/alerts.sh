#!/bin/sh
# netsec-alerts (stacks/netsec CronJob): every 15 minutes, posts Suricata malware
# and C2 alerts that involve one of our hosts to Alertmanager (lane=security,
# so Slack #alerts). The query (alerts.sql) builds the payload; Alertmanager
# dedupes by labels and resolves each alert 20 minutes after the last run that
# saw a hit.
set -eu
# The query is read-only, so it retries: ClickHouse runs as one Recreate
# replica, and a config change or node drain takes it away for about two
# minutes (8 times in 14 days to 2026-12-10, 18 minutes in all). Without the
# retry a run on that tick failed and raised CronJobFailingRepeatedly
# (2026-12-10 15:15). 200 s of retries plus one 30 s try fits the Job's 300 s.
payload=$(curl -fsS --max-time 30 \
  --retry 20 --retry-all-errors --retry-delay 10 --retry-max-time 200 \
  -H "X-ClickHouse-User: netsec_alerts" -H "X-ClickHouse-Key: ${NETSEC_ALERTS_PASSWORD}" \
  --data-binary @/etc/netsec-alerts/alerts.sql \
  "http://clickhouse.claude-sessions.svc.cluster.local:8123/?default_format=TSVRaw")
if [ "$payload" = "[]" ]; then
  echo "netsec-alerts: no home-host malware alerts in the last 25 min"
  exit 0
fi
curl -fsS --max-time 30 -H 'Content-Type: application/json' --data-binary "$payload" \
  http://prometheus-alertmanager.monitoring.svc.cluster.local:9093/api/v2/alerts
echo "netsec-alerts: posted $(printf '%s' "$payload" | grep -o '"alertname"' | wc -l) alert(s)"
