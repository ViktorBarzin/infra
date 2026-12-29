#!/bin/sh
# Tests for site-agent (scripts/site-agent/site-agent.sh): the agent runs
# under busybox sh against a fake router root (stateful uci, iptables and
# ipset stand-ins, recording conntrack, dnsmasq, mosquitto_pub and logger,
# fixtures for iwinfo, ip neigh and the leases) and a stub registry served by
# busybox httpd with a CGI. Each case names the spec ID it covers (Forgejo
# viktor/wifi, specs/001-device-registry/spec.md).
#
#   sh scripts/site-agent/test.sh
#   SA_TEST_ONLY='t_presence' sh scripts/site-agent/test.sh    one case
#
# Needs busybox (with httpd), curl and python3 (the stand-ins).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
AGENT=${SA_TEST_AGENT:-$HERE/site-agent.sh}
STUBS=$HERE/test/stubs
FIX=$HERE/test/fixtures
SH=${SA_TEST_SH:-busybox sh}

T=$(mktemp -d)
SRV=$T/srv
mkdir -p "$SRV" "$T/www/cgi-bin" "$T/bin"
HTTPD_PID=
ALIVE_PID=
cleanup() {
	[ -n "$HTTPD_PID" ] && kill "$HTTPD_PID" 2>/dev/null
	[ -n "$ALIVE_PID" ] && kill "$ALIVE_PID" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT

# The stub registry. GET state serves $SRV/state.body, or "unchanged N" when
# since is already N (after a second, as a long poll would); PUT report keeps
# the body. Every request is logged with its Authorization header.
cat >"$T/www/cgi-bin/api" <<EOF
#!/bin/sh
SRV=$SRV
EOF
cat >>"$T/www/cgi-bin/api" <<'EOF'
echo "$REQUEST_METHOD $PATH_INFO?$QUERY_STRING auth=${HTTP_AUTHORIZATION:-}" >>"$SRV/requests"
case "$REQUEST_METHOD $PATH_INFO" in
"GET /api/router/state")
	if [ -f "$SRV/status" ]; then
		printf 'Status: %s\r\nContent-Type: text/plain\r\n\r\nrefused\n' "$(cat "$SRV/status")"
		exit 0
	fi
	printf 'Content-Type: text/plain\r\n\r\n'
	ver=$(sed -n 's/^version //p' "$SRV/state.body")
	since=$(echo "$QUERY_STRING" | sed -n 's/.*since=\([0-9]*\).*/\1/p')
	# As the registry: never `unchanged` while the router's set is not the one it holds.
	if [ "$since" = "$ver" ] && ! grep -qx 'set needed' "$SRV/state.body"; then
		case $QUERY_STRING in *wait=0*) ;; *) sleep 1 ;; esac
		echo "unchanged $ver"
		[ -f "$SRV/set-needed" ] && echo "set needed"
	else
		cat "$SRV/state.body"
	fi
	;;
"PUT /api/router/report")
	cat >"$SRV/report.last"
	cat "$SRV/report.last" >>"$SRV/reports"
	printf 'Content-Type: text/plain\r\n\r\nok 7\n'
	;;
*) printf 'Status: 404\r\n\r\n' ;;
esac
EOF
chmod +x "$T/www/cgi-bin/api"
port=$((20000 + $$ % 20000))
for i in 1 2 3 4 5; do
	busybox httpd -f -p "127.0.0.1:$port" -h "$T/www" >/dev/null 2>&1 &
	HTTPD_PID=$!
	sleep 0.3
	kill -0 "$HTTPD_PID" 2>/dev/null && break
	port=$((port + 1))
done
URL=http://127.0.0.1:$port/cgi-bin/api

# A process whose command line names site-agent, standing in for a live agent.
printf '#!/bin/sh\nsleep 600 &\ntrap "kill $!; exit 0" TERM\nwait\n' >"$T/bin/site-agent-alive"
chmod +x "$T/bin/site-agent-alive"

