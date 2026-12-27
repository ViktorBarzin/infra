#!/usr/bin/env bash
# Consistent online backup of each t3 user's ~/.t3 state.sqlite (chat/session
# history AND auth tables). ~/.t3 lives on the devvm local disk — NOT a K8s PVC and
# NOT in the 3-2-1 pipeline — so without this it is the only copy and a rebuild
# loses it. It also makes a t3 version bump REVERSIBLE: 0.0.25+ migrate the schema
# FORWARD (a one-way door), so a clean pre-bump backup turns rollback into a restore
# instead of per-user sqlite surgery (see runbooks/t3-version-bump.md). Runs as root
# via t3-backup-state.timer; the per-user .backup runs AS the owning user so the live
# WAL/-shm files keep their owner and the running t3-serve is never perturbed.
set -uo pipefail
DEST="${T3_BACKUP_DEST:-/var/backups/t3-state}"
# 6 (was 14): wizard's state.sqlite grew to ~1.1GB, and the gated nightly tracker
# adds a pre-bump snapshot per bump on top of this daily one — 14 x ~1.1GB would
# fill the devvm root fs. 6 is ample (rollback only ever needs the most recent
# pre-bump backup). Bump per user via T3_BACKUP_KEEP if a DB is small.
# 3 (was 6) since 2026-12-05: wizard's statev2.sqlite reached 6.1 GB and the six
# copies took 13 GB of the 223 GB root fs. The timer is weekly since the same
# day, so 3 copies are three weeks of rollback.
KEEP="${T3_BACKUP_KEEP:-3}"
MAP="${T3_USER_MAP:-/etc/ttyd-user-map}"
LOG() { logger -t t3-backup-state "$*"; echo "t3-backup-state: $*"; }

