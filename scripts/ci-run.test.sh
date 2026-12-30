#!/usr/bin/env bash
# Unit tests for scripts/ci-run (ADR-0064): when a Scheduled run or a Run now
# skips, which commit it applies, and when it posts to Slack. A fake kubectl
# keeps ConfigMaps in files and a throwaway bare repo stands in for Forgejo,
# so nothing touches the cluster or this checkout.
#
#   bash scripts/ci-run.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$HERE/ci-run"

fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $1"; }
bad() { fails=$((fails + 1)); echo "FAIL $1"; [ $# -gt 1 ] && printf '     %s\n' "${@:2}"; }
eq() { # name want got
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $(printf %q "$2")" "got:  $(printf %q "$3")"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
CMS="$T/cms"

# Fake kubectl: ConfigMaps as files, pods from $PODS (the same shape as
# scripts/renovate-rails.test.sh).
kc() {
  local verb=$3 name f j
  shift 3
  case "$verb" in
    create)
      j=$(cat); name=$(jq -r .metadata.name <<<"$j"); f="$CMS/$name"
      [ -e "$f" ] && { echo "Error: configmaps \"$name\" already exists" >&2; return 1; }
      printf '%s' "$j" >"$f" ;;
    get)
      if [ "$1" = pod ]; then
        case " ${PODS:-} " in *" $2 "*) echo "pod/$2" ;; esac; return 0
      fi
      [ ! -e "$CMS/$2" ] || cat "$CMS/$2" ;;
    patch)
      f="$CMS/$2"; [ -e "$f" ] || return 1
      local key; key=$(jq -r '.[0].path | ltrimstr("/data/")' <<<"$6")
      [ "$(jq -r --arg k "$key" '.data[$k]' "$f")" = "$(jq -r '.[0].value' <<<"$6")" ] || return 1
      jq --arg k "$key" --arg v "$(jq -r '.[1].value' <<<"$6")" '.data[$k] = $v' "$f" >"$f.tmp" && mv "$f.tmp" "$f" ;;
    delete) rm -f "$CMS/$2" ;;
    *) echo "fake kc: unexpected $verb $*" >&2; return 1 ;;
  esac
}
slack() { SLACKED=$1; }
WINDOW=closed
window_closed() { [ "$WINDOW" = closed ]; }
holder() { jq -r '.data.holder // empty' "$CMS/infra-apply-lock" 2>/dev/null; }

# "Forgejo": a repo with two commits; the pipeline's clone has only the first
# (the GitHub mirror lagging behind).
mkdir -p "$T/forgejo" && cd "$T/forgejo" || exit 1
git init -q -b master . && git config user.name H && git config user.email h@x
echo 1 >f && git add f && git commit -qm one && ONE=$(git rev-parse HEAD)
echo 2 >f && git commit -qam two && TWO=$(git rev-parse HEAD)
reset_ws() {
  cd "$T" && rm -rf "$CMS" "$T/ws"; mkdir -p "$CMS"
  git clone -q "file://$T/forgejo" "$T/ws" && cd "$T/ws" || exit 1
  git reset -q --hard "$ONE"
}
export CI_RUN_FORGEJO_URL="file://$T/forgejo"

# --- start -------------------------------------------------------------------
reset_ws
HOSTNAME=wp-s PODS=wp-s stage_start cron >/dev/null 2>&1
eq "start: a free lock is taken" "woodpecker/wp-s" "$(holder)"
eq "start: applies Forgejo master, not the lagging clone" "$TWO" "$(cat .run_sha)"
eq "start: HEAD is Forgejo master" "$TWO" "$(git rev-parse HEAD)"

reset_ws
echo '{"metadata":{"name":"infra-apply-lock"},"data":{"holder":"woodpecker/wp-push","pipeline":"https://ci/82/6400"}}' >"$CMS/infra-apply-lock"
eq "start: a Scheduled run skips (10) while a live pipeline holds the lock" "10" "$(HOSTNAME=wp-s PODS="wp-s wp-push" stage_start cron >/dev/null 2>&1; echo $?)"
eq "start: the lock stays with its holder" "woodpecker/wp-push" "$(holder)"
eq "start: a skipped run applies nothing" "no" "$([ -e .run_sha ] && echo yes || echo no)"
eq "start: a Run now waits for the lock, here until its 0 s wait ends" "1" "$(HOSTNAME=wp-n PODS="wp-n wp-push" RAILS_APPLY_LOCK_WAIT=0 stage_start manual >/dev/null 2>&1; echo $?)"
HOSTNAME=wp-s PODS="wp-s" stage_start cron >/dev/null 2>&1
eq "start: a lock whose holder's pod is gone is taken over" "woodpecker/wp-s" "$(holder)"

