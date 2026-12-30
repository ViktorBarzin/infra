#!/bin/bash
# Smart-search maintenance and probe, every 4 hours: task search-probe of the
# Loop in the immich-postgresql pod (stacks/immich/main.tf, where the history
# of this probe is). Per run it
#   - re-prewarms clip_index, the smart_search TOAST, smart_search and the
#     face_search TOAST;
#   - times a representative random-vector ANN query two ways: what Postgres
#     says the query took (the alerting series) and how long the psql process
#     took end to end (context only);
#   - reads clip_index and smart_search (heap + TOAST) residency from
#     pg_buffercache. Both matter: clip_index holds the quantized codes
#     vchordrq scans, smart_search holds the full-precision vectors it
#     re-ranks with (in the TOAST up to Immich v3.x, inline in the heap as
#     halfvec from v4.0.0);
#   - pushes the metrics to the Pushgateway under job immich-search-probe.
# A random probe vector each run samples different vchord lists, so the
# metric reflects true cache warmth rather than one hot list. Stock images
# only: never apt/pip install at runtime (see the status-page-pusher
# disk-write incident).
#
# The job name immich-search-probe is kept: the Pushgateway job label, the
# ImmichSmartSearchSlow / ImmichClipIndexColdCache alerts and cluster-health
# check #46 key on it.
set -uo pipefail
OUT=$(mktemp)
ERR=$(mktemp)
trap 'rm -f "$OUT" "$ERR"' EXIT

# Re-prewarm the ~665MB vchord clip_index (was its own
# clip-index-prewarm CronJob on */5 until 2026-08-16). The index
# decays out of PG shared_buffers over DAYS under buffer
# pressure from thumbnail/OCR/library jobs — the postgres
# postStart hook prewarms once at pod start and
# pg_prewarm.autoprewarm only reloads at startup, so nothing
# else re-warms it during runtime. Every run since 2026-12-27
# (6 a day; 48 on the :00/:30 ticks before), still far more
# often than that decay needs. ImmichClipIndexColdCache
# watches the actual residency percentage and is the backstop
# if that assumption is ever wrong.
#
# Ordered deliberately: clip_index and the smart_search TOAST
# are the smart-search read path and go in first, so that under
# buffer pressure face_search's TOAST is the one that loses.
# pg_prewarm does NOT descend into TOAST (proven 2026-09-06:
# pg_prewarm('smart_search') warms 1,632 blocks of a 13MB stub and
# 0 of the 88,320 TOAST blocks holding the vectors), which is why
# a 100% clip_index residency reading could sit next to a 19.3s
# query. reltoastrelid, not the pg_toast_NNNNN name, which is
# OID-derived and changes across a dump/restore.
if psql -v ON_ERROR_STOP=1 \
    -c "SELECT pg_prewarm('clip_index');" \
    -c "SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='smart_search' AND relnamespace='public'::regnamespace;" \
    -c "SELECT pg_prewarm('smart_search');" \
    -c "SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='face_search' AND relnamespace='public'::regnamespace;" \
    >/dev/null 2>&1; then
  echo "prewarm ok"
else
  echo "prewarm FAILED" >&2
fi

