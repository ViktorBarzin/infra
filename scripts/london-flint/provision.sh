#!/bin/sh
# Install and configure the London Flint's monitoring packages.
#
# A GL firmware upgrade keeps UCI settings but drops every package installed
# with opkg. The 4.9.1 -> 4.11.0 upgrade on 2026-10-02 removed the node
# exporter and london-drop-probe this way, so run this after every upgrade.
# It is idempotent: packages already present at the wanted version are left
# alone, so a second run changes nothing.
#
# It also locks SSH to the keys in authorized_keys and loads the WAN
# brute-force bans from wan-bruteforce.sh.
#
# Run from the devvm, which reaches the router over the WireGuard tunnel:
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

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ipk=$(python3 "$HERE/build-ipk.py" "$PROBE_VERSION" "$tmp")
# shellcheck disable=SC2086 # SSH_OPTS is a list of options
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/london-drop-probe.ipk' <"$ipk"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/60-mtk-debug-off' <"$HERE/mtk-debug-off.hotplug"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/thermal.lua' <"$HERE/thermal.lua"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/firewall.bruteforce' <"$HERE/wan-bruteforce.sh"
# The router gets the key list without its comment lines.
# shellcheck disable=SC2086
grep -v '^#' "$HERE/authorized_keys" | ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'cat > /tmp/authorized_keys'

# ssh joins its arguments into one remote command line, so the package list
# needs its own quotes to arrive as a single argument.
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "sh -s -- '$PROBE_VERSION' '$EXPORTER_PKGS'" <<'EOF'
set -eu
want_probe=$1
pkgs=$2

missing=""
for p in $pkgs; do
	opkg list-installed "$p" | grep -q "^$p " || missing="$missing $p"
done
if [ -n "$missing" ]; then
	echo "installing:$missing"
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
	echo "london-drop-probe: '${have:-none}' -> $want_probe"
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
	echo "installed $col"
else
	rm -f /tmp/thermal.lua
fi

# Listen on every interface: the WAN zone drops 9100 and the tunnel zone
# accepts it, which is how Prometheus in Sofia scrapes 10.3.2.6:9100.
uci set prometheus-node-exporter-lua.main.listen_interface='*'
uci set prometheus-node-exporter-lua.main.listen_port='9100'
uci commit prometheus-node-exporter-lua
/etc/init.d/prometheus-node-exporter-lua enable
/etc/init.d/prometheus-node-exporter-lua restart

# Silence the Wi-Fi driver's debug logging, now and on every interface add.
hook=/etc/hotplug.d/net/60-mtk-debug-off
if ! cmp -s /tmp/60-mtk-debug-off "$hook"; then
	mv /tmp/60-mtk-debug-off "$hook"
	echo "installed $hook"
else
	rm -f /tmp/60-mtk-debug-off
fi
chmod 755 "$hook"
grep -qxF "$hook" /etc/sysupgrade.conf || echo "$hook" >>/etc/sysupgrade.conf
for i in ra0 rax0; do iwpriv "$i" set Debug=0; done

# SSH: keys from authorized_keys only, no passwords (Viktor, 2026-11-22). SSH
# and the admin page stay open on the WAN, and over IPv6 that is the whole
# internet. The key list replaces the router's, and this script's own key is
# in it, so the next run still gets in.
if ! cmp -s /tmp/authorized_keys /etc/dropbear/authorized_keys; then
	cp /tmp/authorized_keys /etc/dropbear/authorized_keys
	echo "ssh: authorized_keys updated"
fi
chmod 600 /etc/dropbear/authorized_keys
rm -f /tmp/authorized_keys
if [ "$(uci -q get dropbear.@dropbear[0].PasswordAuth)" != off ] || [ "$(uci -q get dropbear.@dropbear[0].RootPasswordAuth)" != off ]; then
	uci set dropbear.@dropbear[0].PasswordAuth='off'
	uci set dropbear.@dropbear[0].RootPasswordAuth='off'
	uci commit dropbear
	# Open sessions, this one included, survive the restart.
	/etc/init.d/dropbear restart
	echo "ssh: password login off"
else
	echo "ssh: password login already off"
fi

# Ban WAN sources that open SSH or admin-page connections too fast. A firewall
# include, so every firewall reload puts the rules back; listed in
# sysupgrade.conf, so it outlives a firmware upgrade.
bf=/etc/firewall.bruteforce
if ! cmp -s /tmp/firewall.bruteforce "$bf"; then
	mv /tmp/firewall.bruteforce "$bf"
	echo "installed $bf"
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
	echo "firewall: include $bf"
