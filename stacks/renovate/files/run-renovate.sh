#!/bin/bash
# Runs Renovate once for stacks/renovate (2026-10-10): the entrypoint of the
# renovate-apps and renovate-cloud-apps CronJobs, and what the infra pod's
# renovate-loop.sh starts on every slot. Optionally stops Renovate after the
# first automerge or at a deadline (see below), then records the outcome in
# Pushgateway:
#   renovate_last_run_timestamp_seconds      every run
#   renovate_last_run_exit_code              every run (0 ok, 1 renovate error or a repository
#                                            aborted with external-host-error, 75 skipped:
#                                            the last bump not handled yet, control plane
#                                            not calm, or rails hold cool-down; 143 or 137
#                                            stopped at RENOVATE_DEADLINE)
#   renovate_last_run_duration_seconds       every run
#   renovate_last_success_timestamp_seconds  only when renovate exited 0
# POST (not PUT) replaces only the metrics named in the body, so a failed run
# leaves the previous success timestamp in place for the liveness alert.
# Uses node (always present in renovate/renovate) so the script does not depend
# on curl being in the image.
# RENOVATE_INSTANCE (default "infra") is the Pushgateway instance label. The
# RenovateNotSucceeding alert reads instance="infra" only, so a hand-started
# test run sets another value (e.g. "dryrun") and does not count as a success.
set -uo pipefail

PGW="${PUSHGATEWAY_URL:-http://prometheus-prometheus-pushgateway.monitoring:9091}"
GROUP="${PGW}/metrics/job/renovate/instance/${RENOVATE_INSTANCE:-infra}"
start=$(date +%s)

push() { # $1 = exposition-format body
  node -e '
    const [url, body] = process.argv.slice(1);
    fetch(url, { method: "POST", body, headers: { "Content-Type": "text/plain; version=0.0.4" } })
      .then(r => { if (!r.ok) { console.error("pushgateway HTTP", r.status); process.exit(1); } })
      .catch(e => { console.error("pushgateway", e.message); process.exit(1); });
  ' "$GROUP" "$1" || echo "WARN: Pushgateway push failed" >&2
}

record() { # $1 = exit code to record
  local now; now=$(date +%s)
  local body
  body="# TYPE renovate_last_run_timestamp_seconds gauge
renovate_last_run_timestamp_seconds ${now}
# TYPE renovate_last_run_exit_code gauge
renovate_last_run_exit_code $1
# TYPE renovate_last_run_duration_seconds gauge
renovate_last_run_duration_seconds $((now - start))
"
  if [ "$1" -eq 0 ]; then
    body="${body}# TYPE renovate_last_success_timestamp_seconds gauge
renovate_last_success_timestamp_seconds ${now}
"
  fi
  push "$body"
}

