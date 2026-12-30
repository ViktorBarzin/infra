#!/usr/bin/env bash
# Checks scripts/tg-plan-gate.sh, which scripts/tg sources: a non-interactive
# apply plans first and runs the apply only when the plan has changes, so an
# unchanged stack writes no new state (OpenTofu rewrites any state whose
# check_results it reorders, opentofu#4870, and saves refresh-only drift).
# When it has changes, the apply applies the saved plan, so OpenTofu plans once.
# A fake terragrunt records each call and answers plan with FAKE_PLAN_RC.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

mkdir -p "$T/bin" "$T/tmp"
# The fake writes the file a `plan -out=` names, and records in $FAKE_LOG.saved
# each saved plan an apply is given: its mode, its directory's mode, its path.
# FAKE_STALE answers a saved plan the way OpenTofu does when another apply
# wrote the state after the plan.
cat > "$T/bin/terragrunt" <<'FAKE'
#!/bin/sh
echo "$*" >> "$FAKE_LOG"
echo "output of $1"
last=
for a in "$@"; do
  case "$a" in -out=*) echo "encrypted plan" > "${a#-out=}" ;; esac
  last=$a
done
case " $* " in
  *" plan "*) exit "${FAKE_PLAN_RC:-0}" ;;
  *" apply "*)
    if [ -f "$last" ]; then
      echo "$(stat -c %a "$last") $(stat -c %a "$(dirname "$last")") $last" >> "$FAKE_LOG.saved"
      if [ -n "${FAKE_STALE:-}" ]; then
        echo "Error: Saved plan is stale" >&2 # OpenTofu prints errors on stderr
        exit 1
      fi
      exit "${FAKE_APPLY_RC:-0}"
    fi
    exit "${FAKE_PLAIN_APPLY_RC:-${FAKE_APPLY_RC:-0}}" ;;
esac
FAKE
chmod +x "$T/bin/terragrunt"

