#!/bin/sh
# site-agent: the Device registry's agent on a site router (infra ADR-0059;
# Forgejo viktor/wifi specs/001-device-registry, contracts/router-api.md,
# format=3; docs/architecture/london-site.md, "Device roles").
#
# It long-polls the registry for this site's state, applies it, and reports
# the router's leases and reservations back. The registry token picks the site.
#
#   site-agent run          long-poll loop (procd service site-agent, instance run)
#   site-agent once         one poll that answers at once; provision.sh and by hand
#   site-agent report       send the report now (DHCP hotplug)
#   site-agent presence     presence loop (procd instance presence, SA_PRESENCE=1)
#   site-agent firewall     rebuild the sets and the chain from the state file (firewall include)
#   site-agent status       one line: site, mode, forced, jumps, version, lastsync
#   site-agent report-body | set-hash | alive
#
# The effective mode (mode_now) decides what it applies:
# - observe: SA_MANAGE is not manage in /etc/site-agent.conf, or there is no
#   state yet, or the state has no `all` line (the registry sends none while
#   the site is manage=observe on /admin/sites). Nothing is added: under an
#   observe conf the agent never writes uci, iptables, ipset or conntrack, a
#   local hard guard (site.observe-only); under a manage conf it removes its
#   own jump, chain and sets and forgets the applied reservations, and leaves
#   the reservations on the router as they are. It still reports and runs
#   presence.
# - log or enforce, the state's mode: the role rules (ipsets sa_<role>, chain
#   site_agent, one jump from forwarding_lan_rule for connections a LAN device
#   starts, leaving by SA_EGRESS and, with SA_EGRESS_DST, only toward those
#   nets) and the reservations (uci dhcp host sections, checked with dnsmasq
#   --test). Enforce also cuts a changed device's connections. While
#   /etc/site-agent.force-log exists, enforce is applied as log.
#
# On `set needed` at log or enforce the agent reports before it applies the
# body's host lines, so the registry imports a router-side edit before its
# own lines could overwrite it (poll_once).
#
# Files: the applied state (mode, all, role, dev, own lines) in
# /etc/site-agent.state and the applied host lines in /etc/site-agent.hosts,
# each rewritten only when it changes; runtime files in /tmp/site-agent; the
# bearer token in /etc/site-agent.token (mode 600); the MQTT login as a
# mosquitto_pub options file in /etc/site-agent.mqtt, so the password is never
# on a command line. A heartbeat line (logger -t site-agent "heartbeat ...")
# every SA_HEARTBEAT_SECONDS. Installed by scripts/{london,sofia}-flint/provision.sh;
# tests in scripts/site-agent/test.sh.
set -u

SA_ROOT=${SA_ROOT:-}
SA_CONF=${SA_CONF:-$SA_ROOT/etc/site-agent.conf}
SA_TOKEN_FILE=$SA_ROOT/etc/site-agent.token
SA_STATE=$SA_ROOT/etc/site-agent.state
SA_HOSTS=$SA_ROOT/etc/site-agent.hosts
SA_FORCE_LOG=$SA_ROOT/etc/site-agent.force-log
SA_PUBLISHED=$SA_ROOT/etc/site-agent.presence
SA_MQTT_CONFIG=$SA_ROOT/etc/site-agent.mqtt
SA_RUN=$SA_ROOT/tmp/site-agent
SA_PIDFILE=$SA_ROOT/var/run/site-agent.pid
SA_LOCK=$SA_ROOT/var/lock/site-agent
SA_LEASES=$SA_ROOT/tmp/dhcp.leases
SA_DNSMASQ_CONFS=$SA_ROOT/var/etc
SA_DNSMASQ_INIT=$SA_ROOT/etc/init.d/dnsmasq
# busybox sh runs its own ip and logger applets ahead of PATH; tests set these.
SA_IP=${SA_IP:-ip}
SA_LOGGER=${SA_LOGGER:-logger}

SA_SITE=
SA_URL=https://wifi.viktorbarzin.me
SA_MANAGE=observe
SA_EGRESS=
# Destination nets the jump checks (hash:net set sa_egress); `!net` is a
# hole in them (nomatch). Empty: every destination behind SA_EGRESS.
SA_EGRESS_DST=
SA_LAN_CIDR=
SA_DHCP_SECTION=lan
SA_HOMELAB_NETS=10.0.0.0/8
SA_MQTT_HOST=127.0.0.1
SA_MQTT_PORT=1883
# The spec's away interval: 10 minutes with no connection at the site.
SA_AWAY_SECONDS=600
SA_PRESENCE_INTERVAL=30
SA_REFRESH_SECONDS=300
SA_REPORT_SECONDS=300
SA_HEARTBEAT_SECONDS=300
# shellcheck disable=SC1090 # the config file is the router's own
[ -f "$SA_CONF" ] && . "$SA_CONF"

# role.fixed-list. A role's set is sa_<role> with - as _.
ROLES="admin storage infra-ha infra-k8s media iot"

log() { "$SA_LOGGER" -t site-agent "$*"; }

manage() { [ "$SA_MANAGE" = manage ]; }

# The mode the rules follow: observe, log or enforce (see the header).
mode_now() {
	if ! manage || [ ! -f "$SA_STATE" ] || ! grep -q '^all ' "$SA_STATE"; then
		echo observe
		return 0
	fi
	m=$(awk '$1 == "mode" { print $2 }' "$SA_STATE")
	if [ "$m" = enforce ] && [ -e "$SA_FORCE_LOG" ]; then
		echo log
	else
		echo "$m"
	fi
}

# The only ways this script writes to the router's network config. Each one
# refuses unless the site is managed.
guard() {
	manage && return 0
	log "observe mode: refused $*"
	return 1
}
ipt() { guard iptables "$@" && iptables -w "$@"; }
ips() { guard ipset "$@" && ipset "$@"; }
ct() { guard conntrack "$@" && conntrack "$@"; }
uci_stage() { guard uci "$@" && uci -t "$SA_RUN/uci" "$@"; }

