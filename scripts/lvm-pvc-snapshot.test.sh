#!/bin/bash
# Tests for scripts/lvm-pvc-snapshot.sh. The LVM commands, kubectl, curl and
# sleep are stubs that log every call to $CALLS. No host or cluster access.
# Run: bash scripts/lvm-pvc-snapshot.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

CALLS=$WORK/calls
PVC=vm-9999-pvc-test
SNAP=${PVC}_snap_20261225_0300

# One VG (pve) with one PVC LV and one snapshot of it. sas does not exist.
cat >"$WORK/lvs" <<STUB
#!/bin/bash
echo "lvs \$*" >>"\$CALLS"
case "\$*" in
  "pve/data"|"pve/$PVC"|"pve/$SNAP") exit 0 ;;
  "sas/data") exit 5 ;;
  *"-o data_percent pve/data") echo "  50.00" ;;
  *"-o lv_name,pool_lv pve") printf '  %s data\n  %s data\n  data\n' "$PVC" "$SNAP" ;;
  *"-o lv_active pve/$PVC") echo "" ;;
  *) exit 5 ;;
esac
STUB
cat >"$WORK/kubectl" <<STUB
#!/bin/bash
echo "kubectl \$*" >>"\$CALLS"
case "\$*" in
  "get pv -o json") cat <<JSON
{"items":[{"metadata":{"name":"pvc-test"},
 "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/local-lvm/$PVC"},
         "claimRef":{"namespace":"demo","name":"data"}}}]}
JSON
  ;;
  "get statefulset -n demo -o json") echo '{"items":[]}' ;;
  "get deployment -n demo -o json") cat <<JSON
{"items":[{"metadata":{"name":"app"},"spec":{"replicas":1,
 "template":{"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"data"}}]}}}}]}
JSON
  ;;
esac
exit 0
STUB
# LVM 2.03.31 refuses --setautoactivation on a snapshot at creation, as the
# host did on 2026-12-26: "Option --setautoactivation is unsupported with
# snapshots." The stub does the same, so only lvchange can set it.
cat >"$WORK/lvcreate" <<'STUB'
#!/bin/bash
echo "lvcreate $*" >>"$CALLS"
case " $* " in
  *" -s "*"--setautoactivation"*) echo "  Option --setautoactivation is unsupported with snapshots." >&2; exit 3 ;;
esac
exit 0
STUB
for c in lvchange lvrename lvremove dmsetup cryptsetup curl sleep; do
  printf '#!/bin/bash\necho "%s $*" >>"$CALLS"\nexit 0\n' "$c" >"$WORK/$c"
done
chmod +x "$WORK"/*

run() { # <subcommand> [args...] < stdin -> prints the log; leaves $CALLS
  : >"$CALLS"
  PATH="$WORK:$PATH" CALLS=$CALLS LVM_SNAP_LOCKFILE=$WORK/lock \
    bash "$HERE/lvm-pvc-snapshot.sh" "$@" 2>&1
  echo "rc=$?"
}
line() { grep -n -E "$1" "$CALLS" | head -1 | cut -d: -f1; }

# snapshot.no-autoactivate: a snapshot that activated at boot is what put the
# thin pool's 213 snapshots in the boot path (spec 008).
out=$(run snapshot </dev/null)
grep -q "^lvcreate -s -kn -n ${PVC}_snap_[0-9_]* pve/$PVC$" "$CALLS" \
  && ok "the snapshot is created as before" || bad "lvcreate: $(grep lvcreate "$CALLS") $out"
snap_new=$(grep -o "${PVC}_snap_[0-9_]*" "$CALLS" | head -1)
made=$(line "^lvcreate -s -kn -n $snap_new ")
off=$(line "^lvchange --setautoactivation n pve/$snap_new$")
[ -n "$off" ] && [ -n "$made" ] && [ "$made" -lt "$off" ] \
  && ok "each new snapshot then gets autoactivation off" || bad "autoactivation: $(grep -E 'lvcreate|lvchange' "$CALLS") $out"
grep -q -E '^lvchange (.* )?-a[nyl]' "$CALLS" && bad "the snapshot run changed activation: $(grep lvchange "$CALLS")" || ok "the snapshot run activates and deactivates nothing"
[ "$(grep -c '^lvcreate' "$CALLS")" = 1 ] && ok "only the PVC LV is snapshotted, not its snapshot" || bad "lvcreate count: $(grep lvcreate "$CALLS")"
grep -q 'Snapshot run complete: 1 created, 0 failed' <<<"$out" && ok "the run counts the snapshot as created" || bad "run summary: $out"

# snapshot.restore-from-inactive: a snapshot is no longer active after a
# boot, so restore activates it before the swap.
out=$(run restore "$PVC" "$SNAP" <<<"yes")
act=$(line "^lvchange -ay pve/$SNAP$")
ren1=$(line "^lvrename pve $PVC ${PVC}_pre_restore_")
ren2=$(line "^lvrename pve $SNAP $PVC$")
[ -n "$act" ] && ok "restore activates the snapshot" || bad "no activation: $(cat "$CALLS") $out"
[ -n "$act" ] && [ -n "$ren1" ] && [ "$act" -lt "$ren1" ] \
  && ok "the snapshot is activated before the first rename" || bad "order: act=$act ren1=$ren1"
[ -n "$ren1" ] && [ -n "$ren2" ] && [ "$ren1" -lt "$ren2" ] \
  && ok "the PVC LV is set aside before the snapshot takes its name" || bad "renames: $(grep lvrename "$CALLS")"
[ "$(line '^kubectl scale deployment/app -n demo --replicas=0')" -lt "$ren1" ] \
  && ok "the workload is scaled down before the swap" || bad "scale: $(grep scale "$CALLS")"
grep -q 'Restore complete' <<<"$out" && [ "$(tail -1 <<<"$out")" = "rc=0" ] \
  && ok "restore completes" || bad "restore output: $out"

out=$(run restore "$PVC" "$SNAP" <<<"no")
grep -q -E '^(lvchange|lvrename)' "$CALLS" && bad "an aborted restore changed an LV: $(cat "$CALLS")" || ok "an aborted restore changes no LV"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