# run <args...>: source the gate and run one apply through it; rc in $T/rc.
run() {
  rm -f "$T/log" "$T/log.saved"
  env PATH="$T/bin:$PATH" TMPDIR="$T/tmp" FAKE_LOG="$T/log" LOCK_TIMEOUT=5m "${ENVS[@]}" bash -c '
    . "$1"; shift
    tg_run "$@"' _ "$HERE/scripts/tg-plan-gate.sh" "$@" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
calls() { [ -f "$T/log" ] && wc -l < "$T/log" || echo 0; }
# plans: how many times OpenTofu planned. An apply that is not given a saved
# plan plans again before it applies.
plans() { grep -c -e '^plan ' -e '^apply [^/]*$' "$T/log"; }
saved() { awk '{ print $3 }' "$T/log.saved" 2>/dev/null; }
no_tmp_left() { [ -z "$(ls -A "$T/tmp")" ]; }

ENVS=(FAKE_PLAN_RC=0)
run apply --non-interactive
check "no changes: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "no changes: only a plan runs" '[ "$(calls)" = 1 ] && grep -q "^plan --non-interactive" "$T/log"'
check "no changes: plan asks for a detailed exit code, no input, the lock wait" 'grep -q -- "-detailed-exitcode" "$T/log" && grep -q -- "-input=false" "$T/log" && grep -q -- "-lock-timeout=5m" "$T/log"'
check "no changes: says the apply was skipped" 'grep -q "apply skipped" "$T/out"'
check "no changes: the plan file is gone" 'no_tmp_left'

ENVS=(FAKE_PLAN_RC=2)
run apply --non-interactive
check "changes: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "changes: OpenTofu plans once" '[ "$(plans)" = 1 ]'
check "changes: the auto-approved apply applies the saved plan" 'f=$(saved) && [ -n "$f" ] && [ "$(calls)" = 2 ] && grep -q -- "^plan .*-out=$f" "$T/log" && sed -n 2p "$T/log" | grep -qx -- "apply -auto-approve --non-interactive -lock-timeout=5m $f"'
check "changes: the plan file is mode 600 in a mode 700 directory" 'read -r fm dm _ < "$T/log.saved" && [ "$fm" = 600 ] && [ "$dm" = 700 ]'
check "changes: the plan file is gone after the run" 'no_tmp_left'

ENVS=(FAKE_PLAN_RC=2 FAKE_APPLY_RC=1)
run apply --non-interactive
check "failed apply: its exit code comes back, no second apply" '[ "$(cat "$T/rc")" = 1 ] && [ "$(calls)" = 2 ]'
check "failed apply: the plan file is gone" 'no_tmp_left'

# Stale: another apply wrote the state between the plan and the apply, and
# OpenTofu refuses the saved plan. The normal apply then plans again under the
# state lock, as every apply did before the gate saved its plan.
ENVS=(FAKE_PLAN_RC=2 FAKE_STALE=1)
run apply --non-interactive
check "stale plan: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "stale plan: falls back to the normal auto-approved apply" '[ "$(calls)" = 3 ] && sed -n 3p "$T/log" | grep -qx -- "apply -auto-approve --non-interactive -lock-timeout=5m"'
check "stale plan: says why it plans again" 'grep -q "saved plan is stale" "$T/out"'
check "stale plan: the plan file is gone" 'no_tmp_left'
ENVS=(FAKE_PLAN_RC=2 FAKE_STALE=1 FAKE_PLAIN_APPLY_RC=1)
run apply --non-interactive
check "stale plan, failed fallback: its exit code comes back" '[ "$(cat "$T/rc")" = 1 ] && [ "$(calls)" = 3 ]'

ENVS=(FAKE_PLAN_RC=1)
run apply --non-interactive
check "failed plan: exits non-zero, no apply" '[ "$(cat "$T/rc")" = 1 ] && [ "$(calls)" = 1 ]'
check "failed plan: the plan file is gone" 'no_tmp_left'

ENVS=(FAKE_PLAN_RC=0)
run apply --non-interactive -target=module.x
check "-target: no gate, applies directly" '[ "$(calls)" = 1 ] && grep -q "^apply -auto-approve --non-interactive -target=module.x" "$T/log"'
run apply --non-interactive -replace=a.b
check "-replace: no gate" '[ "$(calls)" = 1 ] && grep -q "^apply " "$T/log"'
run apply --non-interactive -destroy
check "-destroy: no gate" '[ "$(calls)" = 1 ] && grep -q "^apply " "$T/log"'
touch "$T/saved.tfplan"
run apply --non-interactive "$T/saved.tfplan"
check "saved plan file: no gate" '[ "$(calls)" = 1 ] && grep -q "^apply .*saved.tfplan" "$T/log"'
run apply
check "interactive apply: no gate, no auto-approve" '[ "$(calls)" = 1 ] && grep -q "^apply -lock-timeout=5m$" "$T/log"'
run plan
check "plan: passes through with the lock wait" '[ "$(calls)" = 1 ] && grep -q "^plan -lock-timeout=5m$" "$T/log"'
run init -upgrade
check "init: passes through without the lock wait" '[ "$(calls)" = 1 ] && grep -q "^init -upgrade$" "$T/log"'

# TG_APPLY_LOG: scripts/tg-after-apply reads what the apply changed from it.
ENVS=(FAKE_PLAN_RC=2 TG_APPLY_LOG="$T/apply.log")
rm -f "$T/apply.log"; run apply --non-interactive
check "TG_APPLY_LOG: holds the apply's output, not the gate's plan" 'grep -qx "output of apply" "$T/apply.log" && ! grep -q "output of plan" "$T/apply.log"'
check "TG_APPLY_LOG: the output still reaches stdout" 'grep -qx "output of apply" "$T/out"'
ENVS=(FAKE_PLAN_RC=2 FAKE_APPLY_RC=1 TG_APPLY_LOG="$T/apply.log")
rm -f "$T/apply.log"; run apply --non-interactive
check "TG_APPLY_LOG: a failed apply's exit code survives the copy" '[ "$(cat "$T/rc")" = 1 ] && [ -s "$T/apply.log" ]'
ENVS=(TG_APPLY_LOG="$T/apply.log")
rm -f "$T/apply.log"; run destroy
check "TG_APPLY_LOG: an interactive destroy is copied too" 'grep -qx "output of destroy" "$T/apply.log"'
rm -f "$T/apply.log"; run plan
check "TG_APPLY_LOG: a plan is not copied" '[ ! -s "$T/apply.log" ]'

ENVS=(FAKE_PLAN_RC=0 TG_PLAN_GATE=0)
run apply --non-interactive
check "TG_PLAN_GATE=0: applies without planning" '[ "$(calls)" = 1 ] && grep -q "^apply -auto-approve" "$T/log"'

# On an apply of a saved plan terragrunt drops the arguments that start with
# -var, so a separate "-var", "name=value" pair leaves the value behind and
# OpenTofu fails the apply with "Too many command line arguments".
check "terragrunt.hcl files pass each variable as one -var=name=value token" \
  '! grep -rn --include=terragrunt.hcl -E "^[^#]*\"-var(-file)?\"[[:space:]]*," "$HERE/terragrunt.hcl" "$HERE/stacks"'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