# locked NAME COMMAND...: one writer at a time per NAME, across processes.
locked() {
	name=$1
	shift
	mkdir -p "${SA_LOCK%/*}"
	(
		flock -x 9
		"$@"
	) 9>"$SA_LOCK.$name"
}

runtime() {
	mkdir -p "$SA_RUN"
	chmod 700 "$SA_RUN"
}

set_name() { echo "sa_$(echo "$1" | tr - _)"; }

# awk helpers: addresses as numbers, the main LAN as a block of them.
AWKLIB='
function ipok(s,  o, n, i) {
	n = split(s, o, ".")
	if (n != 4) return 0
	for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || o[i] > 255) return 0
	return 1
}
function ip2n(s,  o) { split(s, o, "."); return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
function n2ip(n) { return int(n / 16777216) "." int(n / 65536) % 256 "." int(n / 256) % 256 "." n % 256 }
function lanset(cidr,  c, i) {
	split(cidr, c, "/")
	# No ^: busybox awk can be built without maths.
	blk = 1
	for (i = c[2] == "" ? 32 : c[2]; i < 32; i++) blk *= 2
	lannet = int(ip2n(c[1]) / blk) * blk
}
function inlan(s) { return ipok(s) && int(ip2n(s) / blk) * blk == lannet }
function hostip(s) { return inlan(s) && ip2n(s) != lannet && ip2n(s) != lannet + blk - 1 }
function ismac(s) { return s ~ ("^" H ":" H ":" H ":" H ":" H ":" H "$") }
BEGIN { H = "[0-9a-f][0-9a-f]" }
'

# The main LAN's dhcp host sections as the router has them, one line per
# section: "host <macs> <ip> <name|->", MACs lowercase, sorted and joined by
# commas; lines sorted bytewise. A name with spaces (GL's UI allows them) has
# them as _. Fails when uci cannot read the config or the awk fails.
host_lines() {
	uci -q -X show dhcp >"$SA_RUN/dhcp.show" || return 1
	raw=$SA_RUN/hosts.raw.$$
	awk -v cidr="$SA_LAN_CIDR" "$AWKLIB"'
		BEGIN { lanset(cidr) }
		{
			eq = index($0, "="); key = substr($0, 1, eq - 1); val = substr($0, eq + 1)
			n = split(key, k, ".")
			if (n == 2) { if (val == "host") { sec[++ns] = k[2]; ishost[k[2]] = 1 }; next }
			if (n != 3 || !(k[2] in ishost)) next
			gsub(/\047/, "", val)
			opt[k[2], k[3]] = val
		}
		END {
			for (i = 1; i <= ns; i++) {
				s = sec[i]; ip = opt[s, "ip"]
				if (!inlan(ip)) continue
				m = split(tolower(opt[s, "mac"]), ms, " ")
				if (m == 0) continue
				for (a = 1; a <= m; a++) for (b = a + 1; b <= m; b++) if (ms[b] < ms[a]) { t = ms[a]; ms[a] = ms[b]; ms[b] = t }
				macs = ms[1]
				for (a = 2; a <= m; a++) macs = macs "," ms[a]
				name = opt[s, "name"]; gsub(/[ \t]+/, "_", name)
				print "host", macs, ip, (name == "" ? "-" : name)
			}
		}
	' "$SA_RUN/dhcp.show" >"$raw" || { rm -f "$raw"; return 1; }
	LC_ALL=C sort "$raw"
	rm -f "$raw"
}

# The set hash the poll sends: sha256 of the host lines, each ending in a
# newline (the empty set hashes the empty string), or "unreadable".
set_hash() {
	runtime
	if host_lines >"$SA_RUN/hosts.have"; then
		sha256sum <"$SA_RUN/hosts.have" | cut -d' ' -f1
	else
		echo unreadable
	fi
}

# Every MAC on the main LAN with its address: leases first, then the
# neighbour table for devices with a fixed address and no lease.
# "mac ip hostname|*".
lan_clients() {
	{
		[ -f "$SA_LEASES" ] && awk 'NF >= 4 { print "L", tolower($2), $3, $4 }' "$SA_LEASES"
		"$SA_IP" -4 neigh show 2>/dev/null | awk '{ for (i = 2; i < NF; i++) if ($i == "lladdr") print "N", tolower($(i + 1)), $1, "*" }'
	} | awk -v cidr="$SA_LAN_CIDR" "$AWKLIB"'
		BEGIN { lanset(cidr) }
		inlan($3) && ismac($2) && !(($2, $3) in seen) && !($1 == "N" && ($2 in leased)) {
			seen[$2, $3] = 1; if ($1 == "L") leased[$2] = 1; print $2, $3, $4
		}
	'
}

ips_of() { # mac
	lan_clients | awk -v m="$1" '$1 == m { print $2 }'
}

pool_line() {
	start=$(uci -q get "dhcp.$SA_DHCP_SECTION.start") || return 0
	limit=$(uci -q get "dhcp.$SA_DHCP_SECTION.limit") || return 0
	awk -v cidr="$SA_LAN_CIDR" -v s="$start" -v l="$limit" "$AWKLIB"'
		BEGIN { lanset(cidr); if (s ~ /^[0-9]+$/ && l ~ /^[0-9]+$/ && l > 0) print "pool", n2ip(lannet + s), n2ip(lannet + s + l - 1) }
	'
}

# Would-block counts since the last report (role.log-would-block): the
# counting set is swapped for an empty one, so no connection is lost between
# reading and clearing it. Kept in $SA_RUN/blocks until a report goes through.
drain_blocks() {
	[ "$(mode_now)" != observe ] || return 0
	ipset list -n sa_wb >/dev/null 2>&1 || return 0
	ips create sa_wb_r hash:ip,port,ip counters timeout 3600 -exist || return 0
	ips flush sa_wb_r
	ips swap sa_wb sa_wb_r
	ipset list sa_wb_r >"$SA_RUN/wb.list" 2>/dev/null
	ips destroy sa_wb_r
	lan_clients >"$SA_RUN/clients"
	awk '
		FILENAME == ARGV[1] { mac[$2] = $1; next }
		/^Members:/ { members = 1; next }
		!members || NF < 3 { next }
		{
			split($1, f, ","); src = f[1]; dst = f[3]
			# ipset prints proto:port, the port of ICMP as type/code or a
			# type name, and a protocol with no name as its number. The
			# contract wants <proto>/<port>: icmp:8/0 is icmp/8-0, 50:0 is ip50/0.
			c = index(f[2], ":"); pr = tolower(substr(f[2], 1, c - 1)); pt = tolower(substr(f[2], c + 1))
			gsub(/[^a-z0-9]/, "", pr); if (pr ~ /^[0-9]/) pr = "ip" pr
			gsub(/\//, "-", pt); gsub(/[^0-9a-z-]/, "", pt)
			if (c == 0 || pr !~ /^[a-z]/ || length(pr) > 16 || pt == "" || length(pt) > 32) next
			n = 0; for (i = 2; i < NF; i++) if ($i == "packets") n = $(i + 1)
			if ((src in mac) && n > 0) print mac[src], dst, pr "/" pt, n
		}
	' "$SA_RUN/clients" "$SA_RUN/wb.list" >>"$SA_RUN/blocks"
}

report_body() {
	pool_line
	# A lease is a sighting only while its MAC is here: associated, or a live
	# neighbour. A lease left by a device that has gone (or a rotated private
	# MAC) would otherwise read as "seen now" until it expires.
	present_macs >"$SA_RUN/present"
	lan_clients | awk 'FILENAME == ARGV[1] { here[$1] = 1; next } ($1 in here) { print "lease", $1, $2, $3 }' "$SA_RUN/present" -
	if host_lines >"$SA_RUN/hosts.have"; then
		cat "$SA_RUN/hosts.have"
	else
		echo hosts-unreadable
	fi
	[ -f "$SA_RUN/blocks" ] && awk '{ c[$1 " " $2 " " $3] += $4 } END { for (k in c) print "block", k, c[k] }' "$SA_RUN/blocks" | sort
	[ -f "$SA_RUN/errors" ] && cat "$SA_RUN/errors"
	return 0
}

# http METHOD PATH [BODY-FILE]: the response body lands in $SA_RUN/resp, the
# status code on stdout. The token goes to curl on stdin, not on its command
# line.
http() {
	[ -s "$SA_TOKEN_FILE" ] || { echo 000; return 1; }
	if [ "$1" = GET ]; then
		max=75
	else
		max=20
	fi
	: >"$SA_RUN/resp"
	printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' <"$SA_TOKEN_FILE")" |
		if [ -n "${3:-}" ]; then
			curl -sS -K - --max-time "$max" -X "$1" -H 'Content-Type: text/plain' \
				--data-binary "@$3" -o "$SA_RUN/resp" -w '%{http_code}' "$SA_URL$2" 2>"$SA_RUN/curl.err"
		else
			curl -sS -K - --max-time "$max" -o "$SA_RUN/resp" -w '%{http_code}' "$SA_URL$2" 2>"$SA_RUN/curl.err"
		fi
}

report_once() {
	runtime
	drain_blocks
	report_body >"$SA_RUN/report.put"
	code=$(http PUT /api/router/report?format=3 "$SA_RUN/report.put")
	if [ "$code" != 200 ] && [ "$code" != 204 ]; then
		log "report failed: HTTP $code $(head -c 200 "$SA_RUN/resp" 2>/dev/null)"
		return 1
	fi
	rm -f "$SA_RUN/blocks" "$SA_RUN/errors"
	date +%s >"$SA_RUN/lastreport"
}
report() { locked report report_once; }

# Checks a format=3 body; prints the first problem and fails. A dev line whose
# role has no role line, or any role name not in ROLES, refuses the body.
valid_body() { # file
	awk -v roles=" $ROLES " -v cidr="$SA_LAN_CIDR" "$AWKLIB"'
		function cidrok(s,  c, n) { n = split(s, c, "/"); return ipok(c[1]) && (n == 1 || (n == 2 && c[2] ~ /^[0-9]+$/ && c[2] <= 32)) }
		function portsok(s,  p) {
			if (s == "any") return 1
			if (split(s, p, "/") != 2 || p[1] !~ /^(tcp|udp)$/) return 0
			return p[2] == "any" || p[2] ~ /^[0-9]+([:,][0-9]+)*$/
		}
		function label(s) { return s == "-" || (s ~ /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/ && length(s) <= 63) }
		function known(r) { return index(roles, " " r " ") > 0 }
		function bad(why) { if (!err) err = why " (line " NR ": " $0 ")" }
		BEGIN { lanset(cidr) }
		NR == 1 { if ($0 !~ /^version [0-9]+$/) bad("no version"); next }
		/^$/ { next }
		$1 == "mode" { if (NF != 2 || $2 !~ /^(log|enforce)$/) bad("bad mode"); mode = 1; next }
		$1 == "set" { if (NF != 2 || $2 !~ /^(ok|needed)$/) bad("bad set"); next }
		$1 == "all" { if (NF != 3 || !cidrok($2) || !portsok($3)) bad("bad all"); next }
		$1 == "role" {
			if (NF != 4 || !cidrok($3) || !portsok($4)) bad("bad role line")
			else if (!known($2)) bad("unknown role " $2)
			granted[$2] = 1; next
		}
		$1 == "dev" {
			if (NF != 3 || !ismac($2)) bad("bad dev")
			else if ($3 != "guest" && !known($3)) bad("unknown role " $3)
			else if ($3 != "guest") need[$3] = NR
			next
		}
		$1 == "host" {
			n = split($2, ms, ",")
			ok = NF == 4 && hostip($3) && label($4)
			for (i = 1; i <= n; i++) if (!ismac(ms[i])) ok = 0
			if (!ok) { bad("bad host"); next }
			if ($3 in hip) bad("duplicate host")
			for (i = 1; i <= n; i++) { if (ms[i] in hmac) bad("duplicate host"); hmac[ms[i]] = 1 }
			hip[$3] = 1; next
		}
		$1 == "own" {
			if (NF != 5 || $2 !~ /^[A-Za-z0-9_-]+$/ || !label($3) || $4 ~ /["\\]/) { bad("bad own"); next }
			n = split($5, ms, ",")
			for (i = 1; i <= n; i++) if (!ismac(ms[i])) bad("bad own mac")
			next
		}
		{ bad("unknown line") }
		END {
			if (NR == 0) err = "empty body"
			if (!err && !mode) err = "no mode"
			if (!err) for (r in need) if (!(r in granted)) { err = "role " r " has no role line"; break }
			if (err) { print err; exit 1 }
		}
	' "$1"
}

# MACs whose role differs between two state files, a removed one included.
changed_macs() { # old new
	awk '
		$1 == "dev" { f = FILENAME == ARGV[1] ? 1 : 2; r[f, $2] = ($3 == "guest" ? "" : $3); m[$2] = 1 }
		END { for (x in m) if (r[1, x] != r[2, x]) print x }
	' "$1" "$2" | sort
}

agent_alive() {
	pid=$(cat "$SA_PIDFILE" 2>/dev/null) || return 1
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && grep -q site-agent "/proc/$pid/cmdline" 2>/dev/null
}

# iptables match arguments for "<cidr> <proto>/<ports>|any".
match_args() {
	case $2 in
	any) echo "-d $1" ;;
	*/any) echo "-d $1 -p ${2%/*}" ;;
	*) echo "-d $1 -p ${2%/*} -m multiport --dports ${2#*/}" ;;
	esac
}

# The rules of every jump to the chain in forwarding_lan_rule, whatever its
# spec, one per line, so a jump an older agent added goes too.
jump_rules() {
	iptables -w -S forwarding_lan_rule 2>/dev/null | sed -n 's/^-A forwarding_lan_rule \(.* -j site_agent\)$/\1/p'
}

remove_jumps() {
	jump_rules >"$SA_RUN/jumps"
	# shellcheck disable=SC2086 # each line is a list of arguments
	while read -r rule; do
		ipt -D forwarding_lan_rule $rule
	done <"$SA_RUN/jumps"
}

# Conf manage, site observed: the jump, the chain and every sa_ set go. Each
# step runs only for what is there, so an already clean router sees no write.
firewall_clear() {
	remove_jumps
	if iptables -w -S site_agent >/dev/null 2>&1; then
		ipt -F site_agent
		ipt -X site_agent
	fi
	for s in $(ipset list -n 2>/dev/null | grep '^sa_'); do
		ips destroy "$s"
	done
	return 0
}

# set_swap SET TYPE MEMBERS...: SET holds exactly MEMBERS, swapped in whole.
# A member "!net" is added as nomatch, a hole in the nets around it.
set_swap() {
	sname=$1
	type=$2
	shift 2
	ips create "$sname" "$type" -exist
	ips create "${sname}_new" "$type" -exist
	ips flush "${sname}_new"
	for m in "$@"; do
		case $m in
		!*) ips add "${sname}_new" "${m#!}" nomatch -exist ;;
		*) ips add "${sname}_new" "$m" -exist ;;
		esac
	done
	ips swap "${sname}_new" "$sname"
	ips destroy "${sname}_new"
}

