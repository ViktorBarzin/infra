#!/usr/bin/env bash
# Checks scripts/tg-plan-gate.sh, which scripts/tg sources: a non-interactive
# apply plans first and runs the apply only when the plan has changes, so an
# unchanged stack writes no new state (OpenTofu rewrites any state whose
# check_results it reorders, opentofu#4870, and saves refresh-only drift).
# A fake terragrunt records each call and answers plan with FAKE_PLAN_RC.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

mkdir -p "$T/bin"
cat > "$T/bin/terragrunt" <<'EOF'
#!/bin/sh
echo "$*" >> "$FAKE_LOG"
echo "output of $1"
case " $* " in
  *" plan "*) exit "${FAKE_PLAN_RC:-0}" ;;
  *" apply "*) exit "${FAKE_APPLY_RC:-0}" ;;
esac
EOF
chmod +x "$T/bin/terragrunt"

# run <args...>: source the gate and run one apply through it; rc in $T/rc.
run() {
  rm -f "$T/log"
  env PATH="$T/bin:$PATH" FAKE_LOG="$T/log" LOCK_TIMEOUT=5m "${ENVS[@]}" bash -c '
    . "$1"; shift
    tg_run "$@"' _ "$HERE/scripts/tg-plan-gate.sh" "$@" > "$T/out" 2>&1
  echo $? > "$T/rc"
}
calls() { [ -f "$T/log" ] && wc -l < "$T/log" || echo 0; }

ENVS=(FAKE_PLAN_RC=0)
run apply --non-interactive
check "no changes: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "no changes: only a plan runs" '[ "$(calls)" = 1 ] && grep -q "^plan --non-interactive" "$T/log"'
check "no changes: plan asks for a detailed exit code, no input, the lock wait" 'grep -q -- "-detailed-exitcode" "$T/log" && grep -q -- "-input=false" "$T/log" && grep -q -- "-lock-timeout=5m" "$T/log"'
check "no changes: says the apply was skipped" 'grep -q "apply skipped" "$T/out"'

ENVS=(FAKE_PLAN_RC=2)
run apply --non-interactive
check "changes: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "changes: plan, then the normal auto-approved apply" '[ "$(calls)" = 2 ] && sed -n 2p "$T/log" | grep -q "^apply -auto-approve --non-interactive -lock-timeout=5m$"'

ENVS=(FAKE_PLAN_RC=2 FAKE_APPLY_RC=1)
run apply --non-interactive
check "failed apply: its exit code comes back" '[ "$(cat "$T/rc")" = 1 ]'

ENVS=(FAKE_PLAN_RC=1)
run apply --non-interactive
check "failed plan: exits non-zero, no apply" '[ "$(cat "$T/rc")" = 1 ] && [ "$(calls)" = 1 ]'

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

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
