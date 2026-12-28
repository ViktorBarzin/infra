# shellcheck shell=bash
# Sourced by scripts/tg; tested by tests/tg-plan-gate.test.sh.
#
# tg_run <tg args...> runs terragrunt the way scripts/tg always has (adds
# -auto-approve after `apply` for --non-interactive runs, and -lock-timeout for
# the verbs that lock state), with one difference: a non-interactive apply
# plans first and applies only when the plan has changes.
#
# Why: an apply writes the state back even when nothing changed. OpenTofu
# writes check_results (variable validations, preconditions, check blocks) in
# a random order, so the state of any stack with two or more checks never
# compares equal to the old one (opentofu#4870, accepted 2026-12-01, not
# fixed), and an apply also saves refresh-only drift such as a CronJob's
# resource_version. Each rewrite is the whole encrypted state row in Postgres,
# up to 7.5 MB, and every CI full apply rewrote about 130 of them: about 20%
# of the CNPG cluster's WAL on such a day, which the WAL archive then copies
# four times (docs/plans/2026-12-27-postgres-wal-reduction.md). A plan writes
# no state, and `plan -detailed-exitcode` exits 0 when only refresh drift was
# found.
#
# The apply after a plan with changes is the normal auto-approved apply, not
# the saved plan: terragrunt adds -var flags to every apply, which a saved
# plan cannot take. Not gated: interactive applies, -target, -replace,
# -destroy, -refresh-only, a saved plan file, and TG_PLAN_GATE=0.
#
# Sets TG_APPLIED=true when an apply ran. When TG_APPLY_LOG names a file, a
# copy of the apply's output goes there too: scripts/tg-after-apply reads from
# it what the apply changed. The gate's plan output is not copied.

TG_APPLIED=false

# tg_apply_run <tg args...>: terragrunt, its output copied to TG_APPLY_LOG.
tg_apply_run() {
  if [ -n "${TG_APPLY_LOG:-}" ]; then
    terragrunt "$@" | tee -a "$TG_APPLY_LOG"
    return "${PIPESTATUS[0]}"
  fi
  terragrunt "$@"
}

# tg_gated <tg args...>: true when this call is an apply the gate covers.
tg_gated() {
  local a sub="" ni=false
  [ "${TG_PLAN_GATE:-1}" != 0 ] || return 1
  for a in "$@"; do
    case "$a" in
      --non-interactive) ni=true ;;
      -target | -target=* | -replace | -replace=* | -destroy | -refresh-only) return 1 ;;
      -*) ;;
      *)
        if [ -z "$sub" ]; then
          sub=$a
        elif [ "$sub" = apply ] && [ -f "$a" ]; then
          return 1 # a saved plan file
        fi
        ;;
    esac
  done
  [ "$sub" = apply ] && $ni
}

tg_run() {
  local a ni=false locks=false rc
  local -a run_args=() plan_args=()
  for a in "$@"; do
    case "$a" in
      --non-interactive) ni=true ;;
      plan | apply | destroy | refresh) locks=true ;;
    esac
  done
  for a in "$@"; do
    run_args+=("$a")
    if [ "$a" = apply ] && $ni; then run_args+=("-auto-approve"); fi
  done
  if $locks; then run_args+=("-lock-timeout=$LOCK_TIMEOUT"); fi

  if ! tg_gated "$@"; then
    local mutates=false
    for a in "$@"; do
      case "$a" in
        apply) TG_APPLIED=true; mutates=true ;;
        destroy) mutates=true ;;
      esac
    done
    if $mutates; then tg_apply_run "${run_args[@]}"; else terragrunt "${run_args[@]}"; fi
    return
  fi

  for a in "$@"; do
    if [ "$a" = apply ]; then plan_args+=(plan); else plan_args+=("$a"); fi
  done
  set +e
  terragrunt "${plan_args[@]}" -detailed-exitcode -input=false "-lock-timeout=$LOCK_TIMEOUT"
  rc=$?
  set -e
  case $rc in
    0)
      echo "[tg] plan has no changes: apply skipped, state not rewritten" >&2
      return 0
      ;;
    2)
      TG_APPLIED=true
      tg_apply_run "${run_args[@]}"
      ;;
    *) return "$rc" ;;
  esac
}
