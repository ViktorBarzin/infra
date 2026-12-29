#!/bin/bash
# Nightly snapshot of the claude-sessions ClickHouse to the PVE NFS share,
# mounted at /backups (ADR-0063, amended 2026-12-27; restore steps in
# docs/runbooks/restore-claude-sessions.md).
#
# What: every table of the databases claude, langfuse and netsec, raw netsec
# included, through Altinity clickhouse-backup. `clickhouse-backup create`
# freezes each table (ALTER TABLE ... FREEZE) into a local backup under
# /var/lib/clickhouse/backup/<name>: hard links to the live parts, plus each
# table's schema and part list. That needs the server's own files, so the job
# runs on the server's node with the same data volume mounted (main.tf).
#
# Snapshot: /backups/snap-<UTC stamp>/ is a complete backup on its own.
#   metadata.json   clickhouse-backup's summary of the backup, to read
#   metadata.tar    metadata.json and metadata/<db>/<table>.json (schema and
#                   part list); restore unpacks it first
#   shadow/<db>/<table>/<disk>/<part>.<id>.tar   one tar per data part
#   parts.tsv       each part tar, its size, and whether this run wrote it or
#                   linked it
# <id> is the first 16 hex digits of the SHA-256 of the part's checksums.txt,
# which holds the checksum of every file in the part. The part name alone is
# not enough: after a TRUNCATE, or a table made again under the same name, a
# name can come back with other rows.
#
# Hard links: a part never changes once written; merges and mutations write
# new parts under new names. A part tar that the previous snapshot holds under
# the same path becomes a hard link to that file, so a run writes only the
# parts created since the last one: new rows and merged parts. No snapshot
# depends on another. Deleting one drops its links, and a file stays as long
# as any snapshot links it.
#
# Why a tar per part and not the part's files: netsec.eve keeps its JSON
# payload as about 1,000 subcolumns, so each of its parts holds about 2,000
# files, and the backup held 332,548 files in 2,058 parts on 2026-12-26. Over
# this NFS mount rsync --link-dest made 243 links a second: 23 minutes a night
# to link files that did not change, and 332,548 more names a night for
# nfs-mirror and offsite-sync to walk. A tar per part is 2,058 links.
#
# Bandwidth: tar sleeps one second after each BACKUP_BANDWIDTH bytes it
# writes. The share is on the Proxmox host's sdc, and so is etcd: unthrottled
# writes there pushed etcd WAL fsync p99 to 8 s and restarted kube-apiserver
# (2026-11-29 to 2026-12-12, under the native backup this script replaced).
#
# Retention: a snapshot is deleted once the stamp in its name is KEEP_DAYS
# old, each on its own; the newest is always kept. snap-*.part is a run that
# did not finish: the next run links from it, and it is deleted once a day
# old. Only snap-* is ever deleted, so a copy kept by hand (keep-*) stays.
# The native BACKUP chains written until 2026-12-27 (full-*, incr-*) expire
# by the rules they were written under, below; once the last chain is gone,
# about 2027-01-31, that step finds nothing.
set -euo pipefail

BACKUP_BANDWIDTH=${BACKUP_BANDWIDTH:-8388608}
KEEP_DAYS=${KEEP_DAYS:-35}
ROOT=${BACKUP_ROOT:-/backups}
TABLES=${BACKUP_TABLES:-claude.*,langfuse.*,netsec.*}
LOCAL=/var/lib/clickhouse/backup

t0=$(date -u +%s)
name="snap-$(date -u +%Y%m%d-%H%M%S)"

# One run at a time: two runs could delete each other's unfinished snapshot.
exec 9>"$ROOT/.snapshot.lock"
if ! flock -n 9; then
  echo "another snapshot run holds $ROOT/.snapshot.lock"
  exit 1
fi

# A run that died left its local backup, which keeps parts that merges have
# replaced on the data volume, and maybe a frozen shadow.
for d in "$LOCAL"/snap-*; do
  if [ -d "$d" ]; then clickhouse-backup delete local "${d##*/}"; fi
done
clickhouse-backup clean

clickhouse-backup create --tables "$TABLES" "$name"
trap 'clickhouse-backup delete local "$name" || true' EXIT
# create makes a folder backup/ on every ClickHouse disk, the server's disk
# "backups" on this share included; nothing is ever written there.
rmdir "$ROOT/backup" 2>/dev/null || true

