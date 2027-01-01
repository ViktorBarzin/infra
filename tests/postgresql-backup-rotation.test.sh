#!/usr/bin/env bash
# Checks the rotation in the postgresql-backup CronJob
# (stacks/dbaas/modules/dbaas/main.tf): a database whose dump failed or came
# out empty keeps its last good dump however old it is, a run that found no
# databases prunes no per-database dump, and a failed or empty globals dump
# prunes nothing. Healthy runs still expire dumps past retention_days (28
# days for every database, wrongmove too, since the dumps went weekly),
# dropped databases' dumps, and Cloud's manual dumps. Also that
# technitium's dump leaves out the rows of dns_logs, wrongmove's those of its card
# caches, no other dump leaves out any table's rows, and a DUMP_DBS run dumps
# and prunes only its databases and pushes no metrics.
#
# Runs the CronJob's own script, cut out of main.tf, against a temporary
# /backup with stub pg_dumpall, pg_dump, psql, age, install and perl.
# Needs bash, python3 and GNU coreutils/findutils. No cluster, no docker.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/stacks/dbaas/modules/dbaas/main.tf"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

python3 - "$SRC" "$TMP/job.sh" <<'PY' || { echo "FAIL: cannot cut the postgresql-backup script out of $1"; exit 1; }
import re, sys
text = open(sys.argv[1]).read()
start = text.index('resource "kubernetes_cron_job_v1" "postgresql-backup"')
m = re.compile(r'name  = "postgresql-backup"\n.*?command = \["/bin/bash", "-c", <<-EOT\n(.*?)\n *EOT\n', re.S).search(text, start)
if not m:
    sys.exit("no command heredoc")
lines = m.group(1).split("\n")
indent = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
body = "\n".join(l[indent:] for l in lines).replace("$${", "${")
open(sys.argv[2], "w").write(body + "\n")
PY

mkdir -p "$TMP/bin"
# Stubs. The database list and failures come from the environment.
cat >"$TMP/bin/psql" <<'EOF'
#!/bin/bash
printf '%s\n' ${DB_LIST-}
EOF
cat >"$TMP/bin/pg_dumpall" <<'EOF'
#!/bin/bash
case "${GLOBALS-ok}" in
  fail) exit 1 ;;
  empty) exit 0 ;;
esac
echo "CREATE ROLE app;"
EOF
cat >"$TMP/bin/pg_dump" <<'EOF'
#!/bin/bash
db="${!#}"
case " ${FAIL_DBS-} " in *" $db "*) echo partial; exit 1 ;; esac
case " ${EMPTY_DBS-} " in *" $db "*) exit 0 ;; esac
echo "PGDMP $db $*"
EOF
printf '#!/bin/bash\necho AGE-HEADER\ncat\n' >"$TMP/bin/age"
# install -o 999 needs root; the directory is all the script relies on.
printf '#!/bin/bash\nmkdir -p "${!#}"\n' >"$TMP/bin/install"
printf '#!/bin/bash\ncat >/dev/null\necho pushed >>"%s/pushed"\n' "$TMP" >"$TMP/bin/perl"
chmod +x "$TMP/bin/"*

OLD="35 days ago"
# Seeds a backup tree: one dump past retention for each database, plus
# Cloud's manual dumps and a dropped database, and a wrongmove dump 20 days
# old that is still inside retention.
seed() {
  B="$TMP/run/backup"
  rm -rf "$TMP/run"; mkdir -p "$B/per-db/app" "$B/per-db/wrongmove" "$B/per-db/terraform_state" \
    "$B/per-db/dropped" "$B/cloud-per-db/p_proj" "$B/cloud-manual" "$TMP/run/tools"
  cp "$TMP/bin/age" "$TMP/run/tools/age"
  for f in globals_2026_12_01_00_00.sql.gz per-db/app/dump_2026_12_01_00_00.dump \
    per-db/terraform_state/dump_2026_12_01_00_00.dump.age per-db/dropped/dump_2026_12_01_00_00.dump \
    cloud-per-db/p_proj/dump_2026_12_01_00_00.dump cloud-manual/manual_2026_12_01_00_00.dump; do
    echo old >"$B/$f"; touch -d "$OLD" "$B/$f"
  done
  echo old >"$B/per-db/wrongmove/dump_2026_12_08_00_00.dump"
  touch -d "20 days ago" "$B/per-db/wrongmove/dump_2026_12_08_00_00.dump"
}

