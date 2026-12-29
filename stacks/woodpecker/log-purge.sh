#!/bin/sh
# Nightly Woodpecker pipeline purge. Woodpecker keeps every pipeline and its
# step logs forever (upstream issue #1068); deleting a pipeline deletes its
# logs (v3+). For every repo on the server this runs
#   woodpecker-cli pipeline purge --older-than $OLDER_THAN --keep-min $KEEP_MIN
# which deletes pipelines created before now-$OLDER_THAN, except each repo's
# newest $KEEP_MIN by number. Running or pending pipelines answer 422 and are
# skipped. Defined in log_purge.tf; set DRY_RUN=1 to list without deleting.
set -eu

API="$WOODPECKER_SERVER/api"
CLI="${WOODPECKER_CLI:-/tools/woodpecker-cli}"
DRY=""
[ "${DRY_RUN:-0}" = "1" ] && DRY="--dry-run"

# Every repo on the server, both forges. GET /api/repos is the admin list;
# /api/user/repos would return only the token owner's own repos. Pages of 50.
: > /tmp/repos
page=1
while :; do
  body=$(curl -sf -H "Authorization: Bearer $WOODPECKER_TOKEN" "$API/repos?page=$page&perPage=50")
  [ "$(printf '%s' "$body" | jq 'length')" -gt 0 ] || break
  printf '%s' "$body" | jq -r '.[] | "\(.id) \(.full_name)"' >> /tmp/repos
  page=$((page + 1))
done
repos=$(wc -l < /tmp/repos)
if [ "$repos" -eq 0 ]; then
  echo "ERROR: GET /api/repos listed no repos"
  exit 1
fi

deleted=0
failed=0
while read -r id name; do
  if "$CLI" --log-level debug pipeline purge --older-than "$OLDER_THAN" \
      --keep-min "$KEEP_MIN" $DRY "$id" > /tmp/out 2>&1; then
    rc=0
  else
    rc=$?
  fi
  # One debug line per pipeline it deletes (or would delete, in a dry run);
  # a 422 is logged at error level and the CLI moves on.
  tried=$(grep -c 'pipelines from repo' /tmp/out || true)
  errors=$(grep -c '"level":"error"' /tmp/out || true)
  deleted=$((deleted + tried - errors))
  if [ "$rc" -ne 0 ]; then
    failed=$((failed + 1))
    echo "FAILED repo $id $name (exit $rc):"
    grep -v '"level":"debug"' /tmp/out | tail -5
  elif [ "$tried" -gt 0 ]; then
    echo "repo $id $name: ${DRY:+would delete }$((tried - errors)) pipelines, $errors skipped"
  fi
done < /tmp/repos
echo "Done: $repos repos, $deleted pipelines ${DRY:+would be }deleted, $failed repos failed"

[ -n "$DRY" ] && exit 0

# POST replaces only the metrics it sends, so a failed run keeps the previous
# last-success timestamp and WoodpeckerLogPurgeStale can age it.
now=$(date +%s)
{
  echo "woodpecker_log_purge_repos $repos"
  echo "woodpecker_log_purge_repos_failed $failed"
  echo "woodpecker_log_purge_pipelines_deleted $deleted"
  echo "woodpecker_log_purge_last_run_timestamp_seconds $now"
  [ "$failed" -eq 0 ] && echo "woodpecker_log_purge_last_success_timestamp_seconds $now"
} | curl -sf --data-binary @- "$PUSHGATEWAY_URL/metrics/job/woodpecker-log-purge"

[ "$failed" -eq 0 ]
