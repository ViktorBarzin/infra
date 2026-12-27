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

echo
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