# Rebuilds the role sets and the site_agent chain from the state file, then
# leaves exactly one jump to it, and only while the agent runs. GL reloads
# the firewall on every WAN lease renewal; the include calls this each time.
# With no live agent there is no jump, so the main LAN is unenforced rather
# than every device a guest (role.agent-down-fails-open). The jump matches
# only connections a LAN device starts (-s SA_LAN_CIDR): connections the
# homelab starts toward the LAN stay open. Caller holds the firewall lock.
firewall_rebuild() {
	manage || { log "observe mode: no firewall rules"; return 0; }
	runtime
	mode=$(mode_now)
	echo "$mode" >"$SA_RUN/applied-mode"
	if [ "$mode" = observe ]; then
		firewall_clear
		return 0
	fi
	[ -n "$SA_EGRESS" ] || { log "SA_EGRESS is not set: no firewall rules"; return 1; }
	for role in $ROLES; do
		# shellcheck disable=SC2046 # one MAC per word
		set_swap "$(set_name "$role")" hash:mac $(awk -v r="$role" '$1 == "dev" && $3 == r { print $2 }' "$SA_STATE")
	done
	ips create sa_changed hash:mac timeout 3600 -exist
	ips create sa_wb hash:ip,port,ip counters timeout 3600 -exist
	jump="-s $SA_LAN_CIDR -o $SA_EGRESS"
	if [ -n "$SA_EGRESS_DST" ]; then
		# shellcheck disable=SC2086 # a list of nets
		set_swap sa_egress hash:net $SA_EGRESS_DST
		jump="$jump -m set --match-set sa_egress dst"
	fi
	ipt -N site_agent 2>/dev/null
	ipt -F site_agent
	remove_jumps
	# Connections already open. A firewall reload loses conntrack state, and
	# the next packet of an open connection then arrives as NEW. Only a SYN
	# opens a TCP connection, so every other TCP packet passes, except from a
	# device whose role just changed (sa_changed, an hour).
	ipt -A site_agent -p tcp ! --syn -m set ! --match-set sa_changed src -j RETURN
	# shellcheck disable=SC2046 # match_args is a list of arguments
	while read -r kind a b c; do
		case $kind in
		all) ipt -A site_agent $(match_args "$a" "$b") -j RETURN ;;
		role) ipt -A site_agent -m set --match-set "$(set_name "$a")" src $(match_args "$b" "$c") -j RETURN ;;
		esac
	done <"$SA_STATE"
	if [ "$mode" = enforce ]; then
		ipt -A site_agent -m limit --limit 20/min -j LOG --log-prefix "site-agent-blocked: "
		ipt -A site_agent -j REJECT --reject-with icmp-admin-prohibited
	else
		# Log mode counts every connection enforce would cut, unsampled: the
		# first packet adds (source, port, destination) to sa_wb, and the
		# match counts it. Not --exist on the add: that resets the counters.
		ipt -A site_agent -j SET --add-set sa_wb src,dst,dst
		ipt -A site_agent -m set --match-set sa_wb src,dst,dst -j RETURN
	fi
	if agent_alive; then
		# shellcheck disable=SC2086 # a list of arguments
		ipt -I forwarding_lan_rule $jump -j site_agent
	fi
}
firewall() { locked firewall firewall_rebuild; }