fi
sh "$bf"
echo "firewall: WAN brute-force bans loaded"

# DNS: log every lookup (--log-queries=extra puts a serial and the client on
# each line; the lines leave over the TCP syslog to Loki and nothing goes to
# flash), and raise the concurrent-query limit from 150, which was being hit.
changed=0
[ "$(uci -q get dhcp.@dnsmasq[0].logqueries)" = 1 ] || { uci set dhcp.@dnsmasq[0].logqueries='1'; changed=1; }
[ "$(uci -q get dhcp.@dnsmasq[0].dnsforwardmax)" = 1000 ] || { uci set dhcp.@dnsmasq[0].dnsforwardmax='1000'; changed=1; }
if [ "$changed" = 1 ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq restart
	echo "dnsmasq: query log on, forward-max 1000"
else
	echo "dnsmasq settings present"
fi

# DNS upstream: AdGuard public DNS over TLS (since 2026-12-05), so the ISP
# cannot read the flat's lookups; AdGuard's default list still blocks ads.
# These are GL's own settings (GL -> Network -> DNS -> Manual DNS: Encrypted
# DNS, DNS over TLS, "Apply Manual DNS to Router Itself" on). GL runs dnsproxy
# on port 5453 and points dnsmasq at it alone. GL re-applies them on every
# boot (/etc/init.d/gl_dns) and every save of that page, and each time it
# replaces dnsmasq's server list, so nothing else may live in that list.
gl_dns=0
[ "$(uci -q get gl-dns-v2.@dns[0].mode)" = secure ] || { uci set gl-dns-v2.@dns[0].mode='secure'; gl_dns=1; }
for o in manual_type=secure provider=manual proto=dot proto_manual=dot manual_enable=1 manual_local_dns=1 override_vpn=1; do
	[ "$(uci -q get "gl-dns-v2.@dns[0].${o%%=*}")" = "${o#*=}" ] || { uci set "gl-dns-v2.@dns[0].$o"; gl_dns=1; }
done
if [ "$(uci -q get gl-dns-v2.@dns[0].secure_manual_list)" != tls://dns.adguard-dns.com ]; then
	uci -q delete gl-dns-v2.@dns[0].secure_manual_list || true
	uci add_list gl-dns-v2.@dns[0].secure_manual_list='tls://dns.adguard-dns.com'
	gl_dns=1
fi
if [ "$gl_dns" = 1 ]; then
	uci commit gl-dns-v2
	# The same call GL's boot script makes: read the settings, apply them.
	config=$(ubus call gl-session call '{"module":"dns","func":"get_config"}' | jsonfilter -e '@.result')
	ubus call gl-session call "{\"module\":\"dns\",\"func\":\"set_config\",\"params\":$config}" >/dev/null
	echo "dns: AdGuard over TLS applied"
else
	echo "dns: AdGuard over TLS present"
fi

# London traffic to Sofia keeps its own source address: no masquerade on the
# tunnel (Viktor, 2026-11-22, docs/plans/2026-11-22-london-network-roles-design.md).
# Sofia routes 192.168.8.0/24 back through the tunnel. The one NAT left is
# OPNsense's, for traffic to the Sofia home LAN (192.168.1.0/24), whose
# TP-Link drops asymmetric replies (playbooks/files/opnsense/aliases.yml,
# wg_site_lans). GL keeps the
# setting per WireGuard peer (the "IP Masquerading" option of the VPN client)
# and writes it into the firewall zone, so both are set.
fw_changed=0
for p in $(uci -X show wireguard | sed -n "s/^wireguard\.\(peer_[0-9]*\)\.masq='1'$/\1/p"); do
	[ "$(uci -q get "wireguard.$p.end_point" || true)" = "" ] && continue
	case "$(uci -q get "wireguard.$p.end_point")" in vpn.viktorbarzin.me:*) ;; *) continue ;; esac
	uci set "wireguard.$p.masq=0"
	uci commit wireguard
	echo "wireguard: $p masquerade off"
done
for k in masq masq6; do
	[ "$(uci -q get firewall.wgclient1.$k)" = 0 ] || { uci set "firewall.wgclient1.$k=0"; fw_changed=1; }
done
# The rule that exempted 192.168.8.0/24 -> 10.0.20.0/24 from the masquerade
# (ADR-0045) is no longer needed.
if grep -q 'london-lan-no-nat' /etc/firewall.user; then
	grep -v -e 'london-lan-no-nat' -e 'postrouting_rule -s 192.168.8.0/24 -d 10.0.20.0/24' /etc/firewall.user >/tmp/firewall.user.new
	cat /tmp/firewall.user.new >/etc/firewall.user
	rm -f /tmp/firewall.user.new
	iptables -t nat -D postrouting_rule -s 192.168.8.0/24 -d 10.0.20.0/24 -j ACCEPT 2>/dev/null || true
	echo "firewall.user: london-lan-no-nat removed"