ts=$(date +%Y%m%d-%H%M%S)
# RHS of each non-comment "authentik=os_user" line = an OS user owning a ~/.t3.
# Named users only (t3-cutover-user-service backs up one user before it moves them).
if [[ $# -gt 0 ]]; then users=("$@"); else
mapfile -t users < <(awk -F= '!/^[[:space:]]*#/ && NF==2 { gsub(/[[:space:]]/,"",$2); print $2 }' "$MAP" 2>/dev/null | sort -u)
fi
[[ ${#users[@]} -gt 0 ]] || { LOG "no users in $MAP; nothing to back up"; exit 0; }

rc=0
for u in "${users[@]}"; do
  # t3 0.1.0 imports state.sqlite into statev2.sqlite on first start and stops
  # writing state.sqlite, so back up whichever one the serve uses. The backup
  # keeps the state-<ts> name so retention and the updater's seed glob still match.
  src="${T3_HOME_BASE:-/home}/$u/.t3/userdata/statev2.sqlite"
  [[ -f "$src" ]] || src="${T3_HOME_BASE:-/home}/$u/.t3/userdata/state.sqlite"
  if [[ ! -f "$src" ]]; then LOG "skip $u (no state.sqlite)"; continue; fi
  out="$DEST/$u"; dst="$out/state-$ts.sqlite.gz"
  # The copy is written under hidden temp names and renamed when complete, so
  # no other tool ever sees a half-written snapshot under a state-* name.
  # On 2026-11-12 a pre-bump snapshot ran at the same time as this one, so this
  # copy was not the newest *.sqlite; devvm-cleanup gzipped it mid-write and
  # unlinked it, the [[ -s ]] check failed, and a truncated .gz stayed behind.
  tmp="$out/.state-$ts.partial"; tmpgz="$out/.state-$ts.partial.gz"
  install -d -o "$u" -g "$u" -m 0700 "$out"
  # Free-space guard. The uncompressed copy needs about as much room as the
  # source, and /var/backups shares the root fs with /home, docker and the
  # logs. On 2026-11-30 a 6.5 GB copy ran / out of space (rsyslog failed in the
  # same second), which hurts the whole box, not just this backup. So skip with
  # a clear line when the copy plus headroom would not fit. The next night
  # retries.
  need=$(( $(stat -c%s "$src") + $(stat -c%s "$src-wal" 2>/dev/null || echo 0) \
           + ${T3_BACKUP_HEADROOM_MB:-2048} * 1024 * 1024 ))
  avail=$(df -Pk "$out" 2>/dev/null | awk 'NR==2 { print $4 }')  # KiB
  if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail * 1024 < need )); then
    avail=$((avail * 1024))
    LOG "WARN: backup SKIPPED for $u ($src): $((avail >> 20)) MiB free on $out, need $((need >> 20)) MiB"
    rc=1
  else
  # SQLite's online backup API in ONE step (pages=-1). It holds a single read
  # snapshot for the whole copy, so it is consistent, and concurrent writers on
  # the live WAL database neither block nor restart it. (The sqlite3 CLI's
  # .backup steps 100 pages at a time and restarts on every write, which is why
  # it was avoided here at first.) It copies pages sequentially, with no sort
  # and no temp files.
  # Until 2026-12-01 this was VACUUM INTO, which rebuilds every table and index.
  # At 6.5 GB that took a 3.6 G memory peak, spilled sorts to the /tmp tmpfs,
  # and ran past the 3600 s timeout while devvm-cleanup was busy on the disk
  # (infra#234).
  # The copy is gzipped straight away, while it is still in the page cache, and
  # the uncompressed copy is deleted. Until 2026-12-05 devvm-cleanup gzipped it
  # at 04:00 the next night, which read the whole file back from disk a second
  # time. SQLite has no way to stream a consistent copy into a pipe here (no
  # sqlite_dbpage in this build), so the short-lived uncompressed file stays.
  # gzip, not zstd, because t3-state-pull and t3-restore-state read .gz.
  # Runs as the owning user so WAL/-shm ownership stays right for the live
  # serve. The timeout caps a pathological run; it is 3 h because the unit caps
  # reads at 100 IOPS (t3-backup-state.service).
  err=$(runuser -u "$u" -- timeout "${T3_BACKUP_TIMEOUT:-10800}" python3 -I -c '
import gzip, os, shutil, sqlite3, sys
src = sqlite3.connect(sys.argv[1], timeout=120)
dst = sqlite3.connect(sys.argv[2])
src.backup(dst, pages=-1)
# The copy inherits the WAL flag; make it one self-contained file.
dst.execute("PRAGMA journal_mode=DELETE").fetchall()
dst.close()
src.close()
with open(sys.argv[2], "rb") as f, open(sys.argv[3], "wb") as raw:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=6) as gz:
        shutil.copyfileobj(f, gz, 1 << 20)
    raw.flush()
    os.fsync(raw.fileno())
os.unlink(sys.argv[2])
' "$src" "$tmp" "$tmpgz" 2>&1)
  if [[ $? -eq 0 && -s "$tmpgz" ]] && mv -f "$tmpgz" "$dst"; then
    LOG "backed up $u -> $dst ($(stat -c%s "$dst" 2>/dev/null) bytes)"
  else
    LOG "WARN: backup FAILED for $u ($src): ${err:-no output (killed by the ${T3_BACKUP_TIMEOUT:-10800}s timeout?)}"; rc=1
  fi
  rm -f "$tmp" "$tmp-journal" "$tmp-wal" "$tmp-shm" "$tmpgz"
  fi
  # Retention: keep newest $KEEP per user.
  #
  # The glob must match BOTH state-*.sqlite and state-*.sqlite.gz. Daily
  # copies are .gz and pre-bump copies (t3-safe-restart.sh) are .sqlite. A
  # .sqlite-only glob stopped seeing the compressed ones on 2026-09-15:
  # retention silently became a no-op and the directory would have grown
  # without bound. Found the same day, before any generation was lost.
  ls -1t "$out"/state-*.sqlite "$out"/state-*.sqlite.gz 2>/dev/null \
    | tail -n +$((KEEP+1)) | xargs -r rm -f
done
LOG "done (rc=$rc)"
exit $rc