# A device whose role changed keeps no open connection to the homelab that
# its new role would not allow (role.change-cuts-connections): its
# connections there are deleted, and for an hour it is in sa_changed, so its
# next packets meet the role rules instead of the open-connection rule.
cut_connections() { # file of macs
	guard conntrack || return 1
	while read -r mac; do
		[ -n "$mac" ] || continue
		ips add sa_changed "$mac" -exist
		for ip in $(ips_of "$mac"); do
			for net in $SA_HOMELAB_NETS; do
				case $net in !*) continue ;; esac
				ct -D -s "$ip" -d "$net" >/dev/null 2>&1
			done
		done
		log "role of $mac changed: closed its homelab connections"
	done <"$1"
}

# Reservations (R3, log and enforce only). A host line "host <macs> <ip>
# <name|->" is one reservation, its MACs one section. Each line takes the
# first main-LAN host section that holds any of its MACs, whatever the
# section's name (GL's UI makes anonymous ones, the phpipam import
# sofia_h_*), and that section's MACs become the line's, plus any MAC in it
# the registry never sent; other sections lose the line's MACs. A line with no
# section gets dr_<first mac hex>. Only mac, ip and name are written, so
# options such as broadcast stay; a name of - leaves the section's name.
# Deletes follow the applied set: a MAC that was in /etc/site-agent.hosts and
# is not in the new lines leaves its section, and a section left with no MAC
# goes. A MAC the registry never sent (a router-side edit not imported yet)
# is never touched, so with no file nothing goes. MACs compare without case.
# The change is staged in a private uci save directory, rendered into a copy
# of every running dnsmasq config and checked with dnsmasq --test; a failure
# drops the staged change and is reported (sync.never-breaks-dhcp), and the
# applied set stays as it was. So does any step that fails (an awk the
# router's busybox cannot run, a uci write): the lines count as applied only
# once dnsmasq has them. Caller holds the dhcp lock.
apply_hosts() { # file of host lines
	guard reservations || return 1
	stage=$SA_RUN/uci
	rm -rf "$stage"
	mkdir -p "$stage"
	uci -q -X show dhcp >"$SA_RUN/dhcp.show" || { log "dhcp unreadable: reservations not applied"; return 1; }
	if [ -f "$SA_HOSTS" ]; then cp "$SA_HOSTS" "$SA_RUN/hosts.applied"; else : >"$SA_RUN/hosts.applied"; fi
	awk -v cidr="$SA_LAN_CIDR" "$AWKLIB"'
		FILENAME == ARGV[1] {
			eq = index($0, "="); key = substr($0, 1, eq - 1); val = substr($0, eq + 1)
			n = split(key, k, ".")
			if (n == 2) { if (val == "host") { sec[++ns] = k[2]; ishost[k[2]] = 1 }; next }
			if (n != 3 || !(k[2] in ishost)) next
			gsub(/\047/, "", val)
			opt[k[2], k[3]] = val; has[k[2], k[3]] = 1
			next
		}
		FILENAME == ARGV[2] { if ($1 == "host") { n = split($2, ms, ","); for (a = 1; a <= n; a++) applied[ms[a]] = 1 }; next }
		$1 == "host" {
			nl++; lip[nl] = $3; lname[nl] = $4; lmacs[nl] = $2
			n = split($2, ms, ","); for (a = 1; a <= n; a++) lineof[ms[a]] = nl
		}
		BEGIN { lanset(cidr) }
		END {
			# The main-LAN host sections (a section with no ip counts) and
			# their MACs, lowercase.
			for (i = 1; i <= ns; i++) {
				s = sec[i]
				if (has[s, "ip"] && !inlan(opt[s, "ip"])) continue
				nm[s] = split(tolower(opt[s, "mac"]), ms, " ")
				for (a = 1; a <= nm[s]; a++) m[s, a] = ms[a]
				cons[++nc] = s
			}
			# Each line takes the first unclaimed section holding one of its MACs.
			for (l = 1; l <= nl; l++) {
				for (i = 1; i <= nc && !(l in claim); i++) {
					s = cons[i]
					if (s in owner) continue
					for (a = 1; a <= nm[s]; a++) if ((m[s, a] in lineof) && lineof[m[s, a]] == l) { claim[l] = s; owner[s] = l; break }
				}
			}
			for (i = 1; i <= nc; i++) {
				s = cons[i]; l = (s in owner) ? owner[s] : 0
				# Kept: the MACs of this line, and those the registry never
				# sent. Gone: those of another line, and those it dropped.
				list = ""; cnt = 0
				for (a = 1; a <= nm[s]; a++) {
					x = m[s, a]
					if (x in lineof) { if (lineof[x] != l) continue }
					else if (x in applied) continue
					sep = cnt++ ? " " : ""; list = list sep x; seen[s, x] = 1
				}
				if (l) {
					n = split(lmacs[l], ms, ",")
					for (a = 1; a <= n; a++) if (!((s, ms[a]) in seen)) { sep = cnt++ ? " " : ""; list = list sep ms[a] }
				}
				if (cnt == 0) { if (nm[s] > 0) print "drop|" s; continue }
				if (list != tolower(opt[s, "mac"])) print "mac|" s "|" list
				if (!l) continue
				if (opt[s, "ip"] != lip[l]) print "set|" s "|ip|" lip[l]
				if (lname[l] != "-" && opt[s, "name"] != lname[l]) print "set|" s "|name|" lname[l]
			}
			for (l = 1; l <= nl; l++) {
				if (l in claim) continue
				list = lmacs[l]; gsub(/,/, " ", list)
				hex = substr(lmacs[l], 1, 17); gsub(/:/, "", hex)
				print "new|dr_" hex "|" list "|" lip[l] "|" lname[l]
			}
		}
	' "$SA_RUN/dhcp.show" "$SA_RUN/hosts.applied" "$1" >"$SA_RUN/dhcp.plan" || {
		log "reservations not applied: the plan failed"
		return 1
	}
	[ -s "$SA_RUN/dhcp.plan" ] || { keep_applied "$1"; return 0; }
	staged=1
	while IFS='|' read -r op s a b c; do
		case $op in
		set) uci_stage set "dhcp.$s.$a=$b" || staged=0 ;;
		mac) uci_stage set "dhcp.$s.mac=$a" || staged=0 ;;
		drop) uci_stage delete "dhcp.$s" || staged=0 ;;
		new)
			uci_stage set "dhcp.$s=host" &&
				uci_stage set "dhcp.$s.mac=$a" &&
				uci_stage set "dhcp.$s.ip=$b" &&
				{ [ "$c" = - ] || uci_stage set "dhcp.$s.name=$c"; } || staged=0
			;;
		esac
	done <"$SA_RUN/dhcp.plan"
	# The staged reservations as dnsmasq would get them.
	if [ "$staged" = 0 ] || ! uci -q -X -t "$stage" show dhcp >"$SA_RUN/dhcp.staged"; then
		uci -t "$stage" revert dhcp
		rm -rf "$stage"
		log "reservations not applied: staging them failed"
		return 1
	fi
	awk '
		{ eq = index($0, "="); key = substr($0, 1, eq - 1); val = substr($0, eq + 1); n = split(key, k, ".") }
		n == 2 { if (val == "host") { sec[++ns] = k[2]; ishost[k[2]] = 1 }; next }
		n == 3 && (k[2] in ishost) { gsub(/\047/, "", val); opt[k[2], k[3]] = val }
		END {
			for (i = 1; i <= ns; i++) {
				s = sec[i]; macs = opt[s, "mac"]; gsub(/ +/, ",", macs)
				if (macs != "" && opt[s, "ip"] != "") print "dhcp-host=" macs "," opt[s, "ip"]
			}
		}
	' "$SA_RUN/dhcp.staged" >"$SA_RUN/dhcp-hosts" || {
		uci -t "$stage" revert dhcp
		rm -rf "$stage"
		log "reservations not applied: rendering them for dnsmasq --test failed"
		return 1
	}
	ok=1
	confs=$(ls "$SA_DNSMASQ_CONFS"/dnsmasq.conf.* 2>/dev/null)
	[ -n "$confs" ] || confs=none
	for conf in $confs; do
		if [ "$conf" = none ]; then
			: >"$SA_RUN/dnsmasq.test"
		else
			grep -v '^dhcp-host=' "$conf" >"$SA_RUN/dnsmasq.test"
		fi
		cat "$SA_RUN/dhcp-hosts" >>"$SA_RUN/dnsmasq.test"
		if ! dnsmasq --test -C "$SA_RUN/dnsmasq.test" >"$SA_RUN/dnsmasq.out" 2>&1; then
			ok=0
			break
		fi
	done
	if [ "$ok" = 0 ]; then
		uci -t "$stage" revert dhcp
		rm -rf "$stage"
		msg=$(grep -v -e 'syntax check OK' -e '^[[:space:]]*$' "$SA_RUN/dnsmasq.out" | head -n 1 | tr -s ' \t' ' ')
		err="error dhcp-test ${msg:-dnsmasq --test failed}"
		grep -qxF "$err" "$SA_RUN/errors" 2>/dev/null || echo "$err" >>"$SA_RUN/errors"
		log "reservations refused by dnsmasq --test, kept the old ones: $msg"
		return 1
	fi
	if ! uci_stage commit dhcp; then
		rm -rf "$stage"
		log "reservations: uci commit failed"
		return 1
	fi
	rm -rf "$stage"
	keep_applied "$1"
	"$SA_DNSMASQ_INIT" reload
	log "reservations updated ($(wc -l <"$SA_RUN/dhcp.plan") changes)"
}