n=0
R=
new_root() { # manage|observe [london|sofia]
	n=$((n + 1))
	R=$T/r$n
	mkdir -p "$R/etc/config" "$R/etc/init.d" "$R/etc/site-agent.mqtt" "$R/tmp" "$R/var/run" "$R/var/lock" "$R/var/etc" "$R/fixtures" "$R/log" "$R/state" "$R/fail"
	cp "$FIX/dhcp.show" "$R/etc/config/dhcp.show"
	cp "$FIX/leases" "$R/tmp/dhcp.leases"
	cp "$FIX/neigh" "$FIX/iwinfo" "$FIX"/assoclist.* "$R/fixtures/"
	cp "$FIX/dnsmasq.conf.cfg01411c" "$FIX/dnsmasq.conf.wgclient1" "$R/var/etc/"
	cp "$STUBS/dnsmasq.init" "$R/etc/init.d/dnsmasq"
	echo '{"forwarding_lan_rule": [], "forwarding_guest_rule": []}' >"$R/state/iptables.json"
	printf 'tok-london\n' >"$R/etc/site-agent.token"
	printf -- '-u site-agent\n-P secret-mqtt-pw\n' >"$R/etc/site-agent.mqtt/mosquitto_pub"
	cat >"$R/etc/site-agent.conf" <<EOF
SA_SITE=london
SA_URL=$URL
SA_MANAGE=$1
SA_EGRESS=wgclient1
SA_LAN_CIDR=192.168.8.0/24
SA_HOMELAB_NETS="10.0.0.0/8 192.168.1.0/24"
SA_PRESENCE=1
EOF
	rm -f "$SRV"/*
	cp "$FIX/london.body" "$SRV/state.body"
	[ "${2:-london}" = sofia ] || return 0
	# Sofia: the transit link to OPNsense is on br-lan, so the egress is
	# br-lan and the jump matches the homelab nets (research R1).
	cp "$FIX/sofia.dhcp.show" "$R/etc/config/dhcp.show"
	rm -f "$R/var/etc/"dnsmasq.conf.*
	cp "$FIX/sofia.dnsmasq.conf" "$R/var/etc/dnsmasq.conf.cfg01411c"
	printf 'tok-sofia\n' >"$R/etc/site-agent.token"
	cat >"$R/etc/site-agent.conf" <<EOF
SA_SITE=sofia
SA_URL=$URL
SA_MANAGE=$1
SA_EGRESS=br-lan
SA_LAN_CIDR=192.168.1.0/24
SA_HOMELAB_NETS="10.0.0.0/8 172.31.255.2/32 192.168.0.0/24 192.168.3.0/24 192.168.8.0/24 192.168.9.0/24 192.168.10.0/24"
SA_EGRESS_DST="\$SA_HOMELAB_NETS !10.77.1.0/24"
SA_PRESENCE=1
EOF
	cp "$FIX/sofia.observed.body" "$SRV/state.body"
}

sa() { SA_ROOT=$R PATH="$STUBS:$PATH" SA_IP=$STUBS/ip SA_LOGGER=$STUBS/logger $SH "$AGENT" "$@" 2>>"$R/log/stderr"; }

chain() { python3 -c 'import json,sys; [print(r) for r in json.load(open(sys.argv[1])).get(sys.argv[2], [])]' "$R/state/iptables.json" "$1"; }
has_chain() { python3 -c 'import json,sys; sys.exit(sys.argv[2] not in json.load(open(sys.argv[1])))' "$R/state/iptables.json" "$1"; }
no_chain() { ! has_chain "$1"; }
members() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get(sys.argv[2]); [print(m) for m in (s or {}).get("members", {})]' "$R/state/ipset.json" "$1"; }
# Members with what was added after them, "10.77.1.0/24 nomatch".
member_lines() { python3 -c 'import json,sys; s=json.load(open(sys.argv[1])).get(sys.argv[2]); [print((m + " " + x).strip()) for m, x in (s or {}).get("members", {}).items()]' "$R/state/ipset.json" "$1"; }
sa_sets() { [ -f "$R/state/ipset.json" ] && python3 -c 'import json,sys; [print(n) for n in json.load(open(sys.argv[1])) if n.startswith("sa_")]' "$R/state/ipset.json"; }
jumps() { chain forwarding_lan_rule | grep -c -- '-j site_agent'; }
uci_has() { grep -qxF "$1" "$R/etc/config/dhcp.show"; }
logged() { grep -q -- "$2" "$R/log/$1" 2>/dev/null; }
retained() { cat "$R/mqtt/$(echo "$1" | tr / %)" 2>/dev/null; }
writes() { # tool: calls that change something
	case $1 in
	uci) grep -E '(^| )(set|delete|add|add_list|del_list|commit|revert|rename|reorder) ' "$R/log/uci" 2>/dev/null ;;
	iptables) grep -v '^-S' "$R/log/iptables" 2>/dev/null ;;
	ipset) grep -v '^list' "$R/log/ipset" 2>/dev/null ;;
	*) cat "$R/log/$1" 2>/dev/null ;;
	esac
}
alive() {
	"$T/bin/site-agent-alive" >/dev/null 2>&1 &
	ALIVE_PID=$!
	echo "$ALIVE_PID" >"$R/var/run/site-agent.pid"
}
dead() {
	[ -n "$ALIVE_PID" ] && kill "$ALIVE_PID" 2>/dev/null
	wait "$ALIVE_PID" 2>/dev/null
	ALIVE_PID=
	sh -c 'exit 0' &
	p=$!
	wait "$p"
	echo "$p" >"$R/var/run/site-agent.pid"
}

pass=0
failed=0
bad=0
check() { # description command...
	d=$1
	shift
	if ! "$@"; then
		echo "    not ok: $d"
		bad=1
	fi
}
run_test() { # name function
	if [ -n "${SA_TEST_ONLY:-}" ] && [ "$2" != "$SA_TEST_ONLY" ]; then return 0; fi
	bad=0
	started=$(date +%s)
	$2
	if [ "$bad" = 0 ]; then
		echo "ok - $1 ($(($(date +%s) - started)) s)"
		pass=$((pass + 1))
	else
		echo "FAIL - $1"
		failed=$((failed + 1))
	fi
	[ -n "$ALIVE_PID" ] && kill "$ALIVE_PID" 2>/dev/null
	ALIVE_PID=
}

t_set_hash() {
	new_root manage
	cp "$FIX/set-hash.dhcp.show" "$R/etc/config/dhcp.show"
	lit=$(sed -n 's/^\(host .*\)$/\1/p' "$FIX/set-hash-vector.txt")
	want=$(printf '%s\n' "$lit" | sha256sum | cut -d' ' -f1)
	check "the fixture's hex is sha256 of its literal lines" [ "$want" = "$(sed -n 's/^expected //p' "$FIX/set-hash-vector.txt")" ]
	got=$(sa set-hash)
	check "the router's set hashes to the vector (got $got)" [ "$got" = "$want" ]
	sa report-body | grep '^host ' >"$T/hosts"
	check "the report's host lines are the literal lines" [ "$(cat "$T/hosts")" = "$lit" ]
	grep -v '^dhcp\.\(cfg0a\|lr_\)' "$FIX/set-hash.dhcp.show" >"$R/etc/config/dhcp.show"
	check "an empty set hashes the empty string" [ "$(sa set-hash)" = "$(sed -n 's/^empty //p' "$FIX/set-hash-vector.txt")" ]
}

t_enforced() {
	new_root manage
	alive
	sa once
	check "state file written" [ -f "$R/etc/site-agent.state" ]
	check "the poll asked for format 3 with the site token" grep -q 'GET /api/router/state?format=3&since=0&set=[0-9a-f]\{64\}&wait=0 auth=Bearer tok-london' "$SRV/requests"
	check "admin set holds the iPhone" [ "$(members sa_admin)" = 46:ae:bb:74:a8:e6 ]
	check "media set holds the laptop" [ "$(members sa_media)" = aa:bb:cc:dd:ee:01 ]
	check "a guest is in no set" [ -z "$(for s in admin media infra_ha infra_k8s storage iot; do members "sa_$s"; done | grep 28:ad)" ]
	chain site_agent >"$T/rules1"
	check "everyone reaches the sign-in page" grep -qxF -- '-d 10.0.20.215 -p tcp -m multiport --dports 443 -j RETURN' "$T/rules1"
	check "a role line becomes a set match" grep -qxF -- '-m set --match-set sa_infra_ha src -d 10.0.20.200 -p tcp -m multiport --dports 19532,8554,8080,5432 -j RETURN' "$T/rules1"
	check "admin reaches everything" grep -qxF -- '-m set --match-set sa_admin src -d 0.0.0.0/0 -j RETURN' "$T/rules1"
	check "enforce ends in REJECT" [ "$(tail -n 1 "$T/rules1")" = '-j REJECT --reject-with icmp-admin-prohibited' ]
	# A firewall reload: fw3 drops every chain it does not own; the sets stay.
	echo '{"forwarding_lan_rule": [], "forwarding_guest_rule": []}' >"$R/state/iptables.json"
	sa firewall
	chain site_agent >"$T/rules2"
	check "a reload rebuilds the same rules from the state file" cmp -s "$T/rules1" "$T/rules2"
	check "and the jump" [ "$(jumps)" = 1 ]
	# Sets lost too (a reboot): rebuilt from the state file.
	echo '{}' >"$R/state/ipset.json"
	sa firewall
	check "a reboot's empty sets are refilled from the state file" [ "$(members sa_admin)" = 46:ae:bb:74:a8:e6 ]
}

t_fails_open() {
	new_root manage
	alive
	sa once
	sa firewall
	sa firewall
	sa firewall
	check "repeated reloads leave exactly one jump (got $(jumps))" [ "$(jumps)" = 1 ]
	check "the jump covers only connections the LAN starts into the tunnel" [ "$(chain forwarding_lan_rule)" = '-s 192.168.8.0/24 -o wgclient1 -j site_agent' ]
	check "no jump from the guest network" [ -z "$(chain forwarding_guest_rule)" ]
	python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["forwarding_lan_rule"]=["-o wgclient1 -j site_agent"]*3; json.dump(d,open(sys.argv[1],"w"))' "$R/state/iptables.json"
	sa firewall
	check "three old-spec jumps (phase 1) become one new one" [ "$(chain forwarding_lan_rule)" = '-s 192.168.8.0/24 -o wgclient1 -j site_agent' ]
	dead
	sa firewall
	check "no jump while the agent is dead" [ "$(jumps)" = 0 ]
	check "the rules are still built for when it returns" [ -n "$(chain site_agent)" ]
	rm -f "$R/var/run/site-agent.pid"
	sa firewall
	check "no jump without a pid file" [ "$(jumps)" = 0 ]
	new_root manage
	alive
	sa firewall
	check "no state file yet: no rules and no jump" [ "$(jumps)" = 0 ]
	check "and no chain" no_chain site_agent
}

t_edit_by_mac() {
	new_root manage
	# The host lines the last apply left: the registry has since dropped two.
	printf 'host aa:bb:cc:dd:ee:09 192.168.8.30 old-thing\nhost aa:bb:cc:dd:ee:0a 192.168.8.31 name-only\n' >"$R/etc/site-agent.hosts"
	sa once
	check "unchanged reservation kept as it is" uci_has "dhcp.lr_4889e7180e66.ip='192.168.8.20'"
	check "name changed in place in the lr_ section" uci_has "dhcp.lr_28ad400ab9e1.name='kitchen-camera'"
	check "GL's anonymous section edited, its name kept" uci_has "dhcp.cfg0a1b2c.ip='192.168.8.104'"
	check "no dr_ section for a MAC that had one" [ -z "$(grep 'dr_c4e98410' "$R/etc/config/dhcp.show")" ]
	check "a new MAC gets dr_<hex>" uci_has "dhcp.dr_46aebb74a8e6.ip='192.168.8.199'"
	check "with its name" uci_has "dhcp.dr_46aebb74a8e6.name='viktor-iphone'"
	check "a multi-MAC section holding the MAC takes the line" uci_has "dhcp.cfg112233.ip='192.168.8.51'"
	check "and its name" uci_has "dhcp.cfg112233.name='laptop-wifi'"
	check "the MAC the registry never sent stays in it" uci_has "dhcp.cfg112233.mac='aa:bb:cc:dd:ee:02' 'aa:bb:cc:dd:ee:01'"
	check "no section of its own for the MAC" [ -z "$(grep dr_aabbccddee01 "$R/etc/config/dhcp.show")" ]
	check "a section of a MAC the registry dropped is deleted" [ -z "$(grep lr_aabbccddee09 "$R/etc/config/dhcp.show")" ]
	check "so is a name-only one" [ -z "$(grep lr_aabbccddee0a "$R/etc/config/dhcp.show")" ]
	check "the applied host lines are kept on flash" cmp -s "$R/etc/site-agent.hosts" "$R/tmp/site-agent/hosts.new"
	check "a router-UI section the registry does not list stays" uci_has "dhcp.cfg0d0e0f.ip='192.168.8.40'"
	check "a guest-network section is left alone" uci_has "dhcp.cfg445566.ip='192.168.9.20'"
	check "staged in a private save dir" logged uci "-t $R/tmp/site-agent/uci set dhcp.cfg0a1b2c.ip=192.168.8.104"
	check "checked with dnsmasq --test on every instance" [ "$(grep -c -- '--test -C' "$R/log/dnsmasq")" = 2 ]
	check "dnsmasq reloaded, never stopped" [ "$(cat "$R/log/dnsmasq.init")" = reload ]
	: >"$R/log/dnsmasq.init"
	cp "$R/etc/config/dhcp.show" "$T/after1"
	sa once
	check "a second sync with the same state changes nothing" cmp -s "$T/after1" "$R/etc/config/dhcp.show"
	check "and reloads nothing" [ ! -s "$R/log/dnsmasq.init" ]
}

t_never_breaks_dhcp() {
	new_root manage
	sed -i 's/^host 46:ae:bb:74:a8:e6 192.168.8.199 /host 46:ae:bb:74:a8:e6 192.168.8.40 /' "$SRV/state.body"
	cp "$R/etc/config/dhcp.show" "$T/before"
	sa once
	check "the clash fails dnsmasq --test and the config stays" cmp -s "$T/before" "$R/etc/config/dhcp.show"
	check "dnsmasq is not reloaded" [ ! -s "$R/log/dnsmasq.init" ]
	check "the staged change is gone" [ ! -e "$R/tmp/site-agent/uci" ]
	check "the roles still applied" [ -f "$R/etc/site-agent.state" ]
	check "the refused lines are not recorded as applied" [ ! -e "$R/etc/site-agent.hosts" ]
	sa report
	check "the next report carries the error" grep -q '^error dhcp-test dnsmasq: duplicate dhcp-host IP address 192.168.8.40' "$SRV/report.last"
	sa report
	check "and only that report" [ -z "$(grep '^error' "$SRV/report.last")" ]
}

t_unknown_role() {
	new_root manage
	alive
	sa once
	cp "$R/etc/site-agent.state" "$T/state1"
	: >"$R/log/iptables"
	: >"$R/log/ipset"
	sed -e 's/^version 7$/version 8/' -e 's/^dev aa:bb:cc:dd:ee:01 media$/dev aa:bb:cc:dd:ee:01 superuser/' "$FIX/london.body" >"$SRV/state.body"
	sa once
	check "a body with an unknown role fails the poll" [ $? -ne 0 ]
	check "and keeps the last state" cmp -s "$T/state1" "$R/etc/site-agent.state"
	check "with no firewall change" [ -z "$(writes iptables)$(writes ipset)" ]
	check "and logs why" logged logger 'unknown role superuser'
	sed -e 's/^version 7$/version 9/' -e '/^role media /d' "$FIX/london.body" >"$SRV/state.body"
	sa once
	check "a dev role with no role line refuses the body" cmp -s "$T/state1" "$R/etc/site-agent.state"
	check "and logs why" logged logger 'role media has no role line'
}

t_observe_only() {
	new_root observe
	alive
	echo "set needed" >>"$SRV/state.body"
	sa once
	sa firewall
	sa report
	check "no uci writes" [ -z "$(writes uci)" ]
	check "no iptables calls" [ -z "$(writes iptables)" ]
	check "no ipset calls" [ -z "$(writes ipset)" ]
	check "no conntrack calls" [ -z "$(writes conntrack)" ]
	check "no dnsmasq reload" [ ! -s "$R/log/dnsmasq.init" ]
	check "the owned devices are kept for presence" grep -q '^own 0b7c6a52' "$R/etc/site-agent.state"
	check "the report still goes, with the router's reservations" grep -qxF 'host 48:89:e7:18:0e:66 192.168.8.20 dell-worker' "$SRV/report.last"
	check "and its leases" grep -qxF 'lease 46:ae:bb:74:a8:e6 192.168.8.199 Viktors-iPhone' "$SRV/report.last"
	check "a name with spaces reports with _" grep -qxF 'host aa:bb:cc:dd:ee:10 192.168.8.40 Office_Printer' "$SRV/report.last"
	check "and the pool" grep -qxF 'pool 192.168.8.100 192.168.8.249' "$SRV/report.last"
	check "set needed sent a report" [ "$(grep -c '^PUT /api/router/report?format=3 auth=Bearer tok-london' "$SRV/requests")" = 2 ]
}

t_sightings_present_only() {
	new_root manage
	sa report
	check "an associated MAC with a STALE neighbour entry is reported" grep -qxF 'lease 46:ae:bb:74:a8:e6 192.168.8.199 Viktors-iPhone' "$SRV/report.last"
	check "a REACHABLE neighbour with no lease is reported" grep -qxF 'lease 48:89:e7:18:0e:66 192.168.8.20 *' "$SRV/report.last"
	check "a DELAY neighbour is reported" grep -qxF 'lease c4:e9:84:10:52:c8 192.168.8.103 *' "$SRV/report.last"
	check "a lease whose MAC is neither associated nor reachable is not" [ -z "$(grep '^lease aa:bb:cc:dd:ee:01 ' "$SRV/report.last")" ]
	check "nor an unnamed one" [ -z "$(grep '^lease aa:bb:cc:dd:ee:60 ' "$SRV/report.last")" ]
	check "a STALE neighbour is not reported" [ -z "$(grep '^lease aa:bb:cc:dd:ee:04 ' "$SRV/report.last")" ]
}

t_log_would_block() {
	new_root manage
	alive
	sed -i 's/^mode enforce$/mode log/' "$SRV/state.body"
	sa once
	chain site_agent >"$T/rules"
	check "log mode adds each would-block connection to sa_wb" grep -qxF -- '-j SET --add-set sa_wb src,dst,dst' "$T/rules"
	check "and counts it" [ "$(tail -n 1 "$T/rules")" = '-m set --match-set sa_wb src,dst,dst -j RETURN' ]
	check "with no rate limit and no REJECT" [ -z "$(grep -e limit -e REJECT "$T/rules")" ]
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.160,tcp:8443,10.0.20.100 timeout 3000 packets 5 bytes 300
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.51,udp:53,10.0.20.201 timeout 3000 packets 2 bytes 120
	sa report
	check "counts reported per device, destination and port" grep -qxF 'block aa:bb:cc:dd:ee:60 10.0.20.100 tcp/8443 5' "$SRV/report.last"
	check "a second one" grep -qxF 'block aa:bb:cc:dd:ee:01 10.0.20.201 udp/53 2' "$SRV/report.last"
	check "the counting set is emptied by a swap" [ -z "$(members sa_wb)" ]
	check "swapped, not flushed" logged ipset 'swap sa_wb sa_wb_r'
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.160,tcp:8443,10.0.20.100 timeout 3000 packets 3 bytes 180
	sed -i "s|^SA_URL=.*|SA_URL=http://127.0.0.1:1/x|" "$R/etc/site-agent.conf"
	sa report
	check "a report the registry did not get fails" [ $? -ne 0 ]
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.160,tcp:8443,10.0.20.100 timeout 3000 packets 4 bytes 240
	sed -i "s|^SA_URL=.*|SA_URL=$URL|" "$R/etc/site-agent.conf"
	sa report
	check "counts from a failed report are kept and added up" grep -qxF 'block aa:bb:cc:dd:ee:60 10.0.20.100 tcp/8443 7' "$SRV/report.last"
}

t_cuts_connections() {
	new_root manage
	alive
	sa once
	: >"$R/log/conntrack"
	sed -e 's/^version 7$/version 8/' -e 's/^dev aa:bb:cc:dd:ee:01 media$/dev aa:bb:cc:dd:ee:01 storage/' -e '/^dev 46:ae:bb:74:a8:e6 /d' "$FIX/london.body" >"$SRV/state.body"
	sa once
	check "a changed role cuts the device's homelab connections" logged conntrack '^-D -s 192.168.8.51 -d 10.0.0.0/8$'
	check "on every homelab network" logged conntrack '^-D -s 192.168.8.51 -d 192.168.1.0/24$'
	check "a removed role does too" logged conntrack '^-D -s 192.168.8.199 -d 10.0.0.0/8$'
	check "an unchanged role does not" [ -z "$(grep 192.168.8.20 "$R/log/conntrack")" ]
	check "changed devices meet the role rules for an hour" [ "$(members sa_changed | sort | tr '\n' ' ')" = '46:ae:bb:74:a8:e6 aa:bb:cc:dd:ee:01 ' ]
	check "the laptop moved to storage" [ "$(members sa_storage)" = aa:bb:cc:dd:ee:01 ]
	check "and left media" [ -z "$(members sa_media)" ]
}

t_unreadable() {
	new_root manage
	touch "$R/fail/uci"
	sa once
	check "the poll says the set is unreadable" grep -q 'set=unreadable' "$SRV/requests"
	check "no reservation is touched" [ -z "$(writes uci)" ]
	sa report
	check "the report says hosts-unreadable" grep -qxF hosts-unreadable "$SRV/report.last"
	check "with no host lines" [ -z "$(grep '^host ' "$SRV/report.last")" ]
}

t_presence() {
	new_root manage
	sa once
	echo 'http://127.0.0.1:1/x' >"$T/down"
	sed -i "s|^SA_URL=.*|SA_URL=$(cat "$T/down")|" "$R/etc/site-agent.conf"
	: >"$SRV/requests"
	sa presence-once
	viktor=0b7c6a52-6d3e-4f2c-9a61-2b1d7c0e9f10
	anca=5e1f0c3a-1b2d-4e5f-8a9b-0c1d2e3f4a5b
	check "a phone on the Wi-Fi is home" [ "$(retained "devices/$viktor/state")" = home ]
	check "a device seen only as STALE or on a client link is away" [ "$(retained "devices/$anca/state")" = not_home ]
	cfg=$(retained "homeassistant/device_tracker/kd/$viktor/config")
	check "discovery config names the device and its topics" [ "$cfg" = '{"name":"viktor-iphone","unique_id":"kd_'$viktor'","state_topic":"devices/'$viktor'/state","json_attributes_topic":"devices/'$viktor'/attributes","payload_home":"home","payload_not_home":"not_home","source_type":"router"}' ]
	check "an unnamed device is called after its owner" retained "homeassistant/device_tracker/kd/$anca/config" | grep -q '"name":"Anca Barzina device"'
	check "attributes list the MACs and the owner" sh -c "cat '$R/mqtt/devices%$anca%attributes' | grep -qF '{\"macs\":[\"aa:bb:cc:dd:ee:03\",\"aa:bb:cc:dd:ee:04\"],\"owner\":\"Anca Barzina\",\"last_seen\":null}'"
	check "all retained" [ -z "$(grep -v -- ' -r ' "$R/log/mosquitto_pub")" ]
	check "the password stays off the command line" [ -z "$(grep -e '-P' -e secret-mqtt-pw "$R/log/mosquitto_pub")" ]
	check "the login comes from the options file" [ -z "$(grep -v "^XDG_CONFIG_HOME=$R/etc/site-agent.mqtt " "$R/log/mosquitto_pub")" ]
	check "presence never asked the registry (presence.local)" [ ! -s "$SRV/requests" ]
	: >"$R/log/mosquitto_pub"
	sa presence-once
	check "nothing changed: nothing published" [ ! -s "$R/log/mosquitto_pub" ]
	# A wired device answering ARP is home too.
	sed -i 's/^192.168.8.77 dev br-lan lladdr aa:bb:cc:dd:ee:04 STALE$/192.168.8.77 dev br-lan lladdr aa:bb:cc:dd:ee:04 REACHABLE/' "$R/fixtures/neigh"
	sa presence-once
	check "a wired device that answers is home" [ "$(retained "devices/$anca/state")" = home ]
	rm -f "$R/fixtures/assoclist.rax0"
	sa presence-once
	check "gone for less than the away interval: still home" [ "$(retained "devices/$viktor/state")" = home ]
	echo SA_AWAY_SECONDS=0 >>"$R/etc/site-agent.conf"
	sa presence-once
	check "gone past the away interval: not_home" [ "$(retained "devices/$viktor/state")" = not_home ]
	check "last_seen recorded" sh -c "grep -q '\"last_seen\":\"20[0-9-]*T[0-9:]*Z\"' '$R/mqtt/devices%$viktor%attributes'"
}

t_follows_merge() {
	new_root manage
	sa once
	sa presence-once
	viktor=0b7c6a52-6d3e-4f2c-9a61-2b1d7c0e9f10
	anca=5e1f0c3a-1b2d-4e5f-8a9b-0c1d2e3f4a5b
	check "both published" [ "$(tr '\n' ' ' <"$R/etc/site-agent.presence")" = "$viktor $anca " ]
	# Anca's two MACs merged into Viktor's device: one own line remains.
	sed -e 's/^version 7$/version 8/' -e '/^own 5e1f/d' -e "s/^own $viktor viktor-iphone Viktor 46:ae:bb:74:a8:e6$/own $viktor viktor-iphone Viktor 46:ae:bb:74:a8:e6,aa:bb:cc:dd:ee:03,aa:bb:cc:dd:ee:04/" "$FIX/london.body" >"$SRV/state.body"
	sa once
	touch "$R/fail/mqtt"
	sa presence-once
	check "a failed clear is retried later" grep -qx "$anca" "$R/etc/site-agent.presence"
	rm -f "$R/fail/mqtt"
	sa presence-once
	check "the merged-away tracker's config is cleared" [ ! -e "$R/mqtt/homeassistant%device_tracker%kd%$anca%config" ]
	check "and its state and attributes" [ ! -e "$R/mqtt/devices%$anca%state" ] && [ ! -e "$R/mqtt/devices%$anca%attributes" ]
	check "cleared with empty retained messages" logged mosquitto_pub "-r -t homeassistant/device_tracker/kd/$anca/config -n"
	check "the survivor carries all three MACs" grep -q 'aa:bb:cc:dd:ee:04' "$R/mqtt/devices%$viktor%attributes"
	check "only the survivor stays published" [ "$(cat "$R/etc/site-agent.presence")" = "$viktor" ]
}

t_run_loop() {
	new_root manage
	SA_ROOT=$R PATH="$STUBS:$PATH" SA_IP=$STUBS/ip SA_LOGGER=$STUBS/logger $SH "$AGENT" run 2>>"$R/log/stderr" &
	pid=$!
	i=0
	while [ "$i" -lt 50 ] && ! grep -q 'since=7' "$SRV/requests" 2>/dev/null; do
		sleep 0.2
		i=$((i + 1))
	done
	check "the running agent long-polls from its version" grep -q 'GET /api/router/state?format=3&since=7&set=[0-9a-f]*[^&]* auth=Bearer tok-london$' "$SRV/requests"
	check "and writes its pid" [ "$(cat "$R/var/run/site-agent.pid" 2>/dev/null)" = "$pid" ]
	check "a live agent has its one jump" [ "$(jumps)" = 1 ]
	check "it reported at start" grep -q '^PUT /api/router/report' "$SRV/requests"
	kill "$pid"
	wait "$pid"
	check "a stopped agent removes its jump" [ "$(jumps)" = 0 ]
	check "and its pid file" [ ! -e "$R/var/run/site-agent.pid" ]
}

t_http_errors() {
	new_root manage
	sa once
	cp "$R/etc/site-agent.state" "$T/state1"
	echo 401 >"$SRV/status"
	sed -i 's/^version 7$/version 8/' "$SRV/state.body"
	sa once
	check "a refused token fails the poll" [ $? -eq 2 ]
	check "and keeps the state" cmp -s "$T/state1" "$R/etc/site-agent.state"
	check "and logs the status" logged logger 'poll failed: HTTP 401'
}

# The contract's block grammar (router-api.md): the report is refused whole
# when one line breaks it.
block_ok() { awk '$1 == "block" && !($4 ~ /^[a-z][a-z0-9]*\/[0-9a-z-]+$/ && length($4) <= 49 && $5 ~ /^[0-9]+$/) { bad = 1 } END { exit bad }' "$1"; }
status_of() { sa status | tr ' ' '\n' | sed -n "s/^$1=//p"; }

t_manage_conf_observed_site() {
	new_root manage sofia
	alive
	echo "set needed" >>"$SRV/state.body"
	sa once
	check "the state is kept for presence" grep -q '^own 0b7c6a52' "$R/etc/site-agent.state"
	check "no chain" no_chain site_agent
	check "no jump" [ "$(jumps)" = 0 ]
	check "no sets" [ -z "$(sa_sets)" ]
	check "no uci writes" [ -z "$(writes uci)" ]
	check "no iptables or ipset writes" [ -z "$(writes iptables)$(writes ipset)" ]
	check "no conntrack calls" [ -z "$(writes conntrack)" ]
	check "status says observe (got $(sa status))" sa status | grep -q '^site=sofia mode=observe forced=0 jumps=0 version=4 lastsync=[0-9]*$'
	check "the report still goes" grep -qxF 'host 02:00:5e:10:00:7c,02:00:5e:10:00:7e 192.168.1.12 ND8006' "$SRV/report.last"
}

t_sofia_log() {
	new_root manage sofia
	alive
	sa once
	cp "$R/etc/config/dhcp.show" "$T/sofia.before"
	cp "$FIX/sofia.body" "$SRV/state.body"
	sa once
	check "exactly one jump, for connections a LAN device starts toward the homelab nets" [ "$(chain forwarding_lan_rule)" = '-s 192.168.1.0/24 -o br-lan -m set --match-set sa_egress dst -j site_agent' ]
	check "sa_egress holds the homelab nets" member_lines sa_egress | grep -qxF 192.168.0.0/24
	check "and 10.77.1.0/24 as nomatch" member_lines sa_egress | grep -qxF '10.77.1.0/24 nomatch'
	check "sa_egress is a hash:net set" python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))["sa_egress"]["type"] != "hash:net")' "$R/state/ipset.json"
	chain site_agent >"$T/rules"
	check "log mode counts" [ "$(tail -n 1 "$T/rules")" = '-m set --match-set sa_wb src,dst,dst -j RETURN' ]
	check "and blocks nothing" [ -z "$(grep REJECT "$T/rules")" ]
	check "status mode=log forced=0 jumps=1" sa status | grep -q '^site=sofia mode=log forced=0 jumps=1 version=5 '
	check "no rule-mismatch" [ -z "$(sa status | grep rule-mismatch)" ]
	# Reservations: the first apply, no applied-set file yet.
	check "a two-MAC section stays whole" uci_has "dhcp.sofia_h_192_168_1_12.mac='02:00:5E:10:00:7C 02:00:5E:10:00:7E'"
	check "and takes the registry's name" uci_has "dhcp.sofia_h_192_168_1_12.name='nd8006'"
	check "dnsmasq --test sees one dhcp-host for it" grep -qxF 'dhcp-host=02:00:5E:10:00:7C,02:00:5E:10:00:7E,192.168.1.12' "$R/tmp/site-agent/dnsmasq.test"
	check "a name of - keeps the section's name" uci_has "dhcp.sofia_h_wlan0.name='wlan0'"
	check "and adds none where there was none" [ -z "$(grep '^dhcp.sofia_h_192_168_1_95.name' "$R/etc/config/dhcp.show")" ]
	check "the broadcast option survives" uci_has "dhcp.sofia_h_192_168_1_95.broadcast='1'"
	check "an in-pool reservation stays" uci_has "dhcp.sofia_h_wlan0.ip='192.168.1.200'"
	check "a renamed section keeps its address" uci_has "dhcp.sofia_h_viktorbarzin_mac.name='mbp-london'"
	check "a router-only MAC inside a claimed section stays" uci_has "dhcp.sofia_h_sony_tv_hol.mac='02:00:5E:10:00:19 02:00:5E:10:00:D4'"
	check "a router-only section stays" uci_has "dhcp.sofia_h_network_device.ip='192.168.1.33'"
	check "the guest-net section is untouched" uci_has "dhcp.sofia_h_re305.name='RE305'"
	check "only names changed (plan: $(tr '\n' ' ' <"$R/tmp/site-agent/dhcp.plan"))" [ -z "$(grep -v '^set|[^|]*|name|' "$R/tmp/site-agent/dhcp.plan")" ]
	check "no section added or dropped" [ "$(grep -c '=host$' "$R/etc/config/dhcp.show")" = "$(grep -c '=host$' "$T/sofia.before")" ]
	check "the applied set is on flash" [ "$(cat "$R/etc/site-agent.hosts")" = "$(grep '^host ' "$FIX/sofia.body")" ]
	check "no connection cut in log mode" [ -z "$(writes conntrack)" ]
	# The registry drops one reservation.
	sed -e 's/^version 5$/version 6/' -e '/^host 02:00:5e:10:00:c8 /d' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "a MAC dropped from the applied set loses its section, whatever its name" [ -z "$(grep sofia_h_wlan0 "$R/etc/config/dhcp.show")" ]
	check "a router-only MAC is still untouched" uci_has "dhcp.sofia_h_network_device.mac='02:00:5E:10:00:33'"
	check "and the router-only MAC in a claimed section" uci_has "dhcp.sofia_h_sony_tv_hol.mac='02:00:5E:10:00:19 02:00:5E:10:00:D4'"
	# Back to observe on /admin/sites.
	cp "$R/etc/config/dhcp.show" "$T/sofia.managed"
	: >"$R/log/uci"
	sed 's/^version 4$/version 7/' "$FIX/sofia.observed.body" >"$SRV/state.body"
	sa once
	check "an observed body removes the jump" [ "$(jumps)" = 0 ]
	check "and the chain" no_chain site_agent
	check "and every sa_ set" [ -z "$(sa_sets)" ]
	check "and forgets the applied set" [ ! -e "$R/etc/site-agent.hosts" ]
	check "and leaves the reservations as they are" cmp -s "$T/sofia.managed" "$R/etc/config/dhcp.show"
	check "with no uci write" [ -z "$(writes uci)" ]
	check "status says observe" sa status | grep -q ' mode=observe forced=0 jumps=0 '
}

t_force_log() {
	new_root manage
	touch "$R/etc/site-agent.force-log"
	alive
	sa once
	chain site_agent >"$T/rules"
	check "force-log turns enforce into log: SET rules" grep -qxF -- '-j SET --add-set sa_wb src,dst,dst' "$T/rules"
	check "and no REJECT" [ -z "$(grep REJECT "$T/rules")" ]
	check "status forced=1 mode=log" sa status | grep -q '^site=london mode=log forced=1 jumps=1 '
	dead
	echo SA_HEARTBEAT_SECONDS=0 >>"$R/etc/site-agent.conf"
	SA_ROOT=$R PATH="$STUBS:$PATH" SA_IP=$STUBS/ip SA_LOGGER=$STUBS/logger $SH "$AGENT" run 2>>"$R/log/stderr" &
	pid=$!
	i=0
	while [ "$i" -lt 50 ] && ! grep -q '^-t site-agent heartbeat site=london mode=log forced=1 jumps=1 ' "$R/log/logger" 2>/dev/null; do
		sleep 0.2
		i=$((i + 1))
	done
	check "the heartbeat names the mode, the flag and the jumps" grep -q '^-t site-agent heartbeat site=london mode=log forced=1 jumps=1 version=7 lastsync=[0-9]*$' "$R/log/logger"
	rm "$R/etc/site-agent.force-log"
	i=0
	while [ "$i" -lt 50 ] && ! grep -q 'heartbeat site=london mode=enforce forced=0 jumps=1 ' "$R/log/logger"; do
		sleep 0.2
		i=$((i + 1))
	done
	check "with the file gone, a heartbeat tick brings enforce back" [ "$(chain site_agent | tail -n 1)" = '-j REJECT --reject-with icmp-admin-prohibited' ]
	check "and logs it" grep -q 'heartbeat site=london mode=enforce forced=0 jumps=1 ' "$R/log/logger"
	kill "$pid"
	wait "$pid"
	check "a stopped agent's status says rule-mismatch" sa status | grep -q ' mode=enforce forced=0 jumps=0 .* rule-mismatch$'
	new_root manage sofia
	sa once
	python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["forwarding_lan_rule"]=["-o br-lan -j site_agent"]; d["site_agent"]=[]; json.dump(d,open(sys.argv[1],"w"))' "$R/state/iptables.json"
	check "a jump at an observed site is a rule-mismatch" sa status | grep -q ' mode=observe forced=0 jumps=1 .* rule-mismatch$'
	sa firewall
	check "which the next rebuild removes" [ "$(jumps)" = 0 ]
}

t_log_no_cuts() {
	new_root manage
	alive
	sed -i 's/^mode enforce$/mode log/' "$SRV/state.body"
	sa once
	: >"$R/log/conntrack"
	sed -e 's/^version 7$/version 8/' -e 's/^mode enforce$/mode log/' -e 's/^dev aa:bb:cc:dd:ee:01 media$/dev aa:bb:cc:dd:ee:01 storage/' "$FIX/london.body" >"$SRV/state.body"
	sa once
	check "the role moved" [ "$(members sa_storage)" = aa:bb:cc:dd:ee:01 ]
	check "a role change in log mode cuts nothing" [ ! -s "$R/log/conntrack" ]
	check "and marks nothing as changed" [ -z "$(members sa_changed)" ]
}

t_block_lines() {
	new_root manage
	alive
	sed -i 's/^mode enforce$/mode log/' "$SRV/state.body"
	sa once
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.160,icmp:8/0,10.0.20.1 timeout 3000 packets 3 bytes 180
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.51,50:0,10.0.20.2 timeout 3000 packets 1 bytes 60
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.51,icmp:echo-request,10.0.20.3 timeout 3000 packets 2 bytes 60
	SA_ROOT=$R "$STUBS/ipset" add sa_wb 192.168.8.51,tcp:443,10.0.20.4 timeout 3000 packets 4 bytes 60
	sa report
	check "ICMP type/code becomes icmp/8-0" grep -qxF 'block aa:bb:cc:dd:ee:60 10.0.20.1 icmp/8-0 3' "$SRV/report.last"
	check "a numeric protocol becomes ip50/0" grep -qxF 'block aa:bb:cc:dd:ee:01 10.0.20.2 ip50/0 1' "$SRV/report.last"
	check "an ICMP type name stays" grep -qxF 'block aa:bb:cc:dd:ee:01 10.0.20.3 icmp/echo-request 2' "$SRV/report.last"
	check "tcp unchanged" grep -qxF 'block aa:bb:cc:dd:ee:01 10.0.20.4 tcp/443 4' "$SRV/report.last"
	check "every block line fits the contract" block_ok "$SRV/report.last"
}

t_multi_mac_hosts() {
	new_root manage sofia
	cp "$FIX/sofia.body" "$SRV/state.body"
	sa once
	cp "$R/etc/site-agent.state" "$T/state1"
	cp "$R/etc/config/dhcp.show" "$T/dhcp1"
	sed -e 's/^version 5$/version 6/' -e 's/^host 02:00:5e:10:00:19 /host 02:00:5e:10:00:7e /' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "a MAC on two host lines refuses the body" logged logger 'duplicate host'
	check "and keeps the state" cmp -s "$T/state1" "$R/etc/site-agent.state"
	check "and the reservations" cmp -s "$T/dhcp1" "$R/etc/config/dhcp.show"
	sed -e 's/^version 5$/version 8/' -e 's/^host 02:00:5e:10:00:7c,02:00:5e:10:00:7e /host 02:00:5e:10:00:7c,02:00:5e:10:00:7c /' "$FIX/sofia.body" >"$SRV/state.body"
	: >"$R/log/logger"
	sa once
	check "so does a MAC twice on one line" logged logger 'duplicate host'
	sed -e 's/^version 5$/version 9/' -e 's/^host 02:00:5e:10:00:7c,02:00:5e:10:00:7e /host 02:00:5e:10:00:7c,02:00:5e:10:00:7e,02:00:5e:10:00:7f /' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "a third MAC joins the section, which stays one" uci_has "dhcp.sofia_h_192_168_1_12.mac='02:00:5e:10:00:7c 02:00:5e:10:00:7e 02:00:5e:10:00:7f'"
	check "and renders as one dhcp-host" grep -qxF 'dhcp-host=02:00:5e:10:00:7c,02:00:5e:10:00:7e,02:00:5e:10:00:7f,192.168.1.12' "$R/tmp/site-agent/dnsmasq.test"
	# A line whose MACs are in no section: a dr_ section named after the first.
	sed -e 's/^version 5$/version 10/' -e 's/^host 02:00:5e:10:00:95 192.168.1.95 -$/host 02:00:5e:10:00:95 192.168.1.95 -\nhost 02:00:5e:10:00:a1,02:00:5e:10:00:a2 192.168.1.96 new-tv/' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "a new two-MAC line gets dr_<first mac hex>" uci_has "dhcp.dr_02005e1000a1.mac='02:00:5e:10:00:a1 02:00:5e:10:00:a2'"
	check "and the dropped third MAC leaves the section" uci_has "dhcp.sofia_h_192_168_1_12.mac='02:00:5e:10:00:7c 02:00:5e:10:00:7e'"
}

# A router-side edit reaches the registry before the registry's lines are
# applied: on `set needed` the agent reports first and applies the host lines
# of the body the registry answers after that report.
t_report_before_apply() {
	new_root manage sofia
	alive
	cp "$FIX/sofia.body" "$SRV/state.body"
	sa once
	# Someone moves sony-tv-hol from .19 to .40 in GL's UI.
	sed -i "s/^dhcp.sofia_h_sony_tv_hol.ip='192.168.1.19'$/dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'/" "$R/etc/config/dhcp.show"
	sed -e 's/^version 5$/version 6/' -e 's/^set ok$/set needed/' "$FIX/sofia.body" >"$SRV/state.body"
	: >"$SRV/requests"
	sa once
	check "the report carries the router's edit" grep -qxF 'host 02:00:5e:10:00:19,02:00:5e:10:00:d4 192.168.1.40 sony-tv-hol' "$SRV/report.last"
	check "the body's older line did not overwrite it" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'"
	check "the rules still follow the body" [ "$(jumps)" = 1 ]
	# The registry imported the move: the next body holds it.
	sed -e 's/^version 5$/version 7/' -e 's/^host 02:00:5e:10:00:19 192.168.1.19 /host 02:00:5e:10:00:19 192.168.1.40 /' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "the imported address stays" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'"
	check "and is the applied set" grep -qxF 'host 02:00:5e:10:00:19 192.168.1.40 sony-tv-hol' "$R/etc/site-agent.hosts"
	# The registry kept its own address (both sides changed): the next poll
	# is `unchanged`, and the held-back lines are applied then.
	sed -i "s/^dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'$/dhcp.sofia_h_sony_tv_hol.ip='192.168.1.41'/" "$R/etc/config/dhcp.show"
	sed -e 's/^version 5$/version 8/' -e 's/^set ok$/set needed/' -e 's/^host 02:00:5e:10:00:19 192.168.1.19 /host 02:00:5e:10:00:19 192.168.1.40 /' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "reported, not applied" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.41'"
	sed -i 's/^set needed$/set ok/' "$SRV/state.body"
	sa once
	check "unchanged: the registry's line wins" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'"
	# The registry holds a report back (mass delete): the same set at the same
	# version is asked for again, and then the registry's lines are applied.
	sed -i "s/^dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'$/dhcp.sofia_h_sony_tv_hol.ip='192.168.1.42'/" "$R/etc/config/dhcp.show"
	sed -e 's/^version 5$/version 9/' -e 's/^set ok$/set needed/' -e 's/^host 02:00:5e:10:00:19 192.168.1.19 /host 02:00:5e:10:00:19 192.168.1.40 /' "$FIX/sofia.body" >"$SRV/state.body"
	sa once
	check "first ask: reported only" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.42'"
	sa once
	check "same set asked again: the registry's lines are applied" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'"
	# A report that fails applies nothing.
	sed -i "s/^dhcp.sofia_h_sony_tv_hol.ip='192.168.1.40'$/dhcp.sofia_h_sony_tv_hol.ip='192.168.1.43'/" "$R/etc/config/dhcp.show"
	sed -e 's/^version 5$/version 10/' -e 's/^set ok$/set needed/' "$FIX/sofia.body" >"$SRV/state.body"
	mv "$T/www/cgi-bin/api" "$T/api.saved"
	{
		echo '#!/bin/sh'
		echo "saved=$T/api.saved"
		cat <<'EOF2'
case "$REQUEST_METHOD" in
PUT) printf 'Status: 503\r\n\r\n' ;;
*) exec "$saved" ;;
esac
EOF2
	} >"$T/www/cgi-bin/api"
	chmod +x "$T/www/cgi-bin/api"
	sa once
	mv "$T/api.saved" "$T/www/cgi-bin/api"
	check "a failed report leaves the router's edit in place" uci_has "dhcp.sofia_h_sony_tv_hol.ip='192.168.1.43'"
}

t_awk_no_name_paren() {
	# Busybox awk on the routers reads "name (" as a call to a function
	# called name, so `list = list (cnt++ ? " " : "") x` died there with
	# "Call to undefined function" while gawk and the devvm's busybox 1.36
	# accept it (Sofia, 2026-12-27). Outside comments and double-quoted
	# strings, only keywords may be followed by " (".
	found=$(sed -e 's/^[[:space:]]*#.*//' -e 's/"[^"]*"//g' "$AGENT" |
		grep -noE '[A-Za-z_][A-Za-z0-9_]* \(' |
		grep -vE ':(if|for|while|return|in|print|printf) \($')
	check "no name followed by \" (\" in the agent's awk: $found" [ -z "$found" ]
}