# Two numbers, deliberately separate (2026-09-04, bead code-9hb8):
#
#   db_seconds   what POSTGRES says the query took. The outer
#                projection runs once the sub-select below it has
#                produced its row, so clock_timestamp() there minus
#                statement_timestamp() (fixed when the backend
#                received the statement) is the server-side elapsed
#                time, parse and plan included. This is the series
#                ImmichSmartSearchSlow and cluster-health check #46
#                read, and it is what their thresholds were always
#                meant to judge.
#
#   wall_seconds the old number: how long the psql PROCESS took,
#                start to exit. Kept because it is the only evidence
#                that the probe pod itself burns seconds, which is
#                still unexplained. No alert reads it.
#
# Until now db_seconds carried the wall-clock value, so the alert
# judged psql startup, DNS, TCP connect and pod scheduling against a
# threshold named after query time. Measured over 8 days: the query
# ran 0.085-0.600 s server-side while the probe reported up to
# 19.52 s on days nothing was wrong. Post-mortem:
# docs/post-mortems/2026-09-03-immich-smart-search-probe-measures-wall-clock.md
success=1
start=$(date +%s%3N)
# THE QUERY SHAPE MATTERS MORE THAN THE TIMING METHOD (2026-09-06).
# Until now this timed a bare ANN scan: no owner filter, no join,
# no tiebreaker. That shape uses the vchordrq index and returns in
# 70-94 ms. Immich never runs it. The real searchSmart query joins
# asset, filters ownerId/visibility/deletedAt, and ends
#   ORDER BY smart_search.embedding <=> $1, asset.id ASC
# (server/src/repositories/search.repository.ts, still on upstream
# main). That SECOND sort key means the index cannot satisfy the
# ordering, so Postgres computes the distance for EVERY asset the
# owner has and top-N sorts. Measured on a 59k-asset account, same
# data, three query vectors: 1279/1321/1090 ms with the tiebreaker
# against 10/15/20 ms without it. So the old gauge under-reported
# what a user actually waits for by roughly 15x, and the 1 s alert
# threshold was calibrated against a query nobody issues.
#
# Now timed against the LARGEST library on the instance, because
# cost scales with the owner's asset count and the worst account is
# the one worth alerting on. Picking it by count rather than by
# name keeps this correct as libraries grow.
q_ms=$(psql -v ON_ERROR_STOP=1 -tA -c "SELECT round(extract(epoch from clock_timestamp() - statement_timestamp()) * 1000) FROM (SELECT count(*) FROM (SELECT a.id FROM asset a INNER JOIN smart_search s ON a.id = s.\"assetId\" WHERE a.visibility != 'hidden' AND a.\"ownerId\" = (SELECT u.id FROM \"user\" u JOIN asset a2 ON a2.\"ownerId\" = u.id AND a2.\"deletedAt\" IS NULL GROUP BY u.id ORDER BY count(a2.id) DESC LIMIT 1) AND a.\"deletedAt\" IS NULL ORDER BY s.embedding <=> (SELECT embedding FROM smart_search ORDER BY random() LIMIT 1), a.id ASC LIMIT 21) t) q" 2>"$ERR")
rc=$?
end=$(date +%s%3N)
wall_ms=$((end - start))
# Anything but a clean integer means the query did not finish. Fall
# back to the wall clock so the series never goes missing (the
# Pushgateway would otherwise keep serving the last good value and
# hide the failure), and let probe_success carry the truth.
if [ $rc -ne 0 ] || ! [[ $q_ms =~ ^[0-9]+$ ]]; then
  success=0
  cat "$ERR" >&2
  q_ms=$wall_ms
fi
# The OLD shape, kept as a separate signal. It is the one query
# that does use the vchordrq index, so it isolates index and cache
# health from the plan problem above. Both slow means the index or
# the buffer cache; only db_seconds slow means the plan.
idx_ms=$(psql -tA -c "SELECT round(extract(epoch from clock_timestamp() - statement_timestamp()) * 1000) FROM (SELECT count(*) FROM (SELECT \"assetId\" FROM smart_search ORDER BY embedding <=> (SELECT embedding FROM smart_search ORDER BY random() LIMIT 1) LIMIT 100) s) q" 2>/dev/null)
if [[ $idx_ms =~ ^[0-9]+$ ]]; then
  idx=$(printf '%d.%03d' $((idx_ms/1000)) $((idx_ms%1000)))
else
  idx=-1
