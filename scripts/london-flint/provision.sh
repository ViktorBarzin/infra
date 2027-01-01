#!/bin/sh
# Install and configure the London Flint's monitoring packages.
#
# A GL firmware upgrade keeps UCI settings but drops every package installed
# with opkg. The 4.9.1 -> 4.11.0 upgrade on 2026-10-02 removed the node
# exporter and london-drop-probe this way, so run this after every upgrade.
# An upgrade also drops /etc/rc.d boot links (4.11.3, 2026-12-05); this script
# lists ours in sysupgrade.conf so the next upgrade keeps them.
# It is idempotent: packages already present at the wanted version are left
# alone, so a second run changes nothing. Each line that reports a repair
# starts with "changed:". Nothing runs it on a schedule (Router apply,
# GLOSSARY.md): an admin runs it after landing a change to a file it installs
# and after a firmware upgrade, with `homelab router apply london`, which runs
# this file from a fresh clone of infra master with the caller's Vault token
# and SSH key.
#
# It also loads the WAN brute-force bans from wan-bruteforce.sh, site-agent
# (device roles, reservations, presence) with its Mosquitto, the BitTorrent
# block and the DPI shipper.
#
# Settings live in the web UI (GL's pages and LuCI on port 8443), not here:
# DNS, the query log, the log ring, SSH login, Wi-Fi
# (docs/architecture/london-site.md, "Intended settings"). This
# script only reports them, with a WARNING line when one differs. It sets
# what has no page in the UI, the Technitium servers file and the router's
# 10.0.0.0/8 rule, and one setting that does: the tunnel zone's masquerade,
# which a firmware upgrade turned back on without the UI showing it.
#
# SSH keys live in LuCI's SSH-Keys page, not here.
#
# The devvm reaches the router over the WireGuard tunnel. If the tunnel is
# down, the router answers SSH on its LAN IPv6 address; the verb always uses
# 10.3.2.6, so run this file by hand from an up-to-date master:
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

# One run at a time: two runs would otherwise share the files in the router's
# /tmp. A lock older than 15 minutes is left over from a run that died. mkdir
# exits 1 on a held lock; ssh exits 255 when it cannot reach the router (the
# tunnel is down), which is a failure, not a skip.
rc=0
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'find /tmp/provision.lock -maxdepth 0 -mmin +15 -exec rmdir {} \; 2>/dev/null; mkdir /tmp/provision.lock 2>/dev/null' || rc=$?
case $rc in
0) ;;
1) echo "skipped: another provision run holds /tmp/provision.lock on the router"; exit 0 ;;
*) echo "ERROR: cannot reach $ROUTER over SSH (exit $rc)" >&2; exit "$rc" ;;
esac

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
# The router's own traffic to ha-sofia (192.168.1.8), which is the Mosquitto
# bridge that brings in frigate/reviews, goes through the tunnel too, so it
# leaves as 10.3.2.6. Without it, main sends it to the WAN, and mosquitto
# 2.0.15 ignores bridge_bind_address (its connections still left from the WAN
# address, 2027-01-01).
if [ "$(uci -q get network.router_to_ha_sofia_via_tunnel.priority)" != 5991 ] ||
	[ "$(uci -q get network.router_to_ha_sofia_via_tunnel.dest)" != 192.168.1.8/32 ]; then
	uci set network.router_to_ha_sofia_via_tunnel=rule
	uci set network.router_to_ha_sofia_via_tunnel.in='loopback'
	uci set network.router_to_ha_sofia_via_tunnel.dest='192.168.1.8/32'
	uci set network.router_to_ha_sofia_via_tunnel.lookup='1001'
	uci set network.router_to_ha_sofia_via_tunnel.priority='5991'
	uci commit network
	ubus call network reload
	echo "changed: network: router's traffic to ha-sofia -> tunnel at priority 5991"
else
	echo "network: router-to-ha-sofia rule present"
fi