# Runs the script with /backup and /tools pointed at the seeded tree.
run() {
  sed -e "s#/backup#$TMP/run/backup#g" -e "s#/tools/#$TMP/run/tools/#g" "$TMP/job.sh" >"$TMP/run/job.sh"
  env PATH="$TMP/bin:$PATH" STATE_DUMP_AGE_RECIPIENT=age1test "$@" bash "$TMP/run/job.sh" >"$TMP/run/log" 2>&1
  echo $?
}

present() { [ -e "$TMP/run/backup/$1" ] || { echo "FAIL [$CASE]: $1 was pruned"; FAILS=$((FAILS + 1)); }; }
absent() { [ ! -e "$TMP/run/backup/$1" ] || { echo "FAIL [$CASE]: $1 was kept"; FAILS=$((FAILS + 1)); }; }
status() { [ "$1" = "$2" ] || { echo "FAIL [$CASE]: exit $1, want $2"; sed 's/^/    /' "$TMP/run/log"; FAILS=$((FAILS + 1)); }; }
# Counts files matching a glob that are not the seeded 2026_12_01 and 2026_12_08 ones.
newer() { n=0; for f in "$TMP/run/backup/"$1; do [ -e "$f" ] && [[ $f != *2026_12_01* && $f != *2026_12_08* ]] && n=$((n + 1)); done; echo "$n"; }
fresh() { newer "$1/dump_*"; }
ALL="app p_proj terraform_state wrongmove"

CASE="healthy night"; seed
status "$(run DB_LIST="$ALL")" 0
absent globals_2026_12_01_00_00.sql.gz
absent per-db/app/dump_2026_12_01_00_00.dump
absent per-db/terraform_state/dump_2026_12_01_00_00.dump.age
present per-db/wrongmove/dump_2026_12_08_00_00.dump
absent per-db/dropped/dump_2026_12_01_00_00.dump
absent cloud-per-db/p_proj/dump_2026_12_01_00_00.dump
absent cloud-manual/manual_2026_12_01_00_00.dump
for d in per-db/app per-db/wrongmove per-db/terraform_state cloud-per-db/p_proj; do
  [ "$(fresh "$d")" = 1 ] || { echo "FAIL [$CASE]: no new dump in $d"; FAILS=$((FAILS + 1)); }
done

CASE="one database fails"; seed
status "$(run DB_LIST="$ALL" FAIL_DBS="app wrongmove")" 1
present per-db/app/dump_2026_12_01_00_00.dump
present per-db/wrongmove/dump_2026_12_08_00_00.dump
[ "$(fresh per-db/app)" = 0 ] || { echo "FAIL [$CASE]: a failed dump was left in per-db/app"; FAILS=$((FAILS + 1)); }
absent per-db/terraform_state/dump_2026_12_01_00_00.dump.age
absent cloud-per-db/p_proj/dump_2026_12_01_00_00.dump
absent cloud-manual/manual_2026_12_01_00_00.dump

CASE="encrypted empty dump"; seed
status "$(run DB_LIST="$ALL" EMPTY_DBS=terraform_state)" 1
present per-db/terraform_state/dump_2026_12_01_00_00.dump.age

CASE="empty dumps"; seed
status "$(run DB_LIST="$ALL" EMPTY_DBS="app p_proj")" 1
present per-db/app/dump_2026_12_01_00_00.dump
present cloud-per-db/p_proj/dump_2026_12_01_00_00.dump
[ "$(fresh per-db/app)$(fresh cloud-per-db/p_proj)" = 00 ] || { echo "FAIL [$CASE]: an empty dump was kept as tonight's"; FAILS=$((FAILS + 1)); }

CASE="Cloud database fails"; seed
status "$(run DB_LIST="$ALL" FAIL_DBS="p_proj")" 1
present cloud-per-db/p_proj/dump_2026_12_01_00_00.dump
absent per-db/app/dump_2026_12_01_00_00.dump

