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
# Rebuildable volumes the snapshot run must leave alone: the woodpecker
# buildkitd layer cache, a pipeline workspace, a Renovate cache and the
# immich-memories cache.
CACHE=vm-9999-pvc-cache
WS=vm-9999-pvc-ws
RENO=vm-9999-pvc-reno
MEM=vm-9999-pvc-mem
# With POLICY_FIXTURE=1, three more volumes for scripts/pvc-backup-policy.sh:
# claude-sessions (listed, snapshot "no"), garage-data (listed, snapshot
# "keep") and a PVC LV with no PV at all.
CLAUDE=vm-9999-pvc-claude
GARAGE=vm-9999-pvc-garage
ORPHAN=vm-9999-pvc-orphan

# One VG (pve) with one PVC LV, one snapshot of it and the two woodpecker
# LVs. sas does not exist.
cat >"$WORK/lvs" <<STUB
#!/bin/bash
echo "lvs \$*" >>"\$CALLS"
case "\$*" in
  "pve/data"|"pve/$PVC"|"pve/$SNAP") exit 0 ;;
  "sas/data") exit 5 ;;
  # PRUNE_FREES=1: the pool is at DATA_PCT until a snapshot is removed, then
  # at 50%, as the sas pool went from 9.93% free to about 19% on 2026-12-28.
  *"-o data_percent pve/data")
    if [ "\${PRUNE_FREES:-0}" = 1 ] && grep -q '^lvremove' "\$CALLS"; then echo "  50.00"
    else echo "  \${DATA_PCT:-50.00}"; fi ;;
  *"-o lv_name,pool_lv pve") printf '  %s data\n  %s data\n  %s data\n  %s data\n  %s data\n  %s data\n  data\n' "$PVC" "$SNAP" "$CACHE" "$WS" "$RENO" "$MEM"
    [ "\${POLICY_FIXTURE:-0}" = 1 ] && printf '  %s data\n  %s data\n  %s data\n' "$CLAUDE" "$GARAGE" "$ORPHAN"
    exit 0 ;;
  *"-o lv_active pve/$PVC") echo "  \${LV_ACTIVE:-}" ;;
  # The node's VM holds the LV open for the first OPEN_POLLS polls, as it did
  # for 12 s after the pod went in the 2026-12-26 drill.
  *"-o lv_device_open pve/$PVC")
    n=\$((\$(cat "\$CALLS.open" 2>/dev/null || echo 0) + 1)); echo "\$n" >"\$CALLS.open"
    [ "\$n" -le "\${OPEN_POLLS:-0}" ] && echo "  open" || echo "  " ;;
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
         "claimRef":{"namespace":"demo","name":"data"}}},
 {"metadata":{"name":"pvc-cache"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/sas-lvm/$CACHE"},
          "claimRef":{"namespace":"woodpecker","name":"buildkitd-cache"}}},
 {"metadata":{"name":"pvc-ws"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/sas-lvm/$WS"},
          "claimRef":{"namespace":"woodpecker","name":"wp-01masv3s4dh81r5ecpnrwbsbxg-0-default"}}},
 {"metadata":{"name":"pvc-reno"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/sas-lvm/$RENO"},
          "claimRef":{"namespace":"renovate","name":"renovate-apps-cache"}}},
 {"metadata":{"name":"pvc-mem"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/sas-lvm/$MEM"},
          "claimRef":{"namespace":"immich-memories","name":"immich-memories-cache-encrypted"}}}
JSON
  if [ "\${POLICY_FIXTURE:-0}" = 1 ]; then cat <<JSON
 ,{"metadata":{"name":"pvc-claude"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/local-lvm/$CLAUDE"},
          "claimRef":{"namespace":"claude-sessions","name":"claude-sessions-data-encrypted"}}},
 {"metadata":{"name":"pvc-garage"},
  "spec":{"csi":{"driver":"csi.proxmox.sinextra.dev","volumeHandle":"pve/pve/local-lvm/$GARAGE"},
          "claimRef":{"namespace":"garage","name":"garage-data-encrypted"}}}
JSON
  fi
  echo ']}'
  ;;
  # A Job made from a CronJob: PRE_JOB_STATE is what its status reads,
  # "<succeeded>/<failed>"; JOB_CREATE_FAILS=1 refuses the create.
  *"-n redis create job --from=cronjob/redis-aof-compact "*) [ "\${JOB_CREATE_FAILS:-0}" = 1 ] && exit 1 ;;
  *"-n redis get job/redis-aof-compact-"*) printf '%s' "\${PRE_JOB_STATE-1/}" ;;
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
[ -n "${LVCREATE_FAILS:-}" ] && exit 5
case " $* " in
  *" -s "*"--setautoactivation"*) echo "  Option --setautoactivation is unsupported with snapshots." >&2; exit 3 ;;