# An awk that crashes on the routers' busybox (as `name (` once did) when its
# program text holds $SA_AWK_FAIL; every other awk runs as it is. busybox sh
# runs its own awk whatever PATH says, so these runs use the system sh.
mkdir -p "$T/awkfail"
cat >"$T/awkfail/awk" <<'EOF'
#!/bin/sh
case "$*" in *"$SA_AWK_FAIL"*)
	echo "awk: cmd. line:64: Call to undefined function" >&2
	exit 2
	;;
esac
exec busybox awk "$@"
EOF
chmod +x "$T/awkfail/awk"
sa_awkfail() { # pattern verb...
	p=$1
	shift
	SA_AWK_FAIL=$p SA_ROOT=$R PATH="$T/awkfail:$STUBS:$PATH" SA_IP=$STUBS/ip SA_LOGGER=$STUBS/logger sh "$AGENT" "$@" 2>>"$R/log/stderr"
}

t_hosts_retry() {
	new_root manage
	sed -i 's/^host 46:ae:bb:74:a8:e6 192.168.8.199 /host 46:ae:bb:74:a8:e6 192.168.8.40 /' "$SRV/state.body"
	sa once
	check "a refused apply fails the poll" [ $? -ne 0 ]
	check "and records no version (got $(status_of version))" [ "$(status_of version)" = - ]
	check "and says so" logged logger 'reservations not applied at version 7'
	sa once
	check "the next poll asks for the whole state again" [ "$(grep -c 'since=0&' "$SRV/requests")" = 2 ]
	check "the error waits for the report once, not once per try" [ "$(grep -c '^error dhcp-test' "$R/tmp/site-agent/errors")" = 1 ]
	cp "$FIX/london.body" "$SRV/state.body"
	sa once
	check "with the clash gone the lines apply" uci_has "dhcp.dr_46aebb74a8e6.ip='192.168.8.199'"
	check "and the version is recorded" [ "$(status_of version)" = 7 ]
}