# The host lines now on the router, on flash for the next delete. Rewritten
# only when they change; no lines and no file stay no file.
keep_applied() { # file of host lines
	[ -s "$1" ] || [ -f "$SA_HOSTS" ] || return 0
	cmp -s "$1" "$SA_HOSTS" && return 0
	cp "$1" "$SA_HOSTS.tmp"
	mv "$SA_HOSTS.tmp" "$SA_HOSTS"
}

# Applies a checked body: the state file, then the rules built from it, then
# the connection cuts (enforce only: a role edit during a log-mode review
# keeps every flow), then the reservations. An observed body (no `all` line)
# clears the rules and forgets the applied set, and touches no reservation.
apply_body() { # body-file version
	awk '$1 == "mode" || $1 == "all" || $1 == "role" || $1 == "dev" || $1 == "own"' "$1" >"$SA_RUN/state.new"
	awk '$1 == "host"' "$1" >"$SA_RUN/hosts.new"
	if ! cmp -s "$SA_RUN/state.new" "$SA_STATE"; then
		if [ -f "$SA_STATE" ]; then
			changed_macs "$SA_STATE" "$SA_RUN/state.new" >"$SA_RUN/changed"
		else
			: >"$SA_RUN/changed"
		fi
		cp "$SA_RUN/state.new" "$SA_STATE.tmp"
		mv "$SA_STATE.tmp" "$SA_STATE"
		if manage; then
			firewall
			[ "$(mode_now)" = enforce ] && cut_connections "$SA_RUN/changed"
		fi
		log "sync ok: $SA_SITE state now at version $2"
	fi
	return 0
}