esac
exit 0
STUB
cat >"$WORK/lvchange" <<'STUB'
#!/bin/bash
echo "lvchange $*" >>"$CALLS"
[ "$1" = -an ] && [ "${LVCHANGE_AN_FAILS:-0}" = 1 ] && { echo "  Logical volume in use." >&2; exit 5; }
exit 0
STUB
for c in lvrename lvremove dmsetup cryptsetup curl sleep; do
  printf '#!/bin/bash\necho "%s $*" >>"$CALLS"\nexit 0\n' "$c" >"$WORK/$c"
done
chmod +x "$WORK"/*

run() { # <subcommand> [args...] < stdin -> prints the log; leaves $CALLS
  : >"$CALLS"
  rm -f "$CALLS.open"
  PATH="$WORK:$PATH" CALLS=$CALLS LVM_SNAP_LOCKFILE=$WORK/lock LVM_SNAP_INVENTORY=$WORK/inv/inventory \
    PVC_BACKUP_POLICY=${PVC_BACKUP_POLICY:-$HERE/pvc-backup-policy.sh} \
    bash "$HERE/lvm-pvc-snapshot.sh" "$@" 2>&1
  echo "rc=$?"
}
line() { grep -n -E "$1" "$CALLS" | head -1 | cut -d: -f1; }

# snapshot.no-autoactivate: a snapshot that activated at boot is what put the
# thin pool's 213 snapshots in the boot path (spec 008).
out=$(run snapshot </dev/null)
grep -q "^lvcreate -s -kn -n ${PVC}_snap_[0-9_]* pve/$PVC$" "$CALLS" \
  && ok "the snapshot is created as before" || bad "lvcreate: $(grep lvcreate "$CALLS") $out"
snap_new=$(grep "^lvcreate" "$CALLS" | grep -o "${PVC}_snap_[0-9_]*" | head -1)
made=$(line "^lvcreate -s -kn -n $snap_new ")
off=$(line "^lvchange --setautoactivation n pve/$snap_new$")
[ -n "$off" ] && [ -n "$made" ] && [ "$made" -lt "$off" ] \
  && ok "each new snapshot then gets autoactivation off" || bad "autoactivation: $(grep -E 'lvcreate|lvchange' "$CALLS") $out"
grep -q -E '^lvchange (.* )?-a[nyl]' "$CALLS" && bad "the snapshot run changed activation: $(grep lvchange "$CALLS")" || ok "the snapshot run activates and deactivates nothing"
[ "$(grep -c '^lvcreate' "$CALLS")" = 1 ] && ok "only the PVC LV is snapshotted, not its snapshot" || bad "lvcreate count: $(grep lvcreate "$CALLS")"
grep -q 'Snapshot run complete: 1 created, 0 failed' <<<"$out" && ok "the run counts the snapshot as created" || bad "run summary: $out"
grep -q -E "^lvcreate .*($CACHE|$WS)" "$CALLS" \
  && bad "a rebuildable woodpecker volume was snapshotted: $(grep lvcreate "$CALLS")" \
  || ok "the buildkitd cache and pipeline workspaces are not snapshotted"
grep -q -E "^lvcreate .*($RENO|$MEM)" "$CALLS" \
  && bad "a Renovate or immich-memories cache was snapshotted: $(grep lvcreate "$CALLS")" \
  || ok "the Renovate and immich-memories caches are not snapshotted"

# Redis's append-only log is compacted just before the snapshots: by
# midnight its log holds a day of writes (466 MB against a 32 MB base on
# 2026-12-30), and daily-backup copied the whole file every night.
out=$(run snapshot </dev/null)
made=$(line "^kubectl .*-n redis create job --from=cronjob/redis-aof-compact redis-aof-compact-[0-9]+$")
done_at=$(line "^kubectl .*-n redis get job/redis-aof-compact-")
first=$(line "^lvcreate -s ")
[ -n "$made" ] && [ -n "$done_at" ] && [ -n "$first" ] && [ "$done_at" -lt "$first" ] \
  && ok "redis: the log is compacted, and the snapshots wait for it" || bad "redis compaction: $(grep -E 'job|lvcreate' "$CALLS") $out"
# A compaction that fails, hangs or cannot start costs only a bigger copy:
# the snapshots are still made, the run still succeeds, and the log says so.
for state in "/1" "/" "create"; do
  if [ "$state" = create ]; then out=$(JOB_CREATE_FAILS=1 run snapshot </dev/null)
  else out=$(PRE_JOB_STATE=$state run snapshot </dev/null); fi
  grep -q "^lvcreate -s -kn -n ${PVC}_snap_" "$CALLS" && [ "$(tail -1 <<<"$out")" = "rc=0" ] && grep -q "WARN: .*redis-aof-compact" <<<"$out" \
    && ok "redis: a compaction that ends as '$state' still snapshots, with a warning" || bad "redis '$state': $(grep -E 'job|lvcreate' "$CALLS") $out"
done
[ "$(grep -c '^kubectl .*-n redis get job/' "$CALLS")" -le 60 ] && ok "redis: the wait is bounded" || bad "redis: polled $(grep -c '^kubectl .*-n redis get job/' "$CALLS") times"

# The run's inventory: daily-backup copies exactly the snapshots one run
# made, and learns which expected volumes have none. Since 2026-12-27 it no
# longer picks the newest snapshot per origin, which read two Dec 26
# Renovate snapshots after their caches were excluded.
INV=$WORK/inv/inventory
out=$(run snapshot </dev/null)
grep -q -P "^run\t[0-9]{8}_[0-9]{4}\t[0-9]+$" "$INV" && ok "inventory: names the run" || bad "inventory: no run line: $(cat "$INV" 2>&1)"
grep -q -P "^snap\tpve\t$PVC\t${snap_new}$" "$INV" && ok "inventory: lists this run's snapshot" || bad "inventory: $(cat "$INV" 2>&1)"
grep -q -E "$CACHE|$WS|$RENO|$MEM|_snap_.*_snap_" "$INV" && bad "inventory: lists an excluded volume: $(cat "$INV")" || ok "inventory: no excluded volume"
grep -q -P "^end\t1$" "$INV" && ok "inventory: ends with its entry count" || bad "inventory: no end line: $(cat "$INV")"
[ "$(ls "$WORK/inv")" = inventory ] && ok "inventory: no temporary file left" || bad "inventory dir: $(ls "$WORK/inv")"
[ "$(grep -c '^kubectl get pv' "$CALLS")" = 1 ] && ok "inventory: one PV list per run" || bad "kubectl get pv calls: $(grep -c '^kubectl get pv' "$CALLS")"

out=$(LVCREATE_FAILS=1 run snapshot </dev/null)
grep -q -P "^failed\tpve\t$PVC\t-$" "$INV" && ok "inventory: a failed snapshot is listed as failed" || bad "inventory after lvcreate failure: $(cat "$INV")"

out=$(DATA_PCT=95.00 run snapshot </dev/null)
grep -q -P "^nospace\tpve\t$PVC\t-$" "$INV" && ok "inventory: a full pool lists its volumes as nospace" || bad "inventory with full pool: $(cat "$INV") $out"
[ "$(tail -1 <<<"$out")" = "rc=1" ] && ok "a full pool still fails the run" || bad "full pool rc: $out"

# Prune first: on 2026-12-28 the sas pool had 9.93% free, the run skipped
# the VG (6 volumes without a snapshot) and only then pruned, which freed
# about 9 points. The expired snapshot goes before the space check, so the
# freed space counts.
out=$(DATA_PCT=90.07 PRUNE_FREES=1 run snapshot </dev/null)
grep -q -P "^snap\tpve\t$PVC\t" "$INV" && ok "space freed by the prune counts: the VG is snapshotted" \
  || bad "VG skipped though the prune freed space: $(cat "$INV") $out"
gone=$(line "^lvremove -f pve/$SNAP$")
made=$(line "^lvcreate -s ")
[ -n "$gone" ] && [ -n "$made" ] && [ "$gone" -lt "$made" ] \
  && ok "expired snapshots are pruned before new ones are made" || bad "prune order: $(grep -E 'lvremove|lvcreate' "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=0" ] && ok "a pool the prune freed is a clean run" || bad "prune-freed rc: $out"

# The shared list (scripts/pvc-backup-policy.sh): daily-backup has never
# copied the volumes it lists, but until 2026-12-29 they were snapshotted
# every night, most of the thin pools' copy-on-write work. A listed volume
# with snapshot "no" gets none; one with "keep" (Garage) still does.
out=$(POLICY_FIXTURE=1 run snapshot </dev/null)
grep -q -E "^lvcreate .*$CLAUDE" "$CALLS" \
  && bad "policy: a volume listed with snapshot \"no\" was snapshotted: $(grep lvcreate "$CALLS")" \
  || ok "policy: a volume listed with snapshot \"no\" is not snapshotted"
grep -q -E "^lvcreate -s -kn -n ${GARAGE}_snap_[0-9_]* pve/$GARAGE$" "$CALLS" \
  && ok "policy: a volume listed with snapshot \"keep\" is still snapshotted" || bad "policy: garage: $(grep lvcreate "$CALLS") $out"
# Fail safe: the list names PVCs, so an LV without a PV cannot match it.
grep -q -E "^lvcreate -s -kn -n ${ORPHAN}_snap_[0-9_]* pve/$ORPHAN$" "$CALLS" \
  && ok "policy: a volume with no PV is snapshotted" || bad "policy: orphan: $(grep lvcreate "$CALLS") $out"
grep -q -E "$CLAUDE" "$INV" && bad "policy: inventory lists the left-out volume: $(cat "$INV")" || ok "policy: the left-out volume is not in the inventory"

# Without the list file every volume is snapshotted, and the run says so.
out=$(POLICY_FIXTURE=1 PVC_BACKUP_POLICY=$WORK/no-such-file run snapshot </dev/null)
grep -q -E "^lvcreate .*$CLAUDE" "$CALLS" && grep -q -i "pvc-backup-policy\|no-such-file" <<<"$out" \
  && ok "policy: with no list file every volume is snapshotted, with a warning" || bad "policy: missing list: $(grep lvcreate "$CALLS") $out"

# selection: what a run would snapshot and why, changing nothing.
out=$(POLICY_FIXTURE=1 run selection </dev/null)
grep -q -E "^pve/$CLAUDE +claude-sessions/claude-sessions-data-encrypted +skip: covered by claude-sessions/clickhouse-backup" <<<"$out" \
  && ok "selection: a left-out volume shows its reason" || bad "selection: claude: $out"
grep -q -E "^pve/$GARAGE +garage/garage-data-encrypted +snapshot" <<<"$out" && grep -q -E "^pve/$ORPHAN +- +snapshot" <<<"$out" \
  && grep -q -E "^pve/$PVC +demo/data +snapshot" <<<"$out" \
  && ok "selection: kept, unmapped and ordinary volumes show snapshot" || bad "selection: kept: $out"
grep -q -E "^pve/$CACHE +woodpecker/buildkitd-cache +skip" <<<"$out" && ok "selection: an excluded cache shows skip" || bad "selection: cache: $out"
grep -q -E "_snap_" <<<"$(grep -E '^pve/' <<<"$out")" && bad "selection: lists a snapshot: $out" || ok "selection: lists origins only"
grep -q -E '^(lvcreate|lvremove|lvchange|lvrename)' "$CALLS" && bad "selection changed an LV: $(cat "$CALLS")" || ok "selection changes no LV"

# A run that dies before it finishes leaves no inventory, so daily-backup
# cannot mistake the previous run's for this one's.
mkdir -p "$WORK/inv"; printf 'run\told\t1\n' >"$INV"
out=$(PATH="$WORK:$PATH" CALLS=$CALLS LVM_SNAP_LOCKFILE=$WORK/lock LVM_SNAP_INVENTORY=$INV \
  timeout -s KILL 5 bash -c 'lvcreate() { kill -9 $$; }; export -f lvcreate; bash "$0" snapshot' "$HERE/lvm-pvc-snapshot.sh" 2>&1)
[ ! -e "$INV" ] && ok "inventory: a run that dies leaves none" || bad "inventory after a killed run: $(cat "$INV")"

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

# 2026-12-26 drill: the swap ran while the PV was still attached to the node,
# so the new pod got the old device back and "Restore complete!" restored
# nothing. Restore now waits until the node's VM lets go of the LV ...
out=$(OPEN_POLLS=2 run restore "$PVC" "$SNAP" <<<"yes")
gone=$(grep -n "lv_device_open pve/$PVC" "$CALLS" | sed -n 3p | cut -d: -f1)
ren1=$(line "^lvrename pve $PVC ${PVC}_pre_restore_")
[ -n "$gone" ] && [ -n "$ren1" ] && [ "$gone" -lt "$ren1" ] \
  && ok "restore swaps only after the node's VM lets go of the LV" || bad "release wait: $(grep -E 'lv_device_open|lvrename' "$CALLS") $out"

# ... and swaps nothing while the LV is still in use.
out=$(LV_ACTIVE=active LVCHANGE_AN_FAILS=1 run restore "$PVC" "$SNAP" <<<"yes")
grep -q '^lvrename' "$CALLS" && bad "restore renamed an LV that is still in use: $(grep lvrename "$CALLS")" || ok "restore swaps nothing while the LV is in use"
[ "$(tail -1 <<<"$out")" != "rc=0" ] && grep -q 'kubectl scale deployment/app -n demo --replicas=1' <<<"$out" \
  && ok "it fails and says how to scale the workload back" || bad "in-use exit: $out"

out=$(run restore "$PVC" "$SNAP" <<<"no")
grep -q -E '^(lvchange|lvrename)' "$CALLS" && bad "an aborted restore changed an LV: $(cat "$CALLS")" || ok "an aborted restore changes no LV"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
