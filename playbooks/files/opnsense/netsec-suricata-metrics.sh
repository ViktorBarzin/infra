#!/bin/sh
# Installed as /usr/local/bin/netsec-suricata-metrics by
# playbooks/tasks/opnsense/suricata.yml and run every minute from
# /usr/local/etc/cron.d/netsec-suricata. Writes node_exporter textfile metrics:
# Suricata's capture counters from the last block of stats.log (written every
# 5 minutes; they reset when Suricata restarts, so they are counters):
#   netsec_suricata_capture_kernel_packets_total  packets the capture saw
#   netsec_suricata_capture_kernel_drops_total    packets it missed
#   netsec_suricata_flow_bypassed_packets_total   packets skipped after the
#                                                 stream depth (bypass)
set -eu
dir=/var/tmp/node_exporter
out="$dir/netsec_suricata.prom"
tmp="$out.$$"
mkdir -p "$dir"

stats=/var/log/suricata/stats.log
# Read only the newest block: Suricata leaves zero counters out of a block, so
# an older block's value would otherwise stand in for a zero (seen 2026-11-11:
# no capture.kernel_drops line at all after the restart).
counter() { [ -r "$stats" ] && tail -n 600 "$stats" | awk -v k="$1" '/^Date:/ {v = ""} $1 == k {v = $NF} END {if (v != "") print v}'; }
cap_pkts=$(counter capture.kernel_packets || true)
cap_drops=$(counter capture.kernel_drops || true)
bypassed=$(counter flow_bypassed.local_pkts || true)
# A block that counted packets but printed no drops means zero drops.
if [ -n "$cap_pkts" ] && [ -z "$cap_drops" ]; then cap_drops=0; fi
if [ -n "$cap_pkts" ] && [ -z "$bypassed" ]; then bypassed=0; fi

{
  echo "# HELP netsec_suricata_capture_kernel_packets_total Packets Suricata's capture saw (resets on restart)."
  echo "# TYPE netsec_suricata_capture_kernel_packets_total counter"
  [ -n "$cap_pkts" ] && echo "netsec_suricata_capture_kernel_packets_total $cap_pkts"
  echo "# HELP netsec_suricata_capture_kernel_drops_total Packets Suricata's capture missed (resets on restart)."
  echo "# TYPE netsec_suricata_capture_kernel_drops_total counter"
  [ -n "$cap_drops" ] && echo "netsec_suricata_capture_kernel_drops_total $cap_drops"
  echo "# HELP netsec_suricata_flow_bypassed_packets_total Packets skipped after the stream depth (resets on restart)."
  echo "# TYPE netsec_suricata_flow_bypassed_packets_total counter"
  [ -n "$bypassed" ] && echo "netsec_suricata_flow_bypassed_packets_total $bypassed"
} > "$tmp"
chmod 644 "$tmp"
mv "$tmp" "$out"