# Guest Wi-Fi (the wall panel lives there) reaches Home Assistant's HTTPS on
# the Pi and nothing else on the LAN, so split DNS works for it too and the
# panel keeps working when the tunnel to Sofia is down.
gr_want="firewall.ha_london_guest=rule
firewall.ha_london_guest.name='Guest-to-ha-london-https'
firewall.ha_london_guest.src='guest'
firewall.ha_london_guest.dest='lan'
firewall.ha_london_guest.family='ipv4'
firewall.ha_london_guest.proto='tcp'
firewall.ha_london_guest.dest_ip='192.168.8.103'
firewall.ha_london_guest.dest_port='443'
firewall.ha_london_guest.target='ACCEPT'"
if [ "$(uci -q show firewall.ha_london_guest)" != "$gr_want" ]; then
	uci -q delete firewall.ha_london_guest || true
	uci set firewall.ha_london_guest=rule
	uci set firewall.ha_london_guest.name='Guest-to-ha-london-https'
	uci set firewall.ha_london_guest.src='guest'
	uci set firewall.ha_london_guest.dest='lan'
	uci set firewall.ha_london_guest.family='ipv4'
	uci set firewall.ha_london_guest.proto='tcp'
	uci set firewall.ha_london_guest.dest_ip='192.168.8.103'
	uci set firewall.ha_london_guest.dest_port='443'
	uci set firewall.ha_london_guest.target='ACCEPT'
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "changed: firewall guest Wi-Fi may reach ha-london on 443"
else
	echo "firewall: guest Wi-Fi reaches ha-london on 443"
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

# IPv6 to dell-worker (docs/architecture/london-site.md, "IPv6 for
# dell-worker"). Calico's IPv6 address of the Precision, 2001:470:5a7f:8::20,
# is in London's /64 of Sofia's HE /48 and crosses the tunnel. The tunnel
# MTU is 1350, as on OPNsense: it carries a 1280-byte IPv6 pod packet in
# Calico's IPv6 VXLAN, and below 1280 Linux has no IPv6 on wgclient1 at all.
# These two are GL's VPN client fields; set here so a UI edit is put back.
# GL's IPv6 switch for the client (ipv6_enable) stays off: it would send the
# whole LAN's IPv6 into the tunnel.
ai=$(uci -q get wireguard.peer_855.allowed_ips)
if [ "$(uci -q get wireguard.peer_855.mtu)" != 1350 ] || ! echo ",$ai," | grep -qF ',2001:470:5a7f::/48,'; then
	uci set wireguard.peer_855.mtu='1350'
	echo ",$ai," | grep -qF ',2001:470:5a7f::/48,' || uci set wireguard.peer_855.allowed_ips="$ai,2001:470:5a7f::/48"
	uci commit wireguard
	# This run's SSH session crosses the tunnel; restart it detached.
	(sleep 2; ifup wgclient1) >/dev/null 2>&1 </dev/null &
	echo "changed: wireguard tunnel MTU 1350 and Sofia's /48 allowed; tunnel restarting"
else
	echo "wireguard: tunnel MTU 1350, Sofia's /48 allowed"