# A Run now waiting for the lock gives way to a newer Run now (infra#368):
# the newer one checks out master later, so it applies everything this one
# would, and this one stops holding an agent slot.
reset_ws
echo '{"metadata":{"name":"infra-apply-lock"},"data":{"holder":"woodpecker/wp-push","pipeline":"https://ci/1/9000"}}' >"$CMS/infra-apply-lock"
runs() { # number:status:PIPELINE:created ... -> a /pipelines answer
  local r n s p c out=""
  for r in "$@"; do
    IFS=: read -r n s p c <<<"$r"
    out+="{\"number\":$n,\"status\":\"$s\",\"event\":\"manual\",\"branch\":\"master\",\"variables\":{\"PIPELINE\":\"$p\"},\"created\":$c},"
  done
  echo "[${out%,}]"
}
wait_rc() { HOSTNAME=wp-n PODS="wp-n wp-push" CI_PIPELINE_CREATED=1000 RAILS_APPLY_LOCK_WAIT=0 stage_start manual >/dev/null 2>&1; echo $?; }
wp_api() { runs 9002:running:ci-run:1010 9001:running:ci-run:1000 9000:running:ci-run:900; }
eq "start: a waiting Run now gives way (10) to a newer live Run now" "10" "$(wait_rc)"
eq "start: says which Run now took over" "yes" "$(echo "$(HOSTNAME=wp-n PODS="wp-n wp-push" CI_PIPELINE_CREATED=1000 RAILS_APPLY_LOCK_WAIT=0 stage_start manual 2>&1; true)" | grep -q 'Run now #9002 started after this one' && echo yes)"
eq "start: the lock stays with its holder when a Run now gives way" "woodpecker/wp-push" "$(holder)"
wp_api() { runs 9002:pending:ci-run:1010; }
eq "start: a newer Run now still pending (no agent yet) also takes over" "10" "$(wait_rc)"
wp_api() { runs 9002:success:ci-run:1010 9000:running:ci-run:900; }
eq "start: a newer Run now that already ended does not take over; this one waits" "1" "$(wait_rc)"
wp_api() { runs 9002:running:registry-config-sync:1010; }
eq "start: another manual pipeline does not take over" "1" "$(wait_rc)"
wp_api() { runs 9002:running::1010; }
eq "start: a bare manual run (a Run now too) takes over" "10" "$(wait_rc)"
wp_api() { false; }
eq "start: Woodpecker unreadable -> keeps waiting" "1" "$(wait_rc)"
wp_api() { runs 9002:running:ci-run:1010; }
eq "start: no CI_PIPELINE_CREATED -> keeps waiting" "1" "$(HOSTNAME=wp-n PODS="wp-n wp-push" CI_PIPELINE_CREATED='' RAILS_APPLY_LOCK_WAIT=0 stage_start manual >/dev/null 2>&1; echo $?)"
rm -f "$CMS/infra-apply-lock"
HOSTNAME=wp-n PODS="wp-n" CI_PIPELINE_CREATED=1000 stage_start manual >/dev/null 2>&1
eq "start: a free lock is taken even when a newer Run now is live" "woodpecker/wp-n" "$(holder)"
unset -f wp_api runs wait_rc

reset_ws
WINDOW=open
eq "start: a Maintenance window skips (10)" "10" "$(HOSTNAME=wp-s PODS=wp-s stage_start manual >/dev/null 2>&1; echo $?)"
eq "start: no lock taken in a window" "" "$(holder)"
WINDOW=closed

reset_ws
CI_RUN_FORGEJO_URL="file://$T/nowhere" HOSTNAME=wp-s PODS=wp-s stage_start cron >/dev/null 2>&1
eq "start: a failed fetch releases the lock" "" "$(holder)"
eq "start: a failed fetch fails" "1" "$(CI_RUN_FORGEJO_URL="file://$T/nowhere" HOSTNAME=wp-s PODS=wp-s stage_start cron >/dev/null 2>&1; echo $?)"

# --- notify ------------------------------------------------------------------
reset_ws
SLACKED=""
printf 'a\nb\n' >.pending_stacks; printf 'a\nc\n' >.red_stacks
stage_notify >/dev/null
eq "notify: names only the stacks that newly failed" "c" "$(sed -n 's/^:red_circle: infra CI: \(.*\) failed to apply.*/\1/p' <<<"$SLACKED")"
eq "notify: marks the failure as reported" "yes" "$([ -e .notified ] && echo yes)"
SLACKED=""
printf 'a\n' >.red_stacks
stage_notify >/dev/null
eq "notify: a stack still failing from before posts nothing" "" "$SLACKED"