fi
if [ "$fw_changed" = 1 ]; then
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "firewall: tunnel masquerade off"
fi
if iptables -t nat -S zone_wgclient1_postrouting | grep -q MASQUERADE; then
	echo "firewall: tunnel still masquerades" >&2
	exit 1
fi
echo "firewall: no masquerade on the tunnel"

# Device names and fixed addresses live in the wifi app's manager page
# (wifi.viktorbarzin.me/admin) since 2026-11-22. The role agent writes each
# named device as a host section lr_<mac hex> (london-roles.sh, apply_names),
# which phpipam-import publishes as <name>.viktorbarzin.lan. The sections this
# script kept before then are removed; the app holds their names now.
dhcp_changed=0
for sec in iphone_london dell_worker plug_livia plug_jinx plug_pikkachu plug_michelle plug_thor plug_tapo mbp_london anca_mba_london portal_london projector_london; do
	if uci -q get "dhcp.$sec" >/dev/null; then
		uci delete "dhcp.$sec"
		dhcp_changed=1
		echo "dhcp: $sec removed (named in the wifi app)"
	fi
done
# Reservations made in the GL.iNet UI before the app, for devices that are
# gone: the retired rpi-london (.103, now ha-london's fixed address) and two
# old private MACs (.184, .105). Removed 2026-11-22 (Viktor).
for sec in $(uci -X show dhcp | sed -n "s/^dhcp\.\([^.=]*\)=host$/\1/p"); do
	case "$(uci -q get "dhcp.$sec.mac" | tr 'A-F' 'a-f')" in
	b8:27:eb:e9:18:92 | 28:05:a5:08:0c:00 | ce:4d:cb:95:b2:20)
		echo "dhcp: removed stale reservation $sec ($(uci -q get "dhcp.$sec.mac") $(uci -q get "dhcp.$sec.ip"))"
		uci delete "dhcp.$sec"
		dhcp_changed=1
		;;
	esac
done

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
	echo "network: router's 10.0.0.0/8 traffic -> tunnel at priority 5990"
else
	echo "network: router-to-tunnel rule present"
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
	echo "dnsmasq: wrote $servers"
else
	rm -f /tmp/dnsmasq.servers.new
