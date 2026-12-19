#!/bin/sh
# Install and configure the London Flint's monitoring packages.
#
# A GL firmware upgrade keeps UCI settings but drops every package installed
# with opkg. The 4.9.1 -> 4.11.0 upgrade on 2026-10-02 removed the node
# exporter and london-drop-probe this way, so run this after every upgrade.
# An upgrade also drops /etc/rc.d boot links (4.11.3, 2026-12-05); this script
# lists ours in sysupgrade.conf so the next upgrade keeps them.
# It is idempotent: packages already present at the wanted version are left
# alone, so a second run changes nothing. CI runs it every hour and after
# every push that changes a file it installs (.woodpecker/router-provision.yml),
# so an upgrade is repaired within the hour. Each line that reports a repair
# starts with "changed:"; on an hourly run such a line means something on the
# router had moved, and CI raises RouterProvisionReverted.
#
# It also loads the WAN brute-force bans from wan-bruteforce.sh, the device
# roles, the BitTorrent block and the DPI shipper.
#
# Settings live in the web UI (GL's pages and LuCI on port 8443), not here:
# DNS, the query log, the log ring, SSH login, Wi-Fi
# (docs/architecture/london-site.md, "Intended settings"). This
# script only reports them, with a WARNING line when one differs. It sets
# what has no page in the UI, the Technitium servers file and the router's
# 10.0.0.0/8 rule, and one setting that does: the tunnel zone's masquerade,
# which a firmware upgrade turned back on without the UI showing it.
#
# CI logs in as root with its own key, router-provision@ci (private half in
# Vault secret/woodpecker/router_provision_ssh_key). SSH keys live in LuCI's
# SSH-Keys page, so that line is added there, not here.
#
# By hand, from the devvm, which reaches the router over the WireGuard tunnel:
#   scripts/london-flint/provision.sh
# If the tunnel is down, the router answers SSH on its LAN IPv6 address:
#   ROUTER=root@2a01:4b00:ab23:1200::1 SSH_OPTS="-o HostKeyAlias=10.3.2.6" scripts/london-flint/provision.sh
#
# What gets installed is described in docs/architecture/london-site.md
# (Monitoring). Bump PROBE_VERSION together with any drop-probe.sh change.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROUTER=${ROUTER:-root@10.3.2.6}
SSH_OPTS=${SSH_OPTS:-}
PROBE_VERSION=0.6.3
# The wifi collector is left out on purpose: the MediaTek iwinfo backend has
# no noise, quality or bitrate, so it exports nothing useful.
EXPORTER_PKGS="prometheus-node-exporter-lua prometheus-node-exporter-lua-wifi_stations prometheus-node-exporter-lua-netstat prometheus-node-exporter-lua-openwrt"

# One run at a time: CI's hourly run, a run after a push and one by hand would
# otherwise share the files in the router's /tmp. A lock older than 15
# minutes is left over from a run that died.
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'find /tmp/provision.lock -maxdepth 0 -mmin +15 -exec rmdir {} \; 2>/dev/null; mkdir /tmp/provision.lock 2>/dev/null' ||
	{ echo "skipped: another provision run holds /tmp/provision.lock on the router"; exit 0; }

tmp=$(mktemp -d)
# shellcheck disable=SC2086
trap 'rm -rf "$tmp"; ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" rmdir /tmp/provision.lock' EXIT

ipk=$(python3 "$HERE/build-ipk.py" "$PROBE_VERSION" "$tmp")
# shellcheck disable=SC2086 # SSH_OPTS is a list of options
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/london-drop-probe.ipk' <"$ipk"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/60-mtk-debug-off' <"$HERE/mtk-debug-off.hotplug"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/thermal.lua' <"$HERE/thermal.lua"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/firewall.bruteforce' <"$HERE/wan-bruteforce.sh"

