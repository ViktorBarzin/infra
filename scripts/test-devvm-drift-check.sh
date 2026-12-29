#!/usr/bin/env bash
# Checks scripts/devvm-drift-check against a stand-in ansible-playbook: that it
# judges origin/master, reads the verdict from PLAY RECAP, names the tasks that
# would change or failed, and pushes the gauges the Devvm*Drift* rules read.
#
# Run: bash scripts/test-devvm-drift-check.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$DIR/devvm-drift-check"

pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.invalid; git config --global user.name t
git config --global init.defaultBranch master

mkdir -p "$tmp/bin"
# ansible-playbook stand-in: prints the canned output named by $FAKE_OUTPUT,
# after recording its arguments and the playbook version it was given.
cat > "$tmp/bin/ansible-playbook" <<'EOF'
#!/usr/bin/env bash
echo "ARGS=$* PLAYBOOK=$(cat playbooks/devvm.yml) CWD=$PWD" > "$FAKE_STATE/args"
cat "$FAKE_STATE/$FAKE_OUTPUT"
exit "${FAKE_RC:-0}"
EOF
# curl stand-in: keeps what would be pushed and where, answers 200.
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in @*) cp "${a#@}" "$FAKE_STATE/pushed" ;; http*) echo "$a" > "$FAKE_STATE/url" ;; esac
done
printf 200
EOF
chmod +x "$tmp/bin/ansible-playbook" "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH" FAKE_STATE="$tmp/state"
mkdir -p "$FAKE_STATE"

cat > "$FAKE_STATE/converged" <<'EOF'
TASK [Install the k8s node drift check] ****
ok: [10.0.10.10]

PLAY RECAP *********************************************************************
10.0.10.10                 : ok=301  changed=0    unreachable=0    failed=0    skipped=40   rescued=0    ignored=0
EOF
cat > "$FAKE_STATE/drift" <<'EOF'
TASK [Install the k8s node drift check] ****
changed: [10.0.10.10]

TASK [Install the hourly /tmp sweep units] ****
changed: [10.0.10.10] => (item=tmpfiles-clean-tmp.service)
ok: [10.0.10.10] => (item=tmpfiles-clean-tmp.timer)

TASK [Enable the hourly /tmp sweep] ****
ok: [10.0.10.10]

PLAY RECAP *********************************************************************
10.0.10.10                 : ok=301  changed=2    unreachable=0    failed=0    skipped=40   rescued=0    ignored=0
EOF
cat > "$FAKE_STATE/failed" <<'EOF'
TASK [Install the apt toolset] ****
changed: [10.0.10.10]

TASK [Refresh the apt cache] ****
fatal: [10.0.10.10]: FAILED! => {"changed": false, "msg": "Failed to update apt cache: EXPKEYSIG pkgs.k8s.io"}

PLAY RECAP *********************************************************************
10.0.10.10                 : ok=40   changed=1    unreachable=0    failed=1    skipped=3    rescued=0    ignored=0
EOF
printf 'ERROR! the playbook could not be read\n' > "$FAKE_STATE/norecap"
# A --diff of a deployed file that itself quotes a recap (this script's own
# test does), ahead of the real one. Seen on the first live run, 2026-12-29.
cat > "$FAKE_STATE/quoted" <<'EOF2'
TASK [Install the devvm drift check] ****
--- before: /usr/local/bin/x
+++ after: /usr/local/bin/x
+echo "PLAY RECAP *****"
+10.0.10.10                 : ok=301  changed=0    unreachable=0    failed=0    skipped=40   rescued=0    ignored=0
changed: [10.0.10.10]

PLAY RECAP *********************************************************************
10.0.10.10                 : ok=302  changed=1    unreachable=0    failed=0    skipped=40   rescued=0    ignored=0
EOF2

seed() {  # seed <dir> <version>
  mkdir -p "$1/playbooks" "$1/scripts" "$1/cli"
  echo "$2" > "$1/playbooks/devvm.yml"
  : > "$1/playbooks/inventory.ini"
  echo "$2" > "$1/cli/marker"; echo "$2" > "$1/scripts/marker"
}
git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/author" 2>/dev/null
seed "$tmp/author" v1
git -C "$tmp/author" add -A && git -C "$tmp/author" commit -qm v1 && git -C "$tmp/author" push -q origin master
git clone -q "$tmp/origin.git" "$tmp/checkout"
seed "$tmp/author" v2
git -C "$tmp/author" commit -qam v2 && git -C "$tmp/author" push -q origin master