CASE="no databases listed"; seed
status "$(run DB_LIST="")" 1
present per-db/app/dump_2026_12_01_00_00.dump
present per-db/dropped/dump_2026_12_01_00_00.dump
present per-db/wrongmove/dump_2026_12_08_00_00.dump
present cloud-per-db/p_proj/dump_2026_12_01_00_00.dump

CASE="technitium dns_logs rows"; seed
status "$(run DB_LIST="$ALL technitium")" 0
f=$(ls "$TMP/run/backup/per-db/technitium/"dump_*.dump 2>/dev/null | head -1)
grep -q -- "--exclude-table-data=public.dns_logs" "${f:-/dev/null}" ||
  { echo "FAIL [$CASE]: technitium's dump keeps dns_logs rows"; FAILS=$((FAILS + 1)); }
f=$(ls "$TMP/run/backup/per-db/wrongmove/"dump_*.dump 2>/dev/null | tail -1)
grep -qF -- "--exclude-table-data=public.property_prepared*" "${f:-/dev/null}" ||
  { echo "FAIL [$CASE]: wrongmove's dump keeps the card caches' rows"; FAILS=$((FAILS + 1)); }
! grep -rq -- "--exclude-table-data" "$TMP/run/backup/per-db/app" ||
  { echo "FAIL [$CASE]: another database's dump leaves out table data"; FAILS=$((FAILS + 1)); }
# Every per-database dump uses zstd: on 2026-12-28 dawarich dumped in 81 s
# with zstd:1 against 119 s with the default gzip, and 312 MB against 413.
for d in app wrongmove technitium; do
  f=$(ls "$TMP/run/backup/per-db/$d/"dump_*.dump 2>/dev/null | tail -1)
  grep -q -- "--compress=zstd:1" "${f:-/dev/null}" ||
    { echo "FAIL [$CASE]: $d's dump is not zstd"; FAILS=$((FAILS + 1)); }
done

for mode in fail empty; do
  CASE="globals $mode"; seed
  [ "$(run DB_LIST="$ALL" GLOBALS=$mode)" != 0 ] || { echo "FAIL [$CASE]: exit 0"; FAILS=$((FAILS + 1)); }
  present globals_2026_12_01_00_00.sql.gz
  present per-db/app/dump_2026_12_01_00_00.dump
  n=$(newer "globals_*")
  [ "$n" = 0 ] || { echo "FAIL [$CASE]: a bad globals file was kept"; FAILS=$((FAILS + 1)); }
done

# A DUMP_DBS run (the Renovate rails before a wardrobe bump, the dbaas check)
# dumps only those databases, prunes no other database's dumps, and pushes no
# metrics, so it never stands in for the weekly backup.
CASE="DUMP_DBS run"; seed; rm -f "$TMP/pushed"
status "$(run DB_LIST="$ALL" DUMP_DBS="app")" 0
[ "$(fresh per-db/app)" = 1 ] || { echo "FAIL [$CASE]: no new dump in per-db/app"; FAILS=$((FAILS + 1)); }
[ "$(fresh per-db/wrongmove)$(fresh per-db/terraform_state)$(fresh cloud-per-db/p_proj)" = 000 ] ||
  { echo "FAIL [$CASE]: a database outside DUMP_DBS was dumped"; FAILS=$((FAILS + 1)); }
absent per-db/app/dump_2026_12_01_00_00.dump
present per-db/dropped/dump_2026_12_01_00_00.dump
present per-db/terraform_state/dump_2026_12_01_00_00.dump.age
present cloud-per-db/p_proj/dump_2026_12_01_00_00.dump
[ ! -e "$TMP/pushed" ] || { echo "FAIL [$CASE]: metrics were pushed"; FAILS=$((FAILS + 1)); }

CASE="DUMP_DBS names no database"; seed
status "$(run DB_LIST="$ALL" DUMP_DBS="gone")" 1
present per-db/app/dump_2026_12_01_00_00.dump
present per-db/dropped/dump_2026_12_01_00_00.dump

CASE="full run pushes metrics"; seed; rm -f "$TMP/pushed"
status "$(run DB_LIST="$ALL")" 0
[ -e "$TMP/pushed" ] || { echo "FAIL [$CASE]: no metrics pushed"; FAILS=$((FAILS + 1)); }

[ "$FAILS" -eq 0 ] && echo "PASS: postgresql-backup rotation" || { echo "$FAILS failure(s)"; exit 1; }
