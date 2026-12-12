#!/bin/sh
# Points the HAOS host's own systemd-journal-upload at the homelab receiver and
# keeps it running. The uploader is the host's binary under its stock hardened
# unit; this add-on only writes a runtime drop-in (HAOS /etc is read-only, /run
# is tmpfs, so the drop-in is rewritten at every start) and watches the unit.
# It also keeps the host's journal in RAM instead of on the SD card: Loki has
# the logs, and the card copy cost ~0.5 GB/day of writes. At stop (a clean
# reboot stops add-ons first) the RAM journal is written to the card, so the
# logs of a network outage survive the Wi-Fi watchdog's reboot.
# Stopping the add-on stops the upload, removes the drop-ins and puts the
# journal back on the card.
# At start it also switches off the kernel's MGLRU thrashing guard
# (lru_gen/min_ttl_ms, see README "Memory": it killed add-ons with swap free).
set -eu
. /app/lib.sh

OPTIONS=/data/options.json
UNIT=systemd-journal-upload.service
DROPIN_DIR=/run/systemd/system/$UNIT.d
DROPIN=$DROPIN_DIR/50-homelab.conf
STATE=/var/lib/systemd/journal-upload/state
# The uploader rewrites its cursor every few seconds; it does so in RAM, and
# save_cursor copies it to $STATE on the card hourly and at stop. After a
# freeze it resumes from the last hourly copy.
RUN_STATE_DIR=/run/journal-upload
RUN_STATE=$RUN_STATE_DIR/state
SAVE_EVERY=60 # loop rounds of 60 s
STUCK_LIMIT=10 # rounds with no upload progress before the uploader is restarted
JOURNALD_DIR=/run/systemd/journald.conf.d
JOURNALD_DROPIN=$JOURNALD_DIR/50-homelab.conf
# journald removes this flag when it writes to RAM and sets it on a flush.
FLUSHED=/run/systemd/journal/flushed
MIN_TTL=/sys/kernel/mm/lru_gen/min_ttl_ms

host() { nsenter -t 1 -m -- "$@"; }
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

RAM_JOURNAL=$(option_ram_journal "$OPTIONS")
if ! valid_size "$RAM_JOURNAL"; then
  log "ram_journal option '$RAM_JOURNAL' is not a size such as 48M or 1G"
  exit 1
fi
url=$(option_url "$OPTIONS")
if ! valid_url "$url"; then
  log "url option '$url' is not an http(s) URL without spaces or quotes"
  exit 1
fi

install_dropin() {
  render_dropin "$url" "$RUN_STATE" "${1:-}" | host sh -c "mkdir -p '$DROPIN_DIR' && cat > '$DROPIN'"
  host systemctl daemon-reload
}

# The RAM cursor starts as the card copy (once per boot: /run survives
# add-on restarts).
seed_cursor() {
  host sh -c "mkdir -p '$RUN_STATE_DIR' && chown systemd-journal-upload:systemd-journal-upload '$RUN_STATE_DIR' &&
    if [ ! -s '$RUN_STATE' ] && [ -s '$STATE' ]; then cp -p '$STATE' '$RUN_STATE'; fi"
}

save_cursor() {
  host sh -c "[ -s '$RUN_STATE' ] || exit 0; cmp -s '$RUN_STATE' '$STATE' && exit 0;
    cp -p '$RUN_STATE' '$STATE.tmp' && mv '$STATE.tmp' '$STATE'"
}

# The cursor of the first JSON entry journalctl prints for "$1" (extra
# journalctl arguments), cut on the host so the whole journal never streams
# through nsenter.
host_first_cursor() {
  host sh -c "journalctl -q -o json --no-pager $1 2>/dev/null | head -n 1" | first_cursor
}