fi
grep -qxF "$servers" /etc/sysupgrade.conf || echo "$servers" >>/etc/sysupgrade.conf
[ "$(uci -q get dhcp.@dnsmasq[0].serversfile)" = "$servers" ] || { uci set dhcp.@dnsmasq[0].serversfile="$servers"; dhcp_changed=1; }
if [ "$dhcp_changed" = 1 ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq restart
else
	echo "dhcp: Technitium forwarding present"
fi
# Every other name goes through dnsproxy over TLS only: a plain upstream left
# in the server list would get a copy of every lookup ("All servers" is on).
[ "$(uci -q get dhcp.@dnsmasq[0].server)" = '127.0.0.1#5453' ] || { echo "dnsmasq: server list is '$(uci -q get dhcp.@dnsmasq[0].server)', want only 127.0.0.1#5453 (GL encrypted DNS)" >&2; exit 1; }
# Canary: a name only Technitium knows. The Tailscale toggle rewrites dnsmasq
# settings, so a run that finds this failing after changing nothing means
# something else undid the forwarding.
# It runs on the router, whose own lookups carry no GL mark, so it cannot see
# a routing fault that only hits client lookups (the 9950 rule above). Check
# one from a London client after changing routing.
i=0
until [ "$(dig +short +time=2 +tries=1 @127.0.0.1 openwrt-london.viktorbarzin.lan)" = 192.168.8.1 ]; do
	i=$((i + 1))
	[ "$i" -lt 10 ] || { echo "dnsmasq: openwrt-london.viktorbarzin.lan does not resolve via Technitium" >&2; exit 1; }
	sleep 1
done
echo "dnsmasq: viktorbarzin.lan resolves via Technitium"
# Canary: AdGuard answers through the TLS path and still blocks ads.
i=0
until [ "$(dig +short +time=3 +tries=1 @127.0.0.1 doubleclick.net)" = 0.0.0.0 ]; do
	i=$((i + 1))
	[ "$i" -lt 10 ] || { echo "dns: doubleclick.net is not blocked; is dnsproxy reaching dns.adguard-dns.com?" >&2; exit 1; }
	sleep 1
done
echo "dns: AdGuard over TLS answers and blocks ads"

# System log: an 8 MB ring in RAM (was 512 KB, which the DNS query log filled
# in 3 to 14 minutes). The drop probe backfills tunnel outages from this ring,
# so its size is how long an outage can be and still arrive in Loki whole.
# Never log_file: that would write to flash (Viktor, 2026-09-28).
if [ "$(uci -q get system.@system[0].log_size)" != 8192 ]; then
	uci set system.@system[0].log_size='8192'
	uci commit system
	/etc/init.d/log restart
	# dnsmasq keeps writing to the old logd's socket after a log restart and
	# the query log goes silent (seen 2026-10-03), so restart it too.
	/etc/init.d/dnsmasq restart
	echo "system log: 8 MB ring"
else
	echo "system log ring present"
fi
EOF

# One Wi-Fi network for the flat (docs/plans/2026-11-22-london-network-roles-design.md,
# 2026-11-22): the main 5 GHz SSID (rax0, on br-lan) carries the name and
# password that the guest SSID had, and the guest SSID is off. Devices that were
# on the guest "5G-Tower" see the same name and password and stay; devices on
# the old "5G-Tower Admin" join "5G-Tower" once. Roles, not SSIDs, now decide
# what a device reaches in Sofia. GL's UI applies Wi-Fi changes with
# "wifi reload <radio>"; if an SSID is set in uci but its raX interface is
# missing afterwards, only a reboot fixes it (memory #14586).
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'sh -s' <<'EOF'
set -eu
changed=0
if [ "$(uci -q get wireless.wifi5g.ssid)" != 5G-Tower ]; then
	guest_key=$(uci -q get wireless.guest5g.key || true)
	[ -n "$guest_key" ] || { echo "wifi: guest5g has no key to carry over" >&2; exit 1; }
	uci set wireless.wifi5g.ssid='5G-Tower'
	uci set wireless.wifi5g.key="$guest_key"
	changed=1
fi
for s in guest5g guest2g; do
	[ "$(uci -q get wireless.$s.disabled)" = 1 ] || { uci set "wireless.$s.disabled=1"; changed=1; }
done
if [ "$changed" = 1 ]; then
	uci commit wireless
	/sbin/wifi reload mt798612
	echo "wifi: one 5 GHz SSID, 5G-Tower on br-lan; guest SSID off"
else
	echo "wifi: one 5 GHz SSID present"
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
		echo "london-roles: installed $2"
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
	echo "firewall: include /etc/firewall.london-roles"
fi
/usr/bin/london-roles firewall
/etc/init.d/london-roles enable
if [ "$changed" = 1 ] || ! pgrep -f '/usr/bin/london-roles run' >/dev/null; then
	/etc/init.d/london-roles restart
	echo "london-roles: service (re)started, mode $mode"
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
		echo "london-bittorrent: installed $2"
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
	echo "netifyd: action london-bittorrent set"
fi
if [ "$(uci -q get firewall.london_bittorrent.path)" != /etc/firewall.london-bittorrent ]; then
	uci set firewall.london_bittorrent=include
	uci set firewall.london_bittorrent.type='script'
	uci set firewall.london_bittorrent.path='/etc/firewall.london-bittorrent'
	uci set firewall.london_bittorrent.reload='1'
	uci commit firewall
	echo "firewall: include /etc/firewall.london-bittorrent"
fi

# From 2026-11-23 20:54 to the next night, media players sent all their
# traffic through a NordVPN tunnel on the Flint (london-nordvpn); P2P via
# Sofia replaced it. Make sure none of it is left.
net=0
fw=0
for sec in network.nordvpn network.nordvpn_server network.nordvpn_media network.nordvpn_blackhole; do
	if uci -q get "$sec" >/dev/null; then uci delete "$sec"; net=1; fi
done
for sec in firewall.nordvpn firewall.nordvpn_lan firewall.london_nordvpn; do
	if uci -q get "$sec" >/dev/null; then uci delete "$sec"; fw=1; fi
done
if grep -q 'london-nordvpn' /etc/crontabs/root 2>/dev/null; then
	sed -i '/london-nordvpn/d' /etc/crontabs/root
	/etc/init.d/cron restart
	echo "cron: london-nordvpn watchdog removed"
fi
pid=/var/run/london-nordvpn-dns.pid
if [ -f "$pid" ]; then kill "$(cat "$pid")" 2>/dev/null || true; rm -f "$pid"; echo "london-nordvpn: DNS forwarder stopped"; fi
for ipt in iptables ip6tables; do
	for table in filter nat mangle; do
		$ipt -t "$table" -S 2>/dev/null | grep -E 'london_nordvpn|london_media_dns|lr_media src -j MARK --set-xmark 0x10000/0x10000|--to-ports 2154' | grep '^-A' |
			while read -r rule; do
				# shellcheck disable=SC2086 # the rule is a list of words
				$ipt -t "$table" -D ${rule#-A } 2>/dev/null || true
			done
	done
	for chain in london_nordvpn london_media_dns; do
		$ipt -F "$chain" 2>/dev/null && $ipt -X "$chain" 2>/dev/null || true
	done
done
for f in /usr/bin/london-nordvpn /etc/firewall.london-nordvpn /etc/london-nordvpn.token; do
	if [ -e "$f" ]; then rm -f "$f"; echo "london-nordvpn: removed $f"; fi
	sed -i "\\|^$f\$|d" /etc/sysupgrade.conf
done
if [ "$net" = 1 ]; then
	uci commit network
	ubus call network reload
	echo "network: nordvpn interface, rule and blackhole removed"
fi
if [ "$fw" = 1 ]; then
	uci commit firewall
	/etc/init.d/firewall reload
	echo "firewall: nordvpn zone, forwarding and include removed"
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
		echo "london-netify: installed $2"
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
	echo "netifyd: core plugin streaming flows to 127.0.0.1:1781"
else
	echo "netifyd: core plugin present"
fi

/etc/init.d/london-netify enable
running=$(pgrep -f '/usr/bin/london-netify run' | wc -l)
if [ "$changed" = 1 ] || [ "$running" -lt 3 ]; then
	/etc/init.d/london-netify restart
	echo "london-netify: service (re)started"
else
	echo "london-netify: service running"
fi
EOF

# Verify from this side of the tunnel, the same path Prometheus uses.
metrics=$(curl -s -m 10 http://10.3.2.6:9100/metrics | grep -c '^node_' || true)
# shellcheck disable=SC2086
probe=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'pgrep -f /usr/bin/london-drop-probe >/dev/null && echo running || echo stopped')
echo "node exporter: $metrics node_* series over the tunnel"
# shellcheck disable=SC2086
ring=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'ps w | sed -n "s|.*/sbin/logd -S \([0-9][0-9]*\).*|\1|p"')
# The router should offer publickey and nothing else.
# shellcheck disable=SC2086
auth=$(ssh -v -o BatchMode=yes -o PubkeyAuthentication=no $SSH_OPTS "$ROUTER" true 2>&1 | sed -n 's/.*Authentications that can continue: //p' | head -1 | tr -d '\r')
# shellcheck disable=SC2086
bans=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'ip6tables -C input_wan_rule -j wan_bruteforce && iptables -C input_wan_rule -j wan_bruteforce && echo loaded || echo missing')
echo "drop probe: $probe"
echo "log ring: ${ring} KB"
echo "ssh login methods: $auth"
echo "WAN brute-force bans: $bans"
# shellcheck disable=SC2086
roles=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'pgrep -f "/usr/bin/london-roles run" >/dev/null && iptables -C forwarding_lan_rule -o wgclient1 -j london_roles 2>/dev/null && echo running || echo missing')
echo "london-roles: $roles"
# The BitTorrent block hooked in, netifyd running, and no NordVPN tunnel left.
# shellcheck disable=SC2086
bt=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -C FORWARD -m connmark --mark 0x1000000/0x1000000 -j london_bittorrent 2>/dev/null && ip6tables -C FORWARD -m connmark --mark 0x1000000/0x1000000 -j london_bittorrent 2>/dev/null && pgrep netifyd >/dev/null && ! ip link show nordvpn >/dev/null 2>&1 && echo loaded || echo missing')
echo "BitTorrent WAN block: $bt"
# The core plugin's socket listening and one shipper per kind.
# shellcheck disable=SC2086
dpi=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'netstat -lnt | grep -q "127.0.0.1:1781 " && [ "$(pgrep -f "/usr/bin/london-netify run" | wc -l)" -ge 3 ] && echo running || echo missing')
echo "DPI shipper: $dpi"
[ "$metrics" -gt 0 ] && [ "$probe" = running ] && [ "$ring" = 8192 ] && [ "$auth" = publickey ] && [ "$bans" = loaded ] && [ "$roles" = running ] && [ "$bt" = loaded ] && [ "$dpi" = running ]
