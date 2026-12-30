#!/usr/bin/env bash

# Runs the NAS power watchdog once; the DSM task calls it every 5 min.

cd /var/services/homes/Administrator/server-power-cycle
# Load iDRAC creds / SNMP community from an out-of-band env file (chmod 600,
# NOT in git) so the iDRAC login + the SNMP community aren't baked into the binary.
# Also honours POWERON_MIN_CHARGE_PCT / MAINS_STABLE_DWELL_MINUTES overrides.
[ -f ./powercheck.env ] && set -a && . ./powercheck.env && set +a
# The boot watchdog's Slack and Forgejo tokens (chmod 600, written by
# deploy_to_nas.sh from Vault). Without the file the boot report waits.
[ -f ./boot-watchdog.env ] && set -a && . ./boot-watchdog.env && set +a
# A routine run writes nothing to the NAS disks, so they can hibernate
# (docs/runbooks/synology-storage.md, "Disk hibernation"): the program keeps
# its state and issue queue in RAM and writes the disk copies only on a change
# (quiet_store.go), and its logs go to tmpfs. Only a run that warned or changed
# that state copies its log into DSM's log, which lives on the disks too.
CACHE_DIR=${CACHE_DIR:-/tmp/powercheck}
export CACHE_DIR
run_logs="$CACHE_DIR/logs/$(date +%Y%m%dT%H%M%S)"
mkdir -p "$run_logs"
stamp() { stat -c %Y powercheck-state.json boot-issues.json 2>/dev/null | tr '\n' ' '; }
before=$(stamp)
./powercheck-armv8 -log_dir="$run_logs"
if [ -e "$run_logs/powercheck-armv8.WARNING" ] || [ "$(stamp)" != "$before" ]; then
    while IFS= read -r line; do
        msg=$(echo $line | grep -E '^[IWEF][0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}'| awk '{$1=$2=$3=$4=""; print $0}' | sed 's/^ *//')
        if [[ -n $msg ]]; then
            synologset1 sys info 0x11800000 "$msg"
        fi
    done < "$run_logs/powercheck-armv8.INFO"
fi
# A day of run logs stays in RAM for debugging.
find "$CACHE_DIR/logs" -mindepth 1 -maxdepth 1 -type d -mmin +1440 -exec rm -rf {} +

# Housekeeping on the disks runs once a day, at 03:00-03:04, inside the
# nightly backup copy, while the disks spin anyway.
[ "$(date +%H%M)" \< 0300 ] || [ "$(date +%H%M)" \> 0304 ] && exit 0

# Logs of the program before 2026-12-30 and of the retired restart watcher.
find ./logs -type f -mtime +7 -exec rm {} \;

# Cleanup DSM Task Scheduler run output
#
# The DSM task that runs this script had "save output results" pointed at a
# folder on the Backup share; it is off since 2026-12-30, so the folder only
# drains now. Task Scheduler writes one directory per
# execution there (output.log + script.log, a few hundred bytes each) and
# never rotates them. At the 5-minute cadence that is ~288 directories a day:
# measured 2026-08-24, task 1 held 90,008 run directories going back to
# 2023-12-15, and a retired task 6 still held 46,061 from before Jan 2022 —
# roughly 272,000 tiny files in total.
#
# The space is negligible; the cost is inode count. It slows anything that
# walks the share: `du` over /volume1/Backup no longer finishes on this DS218,
# and the weekly Storage Analyzer run reported 3,819 seconds of work.
#
# Same 7-day spirit as the ./logs cleanup above, with a longer window since
# these are the only record of a past run. Work is capped per invocation so a
# large pass cannot overrun the 5-minute schedule. Pruning by mtime
# also retires the leftovers of tasks that no longer exist.
SCHEDULER_OUTPUT="${SCHEDULER_OUTPUT:-/volume1/Backup/synoscheduler}"
SCHEDULER_RETAIN_DAYS="${SCHEDULER_RETAIN_DAYS:-30}"
SCHEDULER_PRUNE_MAX="${SCHEDULER_PRUNE_MAX:-500}"
if [ -d "$SCHEDULER_OUTPUT" ]; then
    find "$SCHEDULER_OUTPUT" -mindepth 2 -maxdepth 2 -type d \
        -mtime +"$SCHEDULER_RETAIN_DAYS" 2>/dev/null \
        | head -n "$SCHEDULER_PRUNE_MAX" \
        | while IFS= read -r run_dir; do
            rm -rf "$run_dir"
        done
fi