# The reservations of an applied body: none at observe, where the applied
# set is forgotten. Fails when they did not apply.
apply_body_hosts() { # file of host lines
	manage || return 0
	if [ "$(mode_now)" = observe ]; then
		rm -f "$SA_HOSTS"
		return 0
	fi
	locked dhcp apply_hosts "$1"
}

# `set needed` at a managed site: the router's set is not the one the
# registry holds, so a section was edited here (or the registry has never
# seen this set). The report goes first and the body's host lines wait: the
# registry imports the edit (research R3), and its next answer carries
# reservations that include it. The held lines are applied when that answer
# is `unchanged` (nothing imported); a new version brings its own. When the
# registry asks again for the set this agent already reported at this
# version, it kept that set out (a mass delete held for an admin), and its
# own lines are applied as they are.
#
# A version is recorded only once its reservations applied. Until then the
# poll asks for the whole state again (and run() backs off between tries),
# so a failed apply is retried rather than forgotten; held lines that fail
# stay held and are tried on the next answer.
poll_once() { # wait
	runtime
	since=$(cat "$SA_RUN/version" 2>/dev/null)
	{ [ -f "$SA_STATE" ] && [ "${whole:-0}" = 0 ]; } || since=0
	hash=$(set_hash)
	q="format=3&since=${since:-0}&set=$hash"
	# Held lines are applied on the next answer; it need not wait.
	if [ "$1" != 1 ] || [ -f "$SA_RUN/hosts.held" ]; then q="$q&wait=0"; fi
	code=$(http GET "/api/router/state?$q")
	if [ "$code" != 200 ]; then
		log "poll failed: HTTP $code $(head -c 200 "$SA_RUN/resp" 2>/dev/null)$(head -c 200 "$SA_RUN/curl.err" 2>/dev/null)"
		return 2
	fi
	tr -d '\r' <"$SA_RUN/resp" >"$SA_RUN/body"
	head1=$(sed -n 1p "$SA_RUN/body")
	needed=0
	grep -qx 'set needed' "$SA_RUN/body" && needed=1
	case "$head1" in
	"unchanged "*)
		ver=${head1#unchanged }
		echo "$ver" >"$SA_RUN/version"
		if [ -f "$SA_RUN/hosts.held" ]; then
			if [ "$(cat "$SA_RUN/held-version" 2>/dev/null)" = "$ver" ] && ! apply_body_hosts "$SA_RUN/hosts.held"; then
				log "reservations not applied at version $ver; trying again"
				return 4
			fi
			rm -f "$SA_RUN/hosts.held" "$SA_RUN/held-version"
		fi
		;;
	"version "*)
		if ! why=$(valid_body "$SA_RUN/body"); then
			log "refused the registry's state ($head1): $why; kept the last one"
			return 3
		fi
		ver=${head1#version }
		rm -f "$SA_RUN/hosts.held" "$SA_RUN/held-version"
		# A section edited during the long poll: report it before applying.
		now=$(set_hash) && [ "$now" != "$hash" ] && { hash=$now; needed=1; }
		apply_body "$SA_RUN/body" "$ver"
		if [ "$needed" = 1 ] && [ "$(mode_now)" != observe ] &&
			[ "$(cat "$SA_RUN/reported" 2>/dev/null)" != "$ver $hash" ]; then
			if report; then
				echo "$ver $hash" >"$SA_RUN/reported"
				cp "$SA_RUN/hosts.new" "$SA_RUN/hosts.held"
				echo "$ver" >"$SA_RUN/held-version"
			fi
			needed=0
		elif ! apply_body_hosts "$SA_RUN/hosts.new"; then
			log "reservations not applied at version $ver; asking for it again"
			return 4
		fi
		echo "$ver" >"$SA_RUN/version"
		;;
	*)
		log "unexpected reply: $head1"
		return 3
		;;
	esac
	date +%s >"$SA_RUN/lastsync"
	if [ "$needed" = 1 ]; then
		report || true
	fi
	return 0
}

