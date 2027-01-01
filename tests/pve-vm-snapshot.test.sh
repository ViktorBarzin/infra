#!/bin/bash
# Tests for scripts/pve-vm-snapshot --local, the part that runs on the
# Proxmox host. qm, pvesh and hostname are stubs that log calls to $CALLS.
# Run: bash tests/pve-vm-snapshot.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export CALLS=$WORK/calls PATH="$WORK:$PATH"

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

# VM 301 exists, VM 999 does not. Its snapshots: one taken by hand (oldest),
# seven automatic ones and "current".
cat >"$WORK/qm" <<'STUB'
#!/bin/bash
echo "qm $*" >>"$CALLS"
[ "$1 $2" = "status 999" ] && exit 2
[ "$1" = snapshot ] && [ -n "${QM_SNAPSHOT_FAILS:-}" ] && exit 255
exit 0
STUB
cat >"$WORK/pvesh" <<'STUB'
#!/bin/bash
echo "pvesh $*" >>"$CALLS"
echo '[{"name":"by-hand","snaptime":100},
 {"name":"auto-before-a","snaptime":201},{"name":"auto-after-a","snaptime":202},
 {"name":"auto-before-b","snaptime":203},{"name":"auto-after-b","snaptime":204},
 {"name":"auto-before-c","snaptime":205},{"name":"auto-after-c","snaptime":206},
 {"name":"auto-before-d","snaptime":207},
 {"name":"current","running":1}]'
STUB
printf '#!/bin/bash\necho pve\n' >"$WORK/hostname"
chmod +x "$WORK"/qm "$WORK"/pvesh "$WORK"/hostname

run() { : >"$CALLS"; bash "$HERE/scripts/pve-vm-snapshot" --local "$@" 2>"$WORK/err"; }

run 301 before "terraform apply winsrv"
rc=$?
[ $rc = 0 ] && ok "exit 0" || bad "exit $rc"
grep -Eq '^qm snapshot 301 auto-before-[0-9]{8}-[0-9]{6} --description before: terraform apply winsrv$' "$CALLS" &&
  ok "takes auto-before-<time> with the reason" || bad "snapshot call: $(cat "$CALLS")"
grep -q 'pvesh get /nodes/pve/qemu/301/snapshot' "$CALLS" && ok "lists on this node" || bad "no list"
# KEEP=6 of the 7 automatic ones listed: only the oldest goes. The stub list
# stands for the state after the new snapshot, so this checks the ordering.
[ "$(grep -c '^qm delsnapshot' "$CALLS")" = 1 ] && grep -q '^qm delsnapshot 301 auto-before-a$' "$CALLS" &&
  ok "prunes the oldest automatic snapshot only" || bad "prune: $(grep delsnapshot "$CALLS")"
grep -q 'by-hand\|current' <(grep delsnapshot "$CALLS") && bad "touched a manual snapshot" || ok "keeps manual snapshots"

KEEP=3 run 301 after "ansible vm300.yml"
[ "$(grep -c '^qm delsnapshot' "$CALLS")" = 4 ] && ok "KEEP=3 prunes 4" || bad "KEEP=3: $(grep delsnapshot "$CALLS")"

run 999 before "create"
rc=$?
[ $rc = 0 ] && ! grep -q '^qm snapshot' "$CALLS" && ok "missing VM: no snapshot, exit 0" || bad "missing VM rc=$rc"

QM_SNAPSHOT_FAILS=1 run 301 before "x"
rc=$?
[ $rc != 0 ] && ! grep -q delsnapshot "$CALLS" && ok "failed snapshot fails the caller, prunes nothing" || bad "failure rc=$rc"

bash "$HERE/scripts/pve-vm-snapshot" 301 sideways x 2>/dev/null
[ $? = 2 ] && ok "rejects a bad phase" || bad "bad phase accepted"

[ $fails = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