t_awk_crash() {
	new_root manage
	cp "$R/etc/config/dhcp.show" "$T/before"
	sa_awkfail 'new|dr_' once
	check "a crashed plan fails the poll" [ $? -ne 0 ]
	check "and changes no reservation" cmp -s "$T/before" "$R/etc/config/dhcp.show"
	check "and records no lines as applied" [ ! -e "$R/etc/site-agent.hosts" ]
	check "and no version" [ "$(status_of version)" = - ]
	sa_awkfail 'print "dhcp-host="' once
	check "a crashed dnsmasq check commits nothing" cmp -s "$T/before" "$R/etc/config/dhcp.show"
	check "and reloads nothing" [ ! -s "$R/log/dnsmasq.init" ]
	check "and records no lines as applied" [ ! -e "$R/etc/site-agent.hosts" ]
	check "a crashed host_lines is unreadable, not the empty set (got $(sa_awkfail 'print "host", macs' set-hash))" [ "$(sa_awkfail 'print "host", macs' set-hash)" = unreadable ]
	sa once
	check "the next good poll applies the lines" uci_has "dhcp.dr_46aebb74a8e6.ip='192.168.8.199'"
	check "and records them" cmp -s "$R/etc/site-agent.hosts" "$R/tmp/site-agent/hosts.new"
}