# A saved cursor can be AHEAD of the journal. journald numbers entries from the
# tail of the card journal under one seqnum ID, so after a freeze (the RAM
# journal is lost; the card copy of the cursor points into it) the new boot
# reuses seqnums below the cursor. The uploader compares by seqnum first, so it
# skips every new entry until the numbers climb past it, for days (infra#242).
# journalctl --cursor seeks the same way: if it finds nothing at or after the
# cursor, drop it and start from this boot.
drop_stale_cursor() {
  saved=$(host cat "$RUN_STATE" 2>/dev/null | state_cursor || true)
  [ -n "$saved" ] || return 0
  if valid_cursor "$saved" && [ -n "$(host_first_cursor "--cursor='$saved'")" ]; then
    return 0
  fi
  log "saved cursor is past the end of the journal (entries lost in a freeze); uploading from the start of this boot"
  host rm -f "$RUN_STATE"
}

start_unit() {
  host systemctl reset-failed "$UNIT" 2>/dev/null || true
  host systemctl restart "$UNIT"
}

# Journal to RAM. Relinquish first so the restart (needed to read the new
# RuntimeMaxUse) opens the RAM journal, not the card one.
journal_to_ram() {
  want=$(render_journald_dropin "$RAM_JOURNAL")
  have=$(host cat "$JOURNALD_DROPIN" 2>/dev/null || true)
  host journalctl --relinquish-var
  if [ "$want" != "$have" ]; then
    printf '%s\n' "$want" | host sh -c "mkdir -p '$JOURNALD_DIR' && cat > '$JOURNALD_DROPIN'"
    host systemctl restart systemd-journald
  fi
}

cleanup() {
  log "add-on stopping: stopping the uploader, writing the RAM journal to the card"
  host systemctl stop "$UNIT" || true
  save_cursor || log "could not save the cursor to the card"
  host rm -f "$DROPIN" "$JOURNALD_DROPIN"
  host systemctl daemon-reload || true
  host journalctl --flush || log "journal flush failed"
  exit 0
}
trap cleanup TERM INT

# /sys is read-only in the add-on; the host's mount namespace has it writable.
# The value is lost at reboot, so it is set at every start.
if host sh -c "[ -w '$MIN_TTL' ] && echo 0 > '$MIN_TTL'"; then
  log "lru_gen min_ttl_ms set to $(host cat "$MIN_TTL")"
else
  log "could not set lru_gen min_ttl_ms; it stays $(host cat "$MIN_TTL" 2>/dev/null || echo unknown)"
fi

# With no cursor yet (first install, or a stale one dropped), start from the first entry of the
# current boot rather than the whole 500 MB journal.
seed_cursor
drop_stale_cursor
cursor=""
if ! host test -s "$RUN_STATE"; then
  cursor=$(host_first_cursor -b)
fi
install_dropin "$cursor"
start_unit
log "uploading the journal to $url${cursor:+ (first run: from the start of this boot)}"
journal_to_ram || log "could not move the journal to RAM; it stays on the card"
log "journal kept in RAM (up to $RAM_JOURNAL), written to the card when the add-on stops"

round=0
stuck=0
last_cursor=""
while true; do
  sleep 60 &
  wait $! || true
  round=$((round + 1))
  if [ $((round % SAVE_EVERY)) = 0 ]; then
    save_cursor || log "could not save the cursor to the card"
  fi
  if [ -n "$cursor" ] && host test -s "$RUN_STATE"; then
    cursor=""
    install_dropin ""
    log "cursor saved; later restarts resume from it"
  fi
  if host test -e "$FLUSHED"; then
    log "journal was flushed to the card; moving it back to RAM"
    host journalctl --relinquish-var || log "relinquish failed"
  fi
  if ! host systemctl is-active --quiet "$UNIT"; then
    log "uploader not active, restarting it"
    start_unit || log "restart failed: $(host systemctl is-active "$UNIT" || true)"
  fi
  now_cursor=$(host cat "$RUN_STATE" 2>/dev/null | state_cursor || true)
  newer=no
  if valid_cursor "$now_cursor" &&
    [ -n "$(host journalctl --after-cursor="$now_cursor" -n 1 -q -o cat 2>/dev/null)" ]; then
    newer=yes
  fi
  stuck=$(stuck_rounds "$stuck" "$last_cursor" "$now_cursor" "$newer")
  last_cursor=$now_cursor
  if [ "$stuck" -ge "$STUCK_LIMIT" ]; then
    log "no upload progress for $stuck minutes; restarting the uploader"
    start_unit || log "restart failed"
    stuck=0
  fi
done