fi
# Only the London /64 uses the tunnel for IPv6, by source, so household
# devices keep reaching Sofia's public IPv6 (Traefik) over the WAN, and a
# Sofia-range source never leaves by the WAN (table 1001 ends in a
# blackhole). Traffic to the /64 uses main, ahead of GL's mark rules at 6000
# that would send it back to table 1001. No RA announces the /64 on the LAN:
# one host route leads to the Precision's static link-local address
# (playbooks/host_vars/dell-worker.yml).
v6net=0
uci_want() { # section type option value...
	s=$1 t=$2
	shift 2
	[ "$(uci -q get "network.$s")" = "$t" ] || { uci set "network.$s=$t"; v6net=1; }
	while [ $# -gt 1 ]; do
		[ "$(uci -q get "network.$s.$1")" = "$2" ] || { uci set "network.$s.$1=$2"; v6net=1; }
		shift 2
	done
}
uci_want london_v6_to_dell rule6 dest 2001:470:5a7f:8::/64 lookup main priority 5988
uci_want london_v6_from_dell rule6 src 2001:470:5a7f:8::/64 lookup 1001 priority 5989
uci_want sofia_v6_via_tunnel route6 interface wgclient1 target 2001:470:5a7f::/48 table 1001
uci_want dell_worker_v6 route6 interface lan target 2001:470:5a7f:8::20/128 gateway fe80::8:20
if [ "$v6net" = 1 ]; then
	uci commit network
	ubus call network reload
	echo "changed: network: IPv6 rules and routes for dell-worker"
else
	echo "network: IPv6 rules and routes for dell-worker present"
fi

# Resolve every viktorbarzin.lan name (Sofia's and London's alike) and the
# Sofia reverse zones at Technitium over the tunnel, so London clients get the
# same answer Sofia does. dnsmasq keeps answering bare names and <name>.lan
# from its own leases, and those keep working when the tunnel is down.
# dnsmasq's TCP fallback is dropped by GL's tcp_dns_leak_drop rule, so an
# answer over 1232 bytes fails; plain A lookups are far below that.
# The entries live in a servers file, not dnsmasq's server list, because GL
# replaces that list on every boot and every save of its DNS page.
#
# Split DNS for Home Assistant (docs/architecture/london-site.md, "Home
# Assistant on the London LAN"): ha-london.viktorbarzin.me answers with the
# Pi, 192.168.8.103, where the NGINX proxy add-on serves the name's own
# certificate (scripts/ha-london-tls/deploy.sh). Without it London devices
# went to Sofia's Traefik and back over the tunnel: 0.3 s to the first byte
# against 0.01 s on the LAN. The host record gives the A answer; the empty
# server line keeps the name local, so AAAA gets an empty answer instead of
# Sofia's IPv6 address, which clients would prefer. (dnsmasq 2.92 forwards
# AAAA for a host record or address= line alone, and address=/name/:: answers
# with the address ::.)
servers=/etc/dnsmasq.servers
printf 'server=%s\n' /viktorbarzin.lan/10.0.20.201 /1.168.192.in-addr.arpa/10.0.20.201 /10.in-addr.arpa/10.0.20.201 /ha-london.viktorbarzin.me/ >/tmp/dnsmasq.servers.new
if ! cmp -s /tmp/dnsmasq.servers.new "$servers"; then
	mv /tmp/dnsmasq.servers.new "$servers"
	dhcp_changed=1
	echo "changed: dnsmasq wrote $servers"
else
	rm -f /tmp/dnsmasq.servers.new
fi
grep -qxF "$servers" /etc/sysupgrade.conf || echo "$servers" >>/etc/sysupgrade.conf
[ "$(uci -q get dhcp.@dnsmasq[0].serversfile)" = "$servers" ] || { uci set dhcp.@dnsmasq[0].serversfile="$servers"; dhcp_changed=1; }
hr_want="dhcp.ha_london_lan=hostrecord
dhcp.ha_london_lan.name='ha-london.viktorbarzin.me'
dhcp.ha_london_lan.ip='192.168.8.103'"
if [ "$(uci -q show dhcp.ha_london_lan)" != "$hr_want" ]; then
	uci -q delete dhcp.ha_london_lan || true
	uci set dhcp.ha_london_lan=hostrecord
	uci set dhcp.ha_london_lan.name='ha-london.viktorbarzin.me'
	uci set dhcp.ha_london_lan.ip='192.168.8.103'
	dhcp_changed=1
	echo "changed: dnsmasq host record ha-london.viktorbarzin.me -> 192.168.8.103"
fi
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
if answers ha-london.viktorbarzin.me 192.168.8.103 && [ -z "$(dig +short +time=2 +tries=1 @127.0.0.1 ha-london.viktorbarzin.me AAAA)" ]; then
	echo "dns: ha-london.viktorbarzin.me answers the Pi, no IPv6"
else
	echo "WARNING dns: ha-london.viktorbarzin.me does not answer 192.168.8.103 alone"
fi
if answers doubleclick.net 0.0.0.0; then
	echo "dns: AdGuard answers and blocks ads"
else
	echo "WARNING dns: doubleclick.net is not blocked; check GL's encrypted DNS (AdGuard over TLS)"
fi

EOF

# London egress proxy: tinyproxy on 8888, so a cluster workload can send a
# request from London's residential address (Hyperoptic, AS56478, dynamic)
# instead of Sofia's. Basket's worker uses it for Sources set to egress london
# (stacks/basket worker.tf, LONDON_PROXY_URL). It answers only the Kubernetes
# VLAN, which is the address pod traffic arrives from over the tunnel (Calico
# masquerades it to the node), and tunnels HTTPS (CONNECT) to port 443 only.
# The WAN zone drops 8888; the LAN and Tailscale zones reach it but the Allow
# list refuses them. tinyproxy 1.10 needs StartServers (the init script writes
# no default), and its flags are UCI booleans ('1'), not 'On'.
# The router's own traffic to the internet leaves by eth1, so the proxy works
# with the tunnel up; with the tunnel down nothing in Sofia can reach it.
# docs/architecture/london-site.md, "Egress proxy".
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'sh -s' <<'EOF'
set -eu
if ! opkg list-installed tinyproxy | grep -q '^tinyproxy '; then
	echo "changed: installing tinyproxy"
	opkg update >/dev/null
	opkg install tinyproxy
fi
cat >/tmp/tinyproxy.new <<'CONF'

config tinyproxy
	option enabled '1'
	option User 'nobody'
	option Group 'nogroup'
	option Port '8888'
	option Timeout '60'
	option DefaultErrorFile '/usr/share/tinyproxy/default.html'
	option StatFile '/usr/share/tinyproxy/stats.html'
	option Syslog '1'
	option LogLevel 'Connect'
	option MaxClients '10'
	option StartServers '1'
	option MinSpareServers '1'
	option MaxSpareServers '2'
	option MaxRequestsPerChild '0'
	list Allow '10.0.20.0/24'
	list ConnectPort '443'
	option XTinyproxy '0'
CONF
proxy_changed=0
if ! cmp -s /tmp/tinyproxy.new /etc/config/tinyproxy; then
	mv /tmp/tinyproxy.new /etc/config/tinyproxy
	proxy_changed=1
	echo "changed: tinyproxy wrote /etc/config/tinyproxy"
else
	rm -f /tmp/tinyproxy.new
fi
/etc/init.d/tinyproxy enabled || { /etc/init.d/tinyproxy enable; proxy_changed=1; }
if [ "$proxy_changed" = 1 ] || ! /etc/init.d/tinyproxy running; then
	/etc/init.d/tinyproxy restart
	echo "changed: tinyproxy restarted"
else
	echo "tinyproxy: running on 8888"
fi
EOF

# Device roles, reservations and presence: site-agent (scripts/site-agent/,
# infra ADR-0059; docs/architecture/london-site.md, "Device roles"). It
# replaced london-roles on the same router; the cutover is below, in this
# order, and each run repeats only what is missing:
#   1. the guest network's own rules, which hold with no agent;
#   2. Mosquitto, the broker the presence trackers go to (ha-london reads it);
#   3. the agent, its config and its first sync, which must succeed;
#   4. only then london-roles goes (its chain, jumps, sets, files). Its
#      lr_* dhcp host sections stay: site-agent edits them by MAC.
# Bearer token and MQTT passwords come from Vault secret/wifi and live only on
# the router. London's mode (log or enforce) is the registry's site setting.
SA_DIR="$HERE/../site-agent"
for f in site-agent.sh site-agent.init site-agent.hotplug site-agent.firewall; do
	# shellcheck disable=SC2086
	ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" "cat > /tmp/$f.new" <"$SA_DIR/$f"
done
# shellcheck disable=SC2086
vault kv get -field=router_token_london secret/wifi | ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'umask 077; cat > /tmp/site-agent.token.new'
mqtt_agent=$(vault kv get -field=mqtt_london_agent secret/wifi)
mqtt_ha=$(vault kv get -field=mqtt_london_ha secret/wifi)
# The agent's MQTT login as a mosquitto_pub options file, so the password is
# never on a command line on the router.
# shellcheck disable=SC2086
printf -- '-u site-agent\n-P %s\n' "$mqtt_agent" | ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'umask 077; cat > /tmp/site-agent.mqtt.new'
# Mosquitto's password file holds the passwords in plain text: mosquitto-nossl
# is built without OpenSSL and compares the file as written, so a PBKDF2 line
# never matches. The file is mode 600, like the bridge password elsewhere.
# shellcheck disable=SC2086
printf 'site-agent:%s\nha-london:%s\n' "$mqtt_agent" "$mqtt_ha" |
	ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'umask 077; cat > /tmp/mosquitto.passwd.new'
# The bridge to ha-sofia's broker (192.168.1.8:1883, the HAOS Mosquitto
# add-on Frigate publishes to) brings in only frigate/reviews, for ha-london's
# kitchen alert; nothing goes out. It logs in as frigate-london-bridge and
# reaches 192.168.1.8 through the tunnel by the priority 5991 rule above.
# The section carries the password, so the assembled mosquitto.conf is mode 600.
mqtt_bridge=$(vault kv get -field=mqtt_london_bridge secret/wifi)
# shellcheck disable=SC2086
cat <<CONF | ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'umask 077; cat > /tmp/mosquitto.bridge.new'

connection ha-sofia-frigate
address 192.168.1.8:1883
remote_username frigate-london-bridge
remote_password $mqtt_bridge
remote_clientid frigate-london-bridge
cleansession true
notifications false
topic frigate/reviews in 1
CONF
unset mqtt_agent mqtt_ha mqtt_bridge
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'sh -s' <<'EOF'
set -eu
changed=0
place() { # new-file target mode
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		changed=1
		echo "changed: site-agent installed $2"
	else
		rm -f "$1"
	fi
	chmod "$3" "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}

# 1. The guest network (br-guest, 192.168.9.0/24) reaches the tunnel only for
# the sign-in page, whether or not the agent runs (role.guest-network-closed).
# Its zone forwards to wgclient1, so without these rules a guest would reach
# the homelab whenever the agent is down. fw3 applies rules in uci order, so
# the ACCEPT comes first; any other shape is rewritten.
guest_want="firewall.sa_guest_signin=rule
firewall.sa_guest_signin.name='Guest-to-sign-in-page'
firewall.sa_guest_signin.src='guest'
firewall.sa_guest_signin.dest='wgclient1'
firewall.sa_guest_signin.family='ipv4'
firewall.sa_guest_signin.proto='tcp'
firewall.sa_guest_signin.dest_ip='10.0.20.215'
firewall.sa_guest_signin.dest_port='443'
firewall.sa_guest_signin.target='ACCEPT'
firewall.sa_guest_tunnel=rule
firewall.sa_guest_tunnel.name='Guest-no-tunnel'
firewall.sa_guest_tunnel.src='guest'
firewall.sa_guest_tunnel.dest='wgclient1'
firewall.sa_guest_tunnel.proto='all'
firewall.sa_guest_tunnel.target='REJECT'"
guest_have="$(uci -q show firewall | grep -E '^firewall\.sa_guest_(signin|tunnel)[.=]' || true)"
if [ "$guest_have" != "$guest_want" ]; then
	uci -q delete firewall.sa_guest_signin || true
	uci -q delete firewall.sa_guest_tunnel || true
	uci set firewall.sa_guest_signin=rule
	uci set firewall.sa_guest_signin.name='Guest-to-sign-in-page'
	uci set firewall.sa_guest_signin.src='guest'
	uci set firewall.sa_guest_signin.dest='wgclient1'
	uci set firewall.sa_guest_signin.family='ipv4'
	uci set firewall.sa_guest_signin.proto='tcp'
	uci set firewall.sa_guest_signin.dest_ip='10.0.20.215'
	uci set firewall.sa_guest_signin.dest_port='443'
	uci set firewall.sa_guest_signin.target='ACCEPT'
	uci set firewall.sa_guest_tunnel=rule
	uci set firewall.sa_guest_tunnel.name='Guest-no-tunnel'
	uci set firewall.sa_guest_tunnel.src='guest'
	uci set firewall.sa_guest_tunnel.dest='wgclient1'
	uci set firewall.sa_guest_tunnel.proto='all'
	uci set firewall.sa_guest_tunnel.target='REJECT'
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "changed: guest network closed to the tunnel except the sign-in page"
else
	echo "firewall: guest network closed to the tunnel except the sign-in page"
fi

# 2. Mosquitto on the router (R6): site-agent publishes one retained
# device_tracker per owned device; ha-london (192.168.8.103) reads it over the
# LAN address. The WAN and guest zones drop 1883 at input.
mq=0
missing=""
for p in libmosquitto-nossl mosquitto-nossl mosquitto-client-nossl; do
	opkg list-installed "$p" | grep -q "^$p " || missing="$missing $p"
done
if [ -n "$missing" ]; then
	echo "changed: installing$missing"
	opkg update >/dev/null
	# shellcheck disable=SC2086
	opkg install $missing
	mq=1
fi
# The package's init reads /etc/mosquitto/mosquitto.conf unless use_uci is on.
if [ "$(uci -q get mosquitto.owrt.use_uci)" = 1 ]; then
	uci set mosquitto.owrt.use_uci=0
	uci commit mosquitto
	mq=1
fi
cat >/tmp/mosquitto.conf.new <<'CONF'
# Written by scripts/london-flint/provision.sh. Presence trackers from
# site-agent; ha-london's MQTT integration logs in as ha-london. The bridge
# below brings in frigate/reviews from ha-sofia's broker.
per_listener_settings false
allow_anonymous false
password_file /etc/mosquitto/passwd
persistence false
listener 1883 127.0.0.1
listener 1883 192.168.8.1
CONF
chmod 600 /tmp/mosquitto.conf.new
cat /tmp/mosquitto.bridge.new >>/tmp/mosquitto.conf.new
rm -f /tmp/mosquitto.bridge.new
changed=0
place /tmp/mosquitto.conf.new /etc/mosquitto/mosquitto.conf 600
place /tmp/mosquitto.passwd.new /etc/mosquitto/passwd 600
chown mosquitto:mosquitto /etc/mosquitto/mosquitto.conf /etc/mosquitto/passwd
if [ "$changed" = 1 ]; then mq=1; fi
/etc/init.d/mosquitto enabled || { /etc/init.d/mosquitto enable; echo "changed: mosquitto enabled at boot"; }
for l in /etc/rc.d/S[0-9][0-9]mosquitto; do
	if [ -e "$l" ]; then grep -qxF "$l" /etc/sysupgrade.conf || echo "$l" >>/etc/sysupgrade.conf; fi
done
if [ "$mq" = 1 ] || ! /etc/init.d/mosquitto running; then
	/etc/init.d/mosquitto restart
	echo "changed: mosquitto (re)started"
else
	echo "mosquitto: running"
fi

# 3. The agent.
changed=0
mkdir -p /etc/hotplug.d/dhcp /etc/site-agent.mqtt
chmod 700 /etc/site-agent.mqtt
place /tmp/site-agent.sh.new /usr/bin/site-agent 755
place /tmp/site-agent.init.new /etc/init.d/site-agent 755
place /tmp/site-agent.hotplug.new /etc/hotplug.d/dhcp/90-site-agent 644
place /tmp/site-agent.firewall.new /etc/firewall.site-agent 755
place /tmp/site-agent.token.new /etc/site-agent.token 600
place /tmp/site-agent.mqtt.new /etc/site-agent.mqtt/mosquitto_pub 600
cat >/tmp/site-agent.conf.new <<'CONF'
SA_SITE=london
SA_URL=https://wifi.viktorbarzin.me
SA_MANAGE=manage
SA_EGRESS=wgclient1
SA_LAN_CIDR=192.168.8.0/24
SA_HOMELAB_NETS="10.0.0.0/8 192.168.1.0/24"
SA_PRESENCE=1
SA_MQTT_HOST=127.0.0.1
CONF
place /tmp/site-agent.conf.new /etc/site-agent.conf 644
for f in /etc/site-agent.state /etc/site-agent.presence /etc/site-agent.mqtt/ /etc/site-agent.hosts /etc/site-agent.force-log; do
	grep -qxF "$f" /etc/sysupgrade.conf || echo "$f" >>/etc/sysupgrade.conf
done
# The first sync must work before london-roles goes: it writes the state the
# firewall include rebuilds the rules from. london-roles' service stops for
# it, so the two do not both rewrite the lr_* sections; its chain and sets
# keep enforcing meanwhile, and it starts again if the sync fails.
if [ ! -s /etc/site-agent.state ]; then
	lr_was_running=0
	if [ -x /etc/init.d/london-roles ] && pgrep -f '/usr/bin/london-roles run' >/dev/null; then
		/etc/init.d/london-roles stop
		lr_was_running=1
	fi
	if ! /usr/bin/site-agent once || [ ! -s /etc/site-agent.state ]; then
		if [ "$lr_was_running" = 1 ]; then /etc/init.d/london-roles start; fi
		echo "FAILED: site-agent's first sync did not complete (logread -e site-agent); london-roles stays in place"
		exit 1
	fi
	echo "changed: site-agent first sync done"
fi
if [ "$(uci -q get firewall.site_agent.path)" != /etc/firewall.site-agent ]; then
	uci set firewall.site_agent=include
	uci set firewall.site_agent.type='script'
	uci set firewall.site_agent.path='/etc/firewall.site-agent'
	uci set firewall.site_agent.reload='1'
	uci commit firewall
	echo "changed: firewall include /etc/firewall.site-agent"
fi
/etc/init.d/site-agent enabled || { /etc/init.d/site-agent enable; echo "changed: site-agent enabled at boot"; }
# sysupgrade keeps the init script but not its boot link (infra#253).
grep -qxF /etc/rc.d/S99site-agent /etc/sysupgrade.conf || echo /etc/rc.d/S99site-agent >>/etc/sysupgrade.conf
if [ "$changed" = 1 ] || ! /usr/bin/site-agent alive; then
	/etc/init.d/site-agent restart
	echo "changed: site-agent service (re)started"
	# Up with its rules: site-agent status shows log or enforce (the
	# registry's setting, or log under /etc/site-agent.force-log) and
	# exactly one jump.
	i=0
	until /usr/bin/site-agent alive && /usr/bin/site-agent status | grep -Eq ' mode=(log|enforce) .*jumps=1 '; do
		i=$((i + 1))
		if [ "$i" -ge 15 ]; then
			if [ -x /etc/init.d/london-roles ]; then /etc/init.d/london-roles start; fi
			echo "FAILED: site-agent did not come up with its jump (logread -e site-agent); london-roles stays in place"
			exit 1
		fi
		sleep 1
	done
else
	echo "site-agent: service running"
fi

# 4. london-roles, replaced by site-agent. Its lr_* dhcp host sections stay.
if [ -e /etc/init.d/london-roles ] || [ -e /usr/bin/london-roles ] || uci -q get firewall.london_roles >/dev/null ||
	iptables -S london_roles >/dev/null 2>&1 || ipset list -n 2>/dev/null | grep -q '^lr_' || grep -q london-roles /etc/sysupgrade.conf; then
	[ -x /etc/init.d/london-roles ] && { /etc/init.d/london-roles stop || true; /etc/init.d/london-roles disable || true; }
	if uci -q get firewall.london_roles >/dev/null; then
		uci delete firewall.london_roles
		uci commit firewall
	fi
	for c in forwarding_lan_rule forwarding_guest_rule; do
		while iptables -D "$c" -o wgclient1 -j london_roles 2>/dev/null; do :; done
	done
	iptables -F london_roles 2>/dev/null || true
	iptables -X london_roles 2>/dev/null || true
	for s in $(ipset list -n 2>/dev/null | grep '^lr_'); do ipset destroy "$s" || true; done
	rm -f /usr/bin/london-roles /etc/init.d/london-roles /etc/rc.d/S99london-roles /etc/hotplug.d/dhcp/90-london-roles \
		/etc/firewall.london-roles /etc/london-roles.conf /etc/london-roles.token /etc/london-roles.list
	sed -i '/london-roles/d' /etc/sysupgrade.conf
	echo "changed: london-roles removed; site-agent replaces it"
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
# site-agent: alive, synced, managed (log or enforce) with exactly one jump.
# shellcheck disable=SC2086
agent=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" '/usr/bin/site-agent alive && [ -s /etc/site-agent.state ] && /usr/bin/site-agent status | grep -Eq " mode=(log|enforce) .*jumps=1 " && echo running || echo missing')
# shellcheck disable=SC2086
echo "site-agent: $agent ($(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" '/usr/bin/site-agent status' 2>/dev/null))"
# The guest network's own rules, the sign-in ACCEPT ahead of the REJECT.
# shellcheck disable=SC2086
guest=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -S zone_guest_forward | awk "/Guest-to-sign-in-page/ { a = NR } /Guest-no-tunnel/ { r = NR } END { print (a && r && a < r) ? \"closed\" : \"open\" }"')
echo "guest network to the tunnel: $guest"
# Running means listening for ha-london and bridged to ha-sofia's broker.
# shellcheck disable=SC2086
mqtt=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'pgrep -x mosquitto >/dev/null && netstat -lnt | grep -q "192.168.8.1:1883 " && netstat -tn | grep -q "10.3.2.6:[0-9]* *192.168.1.8:1883 *ESTABLISHED" && echo running || echo missing')
echo "mosquitto: $mqtt (listening on 192.168.8.1, bridged to ha-sofia for frigate/reviews)"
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
# IPv6 for dell-worker: wgclient1 at 1350 with IPv6 on, and Sofia's /48 in table 1001.
# shellcheck disable=SC2086
v6=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" '[ "$(cat /sys/class/net/wgclient1/mtu)" = 1350 ] && [ -e /proc/sys/net/ipv6/conf/wgclient1 ] && ip -6 route show table 1001 | grep -q "^2001:470:5a7f::/48 dev wgclient1" && echo up || echo missing')
if [ "$v6" = up ]; then echo "IPv6 to dell-worker: up"; else echo "WARNING IPv6 to dell-worker: wgclient1 MTU, IPv6 or the /48 route in table 1001 is missing"; fi
# Settings made in the web UI: report them, never fail on them.
ui_check() { if [ "$2" = "$3" ]; then echo "ui: $1 $2"; else echo "WARNING ui: $1 is '$2', want '$3'"; fi; }
ui_check "system log ring (KB)" "$ring" 8192
ui_check "ssh login methods" "$auth" publickey
# shellcheck disable=SC2086
cam=$(ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" 'iptables -S zone_lan_forward | grep -qi "mac-source 28:ad:40:0a:b9:e1 .*REJECT" && echo blocked || echo open')
ui_check "kitchen camera internet" "$cam" blocked
[ "$metrics" -gt 0 ] && [ "$probe" = running ] && [ "$bans" = loaded ] && [ "$agent" = running ] && [ "$guest" = closed ] && [ "$mqtt" = running ] && [ "$bt" = loaded ] && [ "$dpi" = running ]