t_restart_resyncs() {
	new_root manage
	sa once
	# An older agent recorded version 7 and its lines without applying them.
	cp "$FIX/dhcp.show" "$R/etc/config/dhcp.show"
	SA_ROOT=$R PATH="$STUBS:$PATH" SA_IP=$STUBS/ip SA_LOGGER=$STUBS/logger $SH "$AGENT" run 2>>"$R/log/stderr" &
	pid=$!
	i=0
	while [ "$i" -lt 50 ] && ! grep -q 'since=7' "$SRV/requests" 2>/dev/null; do
		sleep 0.2
		i=$((i + 1))
	done
	kill "$pid"
	wait "$pid"
	check "a starting agent asks for the whole state" [ "$(grep -c 'since=0&' "$SRV/requests")" = 2 ]
	check "and applies the lines the older one did not" uci_has "dhcp.dr_46aebb74a8e6.ip='192.168.8.199'"
}

run_test "sync.every-site: set hash matches the shared canonical vector" t_set_hash
run_test "role.enforced-every-site: rules and sets rebuilt from the state file on every firewall reload" t_enforced
run_test "role.agent-down-fails-open: one jump while the agent lives, none when it is dead" t_fails_open
run_test "sync.every-site: reservations edit the section that holds the MAC" t_edit_by_mac
run_test "sync.never-breaks-dhcp: a clash is rolled back and reported" t_never_breaks_dhcp
run_test "role.fixed-list: an unknown role refuses the whole body" t_unknown_role
run_test "site.observe-only: an observed site gets no uci, iptables, ipset or conntrack writes" t_observe_only
run_test "device.sightings: a lease is a sighting only while its MAC is here" t_sightings_present_only
run_test "role.log-would-block: unsampled counts per device, destination and port" t_log_would_block
run_test "role.change-cuts-connections: changed MACs lose their homelab connections" t_cuts_connections
run_test "sync.no-mass-delete: an unreadable router sends no host lines" t_unreadable
run_test "presence.home-at-house: retained trackers home and not_home, from the router alone" t_presence
run_test "presence.follows-merge: a merged-away device's tracker is cleared" t_follows_merge
run_test "role.agent-down-fails-open: the run loop adds its jump and removes it on stop" t_run_loop
run_test "sync.survives-outage: a failed poll keeps the last state" t_http_errors

run_test "site.observe-only: conf manage with an observed body adds no rules and writes nothing" t_manage_conf_observed_site
run_test "migrate.router-reservations: Sofia in log mode, one jump, sections kept whole, deletes by the applied set" t_sofia_log
run_test "role.log-would-block: force-log keeps log whatever the server says; heartbeat and rule-mismatch" t_force_log
run_test "role.change-cuts-connections: cuts only in enforce, none in log mode" t_log_no_cuts
run_test "role.log-would-block: ICMP and numeric protocols give contract-valid block lines" t_block_lines
run_test "reservation.one-per-mac-per-site: host lines with several MACs, duplicates refused" t_multi_mac_hosts
run_test "sync.every-site: on set needed the router's edits are reported before the registry's lines apply" t_report_before_apply
run_test "sync.never-breaks-dhcp: the agent's awk parses on the routers' busybox (no name followed by \" (\")" t_awk_no_name_paren

run_test "sync.never-breaks-dhcp: a refused apply records no version and is asked for again" t_hosts_retry
run_test "sync.never-breaks-dhcp: a crashed awk applies and records nothing" t_awk_crash
run_test "sync.every-site: a starting agent asks for the whole state and applies it" t_restart_resyncs

echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
