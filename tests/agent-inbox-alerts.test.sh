#!/usr/bin/env bash
# Checks the agent inbox alerts offline: the "Agent inbox" alert group in
# stacks/monitoring (alert_rules/agent-inbox.yaml) passes `promtool check
# rules` and tests/agent-inbox-alerts/alerts.test.yml. AgentInboxUndelivered
# fires 5 minutes after the oldest undelivered message passes 15 minutes
# (agent-inbox spec ops.undelivered-alert); AgentInboxDown fires after 10
# minutes of agent_inbox_up at 0 or absent.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${AGENT_INBOX_PROM_IMAGE:-prom/prometheus:v3.17.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Agent inbox")" || exit 1
cp "$RULES" "$TMP/agent-inbox.rules.yml"
cp "$HERE/tests/agent-inbox-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules agent-inbox.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: agent-inbox-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
