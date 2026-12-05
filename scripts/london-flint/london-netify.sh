#!/bin/sh
# DPI and DNS shipper on the London Flint (docs/architecture/london-site.md, "DPI").
#
# GL's DPI agent netifyd reports on two local sockets: the core plugin streams
# one record per connection with its app, SNI and JA4 (127.0.0.1:1781, set up
# by provision.sh), and GL's aggregator sends bytes per device and app every
# 15 s (127.0.0.1:1780). dnsmasq logs every lookup. This script trims each
# record to what netsec stores and posts the lines in batches to the netsec
# Vector in Sofia, which writes them to ClickHouse (netsec.london_*).
#
#   london-netify run flows|apps|dns   one pipeline; procd runs one per kind
#   london-netify filter flows|apps|dns   stdin -> trimmed lines (tests)
#   london-netify batch flows|apps|dns    stdin lines -> POSTs (tests)
#
# A batch that cannot be posted is dropped, so the router never holds more
# than one batch whatever happens in Sofia; the log says when posts stop and
# when they work again, with the number of lines lost.
#
# Installed by scripts/london-flint/provision.sh as /usr/bin/london-netify.
set -u

URL=${LONDON_NETIFY_URL:-http://10.0.20.211:5141/london}
BATCH_MAX=${BATCH_MAX:-500}
BATCH_SECONDS=${BATCH_SECONDS:-5}
FLOWS_PORT=${FLOWS_PORT:-1781}
APPS_PORT=${APPS_PORT:-1780}

# flow_dpi_complete: the connection is classified (the record to keep).
# flow_purge: the connection is gone; its totals, matched by digest_prev[0],
# the digest that never changes. flow and flow_dpi_update repeat the first.
#
# Connections that come in from Sofia over the tunnel (wgclient1: the devvm's
# iOS rig polling iphone-london, SSH, scrapes) were 80% of all flows and say
# nothing about London's devices, so they are dropped. A purge names no
# interface: $s.tunnel holds their digests until it arrives.
FLOWS_JQ=$(cat <<'JQ'
def keep:
if .type == "flow_dpi_complete" then
  .flow | {
    k: "flow", ts: .first_seen_at, digest: .digest_prev[0],
    mac: .local_mac, ip: .local_ip, port: .local_port,
    other_ip: .other_ip, other_port: .other_port, other_type: .other_type,
    ip_version: .ip_version, ip_protocol: .ip_protocol, origin: .local_origin,
    proto: .detected_protocol_name, app: .detected_application_name,
    host: (.host_server_name // ""), dns_host: (.dns_host_name // ""),
    sni: (.ssl.client_sni // ""), ja4: (.ssl.client_ja4 // ""),
    risk: (.risks.ndpi_risk_score // 0), iface: (.nfq.src_iface // "")
  }
elif .type == "flow_purge" then
  .reason as $reason | .flow | {
    k: "end", ts: .last_seen_at, digest: .digest_prev[0], reason: $reason,
    total_bytes: .total_bytes, total_packets: .total_packets,
    local_bytes: (.total_local_bytes // 0), other_bytes: (.total_other_bytes // 0)
  }
else empty end;
foreach inputs as $r ({tunnel: {}};
  ($r.flow.digest_prev[0] // "") as $d
  | .out = null
  | if $r.flow.nfq.src_iface == "wgclient1" then .tunnel[$d] = true
    elif .tunnel[$d] then (if $r.type == "flow_purge" then del(.tunnel[$d]) else . end)
    else .out = $r end;
  .out // empty | keep)
JQ
)

APPS_JQ=$(cat <<'JQ'
.log_time_end as $ts | .stats[] | {
  ts: $ts, mac: .local_mac, ip: .local_ip, app: .application_id,
  protocol_id: .protocol_id, upload: .upload, download: .download, packets: .packets
}
JQ
)

filter() {
	case "$1" in
	# exec: in run, each stage's pid is then the program's own.
	flows) exec jq -cn --unbuffered "$FLOWS_JQ" ;;
	apps) exec jq -c --unbuffered "$APPS_JQ" ;;
	# logread -t lines: '<date> [<epoch.ms>] daemon.info dnsmasq[pid]: <serial> <client>/<port> ...'.
	# Keep lookups and their answers as '<epoch.ms> <serial> <client>/<port> ...';
	# forwarded lines only name the upstream.
	dns) exec awk '{
		if (!match($0, /\[[0-9]+\.[0-9]+\]/)) next
		ts = substr($0, RSTART + 1, RLENGTH - 2)
		i = index($0, "]: ")
		if (!i) next
		msg = substr($0, i + 3)
		if (msg !~ /^[0-9]+ [^ ]+\/[0-9]+ (query\[[A-Za-z0-9]+\]|reply|cached|config) /) next
		print ts " " msg
		fflush()
	}' ;;
	*) echo "unknown kind: $1" >&2; return 64 ;;
	esac
}

batch() {
	kind=$1
	exec awk -v url="$URL/$kind" -v kind="$kind" -v max="$BATCH_MAX" -v every="$BATCH_SECONDS" \
		-v tmp="${TMPDIR:-/tmp}/london-netify.$kind" '
	function post(   rc) {
		if (n == 0) return
		close(tmp)
		rc = system("curl -s -f -m 10 -o /dev/null -H \"Content-Type: text/plain\" --data-binary @" tmp " " url)
		if (rc != 0) {
			if (!down) system("logger -t london-netify \"" kind ": posts to " url " fail (curl " rc "), Sofia unreachable; dropping batches\"")
			down = 1
			lost += n
		} else if (down) {
			system("logger -t london-netify \"" kind ": posts work again, " lost " lines dropped\"")
			down = 0
			lost = 0
		}
		n = 0
		last = systime()
	}
	BEGIN { last = systime() }
	{
		print > tmp
		n++
		if (n >= max || systime() - last >= every) post()
	}
	END { post(); system("rm -f " tmp) }'
}

# One pipeline, source -> filter -> batch, built from FIFOs so this shell
# knows every stage's pid. procd starts its services in its own process group
# and stops one by signalling the pid it started, so a plain pipeline would
# outlive a stop. When any stage ends (netifyd restarting closes its socket),
# the rest are stopped and run returns; procd starts it again.
run() {
	kind=$1
	case "$kind" in
	flows) port=$FLOWS_PORT ;;
	apps) port=$APPS_PORT ;;
	dns) port= ;;
	*) echo "unknown kind: $kind" >&2; return 64 ;;
	esac
	dir=${TMPDIR:-/tmp}/london-netify.$kind.d
	rm -rf "$dir"
	mkdir -p "$dir"
	mkfifo "$dir/raw" "$dir/lines"
	pids=
	if [ -n "$port" ]; then
		# busybox nc stops at the end of its stdin, and procd's stdin is
		# /dev/null: a sleep holds a FIFO open for it instead.
		mkfifo "$dir/hold"
		sleep 2147483647 >"$dir/hold" &
		pids=$!
		nc 127.0.0.1 "$port" <"$dir/hold" >"$dir/raw" &
	else
		logread -f -t -l 1 -e dnsmasq >"$dir/raw" &
	fi
	pids="$pids $!"
	(filter "$kind") <"$dir/raw" >"$dir/lines" &
	pids="$pids $!"
	(batch "$kind") <"$dir/lines" &
	pids="$pids $!"
	tick=
	stop() {
		trap - TERM INT
		for p in $pids $tick; do kill "$p" 2>/dev/null; done
		rm -rf "$dir"
	}
	trap 'stop; exit 0' TERM INT
	while :; do
		for p in $pids; do
			kill -0 "$p" 2>/dev/null || { stop; return 0; }
		done
		# In the background, so a TERM is handled at once rather than after the sleep.
		sleep 2 &
		tick=$!
		wait "$tick"
	done
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case "$cmd" in
run | filter | batch) [ $# -eq 1 ] || { echo "usage: london-netify $cmd flows|apps|dns" >&2; exit 64; }; "$cmd" "$1" ;;
*)
	echo "usage: london-netify run|filter|batch flows|apps|dns" >&2
	exit 64
	;;
esac
