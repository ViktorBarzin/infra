#!/bin/sh
# Set the Sofia Flint up as the perimeter firewall: the HE IPv6 tunnel, the
# IPv6 link to OPNsense, the perimeter firewall rules and the block lists
# (CrowdSec bans and C2 blocks, Feodo Tracker C2) with their exporter metrics
# (docs/architecture/networking.md, "IPv6 on the perimeter firewall";
# docs/plans/2026-12-15-sofia-perimeter-firewall.md), the household DNS, the
# static routes to OPNsense's networks, the break-glass WireGuard
# (docs/runbooks/breakglass-ssh.md) and the two restricted SSH keys.
#
# Run it from the devvm after every GL firmware upgrade, and after a change to
# any file it installs. It is idempotent. An upgrade drops opkg packages and
# /etc/rc.d boot links; sysupgrade.conf keeps the files listed here, and
# sofia-ipv6 reinstalls kmod-sit by itself, so the tunnel comes back even
# before this runs again.
#
#   scripts/sofia-flint/provision.sh
#
# Settings that have a page in GL's web UI (Wi-Fi, port forwards, DHCP
# reservations) are left to the UI, except the static routes, which are set
# here; a route added in the UI stays, one edited there is set back. DNS has a page too, but its upstreams and
# the DHCP DNS option are set here; a save of GL's DNS page shows up as a
# WARNING on the next run.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROUTER=${ROUTER:-root@192.168.1.1}

# The weekly config backup (scripts/router-config-backup.sh on the PVE host)
# logs in with a key that can only run sysupgrade -b. Pin it here, and record
# this router's host key on the PVE host so the backup's BatchMode login works.
PVE=${PVE:-root@192.168.1.127}
backup_key=$(ssh -o BatchMode=yes "$PVE" cat /root/.ssh/id_router_backup.pub)
ssh -o BatchMode=yes "$PVE" "ssh-keygen -F 192.168.1.1 >/dev/null || ssh-keyscan -t ed25519 192.168.1.1 2>/dev/null >>/root/.ssh/known_hosts"

for f in sofia-ipv6.sh sofia-ipv6.init sofia-perimeter.firewall sofia-bans.sh sofia-bans.init sofia_blocklists.lua; do
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/$f" <"$HERE/$f"
done

# phpIPAM's importer (stacks/phpipam, ADR-0032) logs in with a key that can
# only run files/sofia_flint_dump.sh. The public half is derived from the
# private key in Vault, so nothing here can drift from what the importer holds.
phpipam_cmd=$(tr -d '\n' <"$HERE/../../stacks/phpipam/files/sofia_flint_dump.sh")
phpipam_pub=$(vault kv get -field=phpipam_flint_ssh_key secret/viktor | ssh-keygen -y -f /dev/stdin | cut -d' ' -f1,2)
printf 'command="%s",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s phpipam-import@k8s\n' "$phpipam_cmd" "$phpipam_pub" |
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-key-phpipam"

# Break-glass WireGuard (docs/runbooks/breakglass-ssh.md, "Break-glass
# WireGuard on the Flint"): the Flint's private key and each peer's public key
# live in Vault secret/viktor, fields sofia_breakglass_wg_*. One line per peer:
# name and tunnel address; add a peer here and its public key in Vault.
BREAKGLASS_PEERS="phone 172.31.254.2"
vault kv get -field=sofia_breakglass_wg_flint_private_key secret/viktor |
	ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/sofia-bgwg.key"
echo "$BREAKGLASS_PEERS" | while read -r name addr; do
	echo "$name $(vault kv get -field="sofia_breakglass_wg_${name}_public_key" secret/viktor) $addr"
done | ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-bgwg.peers"

# ssh joins its arguments into one command line, so the key goes in quotes.
ssh -o BatchMode=yes "$ROUTER" sh -s -- "'$backup_key'" <<'EOF'
set -eu
keys=/etc/dropbear/authorized_keys
# pin_key MARKER LINE: make LINE the only key line that contains MARKER.
pin_key() {
	if ! grep -qxF "$2" "$keys"; then
		{ grep -vF "$1" "$keys" || true; echo "$2"; } >"$keys.new"
		chmod 600 "$keys.new" && mv "$keys.new" "$keys"
		echo "key $1: pinned"
	fi
}
pin_key 'command="sysupgrade -k -b' "command=\"sysupgrade -k -b - 2>/dev/null\",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty $1"
pin_key 'phpipam-import@k8s' "$(cat /tmp/sofia-key-phpipam)"
rm -f /tmp/sofia-key-phpipam

