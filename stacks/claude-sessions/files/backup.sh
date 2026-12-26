#!/bin/bash
# Nightly backup of the claude-sessions ClickHouse to the PVE NFS share
# (mounted at /backups in both the server pod and this job).
#
# What: ClickHouse's native BACKUP of the databases claude, langfuse and netsec,
# each one that exists. netsec is whole: the raw tables (flows, eve, tetragon,
# technitium, ...) as well as the *_hourly rollups. From 2026-11-11 to
# 2026-12-26 only the rollups were saved (decision of 2026-11-11, reversed
# in ADR-0063), and langfuse was not saved at all.
#
# Chain: Sunday takes a full backup, which starts a new chain. Every other run
# is an incremental against the newest finished backup, full or incremental,
# so each daily holds only the parts written since the day before. A restore
# reads back through the chain to its full; ClickHouse follows the bases by
# itself (docs/runbooks/restore-claude-sessions.md). A full is also taken when
# none exists, when the newest full is 7 days old or more (a missed Sunday), or
# with FORCE_FULL=1.
#
# Retention: 35 days, and a chain expires as one unit. The chains are read
# from the .backup metadata (each incremental names its base), never from
# file times: a chain is deleted when its newest backup is older than
# KEEP_DAYS, and no backup is deleted while a kept backup depends on it.
# Only directories named full-* or incr-* are ever deleted, so a backup kept
# by hand under another name (keep-*) stays until someone removes it.
#
# Hard links: a full repeats every part that has not changed since the last
# chain. After a full finishes, each file in it whose name, size and checksum
# in the .backup metadata all match a file stored in an older backup becomes
# a hard link to that file. ClickHouse writes the full in any case; the links
# give the space back. nfs-mirror and offsite-sync copy with rsync -H, so sda
# and the Synology keep the links too.
#
# Bandwidth cap: the BACKUP query reads at most BACKUP_BANDWIDTH bytes/s
# (ClickHouse max_backup_bandwidth, 0 = unlimited). Unthrottled, the run
# that the nightly-chain starts at ~00:01 UTC copied 7.7 GB in ~280 s
# (2026-12-12). The data is on sdd, but the copy lands on /srv/nfs on the
# Proxmox host's sdc, where etcd lives: sdc ran 80-90% busy and etcd WAL fsync
# p99 hit 8 s from 00:03 to the end of the backup every night, and kube-apiserver
# failed liveness and restarted on 11-29, 12-06 (twice, both full backups),
# 12-11 and 12-12 (ControlPlaneStaticPodRestarted). At 8 MiB/s a 25 GB full
# takes about 52 min, inside the chain's 2 h dump timeout.
#
# Client timeout: BACKUP runs synchronously and sends the client nothing until
# it ends, so clickhouse-client's default receive_timeout (300 s) expired on
# every capped full. The server finished the backup anyway, but the client
# exited 159, the Job retried, and the retry started a second 15 GiB full on
# sdc (2026-12-13: EtcdWalFsyncSlow). RECEIVE_TIMEOUT matches the chain's
# 2 h dump timeout.
#
# Retries are cheap: only backups ClickHouse finished (they hold a .backup
# file) count as a base, and a Sunday retry after today's full has finished
# takes an incremental instead of another full.
set -euo pipefail

BACKUP_BANDWIDTH=${BACKUP_BANDWIDTH:-8388608}
RECEIVE_TIMEOUT=${RECEIVE_TIMEOUT:-7200}
KEEP_DAYS=${KEEP_DAYS:-35}
ROOT=${BACKUP_ROOT:-/backups}
ch() { clickhouse-client --host "$CH_HOST" --port 9000 --user default --password "$CLICKHOUSE_PASSWORD" --max_backup_bandwidth="$BACKUP_BANDWIDTH" --receive_timeout="$RECEIVE_TIMEOUT" "$@"; }

t0=$(date -u +%s)
stamp=$(date -u +%Y%m%d-%H%M%S)
today=$(date -u +%Y%m%d)