# One bump at a time (ADR-0064). An infra push starts nothing: the hourly
# Scheduled run applies a bump, and the Renovate rails (scripts/renovate-rails
# in the infra repo) gate, snapshot and apply it, then hand it to a verify
# pipeline. Skip this run while a Renovate commit on infra master is not
# handled yet, that is, while the rails marker (ConfigMap
# woodpecker/renovate-rails, key last_handled) does not contain it. The rails
# move the marker when they hand the bump to its verify pipeline, so a new
# bump may overlap the previous one's 10-minute verify, as it could before.
# A bump lands at about :50 and the :00 run applies it, so this holds Renovate to
# about one bump an hour, and the cluster has the rest of that hour to settle
# after each upgrade (Viktor asked for fewer upgrades at a time on
# 2026-10-11 after outages on the shared host). Fails closed: no answer
# means no run (RenovateNotSucceeding fires if that lasts 13 hours).
# Enabled when RAILS_MARKER_CHECK=1 (the infra pod, whose service account
# may read that one ConfigMap). Forgejo's compare API answers which commits
# master has past the marker; the repo is public, so it needs no token.
if [ "${RAILS_MARKER_CHECK:-0}" = 1 ]; then
  SA=${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}
  unhandled=$(NODE_EXTRA_CA_CERTS="$SA/ca.crt" node -e '
    const fs = require("fs");
    const [api, forgejo, email, sa] = process.argv.slice(1);
    const token = fs.readFileSync(`${sa}/token`, "utf8").trim();
    fetch(`${api}/api/v1/namespaces/woodpecker/configmaps/renovate-rails`, { headers: { Authorization: `Bearer ${token}` } })
      .then(r => r.ok ? r.json() : Promise.reject(new Error("ConfigMap woodpecker/renovate-rails: HTTP " + r.status)))
      .then(cm => {
        const marker = (cm.data || {}).last_handled;
        if (!marker) throw new Error("ConfigMap woodpecker/renovate-rails has no last_handled");
        return fetch(`${forgejo}/api/v1/repos/viktor/infra/compare/${marker}...master`);
      })
      .then(r => r.ok ? r.json() : Promise.reject(new Error("Forgejo compare: HTTP " + r.status)))
      .then(c => console.log((c.commits || []).filter(x => ((x.commit || {}).author || {}).email === email).length))
      .catch(e => { console.error("rails marker:", e.message); console.log("error"); });
  ' "${KUBERNETES_API:-https://kubernetes.default.svc}" "${FORGEJO_URL:-http://forgejo.forgejo.svc.cluster.local}" "${RENOVATE_GIT_EMAIL:-renovate-bot@viktorbarzin.me}" "$SA")
  if [ "$unhandled" != "0" ]; then
    echo "A Renovate commit on infra master is not handled by the rails yet, or the marker cannot be read (${unhandled}); skipping this run"
    record 75
    exit 0
  fi
fi

# Calm gate: skip while the control plane is struggling, because applies then
# time out and the rails can revert a good bump for a slow cluster. Busy means
# etcd WAL fsync p99 over 10 minutes above CALM_MAX_FSYNC seconds (default
# 0.5), or EtcdWalFsyncSlow / EtcdBackendCommitSlow firing. On 2026-10-11 the
# p99 reached 7.8 s while other workloads overloaded the Proxmox host. Fails
# closed: no answer from Prometheus means no run (RenovateNotSucceeding fires
# if that lasts 13 hours).
calm=$(node -e '
  const [base, maxFsync] = process.argv.slice(1);
  const q = s => fetch(`${base}/api/v1/query?query=${encodeURIComponent(s)}`)
    .then(r => r.ok ? r.json() : Promise.reject(new Error("HTTP " + r.status)))
    .then(j => { const v = j.data && j.data.result && j.data.result[0]; return v ? Number(v.value[1]) : 0; });
  Promise.all([
    q("histogram_quantile(0.99, sum by (le) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[10m])))"),
    q("count(ALERTS{alertstate=\"firing\",alertname=~\"EtcdWalFsyncSlow|EtcdBackendCommitSlow\"})"),
  ]).then(([f, a]) => {
    if (Number.isNaN(f)) return console.log("no-etcd-data");
    console.log(f > Number(maxFsync) || a > 0 ? `etcd fsync p99 ${f.toFixed(3)}s, etcd alerts firing ${a}` : "calm");
  }).catch(e => console.log("prometheus unreachable: " + e.message));
' "${PROMETHEUS_URL:-http://prometheus-server.monitoring}" "${CALM_MAX_FSYNC:-0.5}")
if [ "$calm" != "calm" ]; then
  echo "Control plane not calm (${calm}); skipping this run"
  record 75
  exit 0
fi

# Hold cool-down: when the Woodpecker rails held a bump (upgrade gate blocked
# or the pre-upgrade snapshot failed; scripts/renovate-rails in the infra repo)
# within the last RAILS_HOLD_COOLDOWN seconds, skip this run, so Renovate does
# not push the same bump into a blocked gate every 30 minutes. The rails write
# renovate_rails_hold_timestamp_seconds to Pushgateway (job renovate-rails).
# An unreachable Pushgateway does not block the run.
age=$(node -e '
  const [base] = process.argv.slice(1);
  fetch(`${base}/api/v1/metrics`)
    .then(r => r.ok ? r.json() : Promise.reject(new Error("HTTP " + r.status)))
    .then(j => {
      const g = (j.data || []).find(x => x.labels && x.labels.job === "renovate-rails");
      const m = g && g.renovate_rails_hold_timestamp_seconds;
      const v = m && m.metrics && m.metrics[0] && Number(m.metrics[0].value);
      console.log(v ? Math.round(Date.now() / 1000 - v) : "none");
    })
    .catch(e => { console.error("pushgateway", e.message); console.log("none"); });
' "$PGW")
if [ "$age" != "none" ] && [ "$age" -lt "${RAILS_HOLD_COOLDOWN:-7200}" ] 2>/dev/null; then
  echo "The rails held a bump ${age}s ago; skipping this run (cool-down ${RAILS_HOLD_COOLDOWN:-7200}s)"
  record 75
  exit 0
fi

# CVE-first ordering (CVE_PRIORITY=1, set on the infra job only,
# 2026-11-04). cve-priority.js reads Trivy's fixable Critical/High findings
# from Prometheus and prints packageRules that give each affected image (and
# Helm charts in the affected namespaces' stacks) a prPriority equal to its
# CVE count, so the pending patch or minor update with the most fixable CVEs
# lands first. Images with a CVE on CISA's known-exploited list go ahead of
# every count (2026-12-21). Still one bump per run. When Prometheus does not answer it
# prints nothing and Renovate keeps its usual order.
if [ "${CVE_PRIORITY:-0}" = 1 ]; then
  cve_rules=$(node "$(dirname "$0")/cve-priority.js" "${PROMETHEUS_URL:-http://prometheus-server.monitoring}")
  if [ -n "$cve_rules" ]; then
    export RENOVATE_PACKAGE_RULES="$cve_rules"
  fi
fi

# Pending-fix signal (2026-11-10). With CVE_PRIORITY=1 Renovate also writes
# its report (every dependency with its pending updates), and after a run
# that exited 0, cve-fix-pending.js pushes the updates that would touch an
# image with fixable CVEs to Pushgateway (job renovate-cve-fix) for the
# UpgradeFixNotLanded alert. A failure there is logged and does not fail the
# run; RenovateCveFixSignalStale fires if it keeps failing.
REPORT_PATH=/tmp/renovate-report.json
if [ "${CVE_PRIORITY:-0}" = 1 ]; then
  rm -f "$REPORT_PATH"
  export RENOVATE_REPORT_TYPE=file RENOVATE_REPORT_PATH="$REPORT_PATH"
fi

# Optional stop after the first automerge (RENOVATE_STOP_AFTER_AUTOMERGE=1).
# Once a branch is automerged, Renovate logs "Restarting repository job after
# automerge result" and runs the whole repository job again. With
# prCommitsPerRunLimit=1 that second pass lands nothing, but it is the pass
# that rewrites the Dependency Dashboard issue and the repository cache.
# On 2026-10-11 Woodpecker step pods (tier-3-edge) preempted the then
# tier-4-aux Renovate pod in that window twice, so this stop was turned on
# by default; it also kept the dashboard from ever refreshing. The default
# is now to let the run finish. The pod takes its namespace's priority class
# (nice-to-have), which ci step pods can preempt, so set it to 1 to go back
# to stopping if preemptions return. RENOVATE_STOP_GRACE (default 20 s) bounds the wait after
# SIGTERM before SIGKILL. Output is still passed through line by line.
#
# Deadline (RENOVATE_DEADLINE seconds, unset means none; 2026-12-29). The
# infra job runs in a long-lived pod (renovate-loop.sh), which has no Job
# activeDeadlineSeconds, so a hung run would block every later slot. At the
# deadline the timer sends SIGTERM to Renovate's process group and SIGKILL
# after RENOVATE_STOP_GRACE; Renovate's signal exit status (143 or 137) is
# recorded, so the run counts as failed. The timer has its own process group
# and is killed when Renovate ends first, so it never outlives the run.
#
# External host errors: when a host Renovate depends on (GitHub, a registry,
# Forgejo) fails, Renovate aborts that repository, logs "Repository finished"
# with "result": "external-host-error", and still exits 0. The loop flags that
# line and the run is recorded as a failure (1), so RenovateNotSucceeding
# sees a run that did nothing.
fifo=$(mktemp -u /tmp/run-renovate.XXXXXX)
mkfifo "$fifo"
# Job control gives Renovate its own process group, so the signals below also
# reach its git child processes.
set -m
renovate "$@" >"$fifo" 2>&1 &
pid=$!
timer=
if [ -n "${RENOVATE_DEADLINE:-}" ]; then
  (
    sleep "$RENOVATE_DEADLINE"
    echo "run-renovate: still running at the ${RENOVATE_DEADLINE}s deadline; stopping Renovate"
    kill -TERM -- "-$pid" 2>/dev/null
    sleep "${RENOVATE_STOP_GRACE:-20}"
    kill -KILL -- "-$pid" 2>/dev/null
  ) &
  timer=$!
fi
set +m
stopped=0
host_error=0
while IFS= read -r line || [ -n "$line" ]; do
  printf '%s\n' "$line"
  [[ "$line" == *'"result": "external-host-error"'* ]] && host_error=1
  if [ "${RENOVATE_STOP_AFTER_AUTOMERGE:-0}" = 1 ] && [ "$stopped" = 0 ] && [[ "$line" == *"Restarting repository job after automerge result"* ]]; then
    stopped=1
    echo "run-renovate: one bump landed; stopping Renovate before its post-automerge restart (prCommitsPerRunLimit=1 skips every branch in it)"
    kill -TERM -- "-$pid" 2>/dev/null
    (
      sleep "${RENOVATE_STOP_GRACE:-20}"
      kill -KILL -- "-$pid" 2>/dev/null
    ) >/dev/null 2>&1 &
    break
  fi
done <"$fifo"
if [ "$stopped" = 1 ]; then
  # Keep draining so a Renovate still writing on its way out does not block.
  cat "$fifo" >/dev/null 2>&1 &
fi
wait "$pid"
rc=$?
[ -n "$timer" ] && kill -- "-$timer" 2>/dev/null
rm -f "$fifo"
[ "$stopped" = 1 ] && rc=0
if [ "$host_error" = 1 ] && [ "$rc" = 0 ]; then
  echo "run-renovate: a repository aborted with external-host-error; recording the run as failed"
  rc=1
fi
if [ "${CVE_PRIORITY:-0}" = 1 ] && [ "$rc" = 0 ] && [ "$stopped" = 0 ]; then
  if [ -s "$REPORT_PATH" ]; then
    node "$(dirname "$0")/cve-fix-pending.js" "$REPORT_PATH" "${PROMETHEUS_URL:-http://prometheus-server.monitoring}" "$PGW" ||
      echo "WARN: cve-fix-pending failed; the pending-fix metrics keep their last values" >&2
  else
    echo "WARN: Renovate wrote no report at $REPORT_PATH; pending-fix metrics not updated" >&2
  fi
fi
record "$rc"
exit "$rc"
