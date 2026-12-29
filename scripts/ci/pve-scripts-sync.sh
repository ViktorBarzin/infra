#!/bin/sh
# Sync the PVE host backup scripts and their systemd units from this repo.
#
# Covers nine: t3-state-pull (since 2026-11-11), nightly-chain (since
# 2026-11-10, with its helper kured-lock),
# lvm-pvc-snapshot, daily-backup, offsite-sync-backup,
# devvm-home-backup, vzdump-vms, nfs-mirror and router-config-backup (joined
# 2026-10-05, the weekly site-router config backup). The first three were here from
# the start; devvm-home-backup and vzdump-vms joined on 2026-09-03, the former
# because nothing deployed it at all and the latter to close a drift window.
# nfs-mirror joined 2026-09-04, the last one still deployed by hand.
#
# Run by .woodpecker/pve-scripts-sync.yml. Lives in a file rather than inline in
# the pipeline because Woodpecker traces each `commands:` entry through
# /bin/sh -c, and a multi-line loop containing quotes failed to parse there
# ("syntax error: unterminated quoted string", pipeline #1466, 2026-09-03).
# A script is also something you can run `sh -n` over before landing it.
#
# Idempotent: copies the same bytes every run. It diffs first so the pipeline
# log shows the intended change even when nothing moves.
#
# Requires: openssh-client, a key at ~/.ssh/id_ed25519 authorised for
# root@$PVE_HOST, and $PVE_HOST in ~/.ssh/known_hosts. Run from the repo root.

set -eu

PVE_HOST="${PVE_HOST:-192.168.1.127}"
# vm300-restic-prune joined 2026-12-27: playbooks/pve-host.yml (tag
# vm300-backup) installs it with the rest of VM 300's backup, but nothing ran
# that playbook on a push, so a fix to the script would sit undeployed. Both
# copy the same repo files.
NAMES="${NAMES:-lvm-pvc-snapshot daily-backup offsite-sync-backup devvm-home-backup vzdump-vms nfs-mirror router-config-backup nightly-chain t3-state-pull vm300-restic-prune immich-synology-pull}"
# Scripts with no units of their own, copied to /usr/local/bin/<name>.
# kured-lock is sourced by nightly-chain (and by the k8s upgrade chain, which
# gets it from its ConfigMap instead). nfs-changes-take (2026-12-26) hands
# nfs-change-tracker's log to nfs-mirror and offsite-sync-backup, which both
# run it. pvc-backup-policy (2026-12-29) is the volume list lvm-pvc-snapshot
# and daily-backup both source. Helpers deploy before the scripts that call
# them.
HELPERS="${HELPERS:-kured-lock nfs-changes-take pvc-backup-policy}"

# Timers that are deployed but must stay off. Their script and units keep
# arriving with everyone else's, so re-enabling one is a single systemctl
# away, but this loop makes sure nothing quietly turns them back on.
#
# vzdump-vms, retired 2026-09-15. It read all 228 GiB of devvm's disk every
# Sunday at 01:00 and was the largest single IO cliff on the host: measured
# live on 2026-09-13, sdc read latency went from 0.23 ms to 107.26 ms and
# etcd write latency from 1.36 ms to 22.07 ms for the duration. Its own
# --ionice 7 does nothing, because sdc runs mq-deadline, which ignores
# ionice classes. The restore path it covered is now the devvm playbook plus
# devvm-home-backup, validated end to end on 2026-08-29, and the last three
# full images stay on /mnt/backup as a floor that no longer advances.
# Reasoning in docs/plans/2026-09-12-io-bottleneck-ssd-vs-spindles.md.
#
# Disabled rather than masked on purpose: these unit files live in
# /etc/systemd/system, and a mask puts its symlink at that same path, so it
# never takes and every run reports a change that no apply can settle.
# The five nightly backup steps, since 2026-11-10: nightly-chain starts them
# in dependency order (dumps, nfs-mirror, lvm-pvc-snapshot, daily-backup,
# devvm-home-backup, offsite-sync-backup), so their own timers must stay off
# or each would also run at its old time. Their timer files still ship, so
# running one step on its own schedule again is one systemctl away.
# t3-state-pull joined them on 2026-11-11, a chain step between
# devvm-home-backup and offsite-sync-backup.
DISABLED_TIMERS="${DISABLED_TIMERS:-vzdump-vms nfs-mirror lvm-pvc-snapshot daily-backup devvm-home-backup t3-state-pull offsite-sync-backup}"
# One SSH connection for the whole run. Without it each command was its own
# root login, about 84 a run and 2,415 on 2026-12-26, and every login writes
# about ten lines to the host's journal, which is on disk since 2026-12-26
# (docs/research/2026-12-26-write-sources.md, section 5).
SSH_OPTS="-o BatchMode=yes -o ControlMaster=auto -o ControlPath=/tmp/pve-sync-%C -o ControlPersist=300"
SSH="ssh $SSH_OPTS root@$PVE_HOST"
trap 'ssh $SSH_OPTS -O exit root@$PVE_HOST 2>/dev/null || true' EXIT