run() {  # run <canned output> [rc]
  rm -f "$FAKE_STATE/pushed" "$FAKE_STATE/args"
  FAKE_OUTPUT="$1" FAKE_RC="${2:-0}" DEVVM_DRIFT_REPO="$tmp/checkout" \
    DEVVM_DRIFT_LOCK="$tmp/lock" DEVVM_DRIFT_PUSHGATEWAY=http://pgw.invalid:9091 \
    bash "$CHECK" 2>&1
}
metric() { awk -v m="$1" '$1==m {print $2}' "$FAKE_STATE/pushed"; }

# --- converged ---------------------------------------------------------------
out="$(run converged)"; rc=$?
ok "a converged run exits 0" test "$rc" -eq 0
ok "the playbook comes from origin/master" grep -q 'PLAYBOOK=v2 ' "$FAKE_STATE/args"
no "it does not run inside the checkout" grep -q "CWD=$tmp/checkout " "$FAKE_STATE/args"
ok "it runs --check --diff" grep -q -- '--check --diff' "$FAKE_STATE/args"
ok "it passes the stale-checkout flag the export needs" grep -q 'devvm_allow_stale_checkout=true' "$FAKE_STATE/args"
ok "the checkout's working tree is left as it was" grep -qx v1 "$tmp/checkout/playbooks/devvm.yml"
ok "it pushes to the devvm-drift-check job" grep -qx 'http://pgw.invalid:9091/metrics/job/devvm-drift-check' "$FAKE_STATE/url"
ok "converged: changed 0" test "$(metric devvm_drift_changed_tasks)" = 0
ok "converged: failed 0" test "$(metric devvm_drift_failed_tasks)" = 0
ok "converged: checked" test "$(metric devvm_drift_could_not_check)" = 0
ok "a run timestamp is pushed" grep -qE '^devvm_drift_last_run_timestamp_seconds [0-9]{10}$' "$FAKE_STATE/pushed"
ok "the log says converged" grep -q CONVERGED <<<"$out"

# --- drift -------------------------------------------------------------------
out="$(run drift)"; rc=$?
ok "drift exits 1" test "$rc" -eq 1
ok "drift: changed count from the recap" test "$(metric devvm_drift_changed_tasks)" = 2
ok "drift: failed 0" test "$(metric devvm_drift_failed_tasks)" = 0
ok "the log names a changed task" grep -q 'would change: Install the k8s node drift check$' <<<"$out"
ok "the log names a changed loop task" grep -q 'would change: Install the hourly /tmp sweep units$' <<<"$out"
no "an ok task is not named" grep -q 'Enable the hourly /tmp sweep' <<<"$out"

# --- a recap quoted inside a --diff --------------------------------------------
out="$(run quoted)"; rc=$?
ok "a quoted recap is not read as the verdict" test "$(metric devvm_drift_changed_tasks)" = 1
ok "and the run is drift" test "$rc" -eq 1

# --- a task failed (the 2026-12-29 apt key expiry) ---------------------------
out="$(run failed 2)"; rc=$?
ok "a failed task exits 2" test "$rc" -eq 2
ok "failed: failed count from the recap" test "$(metric devvm_drift_failed_tasks)" = 1
ok "failed: the run still had a recap" test "$(metric devvm_drift_could_not_check)" = 0
ok "the log names the failed task" grep -q 'failed: Refresh the apt cache$' <<<"$out"

# --- no recap at all (timeout, syntax error) ---------------------------------
out="$(run norecap 124)"; rc=$?
ok "no recap exits 2" test "$rc" -eq 2
ok "no recap: could not check" test "$(metric devvm_drift_could_not_check)" = 1
ok "no recap: the run is still timestamped" grep -q '^devvm_drift_last_run_timestamp_seconds ' "$FAKE_STATE/pushed"
ok "no recap: the output tail is logged" grep -q 'could not be read' <<<"$out"

# --- another playbook run holds the lock -------------------------------------
( exec 9>"$tmp/lock"; flock 9; sleep 5 ) &
sleep 0.5
out="$(DEVVM_DRIFT_LOCK_WAIT=1 run converged)"; rc=$?
ok "a held lock exits 2" test "$rc" -eq 2
ok "a held lock: could not check" test "$(metric devvm_drift_could_not_check)" = 1
no "a held lock: ansible is not run" test -f "$FAKE_STATE/args"
wait

echo "devvm-drift-check: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