# --- newer -------------------------------------------------------------------
# Forgejo master gains a commit to stack s1 after the run checked out: s1 is
# left to the next run (a push no longer cancels a running pipeline, so this
# is what keeps a run from applying an older tree over a newer apply).
cd "$T/forgejo" || exit 1
mkdir -p stacks/s1 stacks/s2 && touch stacks/s1/terragrunt.hcl stacks/s2/terragrunt.hcl
echo a >stacks/s1/main.tf && echo a >stacks/s2/main.tf
git add stacks && git commit -qm "two stacks"
reset_ws
HOSTNAME=wp-s PODS=wp-s stage_start cron >/dev/null 2>&1
cd "$T/forgejo" && echo b >stacks/s1/main.tf && git commit -qam "s1: newer" && cd "$T/ws" || exit 1
eq "newer: a stack master changed after the checkout is skipped (0)" "0" "$(stage_newer s1 >/dev/null 2>&1; echo $?)"
eq "newer: says which commit" "yes" "$(stage_newer s1 2>&1 | grep -q 's1: newer' && echo yes)"
eq "newer: an unchanged stack is applied (1)" "1" "$(stage_newer s2 >/dev/null 2>&1; echo $?)"
echo verify >.rails_mode; echo s1 >.rails_stacks
eq "newer: a stack the rails verify in this run is applied: its bump must apply here (1)" "1" "$(stage_newer s1 >/dev/null 2>&1; echo $?)"
rm -f .rails_mode .rails_stacks
git remote set-url origin "file://$T/nowhere"
eq "newer: master unreadable -> applied from this run's tree (1)" "1" "$(stage_newer s1 >/dev/null 2>&1; echo $?)"

# The CI clone is shallow. Master then merges a branch forked before the run's
# shallow boundary: a commit older than the run, reached through that branch,
# is already in the run's tree and must not read as newer. Run #9316
# (2026-12-30) skipped 17 stacks that way and moved the marker past them.
cd "$T/forgejo" || exit 1
echo c >stacks/s2/main.tf && git commit -qam "s2: older than the run"
git branch -q side
echo x >f && git commit -qam x && echo y >f && git commit -qam y
git checkout -q side && echo s >side.txt && git add side.txt && git commit -qm "side: unrelated" && git checkout -q master
cd "$T" && rm -rf "$T/ws" && git clone -q --depth=2 "file://$T/forgejo" "$T/ws" && cd "$T/ws" || exit 1
git rev-parse HEAD >.run_sha
cd "$T/forgejo" && git merge -q --no-ff side -m "merge side" && cd "$T/ws" || exit 1
eq "newer: an old commit reached through a merged branch is not newer (1)" "1" "$(stage_newer s2 >/dev/null 2>&1; echo $?)"
cd "$T/forgejo" && echo d >stacks/s2/main.tf && git commit -qam "s2: newer" && cd "$T/ws" || exit 1
eq "newer: a shallow run still sees a real newer change (0)" "0" "$(stage_newer s2 >/dev/null 2>&1; echo $?)"

# --- audit -------------------------------------------------------------------
reset_ws
SLACKED=""
BASE=$(git rev-parse HEAD)
c() { git -c user.name="$1" -c user.email="$2" commit -q --allow-empty -m "$3"; }
c "Viktor Barzin" vbarzin@gmail.com "admin change"
c "Renovate Bot" renovate-bot@viktorbarzin.me "tv: bump"
c "Woodpecker CI" ci@viktorbarzin.me "state [CI SKIP]"
c root root@apply.wp-hsvc-1.woodpecker.svc.cluster.local "state(dbaas)"
stage_audit "$BASE" HEAD >/dev/null
eq "audit: admin, Renovate and CI commits post nothing" "" "$SLACKED"
c "Emil Barzin" emil.barzin@gmail.com "stremio: add a user"
c infra-agent infra-agent@viktorbarzin.me "fix the probe"
stage_audit "$BASE" HEAD >/dev/null
eq "audit: names each non-admin commit" "yes" "$(grep -q 'Emil Barzin: [0-9a-f]* stremio: add a user' <<<"$SLACKED" && grep -q 'infra-agent: [0-9a-f]* fix the probe' <<<"$SLACKED" && echo yes)"
eq "audit: and no other" "no" "$(grep -q 'admin change\|tv: bump' <<<"$SLACKED" && echo yes || echo no)"