once() { locked poll poll_once "$1"; }

due_report() {
	last=$(cat "$SA_RUN/lastreport" 2>/dev/null || echo 0)
	[ $(($(date +%s) - last)) -ge "$SA_REPORT_SECONDS" ]
}

# On TERM the jump goes, so a stopped agent leaves the main LAN unenforced.
# A poll still in flight finishes on its own; with the pid file gone it adds
# no jump.
stop_run() {
	rm -f "$SA_PIDFILE"
	manage && firewall
	exit 0
}

# site=<site> mode=<observe|log|enforce> forced=<0|1> jumps=<n> version=<v>
# lastsync=<epoch>, and rule-mismatch when the jumps do not fit the mode:
# log and enforce need exactly one, observe none.
status_line() {
	mode=$(mode_now)
	forced=0
	[ -e "$SA_FORCE_LOG" ] && forced=1
	jumps=$(jump_rules | wc -l | tr -d ' ')
	line="site=$SA_SITE mode=$mode forced=$forced jumps=$jumps version=$(cat "$SA_RUN/version" 2>/dev/null || echo -) lastsync=$(cat "$SA_RUN/lastsync" 2>/dev/null || echo -)"
	if { [ "$mode" = observe ] && [ "$jumps" != 0 ]; } || { [ "$mode" != observe ] && [ "$jumps" != 1 ]; }; then
		line="$line rule-mismatch"
	fi
	echo "$line"
}

# A heartbeat in the log, so Loki shows a stale or missing rule. When the
# effective mode is not the one the last rebuild made (force-log added or
# removed), the rules are rebuilt first.
heartbeat() {
	if manage && [ "$(mode_now)" != "$(cat "$SA_RUN/applied-mode" 2>/dev/null)" ]; then
		firewall
	fi
	log "heartbeat $(status_line)"
	beat=$(date +%s)
}

# Until its first good poll a started agent asks for the whole state
# (since=0) and applies it, so one installed over an agent whose apply
# failed unnoticed converges by itself.
run() {
	runtime
	mkdir -p "${SA_PIDFILE%/*}"
	echo $$ >"$SA_PIDFILE"
	trap stop_run TERM INT
	manage && firewall
	heartbeat
	report || true
	wait_s=5
	whole=1
	while :; do
		# In the background, so a TERM is handled at once, not after the poll.
		once 1 &
		if wait $!; then
			whole=0
			wait_s=5
		else
			sleep "$wait_s" &
			wait $!
			wait_s=$((wait_s * 2))
			[ "$wait_s" -gt 60 ] && wait_s=60
		fi
		due_report && { report || true; }
		[ $(($(date +%s) - beat)) -ge "$SA_HEARTBEAT_SECONDS" ] && heartbeat
	done
}