# ssh joins its arguments into one remote command line, so the package list
# needs its own quotes to arrive as a single argument.
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "sh -s -- '$PROBE_VERSION' '$EXPORTER_PKGS'" <<'EOF'
set -eu
want_probe=$1
pkgs=$2

exporter_changed=0
missing=""
for p in $pkgs; do
	opkg list-installed "$p" | grep -q "^$p " || missing="$missing $p"
done
if [ -n "$missing" ]; then
	echo "changed: installing$missing"
	exporter_changed=1
	# Package lists land in /tmp (RAM); only the packages touch flash.
	opkg update >/dev/null
	# shellcheck disable=SC2086
	opkg install $missing
else
	echo "exporter packages present"
fi

have=$(opkg list-installed london-drop-probe | awk '{print $3}')
if [ "$have" = "$want_probe" ]; then
	echo "london-drop-probe $have present"
else
	echo "changed: london-drop-probe '${have:-none}' -> $want_probe"
	# postinst enables and starts the procd service.
	opkg install --force-reinstall /tmp/london-drop-probe.ipk
fi
rm -f /tmp/london-drop-probe.ipk

# CPU temperature for Prometheus: the feed has no thermal collector package,
# so a collector of our own (thermal.lua) goes next to the packaged ones. A
# firmware upgrade removes it with the exporter; this script puts both back.
col=/usr/lib/lua/prometheus-collectors/thermal.lua
if ! cmp -s /tmp/thermal.lua "$col"; then
	mv /tmp/thermal.lua "$col"
	exporter_changed=1
	echo "changed: installed $col"
else
	rm -f /tmp/thermal.lua
fi

# Listen on every interface: the WAN zone drops 9100 and the tunnel zone
# accepts it, which is how Prometheus in Sofia scrapes 10.3.2.6:9100.
if [ "$(uci -q get prometheus-node-exporter-lua.main.listen_interface)" != '*' ] ||
	[ "$(uci -q get prometheus-node-exporter-lua.main.listen_port)" != 9100 ]; then
	uci set prometheus-node-exporter-lua.main.listen_interface='*'
	uci set prometheus-node-exporter-lua.main.listen_port='9100'
	uci commit prometheus-node-exporter-lua
	exporter_changed=1
fi
/etc/init.d/prometheus-node-exporter-lua enabled || { /etc/init.d/prometheus-node-exporter-lua enable; exporter_changed=1; }
if [ "$exporter_changed" = 1 ] || ! /etc/init.d/prometheus-node-exporter-lua running; then
	/etc/init.d/prometheus-node-exporter-lua restart
	echo "changed: node exporter restarted"
fi

# Silence the Wi-Fi driver's debug logging, now and on every interface add.
hook=/etc/hotplug.d/net/60-mtk-debug-off
if ! cmp -s /tmp/60-mtk-debug-off "$hook"; then
	mv /tmp/60-mtk-debug-off "$hook"
	echo "changed: installed $hook"
else
	rm -f /tmp/60-mtk-debug-off
fi
chmod 755 "$hook"
grep -qxF "$hook" /etc/sysupgrade.conf || echo "$hook" >>/etc/sysupgrade.conf
for i in ra0 rax0; do iwpriv "$i" set Debug=0; done

# Ban WAN sources that open SSH or admin-page connections too fast. A firewall
# include, so every firewall reload puts the rules back; listed in
# sysupgrade.conf, so it outlives a firmware upgrade.
bf=/etc/firewall.bruteforce
if ! cmp -s /tmp/firewall.bruteforce "$bf"; then
	mv /tmp/firewall.bruteforce "$bf"
	echo "changed: installed $bf"
else
	rm -f /tmp/firewall.bruteforce
fi
chmod 755 "$bf"
grep -qxF "$bf" /etc/sysupgrade.conf || echo "$bf" >>/etc/sysupgrade.conf
if [ "$(uci -q get firewall.bruteforce.path)" != "$bf" ]; then
	uci set firewall.bruteforce=include
	uci set firewall.bruteforce.type='script'
	uci set firewall.bruteforce.path="$bf"
	uci set firewall.bruteforce.reload='1'
	uci commit firewall
	echo "changed: firewall include $bf"
