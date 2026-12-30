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
# When the plan has changes, the auto-approved apply applies the saved plan,
# so OpenTofu refreshes providers and renders Helm charts once instead of
# twice. The plan holds the variable values; terragrunt drops its -var and
# -var-file arguments from an apply whose last argument is a plan file, which
# is why terragrunt.hcl passes each one as a single -var=name=value token
# (a two-token pair would leave a stray value). The state lock is free
# between the plan and the apply. If another apply writes the state in that
# gap, OpenTofu refuses the plan ("Saved plan is stale": it compares the
# state's lineage and serial), and the gate runs the normal apply instead,
# which plans again under the lock. The plan file is encrypted like the state (terragrunt.hcl,
# "encryption", plan block), lives mode 600 in a private temporary directory
# and is removed when the run ends.
#
# Not gated: interactive applies, -target, -replace, -destroy, -refresh-only,
# a saved plan file, and TG_PLAN_GATE=0.
#
# When TG_APPLY_LOG names a file, a copy of the apply's output goes there
# too: scripts/tg-after-apply reads from it what the apply changed. The gate's
# plan output is not copied.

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
        apply | destroy) mutates=true ;;
      esac
    done
    if $mutates; then tg_apply_run "${run_args[@]}"; else terragrunt "${run_args[@]}"; fi
    return
  fi

  for a in "$@"; do
    if [ "$a" = apply ]; then plan_args+=(plan); else plan_args+=("$a"); fi
  done
  # A subshell, so the EXIT trap that removes the plan cannot replace the one
  # scripts/tg sets for the Tier-0 lock.
  (
    dir=$(mktemp -d) # mode 700
    trap 'rm -rf "$dir"' EXIT
    plan="$dir/plan.tfplan"
    set +e
    (umask 077 && terragrunt "${plan_args[@]}" -detailed-exitcode -input=false \
      "-lock-timeout=$LOCK_TIMEOUT" "-out=$plan")
    rc=$?
    set -e
    case $rc in
      0)
        echo "[tg] plan has no changes: apply skipped, state not rewritten" >&2
        exit 0
        ;;
      2) ;;
      *) exit "$rc" ;;
    esac
    # OpenTofu prints its errors on stderr: keep a copy of that to find the
    # stale-plan error, and pass stdout and stderr through unchanged.
    set +e
    { tg_apply_run "${run_args[@]}" "$plan" 2>&1 1>&3 3>&- | tee "$dir/apply.err" >&2; } 3>&1
    rc=${PIPESTATUS[0]}
    set -e
    if [ "$rc" != 0 ] && grep -q "Saved plan is stale" "$dir/apply.err"; then
      echo "[tg] saved plan is stale: another apply wrote the state since the plan; applying without it" >&2
      tg_apply_run "${run_args[@]}"
      exit
    fi
    exit "$rc"
  )
}