# Presence (R6): which owned Known devices are connected here, from the Wi-Fi
# association lists and the neighbour table, published as retained MQTT
# discovery device_trackers on the router's broker. It reads only the state
# file, so it keeps working with the registry or the tunnel down
# (presence.local).
present_macs() {
	{
		iwinfo 2>/dev/null | awk '/^[^ \t]/ { ifc = $1 } /Mode: Master/ && ifc !~ /^apcli/ { print ifc }' |
			while read -r ifc; do
				iwinfo "$ifc" assoclist 2>/dev/null | awk "$AWKLIB"'ismac(tolower($1)) { print tolower($1) }'
			done
		"$SA_IP" -4 neigh show 2>/dev/null | awk -v cidr="$SA_LAN_CIDR" "$AWKLIB"'
			BEGIN { lanset(cidr) }
			inlan($1) && $NF ~ /^(REACHABLE|DELAY|PROBE)$/ { for (i = 2; i < NF; i++) if ($i == "lladdr") print tolower($(i + 1)) }
		'
	} | sort -u
}

mqtt() { # mosquitto_pub arguments; the login comes from the options file
	XDG_CONFIG_HOME=$SA_MQTT_CONFIG mosquitto_pub -h "$SA_MQTT_HOST" -p "$SA_MQTT_PORT" -q 1 -r "$@" </dev/null
}

publish_device() { # id name owner macs state seen
	who=$(echo "$3" | tr _ ' ')
	if [ "$2" = - ]; then label="$who device"; else label=$2; fi
	if [ -n "$6" ]; then
		seen="\"$(date -u -d "@$6" +%Y-%m-%dT%H:%M:%SZ)\""
	else
		seen=null
	fi
	macs=$(echo "$4" | sed 's/,/","/g')
	mqtt -t "homeassistant/device_tracker/kd/$1/config" -m "{\"name\":\"$label\",\"unique_id\":\"kd_$1\",\"state_topic\":\"devices/$1/state\",\"json_attributes_topic\":\"devices/$1/attributes\",\"payload_home\":\"home\",\"payload_not_home\":\"not_home\",\"source_type\":\"router\"}" &&
		mqtt -t "devices/$1/attributes" -m "{\"macs\":[\"$macs\"],\"owner\":\"$who\",\"last_seen\":$seen}" &&
		mqtt -t "devices/$1/state" -m "$5"
}

unpublish_device() { # id
	mqtt -t "homeassistant/device_tracker/kd/$1/config" -n &&
		mqtt -t "devices/$1/attributes" -n &&
		mqtt -t "devices/$1/state" -n
}

presence_once() {
	runtime
	dir=$SA_RUN/presence
	mkdir -p "$dir"
	now=$(date +%s)
	present_macs >"$dir/present"
	if [ -f "$SA_STATE" ]; then awk '$1 == "own"' "$SA_STATE" >"$dir/own"; else : >"$dir/own"; fi
	last=$(cat "$dir/refresh" 2>/dev/null || echo 0)
	refresh=0
	[ $((now - last)) -ge "$SA_REFRESH_SECONDS" ] && refresh=1
	all_ok=1
	while read -r _ id name owner macs; do
		if awk -v m="$macs" 'BEGIN { n = split(m, a, ","); for (i = 1; i <= n; i++) w[a[i]] = 1 } ($1 in w) { f = 1 } END { exit !f }' "$dir/present"; then
			echo "$now" >"$dir/$id.seen"
		fi
		seen=$(cat "$dir/$id.seen" 2>/dev/null || true)
		state=not_home
		[ -n "$seen" ] && [ $((now - seen)) -lt "$SA_AWAY_SECONDS" ] && state=home
		sig="$name $owner $macs $state"
		if [ "$refresh" = 1 ] || [ "$sig" != "$(cat "$dir/$id.sig" 2>/dev/null)" ]; then
			if publish_device "$id" "$name" "$owner" "$macs" "$state" "$seen"; then
				echo "$sig" >"$dir/$id.sig"
			else
				all_ok=0
			fi
		fi
	done <"$dir/own"
	# Trackers of devices that left the list, merged away or no longer owned,
	# are cleared (presence.follows-merge). The list of published ones is on
	# flash, so a reboot in between does not leave a tracker behind.
	awk '{ print $2 }' "$dir/own" | sort -u >"$dir/ids"
	cp "$dir/ids" "$dir/published.new"
	if [ -f "$SA_PUBLISHED" ]; then
		grep -vxF -f "$dir/ids" "$SA_PUBLISHED" 2>/dev/null | while read -r id; do
			[ -n "$id" ] || continue
			if unpublish_device "$id"; then
				rm -f "$dir/$id.seen" "$dir/$id.sig"
				log "presence: removed the tracker of $id"
			else
				echo "$id" >>"$dir/published.new"
			fi
		done
	fi
	sort -u "$dir/published.new" >"$dir/published"
	if ! cmp -s "$dir/published" "$SA_PUBLISHED"; then
		cp "$dir/published" "$SA_PUBLISHED.tmp"
		mv "$SA_PUBLISHED.tmp" "$SA_PUBLISHED"
	fi
	[ "$refresh" = 1 ] && [ "$all_ok" = 1 ] && echo "$now" >"$dir/refresh"
	return 0
}

presence() {
	while :; do
		presence_once
		sleep "$SA_PRESENCE_INTERVAL"
	done
}

[ -n "$SA_LAN_CIDR" ] || { log "SA_LAN_CIDR is not set in $SA_CONF"; exit 78; }
case "${1:-}" in
run) run ;;
once) once 0 ;;
report) report ;;
presence) presence ;;
presence-once) presence_once ;;
firewall) firewall ;;
status) runtime && status_line ;;
report-body) runtime && report_body ;;
set-hash) set_hash ;;
alive) agent_alive ;;
*)
	echo "usage: site-agent run|once|report|presence|firewall|status|report-body|set-hash|alive" >&2
	exit 64
	;;
esac