fi
sh "$bf"
echo "firewall: WAN brute-force bans loaded"

dhcp_changed=0
# The router's own traffic to 10.0.0.0/8 goes through the tunnel (table 1001),
# ahead of GL's fwmark rules at 6000. dnsmasq copies each client query's mark
# onto its upstream query (GL's conntrack option), and LAN traffic is marked
# 0x8000, "use main". At priority 9950 this rule came after that, so lookups
# forwarded to Technitium for London clients left via the WAN and were never
# answered, while the router's own unmarked lookups worked (2026-10-13). With
# the tunnel down, table 1001 holds only a blackhole, so this fails closed.
if [ "$(uci -q get network.router_to_sofia_via_tunnel.priority)" != 5990 ] ||
	[ "$(uci -q get network.router_to_sofia_via_tunnel.lookup)" != 1001 ]; then
	uci set network.router_to_sofia_via_tunnel=rule
	uci set network.router_to_sofia_via_tunnel.in='loopback'
	uci set network.router_to_sofia_via_tunnel.dest='10.0.0.0/8'
	uci set network.router_to_sofia_via_tunnel.lookup='1001'
	uci set network.router_to_sofia_via_tunnel.priority='5990'
	uci commit network
	ubus call network reload
	echo "changed: network: router's 10.0.0.0/8 traffic -> tunnel at priority 5990"
else
	echo "network: router-to-tunnel rule present"
fi

# London traffic reaches Sofia under each device's own address: no masquerade
# into the tunnel zone. GL's 4.11.3 upgrade (2026-12-05) set the zone's masq
# and masq6 back to 1 while leaving the VPN client's "IP Masquerading" toggle
# (wireguard.peer_855.masq) at 0, so the UI read off while the zone NATed to
# 10.3.2.6 for 11 days. The zone is what counts, so it is set here.
if [ "$(uci -q get firewall.wgclient1.masq)" != 0 ] ||
	[ "$(uci -q get firewall.wgclient1.masq6)" != 0 ]; then
	uci set firewall.wgclient1.masq='0'
	uci set firewall.wgclient1.masq6='0'
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "changed: firewall tunnel masquerade turned off"
else
	echo "firewall: tunnel masquerade off"
fi

# Resolve every viktorbarzin.lan name (Sofia's and London's alike) and the
# Sofia reverse zones at Technitium over the tunnel, so London clients get the
# same answer Sofia does. dnsmasq keeps answering bare names and <name>.lan
# from its own leases, and those keep working when the tunnel is down.
# dnsmasq's TCP fallback is dropped by GL's tcp_dns_leak_drop rule, so an
# answer over 1232 bytes fails; plain A lookups are far below that.
# The entries live in a servers file, not dnsmasq's server list, because GL
# replaces that list on every boot and every save of its DNS page.
servers=/etc/dnsmasq.servers
printf 'server=%s\n' /viktorbarzin.lan/10.0.20.201 /1.168.192.in-addr.arpa/10.0.20.201 /10.in-addr.arpa/10.0.20.201 >/tmp/dnsmasq.servers.new
if ! cmp -s /tmp/dnsmasq.servers.new "$servers"; then
	mv /tmp/dnsmasq.servers.new "$servers"
	dhcp_changed=1
	echo "changed: dnsmasq wrote $servers"
else
	rm -f /tmp/dnsmasq.servers.new