# DATABASE claude, DATABASE langfuse, DATABASE netsec: those that exist.
what=$(ch -q "SELECT arrayStringConcat(groupArray(concat('DATABASE ', name)), ', ')
  FROM (SELECT name FROM system.databases WHERE name IN ('claude', 'langfuse', 'netsec') ORDER BY name)")
if [ -z "$what" ]; then
  echo "no database to back up"
  exit 1
fi

# Finished backups (a directory without .backup is an interrupted run), oldest
# first by the UTC stamp in the name.
finished=$(for d in "$ROOT"/full-* "$ROOT"/incr-*; do
  if [ -f "$d/.backup" ]; then basename "$d"; fi
done | awk -F- '{ print $2 $3 " " $0 }' | sort | cut -d' ' -f2)
newest=$(printf '%s\n' "$finished" | tail -1)
newest_full=$(printf '%s\n' "$finished" | grep '^full-' | tail -1 || true)
full_day=${newest_full:5:8}

if [ -z "$newest_full" ] || [ "${FORCE_FULL:-0}" = 1 ] || \
   [ "$full_day" -le "$(date -u -d '7 days ago' +%Y%m%d)" ] || \
   { [ "$(date -u +%u)" = 7 ] && [ "$full_day" != "$today" ] && [ "${FORCE_INCREMENTAL:-0}" != 1 ]; }; then
  kind=full
  name="full-$stamp"
  base=none
  query="BACKUP $what TO Disk('backups', '$name')"
else
  kind=incremental
  name="incr-$stamp"
  base=$newest
  query="BACKUP $what TO Disk('backups', '$name') SETTINGS base_backup = Disk('backups', '$base')"
fi

echo "backup kind=$kind name=$name base=$base what=$what"
result=$(ch -q "$query" --format TSV)
echo "$result"
status=$(printf '%s' "$result" | cut -f2)
if [ "$status" != BACKUP_CREATED ]; then
  echo "backup failed: status=$status"
  exit 1
fi
if [ ! -f "$ROOT/$name/.backup" ]; then
  echo "backup reported success but $ROOT/$name/.backup is missing"
  exit 1
fi

# Hard-link a new full's files to the same files in older backups. A file is
# the same only when its name, size and checksum in both .backup files match.
# Of several older copies the one whose path sorts first is used: rsync -H
# (nfs-mirror) then finds the group's first path already on sda and links the
# new one to it instead of copying it.
if [ "$kind" = full ]; then
  perl -e '
    use strict; use warnings;
    my ($root, $new, @older) = @ARGV;
    sub unxml { my $s = shift; $s =~ s/&lt;/</g; $s =~ s/&gt;/>/g; $s =~ s/&quot;/"/g; $s =~ s/&apos;/\x27/g; $s =~ s/&amp;/&/g; return $s }
    # The files a backup holds itself: not taken from its base, not stored
    # under another name (data_file), and not empty.
    sub stored {
      my ($dir) = @_;
      open(my $fh, "<", "$root/$dir/.backup") or die "$dir/.backup: $!";
      local $/; my $x = <$fh>; close $fh;
      my %e;
      while ($x =~ m{<file>(.*?)</file>}gs) {
        my $f = $1;
        next if $f =~ m{<use_base>true</use_base>};
        my ($n) = $f =~ m{<name>(.*?)</name>};
        my ($s) = $f =~ m{<size>(\d+)</size>};
        my ($c) = $f =~ m{<checksum>([0-9a-f]+)</checksum>};
        next unless defined $n && defined $s && defined $c && $s > 0;
        my ($d) = $f =~ m{<data_file>(.*?)</data_file>};
        next if defined $d && $d ne $n;
        $e{unxml($n)} = "$s:$c";
      }
      return \%e;
    }
    my $want = stored($new);
    my %from;
    for my $dir (@older) {
      my $have = stored($dir);
      for my $n (keys %$want) {
        $from{$n} //= $dir if defined $have->{$n} && $have->{$n} eq $want->{$n};
      }
    }
    my ($files, $bytes) = (0, 0);
    for my $n (sort keys %from) {
      my ($old, $cur) = ("$root/$from{$n}/$n", "$root/$new/$n");
      my ($size) = split /:/, $want->{$n};
      my @o = stat($old); my @c = stat($cur);
      next unless @o && @c && $o[7] == $size && $c[7] == $size;
      next if $o[0] == $c[0] && $o[1] == $c[1];
      link($old, "$cur.link") or die "link $old: $!";
      rename("$cur.link", $cur) or die "rename $cur.link: $!";
      $files++; $bytes += $size;
    }
    print "linked files=$files bytes=$bytes of ", scalar(keys %$want), " files\n";
  ' "$ROOT" "$name" $(printf '%s\n' "$finished" | sort)
fi

lines=$(ch -q "SELECT count() FROM claude.lines")

# Retention. Each finished backup names its base in .backup; following the
# bases from any backup ends at the full that started its chain.
perl -e '
  use strict; use warnings;
  my ($root, $keep_days, $now, $just) = @ARGV;
  opendir(my $dh, $root) or die "$root: $!";
  my @dirs = grep { /^(full|incr)-\d{8}-\d{6}$/ } readdir($dh);
  closedir $dh;
  my (%base, %stamp, @partial);
  for my $d (@dirs) {
    if (! -f "$root/$d/.backup") {
      # Interrupted run: nothing can use it as a base.
      push @partial, $d if -M "$root/$d" > 2;
      next;
    }
    open(my $fh, "<", "$root/$d/.backup") or die "$d/.backup: $!";
    local $/; my $x = <$fh>; close $fh;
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
  # A kept backup needs every base up to its full.
  for my $d (keys %keep) {
    my ($b, %seen) = ($base{$d});
    while (defined $b && !$seen{$b}++) {
      die "retention would delete $b, a base of kept $d\n" if $drop{$b};
      $b = $base{$b};
    }
  }
  die "retention would delete $just, just written\n" if $drop{$just};
  for my $d (sort(keys %drop), sort(@partial)) {
    print "delete $d\n";
    system("rm", "-rf", "--", "$root/$d") == 0 or die "rm $d failed\n";
  }
  printf "kept %d backups in %d chains\n", scalar(keys %keep), scalar(grep { !$drop{$_} } keys %chain);
' "$ROOT" "$KEEP_DAYS" "$(date -u +%s)" "$name"

dur=$(( $(date -u +%s) - t0 ))
bytes=$(du -sb "$ROOT/$name" | cut -f1)
echo "backup written: $ROOT/$name kind=$kind bytes=$bytes lines=$lines duration_s=$dur"
# No "# TYPE" lines: other backup jobs push these names untyped, and
# Pushgateway rejects a push whose type disagrees (400 Bad Request).
cat > /tmp/metrics <<METRICS
backup_last_success_timestamp $(date -u +%s)
backup_duration_seconds $dur
backup_output_bytes{kind="$kind"} $bytes
claude_sessions_backup_lines $lines
METRICS
wget -qO- --post-file=/tmp/metrics "$PUSHGATEWAY/metrics/job/claude-sessions-backup" || { echo "pushgateway push failed"; exit 1; }