# Link sources, newest complete snapshot first, then unfinished runs.
prev=
partial=()
for d in "$ROOT"/snap-*; do
  if [[ ${d##*/} =~ ^snap-[0-9]{8}-[0-9]{6}$ ]]; then prev=$d; fi
  if [[ ${d##*/} =~ ^snap-[0-9]{8}-[0-9]{6}\.part$ ]]; then partial+=("$d"); fi
done
from=()
if [ -n "$prev" ]; then from+=("$prev"); fi
from+=("${partial[@]}")

dst="$ROOT/$name.part"
mkdir "$dst"
# tar counts 10 KiB records: sleep 1 s each BACKUP_BANDWIDTH bytes.
checkpoint=$(( BACKUP_BANDWIDTH / 10240 ))
if [ "$checkpoint" -lt 1 ]; then checkpoint=1; fi
summary=$(perl -e '
  use strict; use warnings;
  use Digest::SHA;
  use File::Glob qw(bsd_glob);
  use File::Path qw(make_path);
  my ($src, $dst, $checkpoint, @from) = @ARGV;
  # Sizes of the tars the link sources hold, from their parts.tsv, so a
  # linked tar needs no stat over NFS.
  my %size;
  for my $f (@from) {
    open(my $fh, "<", "$f/parts.tsv") or next;
    while (<$fh>) { chomp; my ($t, $s) = split /\t/; $size{"$f/$t"} = $s }
    close $fh;
  }
  open(my $tsv, ">", "$dst/parts.tsv.tmp") or die "parts.tsv: $!";
  my ($linked, $written, $lbytes, $wbytes) = (0, 0, 0, 0);
  for my $p (sort(bsd_glob("$src/shadow/*/*/*/*"))) {
    next unless -d $p;
    my $rel = substr($p, length($src) + 1);
    my ($dir, $part) = $rel =~ m{^(.*)/([^/]+)$};
    open(my $ck, "<", "$p/checksums.txt") or die "$rel/checksums.txt: $!";
    binmode $ck;
    my $id = substr(Digest::SHA->new(256)->addfile($ck)->hexdigest, 0, 16);
    close $ck;
    my $tar = "$rel.$id.tar";
    make_path("$dst/$dir");
    my $size;
    for my $f (@from) {
      if (link("$f/$tar", "$dst/$tar")) {
        $size = $size{"$f/$tar"} // (stat("$dst/$tar"))[7];
        last;
      }
      die "link $f/$tar: $!\n" unless $!{ENOENT};
    }
    if (defined $size) {
      $linked++; $lbytes += $size;
      print $tsv "$tar\t$size\tlinked\n";
      next;
    }
    system("tar", "-cf", "$dst/$tar.tmp", "--sort=name",
           "--checkpoint=$checkpoint", "--checkpoint-action=sleep=1",
           "-C", "$src/$dir", $part) == 0 or die "tar $rel failed\n";
    rename("$dst/$tar.tmp", "$dst/$tar") or die "rename $tar: $!\n";
    $size = (stat("$dst/$tar"))[7];
    $written++; $wbytes += $size;
    print $tsv "$tar\t$size\twritten\n";
  }
  close $tsv or die "parts.tsv: $!";
  rename("$dst/parts.tsv.tmp", "$dst/parts.tsv") or die "rename parts.tsv: $!";
  print "linked=$linked linked_bytes=$lbytes written=$written written_bytes=$wbytes\n";
' "$LOCAL/$name" "$dst" "$checkpoint" "${from[@]}")
echo "$summary"
tar -cf "$dst/metadata.tar" -C "$LOCAL/$name" --exclude=./shadow .
cp "$LOCAL/$name/metadata.json" "$dst/metadata.json"
mv "$dst" "$ROOT/$name"
clickhouse-backup delete local "$name"
trap - EXIT

lines=$(clickhouse-client --host "$CLICKHOUSE_HOST" --port 9000 --user default --password "$CLICKHOUSE_PASSWORD" -q "SELECT count() FROM claude.lines")

# Retention of snapshots, by the stamp in the name.
cutoff=$(date -u -d "$KEEP_DAYS days ago" +%Y%m%d%H%M%S)
stale=$(date -u -d "1 day ago" +%Y%m%d%H%M%S)
for d in "$ROOT"/snap-*; do
  [ -d "$d" ] || continue
  n=${d##*/}
  if [[ $n =~ ^snap-([0-9]{8})-([0-9]{6})$ ]]; then
    if [ "${BASH_REMATCH[1]}${BASH_REMATCH[2]}" -lt "$cutoff" ] && [ "$n" != "$name" ]; then
      echo "delete $n"
      rm -rf -- "$d"
    fi
  elif [[ $n =~ ^snap-([0-9]{8})-([0-9]{6})\.part$ ]]; then
    if [ "${BASH_REMATCH[1]}${BASH_REMATCH[2]}" -lt "$stale" ]; then
      echo "delete unfinished $n"
      rm -rf -- "$d"
    fi
  fi
done

# Retention of the native chains (full-*, incr-*), unchanged from the native
# backup script (files/backup.sh in git history): each backup names its base
# in .backup; a chain is deleted when its newest backup is older than
# KEEP_DAYS, and no backup is deleted while a kept one depends on it.
perl -e '
  use strict; use warnings;
  my ($root, $keep_days, $now) = @ARGV;
  opendir(my $dh, $root) or die "$root: $!";
  my @dirs = grep { /^(full|incr)-\d{8}-\d{6}$/ } readdir($dh);
  closedir $dh;
  exit 0 unless @dirs;
  my (%base, %stamp, @partial);
  for my $d (@dirs) {
    if (! -f "$root/$d/.backup") {
      push @partial, $d if -M "$root/$d" > 2;
      next;
    }
    # <base_backup> is in the first few hundred bytes; the rest of .backup
    # lists every file (224 MB across the chains on 2026-12-27).
    open(my $fh, "<", "$root/$d/.backup") or die "$d/.backup: $!";
    defined(read($fh, my $x, 4096)) or die "$d/.backup: $!";
    close $fh;
    ($base{$d}) = $x =~ m{<base_backup>Disk\(&apos;[^&]*&apos;, &apos;([^&]+)&apos;\)</base_backup>};
    my ($y, $mo, $da, $h, $mi, $s) = $d =~ /-(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)$/;
    $stamp{$d} = sprintf("%04d%02d%02d%02d%02d%02d", $y, $mo, $da, $h, $mi, $s);
  }
  my %chain;
  for my $d (keys %stamp) {
    my ($r, %seen) = ($d);
    while (defined $base{$r} && exists $stamp{$base{$r}} && !$seen{$r}++) { $r = $base{$r} }
    push @{ $chain{$r} }, $d;
  }
  my @t = gmtime($now - $keep_days * 86400);
  my $cutoff = sprintf("%04d%02d%02d%02d%02d%02d", $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
  my (%drop, %keep);
  for my $r (keys %chain) {
    my ($newest) = sort { $b cmp $a } map { $stamp{$_} } @{ $chain{$r} };
    my $old = $newest lt $cutoff;
    for my $d (@{ $chain{$r} }) { if ($old) { $drop{$d} = 1 } else { $keep{$d} = 1 } }
  }
  for my $d (keys %keep) {
    my ($b, %seen) = ($base{$d});
    while (defined $b && !$seen{$b}++) {
      die "retention would delete $b, a base of kept $d\n" if $drop{$b};
      $b = $base{$b};
    }
  }
  for my $d (sort(keys %drop), sort(@partial)) {
    print "delete $d\n";
    system("rm", "-rf", "--", "$root/$d") == 0 or die "rm $d failed\n";
  }
  printf "native chains: kept %d backups in %d chains\n", scalar(keys %keep), scalar(grep { !$drop{$_} } keys %chain);
' "$ROOT" "$KEEP_DAYS" "$(date -u +%s)"

dur=$(( $(date -u +%s) - t0 ))
written_bytes=$(printf '%s\n' "$summary" | sed -n 's/.* written_bytes=\([0-9]*\).*/\1/p')
linked_bytes=$(printf '%s\n' "$summary" | sed -n 's/.* linked_bytes=\([0-9]*\).*/\1/p')
bytes=$(( linked_bytes + written_bytes ))
echo "snapshot written: $ROOT/$name bytes=$bytes written_bytes=$written_bytes lines=$lines duration_s=$dur"
# No "# TYPE" lines: other backup jobs push these names untyped, and
# Pushgateway rejects a push whose type disagrees (400 Bad Request).
# backup_output_bytes is the whole snapshot, backup_written_bytes what this
# run wrote to the share.
cat > /tmp/metrics <<METRICS
backup_last_success_timestamp $(date -u +%s)
backup_duration_seconds $dur
backup_output_bytes{kind="snapshot"} $bytes
backup_written_bytes $written_bytes
claude_sessions_backup_lines $lines
METRICS
wget -qO- --post-file=/tmp/metrics "$PUSHGATEWAY/metrics/job/claude-sessions-backup" || { echo "pushgateway push failed"; exit 1; }