fi
grep -qxF "$servers" /etc/sysupgrade.conf || echo "$servers" >>/etc/sysupgrade.conf
[ "$(uci -q get dhcp.@dnsmasq[0].serversfile)" = "$servers" ] || { uci set dhcp.@dnsmasq[0].serversfile="$servers"; dhcp_changed=1; }
if [ "$dhcp_changed" = 1 ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq restart
	echo "changed: dnsmasq restarted"
else
	echo "dhcp: Technitium forwarding present"
fi
# The checks below cover settings made in the web UI (docs/architecture/london-site.md,
# "Intended settings"). They warn and do not stop the run.
# Every other name should go through GL's encrypted DNS: a plain upstream left
# in the server list would get a copy of every lookup ("All servers" is on).
[ "$(uci -q get dhcp.@dnsmasq[0].server)" = '127.0.0.1#5453' ] || echo "WARNING dns: server list is '$(uci -q get dhcp.@dnsmasq[0].server)'; GL's encrypted DNS sets only 127.0.0.1#5453"
# Canary: a name only Technitium knows. The Tailscale toggle rewrites dnsmasq
# settings, so a run that finds this failing after changing nothing means
# something else undid the forwarding.
# It runs on the router, whose own lookups carry no GL mark, so it cannot see
# a routing fault that only hits client lookups (the 9950 rule above). Check
# one from a London client after changing routing.
answers() {
	i=0
	until [ "$(dig +short +time=2 +tries=1 @127.0.0.1 "$1" | tail -1)" = "$2" ]; do
		i=$((i + 1))
		[ "$i" -lt 10 ] || return 1
		sleep 1
	done
}
if answers openwrt-london.viktorbarzin.lan 192.168.8.1; then
	echo "dnsmasq: viktorbarzin.lan resolves via Technitium"
else
	echo "WARNING dnsmasq: openwrt-london.viktorbarzin.lan does not resolve via Technitium"
fi
# Canary: AdGuard answers through GL's encrypted DNS and still blocks ads.
if answers doubleclick.net 0.0.0.0; then
	echo "dns: AdGuard answers and blocks ads"
else
	echo "WARNING dns: doubleclick.net is not blocked; check GL's encrypted DNS (AdGuard over TLS)"
fi

EOF

# London device roles (docs/plans/2026-11-22-london-network-roles-design.md):
# the agent, its procd service, the DHCP hook that sends leases, and the
# firewall include that rebuilds the london_roles chain. The bearer token for
# the wifi app comes from Vault and lives only on the router. ROLES_MODE is
# "log" (log what enforce would block) or "enforce".
ROLES_MODE=enforce
for f in london-roles.sh:london-roles london-roles.init:london-roles.init london-roles.hotplug:london-roles.hotplug london-roles.firewall:london-roles.firewall; do
	# shellcheck disable=SC2086
	ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "cat > /tmp/${f#*:}.new" <"$HERE/${f%%:*}"
done
# shellcheck disable=SC2086
vault kv get -field=router_token secret/wifi | ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'umask 077; cat > /tmp/london-roles.token.new'
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "sh -s -- '$ROLES_MODE'" <<'EOF'
set -eu
mode=$1
changed=0
place() { # new-file target mode
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		changed=1
		echo "changed: london-roles installed $2"
	else
		rm -f "$1"
	fi
	chmod "$3" "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}
mkdir -p /etc/hotplug.d/dhcp
place /tmp/london-roles.new /usr/bin/london-roles 755
place /tmp/london-roles.init.new /etc/init.d/london-roles 755
place /tmp/london-roles.hotplug.new /etc/hotplug.d/dhcp/90-london-roles 644
place /tmp/london-roles.firewall.new /etc/firewall.london-roles 755
place /tmp/london-roles.token.new /etc/london-roles.token 600
printf 'LR_URL=https://wifi.viktorbarzin.me\nLR_MODE=%s\n' "$mode" >/tmp/london-roles.conf.new
place /tmp/london-roles.conf.new /etc/london-roles.conf 644
grep -qxF /etc/london-roles.list /etc/sysupgrade.conf || echo /etc/london-roles.list >>/etc/sysupgrade.conf
if [ "$(uci -q get firewall.london_roles.path)" != /etc/firewall.london-roles ]; then
	uci set firewall.london_roles=include
	uci set firewall.london_roles.type='script'
	uci set firewall.london_roles.path='/etc/firewall.london-roles'
	uci set firewall.london_roles.reload='1'
	uci commit firewall
	echo "changed: firewall include /etc/firewall.london-roles"
fi
/usr/bin/london-roles firewall
/etc/init.d/london-roles enabled || { /etc/init.d/london-roles enable; echo "changed: london-roles enabled at boot"; }
# sysupgrade keeps the init script but not its boot link, so a firmware upgrade
# left the agent off (infra#253); keep the link too.
grep -qxF /etc/rc.d/S99london-roles /etc/sysupgrade.conf || echo /etc/rc.d/S99london-roles >>/etc/sysupgrade.conf
if [ "$changed" = 1 ] || ! pgrep -f '/usr/bin/london-roles run' >/dev/null; then
	/etc/init.d/london-roles restart
	echo "changed: london-roles service (re)started, mode $mode"
else
	echo "london-roles: service running, mode $mode"
fi
EOF

# BitTorrent (docs/architecture/london-site.md, "BitTorrent"). The flat's ISP
# objects to it, and no London device should torrent: Stremio plays torrent
# rows from the Sofia streaming server ("P2P via Sofia", stacks/servarr/aiostreams).
# As a net, GL's DPI agent marks flows it recognises as BitTorrent and the
# london_bittorrent chain rejects them on the WAN.
for f in london-bittorrent.sh:london-bittorrent london-bittorrent.firewall:london-bittorrent.firewall; do
	# shellcheck disable=SC2086
	ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "cat > /tmp/${f#*:}.new" <"$HERE/${f%%:*}"
done
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'sh -s' <<'EOF'
set -eu
place() { # new-file target mode
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		echo "changed: london-bittorrent installed $2"
	else
		rm -f "$1"
	fi
	chmod "$3" "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}
place /tmp/london-bittorrent.new /usr/bin/london-bittorrent 755
place /tmp/london-bittorrent.firewall.new /etc/firewall.london-bittorrent 755

# BitTorrent safety net for the other London devices: GL's DPI agent
# (netifyd, flow-actions plugin) marks flows it recognises as BitTorrent
# (protocol bittorrent, apps netify.bittorrent and netify.utorrent) with connmark
# 0x1000000, and london-bittorrent's chain rejects them on the WAN. A GL firmware upgrade or a GL UI change to DPI can rewrite the JSON:
# provision.sh puts the action back.
crit=/etc/netifyd/nfa-block.d/20-london-bittorrent.conf
printf "protocol == 'bittorrent';\napplication == 'netify.bittorrent';\napplication == 'netify.utorrent';\n" >/tmp/london-bittorrent.conf
dpi=0
if ! cmp -s /tmp/london-bittorrent.conf "$crit"; then mv /tmp/london-bittorrent.conf "$crit"; dpi=1; else rm -f /tmp/london-bittorrent.conf; fi
if lua - <<'LUA'
local c = require("cjson")
local path = "/etc/netifyd/netify-proc-flow-actions.json"
local f = assert(io.open(path))
local d = c.decode(f:read("*a"))
f:close()
local t = d.targets.ctmark_london_bittorrent or {}
local a = d.actions["london-bittorrent"] or {}
local same = t.target_type == "ctmark" and t.target_enabled == true and t.mark == "0x01000000"
	and t.mask == "0x01000000" and t.shift == 0 and a.enabled == true and a.interface == "*"
	and a.criteria == "${path_state_persistent}/nfa-block.d/20-london-bittorrent.conf"
	and type(a.targets) == "table" and a.targets[1] == "ctmark_london_bittorrent" and #a.targets == 1
if same then os.exit(1) end
d.targets.ctmark_london_bittorrent = { target_type = "ctmark", target_enabled = true,
	mark = "0x01000000", mask = "0x01000000", shift = 0 }
d.actions["london-bittorrent"] = { enabled = true, targets = { "ctmark_london_bittorrent" },
	criteria = "${path_state_persistent}/nfa-block.d/20-london-bittorrent.conf", interface = "*" }
f = assert(io.open(path, "w"))
f:write(c.encode(d))
f:close()
LUA
then
	dpi=1
fi
if [ "$dpi" = 1 ]; then
	/etc/init.d/netifyd restart
	echo "changed: netifyd action london-bittorrent set"
fi
if [ "$(uci -q get firewall.london_bittorrent.path)" != /etc/firewall.london-bittorrent ]; then
	uci set firewall.london_bittorrent=include
	uci set firewall.london_bittorrent.type='script'
	uci set firewall.london_bittorrent.path='/etc/firewall.london-bittorrent'
	uci set firewall.london_bittorrent.reload='1'
	uci commit firewall
	echo "changed: firewall include /etc/firewall.london-bittorrent"
fi

/usr/bin/london-bittorrent apply
EOF

# DPI into netsec (docs/architecture/london-site.md, "DPI"; Viktor, 2026-12-04).
# netifyd's core plugin (GPL, no GL licence needed) streams one record per
# connection to a second sink-socket channel, 127.0.0.1:1781, next to GL's
# aggregator on 1780. Its only sink is that socket: the plugin's stock config
# also sends to sink.netify.ai, and this one does not. london-netify posts the
# flows, GL's per-app byte counts and dnsmasq's lookups to the netsec Vector.
for f in london-netify.sh:london-netify london-netify.init:london-netify.init; do
	# shellcheck disable=SC2086
	ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "cat > /tmp/${f#*:}.new" <"$HERE/${f%%:*}"
done
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'sh -s' <<'EOF'
set -eu
changed=0
place() { # new-file target mode
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		changed=1
		echo "changed: london-netify installed $2"
	else
		rm -f "$1"
	fi
	chmod "$3" "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}
place /tmp/london-netify.new /usr/bin/london-netify 755
place /tmp/london-netify.init.new /etc/init.d/london-netify 755

nd=/etc/netifyd
dpi=0
sock=$nd/netify-sink-socket.json
jq -e '.channels.flows == {"enable": true, "bind_address": "tcp://127.0.0.1:1781"}' "$sock" >/dev/null || {
	jq '.channels.flows = {"enable": true, "bind_address": "tcp://127.0.0.1:1781"}' "$sock" >/tmp/sink-socket.json
	mv /tmp/sink-socket.json "$sock"
	dpi=1
}
cat >/tmp/proc-core.json <<'JSON'
{
    "format": "json",
    "compressor": "none",
    "sinks": {
        "sink-socket": {
            "flows": { "enable": true, "types": [ "stream-flows" ] }
        }
    }
}
JSON
if ! cmp -s /tmp/proc-core.json $nd/netify-proc-core.json; then mv /tmp/proc-core.json $nd/netify-proc-core.json; dpi=1; else rm -f /tmp/proc-core.json; fi
loader=$nd/plugins.d/10-netify-proc-core.conf
if grep -q '^enable = no' "$loader"; then sed -i 's/^enable = no/enable = yes/' "$loader"; dpi=1; fi
for f in "$sock" $nd/netify-proc-core.json "$loader"; do
	grep -qxF "$f" /etc/sysupgrade.conf || echo "$f" >>/etc/sysupgrade.conf
done
if [ "$dpi" = 1 ]; then
	/etc/init.d/netifyd restart
	echo "changed: netifyd core plugin streaming flows to 127.0.0.1:1781"
else
	echo "netifyd: core plugin present"
fi

/etc/init.d/london-netify enabled || { /etc/init.d/london-netify enable; echo "changed: london-netify enabled at boot"; }
grep -qxF /etc/rc.d/S99london-netify /etc/sysupgrade.conf || echo /etc/rc.d/S99london-netify >>/etc/sysupgrade.conf
running=$(pgrep -f '/usr/bin/london-netify run' | wc -l)
if [ "$changed" = 1 ] || [ "$running" -lt 3 ]; then
	/etc/init.d/london-netify restart
	echo "changed: london-netify service (re)started"
else
	echo "london-netify: service running"
fi
EOF

# Verify from this side of the tunnel, the same path Prometheus uses.
metrics=$(curl -s -m 10 http://10.3.2.6:9100/metrics | grep -c '^node_' || true)
# shellcheck disable=SC2086
probe=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'pgrep -f "[/]usr/bin/london-drop-probe" >/dev/null && echo running || echo stopped')
echo "node exporter: $metrics node_* series over the tunnel"
# shellcheck disable=SC2086
ring=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'ps w | sed -n "s|.*/sbin/logd -S \([0-9][0-9]*\).*|\1|p"')
# The router should offer publickey and nothing else.
# shellcheck disable=SC2086
auth=$(ssh -v -o BatchMode=yes -o PubkeyAuthentication=no $SSH_OPTS "$ROUTER" true 2>&1 | sed -n 's/.*Authentications that can continue: //p' | head -1 | tr -d '\r')
# shellcheck disable=SC2086
bans=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'ip6tables -C input_wan_rule -j wan_bruteforce && iptables -C input_wan_rule -j wan_bruteforce && echo loaded || echo missing')
echo "drop probe: $probe"
echo "WAN brute-force bans: $bans"
# shellcheck disable=SC2086
roles=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'pgrep -f "[/]usr/bin/london-roles run" >/dev/null && iptables -C forwarding_lan_rule -o wgclient1 -j london_roles 2>/dev/null && echo running || echo missing')
echo "london-roles: $roles"
# The BitTorrent block hooked in, netifyd running, and no NordVPN tunnel left.
# shellcheck disable=SC2086
bt=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -C FORWARD -m connmark --mark 0x1000000/0x1000000 -j london_bittorrent 2>/dev/null && ip6tables -C FORWARD -m connmark --mark 0x1000000/0x1000000 -j london_bittorrent 2>/dev/null && pgrep netifyd >/dev/null && ! ip link show nordvpn >/dev/null 2>&1 && echo loaded || echo missing')
echo "BitTorrent WAN block: $bt"
# The core plugin's socket listening and one shipper per kind.
# shellcheck disable=SC2086
dpi=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'netstat -lnt | grep -q "127.0.0.1:1781 " && [ "$(pgrep -f "[/]usr/bin/london-netify run" | wc -l)" -ge 3 ] && echo running || echo missing')
echo "DPI shipper: $dpi"
# The live NAT table, in case something re-adds the masquerade after the setter.
# shellcheck disable=SC2086
masq=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -t nat -S zone_wgclient1_postrouting | grep -q MASQUERADE && echo on || echo off')
if [ "$masq" = off ]; then echo "tunnel masquerade: off"; else echo "WARNING tunnel masquerade: on in the NAT table although uci says off"; fi
# Settings made in the web UI: report them, never fail on them.
ui_check() { if [ "$2" = "$3" ]; then echo "ui: $1 $2"; else echo "WARNING ui: $1 is '$2', want '$3'"; fi; }
ui_check "system log ring (KB)" "$ring" 8192
ui_check "ssh login methods" "$auth" publickey
# shellcheck disable=SC2086
cam=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -S zone_lan_forward | grep -qi "mac-source 28:ad:40:0a:b9:e1 .*REJECT" && echo blocked || echo open')
ui_check "kitchen camera internet" "$cam" blocked
[ "$metrics" -gt 0 ] && [ "$probe" = running ] && [ "$bans" = loaded ] && [ "$roles" = running ] && [ "$bt" = loaded ] && [ "$dpi" = running ]
