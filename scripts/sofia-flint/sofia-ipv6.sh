#!/bin/sh
# The HE 6in4 tunnel and the IPv6 link to OPNsense on the Sofia Flint, the
# perimeter firewall (docs/architecture/networking.md, "IPv6 on the perimeter
# firewall"). provision.sh installs it as /usr/bin/sofia-ipv6.
#
# GL firmware keeps IPv6 off while its own IPv6 mode is off: a hotplug script
# and every `/etc/init.d/sysctl restart` write disable_ipv6=1 to all
# interfaces, which flushes our addresses and routes. GL's IPv6 mode brings
# NAT6, odhcpd and guest IPv6, so the tunnel lives outside netifd instead and
# `watch` puts it back within a second of a flush.
#
#   sofia-ipv6 apply   bring the tunnel, the addresses and the routes up
#   sofia-ipv6 check   apply only when something is missing, and log what was
#   sofia-ipv6 watch   check now, on every address, route or link change, and
#                      every 60 s (the procd service runs this)
#
# The tunnel's outer source is the WAN address, read on every check, so a new
# DHCP lease rebuilds the tunnel. HE must then be told the new address
# (tunnelbroker.net, tunnel 956057).
set -u

HE_SERVER=216.66.86.122
TUN=he6
TUN_ADDR=2001:470:6e:43d::2/64
HE_GW=2001:470:6e:43d::1
# The Flint and OPNsense reach each other over link-local addresses, and the
# Flint keeps 2001:470:5a7f:1::1 as a /128 only. A /64 on this link was
# advertised by OPNsense's radvd to every household device, which then held a
# public address with no route out (2026-12-17). OPNsense's link-local comes
# from its WAN MAC bc:24:11:d7:3f:ba, fixed in VM 100's config.
LINK_ADDR=2001:470:5a7f:1::1/128
OLD_LINK_ADDR=2001:470:5a7f:1::1/64
OPNSENSE=fe80::be24:11ff:fed7:3fba
ROUTED="2001:470:5a7f::/48 2001:470:6f:43d::/64"
MTU=1480
WAN=${SOFIA_IPV6_WAN:-eth2}
LAN=${SOFIA_IPV6_LAN:-br-lan}
LOCK=${SOFIA_IPV6_LOCK:-/var/lock/sofia-ipv6.lock}
SIT=${SOFIA_IPV6_SIT:-/sys/module/sit}

log() { logger -t sofia-ipv6 "$*"; }

wan_ip() {
	ip -4 -o addr show dev "$WAN" | awk '{ sub(/\/.*/, "", $4); print $4; exit }'
}

# The first missing piece, or nothing when all is in place.
missing() {
	local_ip=$1
	ip tunnel show "$TUN" 2>/dev/null | grep -Eq "remote $HE_SERVER +local $local_ip( |$)" || { echo "tunnel"; return; }
	ip link show "$TUN" | grep -q ',UP' || { echo "tunnel down"; return; }
	ip -6 addr show dev "$TUN" | grep -q "inet6 $TUN_ADDR scope global" || { echo "tunnel address"; return; }
	ip -6 addr show dev "$LAN" | grep "inet6 $LINK_ADDR " | grep -qvE 'tentative|dadfailed' || { echo "link address"; return; }
	ip -6 route show default | grep -q "via $HE_GW dev $TUN" || { echo "default route"; return; }
	for net in $ROUTED; do
		ip -6 route show "$net" | grep -q "via $OPNSENSE dev $LAN" || { echo "route $net"; return; }
	done
}

ensure_sit() {
	[ -d "$SIT" ] && return 0
	modprobe sit 2>/dev/null
	[ -d "$SIT" ] && return 0
	# A GL firmware upgrade drops every opkg package.
	log "sit module missing, installing kmod-sit and 6in4"
	opkg update >/dev/null 2>&1
	opkg install kmod-sit 6in4 >/dev/null 2>&1
	modprobe sit 2>/dev/null
	[ -d "$SIT" ] || { log "kmod-sit install failed"; return 1; }
}

apply() {
	local_ip=$1
	ensure_sit || return 1
	if ! ip tunnel show "$TUN" 2>/dev/null | grep -Eq "remote $HE_SERVER +local $local_ip( |$)"; then
		ip tunnel del "$TUN" 2>/dev/null
		ip tunnel add "$TUN" mode sit remote "$HE_SERVER" local "$local_ip" ttl 255
	fi
	sysctl -qw "net.ipv6.conf.$TUN.disable_ipv6=0"
	sysctl -qw "net.ipv6.conf.$LAN.disable_ipv6=0"
	# Household devices see OPNsense's ULA adverts on this LAN; the Flint
	# routes, so it takes no address or route from them.
	sysctl -qw "net.ipv6.conf.$LAN.accept_ra=0"
	sysctl -qw "net.ipv6.conf.$LAN.forwarding=1"
	sysctl -qw "net.ipv6.conf.$TUN.forwarding=1"
	ip link set "$TUN" mtu "$MTU" up
	ip -6 addr replace "$TUN_ADDR" dev "$TUN"
	ip -6 addr show dev "$LAN" | grep -q "inet6 $OLD_LINK_ADDR " && ip -6 addr del "$OLD_LINK_ADDR" dev "$LAN"
	ip -6 addr replace "$LINK_ADDR" dev "$LAN" nodad
	ip -6 route replace default via "$HE_GW" dev "$TUN"
	for net in $ROUTED; do
		ip -6 route replace "$net" via "$OPNSENSE" dev "$LAN"
	done
}

check() {
	local_ip=$(wan_ip)
	[ -n "$local_ip" ] || return 0
	gap=$(missing "$local_ip")
	[ -z "$gap" ] && return 0
	log "repairing: $gap"
	apply "$local_ip"
}

locked() {
	(
		flock 9
		"$@"
	) 9>"$LOCK"
}

# One line per address, route or link change, and a tick every 60 s. Ends when
# ip monitor dies, so procd restarts the service.
events() {
	ip monitor address route link &
	mon=$!
	while sleep 60; do
		kill -0 "$mon" 2>/dev/null || exit 1
		echo tick
	done
}

case "${1:-}" in
apply)
	local_ip=$(wan_ip)
	[ -n "$local_ip" ] || { echo "no IPv4 address on $WAN" >&2; exit 1; }
	locked apply "$local_ip"
	;;
check)
	locked check
	;;
watch)
	locked check
	events | while read -r _; do
		locked check
	done
	;;
*)
	echo "usage: $0 apply|check|watch" >&2
	exit 2
	;;
esac