# install SRC DEST: move SRC into place if it differs, keep DEST over upgrades.
install() {
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		echo "installed $2"
	else
		rm -f "$1"
	fi
	chmod 755 "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}

opkg list-installed | grep -q '^kmod-sit ' || { opkg update >/dev/null; opkg install kmod-sit 6in4; }

install /tmp/sofia-ipv6.sh /usr/bin/sofia-ipv6
install /tmp/sofia-ipv6.init /etc/init.d/sofia-ipv6
install /tmp/sofia-perimeter.firewall /etc/firewall.sofia-perimeter
install /tmp/sofia-bans.sh /usr/bin/sofia-bans
install /tmp/sofia-bans.init /etc/init.d/sofia-bans
install /tmp/sofia_blocklists.lua /usr/lib/lua/prometheus-collectors/sofia_blocklists.lua

# uset FLAG KEY VALUE: set a uci option, or a section type when KEY has no
# dot after the config name, and note a change in the variable FLAG.
uset() {
	[ "$(uci -q get "$2")" = "$3" ] || { uci set "$2=$3"; eval "$1=1"; }
}
# ulist FLAG KEY VALUE...: make a uci list hold exactly the VALUEs.
ulist() {
	flag=$1 key=$2
	shift 2
	[ "$(uci -q get "$key")" = "$*" ] && return 0
	uci -q delete "$key" || true
	for v in "$@"; do uci add_list "$key=$v"; done
	eval "$flag=1"
}

# Routes to the networks behind OPNsense. The Flint's own traffic to them
# (ban mirror pulls, DNS to Technitium, phpIPAM's view) must leave from
# 192.168.1.1: the ban mirror admits only 192.168.1.1/32, and Technitium's
# split horizon answers 192.168.1.0/24 with internal addresses. Today the
# kernel picks 192.168.1.1 anyway; source pins it once a second address joins
# br-lan (ADR-0049, the transit link).
net_changed=
ROUTES="cluster 10.0.0.0/8 255.0.0.0
valchedrym 192.168.0.0/24 255.255.255.0
mladost3 192.168.3.0/24 255.255.255.0
london 192.168.8.0/24 255.255.255.0
london_guest 192.168.9.0/24 255.255.255.0
london_lan 192.168.10.0/24 255.255.255.0"
while read -r name net mask; do
	s=network.sofia_rt_$name
	uset net_changed "$s" route
	uset net_changed "$s.interface" lan
	uset net_changed "$s.target" "${net%/*}"
	uset net_changed "$s.netmask" "$mask"
	uset net_changed "$s.gateway" 192.168.1.2
	uset net_changed "$s.source" 192.168.1.1
done <<END
$ROUTES
END

# Break-glass WireGuard: a netifd interface of its own, not GL's
# wireguard_server (that one takes 51820 and GL's UI rewrites it). UDP 51830
# ends on the Flint itself, so it works with OPNsense and the cluster down.
# Peers reach the home LAN (the Proxmox host's SSH on 22 and 52222) and the
# Flint; nothing is masqueraded, the LAN hosts route 172.31.254.0/24 back by
# their default route, the Flint.
uset net_changed network.bgwg interface
uset net_changed network.bgwg.proto wireguard
uset net_changed network.bgwg.private_key "$(cat /tmp/sofia-bgwg.key)"
uset net_changed network.bgwg.listen_port 51830
ulist net_changed network.bgwg.addresses 172.31.254.1/24
rm -f /tmp/sofia-bgwg.key
while read -r name pub addr; do
	s=network.bgwg_$name
	uset net_changed "$s" wireguard_bgwg
	uset net_changed "$s.description" "$name"
	uset net_changed "$s.public_key" "$pub"
	ulist net_changed "$s.allowed_ips" "$addr/32"
done </tmp/sofia-bgwg.peers
for s in $(uci show network | sed -n 's/^network\.\(bgwg_[A-Za-z0-9_]*\)=wireguard_bgwg$/\1/p'); do
	grep -q "^${s#bgwg_} " /tmp/sofia-bgwg.peers || { uci delete "network.$s"; net_changed=1; }
done
rm -f /tmp/sofia-bgwg.peers
if [ -n "$net_changed" ]; then
	uci commit network
	# Not /etc/init.d/network reload: that also reloads Wi-Fi.
	ubus call network reload
	echo "network: reloaded"
	sleep 2
fi
# netifd installs a changed route before it deletes the old one; the kernel
# refuses the add as a duplicate, then the delete removes the route
# (2026-12-15: 10/8 was gone for a minute). Put back any route it lost.
while read -r name net mask; do
	if ! ip route show "$net" | grep -q 'via 192.168.1.2 dev br-lan .*src 192.168.1.1'; then
		ip route replace "$net" via 192.168.1.2 dev br-lan proto static src 192.168.1.1
		echo "route $net: put back"
	fi
done <<END
$ROUTES
END

# Firewall: the perimeter include, no IPv6 on the WAN, IPSec over IPv4 only,
# the break-glass WireGuard zone.
changed=
uset changed firewall.sofia_bgwg zone
uset changed firewall.sofia_bgwg.name bgwg
ulist changed firewall.sofia_bgwg.network bgwg
uset changed firewall.sofia_bgwg.input ACCEPT
uset changed firewall.sofia_bgwg.output ACCEPT
uset changed firewall.sofia_bgwg.forward REJECT
uset changed firewall.sofia_bgwg_lan forwarding
uset changed firewall.sofia_bgwg_lan.src bgwg
uset changed firewall.sofia_bgwg_lan.dest lan
uset changed firewall.sofia_bgwg_in rule
uset changed firewall.sofia_bgwg_in.name Allow-Breakglass-WG
uset changed firewall.sofia_bgwg_in.src wan
uset changed firewall.sofia_bgwg_in.family ipv4
uset changed firewall.sofia_bgwg_in.proto udp
uset changed firewall.sofia_bgwg_in.dest_port 51830
uset changed firewall.sofia_bgwg_in.target ACCEPT
if [ "$(uci -q get firewall.sofia_perimeter.path)" != /etc/firewall.sofia-perimeter ]; then
	uci set firewall.sofia_perimeter=include
	uci set firewall.sofia_perimeter.type='script'
	uci set firewall.sofia_perimeter.path='/etc/firewall.sofia-perimeter'
	uci set firewall.sofia_perimeter.reload='1'
	changed=1
fi
for r in ssh_wan6 https_wan6; do
	uci -q get "firewall.$r" >/dev/null && { uci delete "firewall.$r"; changed=1; }
done
for r in $(uci show firewall | grep -E "\.name='(Allow-IPSec-ESP|Allow-ISAKMP)'$" | sed 's/\.name=.*//'); do
	[ "$(uci -q get "$r.family")" = ipv4 ] || { uci set "$r.family=ipv4"; changed=1; }
done
if [ -n "$changed" ]; then
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "firewall: reloaded"
else
	sh /etc/firewall.sofia-perimeter
fi

# Household DNS (docs/architecture/dns.md, "LAN client"). DHCP hands out only
# the Flint; dnsmasq asks Technitium first and Quad9 only when Technitium
# does not answer (strict-order), and the WAN's resolvers are ignored. The
# Flint's own lookups take the same path through 127.0.0.1. Its queries to
# Technitium leave from 192.168.1.1, inside 192.168.1.0/24, so Technitium's
# split horizon still gives household clients the internal addresses.
# viktorbarzin.lan needs its own line, because GL's local=/lan/ would answer
# it from the leases alone. Reverse lookups of private addresses go to
# Technitium too: boguspriv would answer them locally otherwise.
# The servers live in a servers file, because GL's DNS page rewrites dnsmasq's
# own server list. dnsmasq 2.85 reads the file bottom up, so Quad9 comes
# first in the file to be tried last; its log line "using nameserver" lists
# them in the order it tries them.
# Guests get Quad9 directly: they cannot reach the internal addresses that
# Technitium's split horizon would hand them.
dhcp_changed=
servers=/etc/dnsmasq.servers
printf 'server=%s\n' 9.9.9.9 10.0.20.201 /viktorbarzin.lan/10.0.20.201 /1.168.192.in-addr.arpa/10.0.20.201 /10.in-addr.arpa/10.0.20.201 >/tmp/dnsmasq.servers.new
if ! cmp -s /tmp/dnsmasq.servers.new "$servers"; then
	mv /tmp/dnsmasq.servers.new "$servers"
	dhcp_changed=1
	echo "dnsmasq: wrote $servers"
else
	rm -f /tmp/dnsmasq.servers.new
fi
grep -qxF "$servers" /etc/sysupgrade.conf || echo "$servers" >>/etc/sysupgrade.conf
# dhcp_set KEY VALUE: set a uci option, noting a change.
dhcp_set() {
	[ "$(uci -q get "$1")" = "$2" ] || { uci set "$1=$2"; dhcp_changed=1; }
}
# dhcp_list KEY VALUE: make a uci list hold only VALUE.
dhcp_list() {
	[ "$(uci -q get "$1")" = "$2" ] || { uci -q delete "$1" || true; uci add_list "$1=$2"; dhcp_changed=1; }
}
dhcp_set 'dhcp.@dnsmasq[0].serversfile' "$servers"
dhcp_set 'dhcp.@dnsmasq[0].noresolv' 1
dhcp_set 'dhcp.@dnsmasq[0].strictorder' 1
dhcp_list dhcp.lan.dhcp_option 6,192.168.1.1
dhcp_list dhcp.guest.dhcp_option 6,9.9.9.9,149.112.112.112
if [ -n "$dhcp_changed" ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq restart
	echo "dnsmasq: restarted"
fi
[ -z "$(uci -q get 'dhcp.@dnsmasq[0].server')" ] || echo "WARNING dns: dnsmasq server list is '$(uci -q get 'dhcp.@dnsmasq[0].server')'; GL's DNS page set it, and it bypasses Technitium"

for svc in sofia-ipv6 sofia-bans; do
	/etc/init.d/$svc enable
	grep -qxF /etc/rc.d/S99$svc /etc/sysupgrade.conf || echo /etc/rc.d/S99$svc >>/etc/sysupgrade.conf
	if /etc/init.d/$svc running; then /etc/init.d/$svc restart; else /etc/init.d/$svc start; fi
done
/etc/init.d/prometheus-node-exporter-lua restart
# A stale proto-41 entry from the old tunnel would swallow HE's replies.
conntrack -D -p 41 >/dev/null 2>&1 || true

sleep 3
ip -6 addr show dev he6 | grep -q 'inet6 2001:470:6e:43d::2/64' && echo "he6: up" || echo "WARNING: he6 has no address"
ping6 -c 2 -W 2 2001:470:6e:43d::1 >/dev/null 2>&1 && echo "HE: answers" || echo "WARNING: HE does not answer"
[ "$(wg show bgwg listen-port 2>/dev/null)" = 51830 ] && echo "bgwg: listening on 51830, $(wg show bgwg peers | wc -l) peers" || echo "WARNING: bgwg is not listening on 51830"
ip route get 10.0.20.1 | grep -q 'src 192.168.1.1 ' && echo "routes: own traffic to 10/8 leaves from 192.168.1.1" || echo "WARNING routes: $(ip route get 10.0.20.1 | head -1)"
for set in sofia_ban4 sofia_ban6 sofia_c2 sofia_c2_6 sofia_feodo; do
	echo "$set: $(ipset list -t $set | awk '/^Number of entries:/ { print $4 }') entries"
done
# Canary: a name only Technitium knows.
if [ "$(dig +short +time=2 +tries=2 @127.0.0.1 idrac.viktorbarzin.lan | tail -1)" = 192.168.1.4 ]; then
	echo "dnsmasq: viktorbarzin.lan resolves via Technitium"
else
	echo "WARNING dnsmasq: idrac.viktorbarzin.lan does not resolve via Technitium"
fi
EOF