echo "---diff---"
for n in $NAMES; do
    $SSH "cat /usr/local/bin/$n" > "/tmp/remote.$n" 2>/dev/null || true
    if diff -u "/tmp/remote.$n" "scripts/$n.sh" > /dev/null 2>&1; then
        echo "$n.sh: unchanged"
    else
        diff -u "/tmp/remote.$n" "scripts/$n.sh" || true
    fi
    for u in service timer; do
        $SSH "cat /etc/systemd/system/$n.$u" > "/tmp/remote.$n.$u" 2>/dev/null || true
        if diff -u "/tmp/remote.$n.$u" "scripts/$n.$u" > /dev/null 2>&1; then
            echo "$n.$u: unchanged"
        else
            diff -u "/tmp/remote.$n.$u" "scripts/$n.$u" || true
        fi
    done
done

# put copies a script beside its target and renames it into place. scp onto
# the live file would rewrite the bytes a running job is still reading: bash
# reads a script as it goes, so a job that was running when CI deployed
# failed mid-run (offsite-sync-backup, 2026-12-26). A rename leaves the
# running job on the old file, and the next run gets the new one.
put() { # repo file, host path
    scp $SSH_OPTS "$1" "root@$PVE_HOST:$2.new"
    $SSH "chmod 755 '$2.new' && bash -n '$2.new' && mv -f '$2.new' '$2'"
}

echo "---applying---"
for n in $HELPERS; do
    put "scripts/$n.sh" "/usr/local/bin/$n"
    echo "$n: deployed (helper)"
done
for n in $NAMES; do
    put "scripts/$n.sh" "/usr/local/bin/$n"
    scp $SSH_OPTS "scripts/$n.service" "scripts/$n.timer" \
        "root@$PVE_HOST:/etc/systemd/system/"
    echo "$n: deployed"
done

echo "---disabling---"
for n in $DISABLED_TIMERS; do
    $SSH "systemctl disable --now $n.timer" || true
    echo "$n.timer: $($SSH "systemctl is-enabled $n.timer" 2>&1 || true) / $($SSH "systemctl is-active $n.timer" 2>&1 || true)"
done

echo "---reloading---"
$SSH "systemctl daemon-reload"
# Enable every timer that is not deliberately disabled, so a newly added unit
# runs without a hand step. A no-op for the ones already enabled (all six were
# on 2026-10-05, except vzdump-vms, which DISABLED_TIMERS skips).
for n in $NAMES; do
    case " $DISABLED_TIMERS " in *" $n "*) continue ;; esac
    $SSH "systemctl enable --now $n.timer" 2>&1 | grep -v '^Created symlink' || true
done
# Naming every timer explicitly: list-timers with no argument would hide a unit
# that failed to load, which is the failure this sync exists to surface.
for n in $NAMES; do
    case " $DISABLED_TIMERS " in *" $n "*) continue ;; esac
    $SSH "systemctl list-timers --no-pager --all $n.timer"
done

echo "---done---"
