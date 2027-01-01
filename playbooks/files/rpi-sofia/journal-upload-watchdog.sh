#!/bin/sh
# Restarts systemd-journal-upload when it has stopped making progress.
#
# The uploader sends this Pi's journal to the alloy-journal receiver in the
# cluster (10.0.20.200:19532). When the far end of its connection vanishes
# (the receiver pod was replaced), it stays active and keeps answering the
# systemd watchdog, but sends nothing and logs no error. The Home Assistant
# add-on that runs the same uploader on ha-london and ha-sofia restarts it
# after 10 minutes without progress (ha-addons/journal_upload/run.sh); this is
# the same check for the stock unit.
#
# Progress is the saved cursor moving. The uploader rewrites its state file
# after each batch, so a state file older than STUCK_AFTER seconds while the
# journal holds entries after its cursor means it is stuck. A missing state
# file is stuck only once the unit has been up that long without writing one.
# Run by journal-upload-watchdog.timer (playbooks/rpi-sofia-netmap.yml).
set -eu

UNIT=systemd-journal-upload.service
STATE=${STATE:-/run/systemd-journal-upload/state}
STUCK_AFTER=${STUCK_AFTER:-600}

now=$(date +%s)

if ! systemctl is-active --quiet "$UNIT"; then
  echo "uploader not active; starting it"
  systemctl reset-failed "$UNIT" 2>/dev/null || true
  exec systemctl start "$UNIT"
fi

if [ ! -s "$STATE" ]; then
  since=$(systemctl show -P ActiveEnterTimestampMonotonic "$UNIT")
  up=$(( $(cut -d' ' -f1 /proc/uptime | cut -d. -f1) - since / 1000000 ))
  if [ "$up" -ge "$STUCK_AFTER" ]; then
    echo "uploader up ${up}s without saving a cursor; restarting it"
    exec systemctl restart "$UNIT"
  fi
  exit 0
fi

age=$(( now - $(stat -c %Y "$STATE") ))
[ "$age" -ge "$STUCK_AFTER" ] || exit 0

cursor=$(sed -n 's/^LAST_CURSOR=//p' "$STATE" | tail -n 1)
if [ -n "$cursor" ] &&
  [ -z "$(journalctl --after-cursor="$cursor" -n 1 -q -o cat 2>/dev/null)" ]; then
  exit 0 # nothing new to send
fi
echo "no upload progress for ${age}s with newer journal entries; restarting the uploader"
exec systemctl restart "$UNIT"
