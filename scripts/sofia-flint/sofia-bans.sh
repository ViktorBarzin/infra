#!/bin/sh
# Keep two block lists in ipsets on the Sofia Flint, the perimeter firewall
# (docs/architecture/networking.md, "IPv6 on the perimeter firewall").
# provision.sh installs it as /usr/bin/sofia-bans; sofia-perimeter.firewall
# drops or rejects on the sets.
#
#   ban    CrowdSec bans from the cluster's ban mirror (stacks/crowdsec,
#          blocklist_mirrors.tf), every 60 s, into sofia_ban4 and sofia_ban6.
#          Dropped on arrival from the WAN and the HE tunnel, before NAT.
#   feodo  abuse.ch Feodo Tracker's recommended botnet C2 list, every hour,
#          into sofia_feodo. Connections to it out of the WAN are rejected.
#
# A list is swapped in only when the download answers 200 and holds at least
# half the entries the set has now, so an empty or cut-off answer never
# clears a set. Each run writes the list sizes and the time of the last good
# download for the node exporter (sofia_blocklists.lua).
#
#   sofia-bans run           the loop the procd service runs
#   sofia-bans update LIST   one download of ban or feodo
set -u

BAN_URL=${SOFIA_BAN_URL:-http://10.0.20.216:41412/security/blocklist}
FEODO_URL=${SOFIA_FEODO_URL:-https://feodotracker.abuse.ch/downloads/ipblocklist_recommended.txt}
STATE=${SOFIA_BANS_STATE:-/var/run/sofia-bans}
PROM=${SOFIA_BANS_PROM:-/tmp/sofia-blocklists.prom}
MAXELEM=131072

V4='^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'
V6='^[0-9a-fA-F:]*:[0-9a-fA-F:.]*(/[0-9]{1,3})?$'

log() { logger -t sofia-bans "$*"; }

entries() {
	ipset list -t "$1" 2>/dev/null | awk '/^Number of entries:/ { print $4; exit }'
}

# swap SET FAMILY FILE: replace the contents of SET with the lines of FILE,
# unless FILE has fewer than half of SET's entries. Returns 1 when refused.
swap() {
	name=$1 family=$2 file=$3
	ipset create -exist "$name" hash:net family "$family" maxelem "$MAXELEM"
	new=$(grep -c . "$file")
	old=$(entries "$name")
	if [ "$new" -lt $((${old:-0} / 2)) ]; then
		log "$name: refused $new entries, the set has $old"
		return 1
	fi
	ipset create -exist "${name}_new" hash:net family "$family" maxelem "$MAXELEM"
	ipset flush "${name}_new"
	sed "s/^/add ${name}_new /" "$file" | ipset restore -exist
	ipset swap "${name}_new" "$name"
	ipset destroy "${name}_new"
}

update() {
	list=$1
	mkdir -p "$STATE"
	body=$STATE/$list.body
	case "$list" in
	ban) url=$BAN_URL ;;
	feodo) url=$FEODO_URL ;;
	*) echo "unknown list: $list" >&2; return 2 ;;
	esac
	code=$(curl -s -m 30 -o "$body" -w '%{http_code}' "$url")
	if [ "$code" != 200 ]; then
		log "$list: download answered ${code:-nothing}"
		rm -f "$body"
		return 1
	fi
	# Feodo Tracker ends its lines with CRLF.
	tr -d '\r' <"$body" >"$body.lf"
	mv "$body.lf" "$body"
	grep -E "$V4" "$body" >"$STATE/$list.v4"
	ok=0
	if [ "$list" = ban ]; then
		grep -E "$V6" "$body" >"$STATE/$list.v6"
		swap sofia_ban4 inet "$STATE/$list.v4" || ok=1
		swap sofia_ban6 inet6 "$STATE/$list.v6" || ok=1
	else
		swap sofia_feodo inet "$STATE/$list.v4" || ok=1
	fi
	rm -f "$body" "$STATE/$list.v4" "$STATE/$list.v6"
	[ "$ok" = 0 ] && date +%s >"$STATE/$list.ok"
	return "$ok"
}

# One line per value: "fresh LIST - SECONDS" or "size SET FAMILY COUNT".
metrics() {
	{
		for list in ban feodo; do
			[ -f "$STATE/$list.ok" ] && echo "fresh $list - $(cat "$STATE/$list.ok")"
		done
		for s in sofia_ban4:ipv4 sofia_ban6:ipv6 sofia_feodo:ipv4; do
			n=$(entries "${s%%:*}")
			[ -n "$n" ] && echo "size ${s%%:*} ${s##*:} $n"
		done
	} >"$PROM.tmp"
	mv "$PROM.tmp" "$PROM"
}

case "${1:-}" in
run)
	next_feodo=0
	while :; do
		update ban
		now=$(date +%s)
		if [ "$now" -ge "$next_feodo" ]; then
			# Hourly when it works, again in 10 minutes when it does not.
			if update feodo; then next_feodo=$((now + 3600)); else next_feodo=$((now + 600)); fi
		fi
		metrics
		sleep 60
	done
	;;
update)
	update "${2:-}"
	rc=$?
	metrics
	exit "$rc"
	;;
*)
	echo "usage: $0 run | update ban|feodo" >&2
	exit 2
	;;
esac