# --- status: a Scheduled run reports its outcome ------------------------------
# A fake Pushgateway: curl records the method and body, and answers a GET
# with the metrics in $PGW_METRICS.
PGW_SENT="$T/pgw_sent"
curl() {
  local method=GET a
  for a in "$@"; do case "$a" in PUT | POST) method=$a ;; esac; done
  if [ "$method" = GET ]; then printf '%s\n' "${PGW_METRICS:-}"; return 0; fi
  { echo "$method ${*: -1}"; cat; } >"$PGW_SENT"
}
sent() { grep -E "^($1)( |\$)" "$PGW_SENT" | awk '{print $2}'; }
CI_PIPELINE_EVENT=cron
stage_status green >/dev/null
eq "status: green replaces the whole group" "PUT $PGW/metrics/job/infra-ci-status" "$(head -1 "$PGW_SENT")"
eq "status: green ends the streak and stamps success and finish" "0 0 yes" "$(sent infra_ci_red_streak) $(sent infra_ci_newest_red_pipeline) $([ "$(sent infra_ci_last_success_timestamp_seconds)" = "$(sent infra_ci_last_finished_timestamp_seconds)" ] && [ "$(sent infra_ci_last_success_timestamp_seconds)" -gt 1798000000 ] && echo yes)"
PGW_METRICS='infra_ci_last_success_timestamp_seconds{instance="",job="infra-ci-status"} 1.7984232e+09
infra_ci_red_streak{instance="",job="infra-ci-status"} 1
infra_ci_red_streak{instance="",job="other"} 7'
CI_PIPELINE_NUMBER=9004 stage_status red >/dev/null
eq "status: red adds to the streak and keeps the last success (POST)" "POST 2 9004 none" "$(head -1 "$PGW_SENT" | cut -d' ' -f1) $(sent infra_ci_red_streak) $(sent infra_ci_newest_red_pipeline) $(sent infra_ci_last_success_timestamp_seconds | grep -q . && echo kept || echo none)"
PGW_METRICS=""
CI_PIPELINE_NUMBER=9005 stage_status red >/dev/null
eq "status: red with no earlier report starts at 1" "1" "$(sent infra_ci_red_streak)"
rm -f "$PGW_SENT"
CI_PIPELINE_EVENT=manual stage_status red >/dev/null
eq "status: a Run now reports nothing" "no" "$([ -e "$PGW_SENT" ] && echo yes || echo no)"
CI_PIPELINE_EVENT=cron
curl() { return 7; }
eq "status: an unreachable Pushgateway never fails the run" "0" "$(stage_status green >/dev/null 2>&1; echo $?)"
unset -f curl

# --- reap: orphaned workspace claims -----------------------------------------
# Claims: wp-old (2 h, no pod), wp-used (2 h, a pod has it), wp-young (10 min,
# no pod), keep (not wp-*). The queue's oldest workflow was queued at $QUEUED.
NOW=$(date +%s)
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
DELETED="$T/deleted"
kc() {
  case "$3 $4" in
    "get pods") echo '{"items":[{"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"wp-used"}},{"emptyDir":{}}]}}]}' ;;
    "get pvc") jq -n --arg o "$(iso $((NOW - 7200)))" --arg y "$(iso $((NOW - 600)))" \
      '{items: [{metadata: {name: "wp-old", creationTimestamp: $o}}, {metadata: {name: "wp-used", creationTimestamp: $o}},
                {metadata: {name: "wp-young", creationTimestamp: $y}}, {metadata: {name: "keep", creationTimestamp: $o}}]}' ;;
    "delete pvc") echo "$5" >>"$DELETED" ;;
    *) echo "fake kc: unexpected $*" >&2; return 1 ;;
  esac
}
queue() { echo "{\"stats\":{},\"running\":$1,\"pending\":null,\"waiting_on_deps\":[]}"; }
wp_api() { queue '[]'; }
: >"$DELETED"; stage_reap >/dev/null
eq "reap: only an unreferenced wp- claim past 30 min, nothing queued" "wp-old" "$(paste -sd' ' "$DELETED")"
wp_api() { queue "[{\"id\":\"1\",\"created\":$((NOW - 7300))}]"; }
: >"$DELETED"; stage_reap >/dev/null
eq "reap: a claim made after a still-running workflow was queued is kept" "" "$(paste -sd' ' "$DELETED")"
wp_api() { queue "[{\"id\":\"1\",\"created\":$((NOW - 3600))}]"; }
: >"$DELETED"; stage_reap >/dev/null
eq "reap: a claim made before every running workflow was queued goes" "wp-old" "$(paste -sd' ' "$DELETED")"
wp_api() { return 22; }
: >"$DELETED"; stage_reap >/dev/null
eq "reap: queue unreadable -> nothing deleted, run not failed" "0 " "$(stage_reap >/dev/null 2>&1; echo $?) $(paste -sd' ' "$DELETED")"

echo
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