fi
dur=$(printf '%d.%03d' $((q_ms/1000)) $((q_ms%1000)))
wall=$(printf '%d.%03d' $((wall_ms/1000)) $((wall_ms%1000)))
pct=$(psql -tA -c "SELECT COALESCE(round(100.0*count(*)*8192/greatest(pg_relation_size('clip_index'::regclass),1),1),0) FROM pg_buffercache b JOIN pg_class c ON b.relfilenode=pg_relation_filenode(c.oid) WHERE c.relname='clip_index'" 2>/dev/null)
if [ -z "$pct" ]; then pct=-1; fi
# The other half of the smart-search read path. vchordrq scans the
# quantized codes in clip_index, then RE-RANKS by reading the
# full-precision vectors from smart_search. Until 2026-09-06
# nothing measured them, so clip_index at 100% was read as "the
# cache is fine" while the re-rank ran cold.
# Where the vectors live depends on the schema: up to v3.x they
# were vector(768) (3 KB, TOASTed, ~770MB of TOAST and a 13MB
# heap stub); from v4.0.0 they are halfvec(768) (1.5 KB, stored
# inline, a ~300MB heap and an empty TOAST) and clip_index is
# built with rerank_in_table. So this measures the heap and its
# TOAST together: measuring the TOAST alone read 0% (0 of 0
# bytes) from the v4.0.0 upgrade on, with the heap 100% resident.
# relforknumber=0: the sizes are main-fork sizes, so FSM/VM
# buffers must not count.
toast_pct=$(psql -tA -c "SELECT round(100.0*count(b.bufferid)*8192/greatest(pg_relation_size(c.oid)+COALESCE(pg_relation_size(NULLIF(c.reltoastrelid,0)),0),1),1) FROM pg_class c LEFT JOIN pg_buffercache b ON b.relfilenode IN (pg_relation_filenode(c.oid), pg_relation_filenode(NULLIF(c.reltoastrelid,0))) AND b.relforknumber=0 AND b.reldatabase=(SELECT oid FROM pg_database WHERE datname=current_database()) WHERE c.relname='smart_search' AND c.relnamespace='public'::regnamespace GROUP BY c.oid" 2>/dev/null)
if [ -z "$toast_pct" ]; then toast_pct=-1; fi
{
  echo "# HELP immich_smart_search_db_seconds Postgres-reported elapsed time of Immich's ACTUAL searchSmart query (asset join, owner/visibility/deletedAt filters, and the asset.id tiebreaker) against the largest library on the instance."
  echo "# TYPE immich_smart_search_db_seconds gauge"
  echo "immich_smart_search_db_seconds $dur"
  echo "# HELP immich_smart_search_probe_wall_seconds End-to-end wall clock of the probe psql process, including startup, DNS and connect. Context only, no alert reads it."
  echo "# TYPE immich_smart_search_probe_wall_seconds gauge"
  echo "immich_smart_search_probe_wall_seconds $wall"
  echo "# HELP immich_clip_index_cached_pct Percent of clip_index vchord index resident in PG shared_buffers."
  echo "# TYPE immich_clip_index_cached_pct gauge"
  echo "immich_clip_index_cached_pct $pct"
  # Consumed by ImmichSmartSearchToastColdCache in
  # stacks/monitoring/modules/monitoring/alert_rules/immich-smart-search.yaml.
  # Renaming this gauge without changing that alert leaves the
  # alert silently never firing, so the two move together.
  echo "# HELP immich_smart_search_index_seconds Postgres-reported time of a bare ANN scan that DOES use the vchordrq index (no owner filter, no tiebreaker). Index and cache health only; not what a user waits for. -1 means the query failed."
  echo "# TYPE immich_smart_search_index_seconds gauge"
  echo "immich_smart_search_index_seconds $idx"
  echo "# HELP immich_smart_search_toast_cached_pct Percent of smart_search (heap plus its TOAST: the full-precision vectors the vchordrq re-rank reads) resident in PG shared_buffers. The name predates Immich v4, which moved the vectors inline into the heap."
  echo "# TYPE immich_smart_search_toast_cached_pct gauge"
  echo "immich_smart_search_toast_cached_pct $toast_pct"
  echo "# HELP immich_smart_search_probe_success 1 if the probe ANN query succeeded."
  echo "# TYPE immich_smart_search_probe_success gauge"
  echo "immich_smart_search_probe_success $success"
  echo "# HELP immich_smart_search_probe_last_run_timestamp Unix time of last probe run."
  echo "# TYPE immich_smart_search_probe_last_run_timestamp gauge"
  echo "immich_smart_search_probe_last_run_timestamp $(date +%s)"
} > "$OUT"
echo "probe dur=$dur wall=$wall idx=$idx pct=$pct toast_pct=$toast_pct success=$success"

# The probe's own health is immich_smart_search_probe_success above, not the
# exit code. The exit code is the push: a failed push fails the task
# (LoopTaskFailing) and the alerts read the last pushed values.
# Perl's core HTTP::Tiny: the image has no curl or wget.
perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 20)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' \
  "${PUSHGATEWAY_URL:-http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-search-probe}" <"$OUT"
