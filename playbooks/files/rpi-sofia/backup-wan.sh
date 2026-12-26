#!/bin/bash
# Managed by playbooks/rpi-sofia-netmap.yml — edit there, not here.
#
# backup-wan: the Sofia home router's second internet line, through the
# Vermont complex's Prolan line (docs/architecture/networking.md, "Backup WAN
# through rpi-sofia"; plan docs/plans/2026-12-26-home-resilience.md).
#
#   home router eth1.40 172.31.255.5 ── VLAN 40 on the cable to the Pi's eth1
#     ── backupwan 172.31.255.6, in netns guestns ── NAT out eth0 (192.168.1.2,
#     the complex network) ── complex gateway 192.168.1.1 ── Prolan
#
# The router masquerades its household traffic to 172.31.255.5 before it
# sends it here, and uses this line only while A1 is down (its multi-WAN
# failover). In guestns only what arrives on backupwan uses the routing table
# backupwan (default via the complex gateway); guestns' own default route,
# the camera DNAT, the NETMAP alias and home-uplink-watch's temporary routes
# stay as they are. The complex side may not open connections towards the
# VLAN, and the line is capped at RATE in each direction so the complex
# cameras on the same 100 Mbit/s leg keep their bandwidth.
#
# Usage: backup-wan.sh start|stop|status
set -u
NS=guestns
PARENT=eth1
VLAN_ID=40
DEV=backupwan
ADDR=172.31.255.6/30
ROUTER=172.31.255.5
COMPLEX_IF=eth0
COMPLEX_NET=192.168.1.0/24
COMPLEX_GW=192.168.1.1
TABLE=40
PRIO=1040
MARK=0x40
RATE=60mbit
LINK=100mbit
CHAIN_FWD=BACKUP_WAN_FWD
CHAIN_IN=BACKUP_WAN_IN

ns() { ip netns exec "$NS" "$@"; }
nsipt() { ns iptables -w "$@"; }

# hook TABLE PARENT RULE...: RULE once, first in PARENT.
hook() {
	local t=$1 p=$2
	shift 2
	while nsipt -t "$t" -D "$p" "$@" 2>/dev/null; do :; done
	nsipt -t "$t" -I "$p" 1 "$@"
}
unhook() {
	local t=$1 p=$2
	shift 2
	while nsipt -t "$t" -D "$p" "$@" 2>/dev/null; do :; done
}

start() {
	set -e
	ns true || { echo "netns $NS is missing (camera-net.service)" >&2; exit 1; }
	# The VLAN device is made on the parent in the host namespace and moved
	# into guestns, so the host never holds an address on the transit link.
	if ! ns ip link show "$DEV" >/dev/null 2>&1; then
		ip link show "$DEV" >/dev/null 2>&1 || ip link add link "$PARENT" name "$DEV" type vlan id "$VLAN_ID"
		ip link set "$DEV" netns "$NS"
	fi
	ns ip addr replace "$ADDR" dev "$DEV"
	ns ip link set "$DEV" up

	ns ip route replace default via "$COMPLEX_GW" dev "$COMPLEX_IF" table "$TABLE"
	ns ip rule del iif "$DEV" lookup "$TABLE" priority "$PRIO" 2>/dev/null || true
	ns ip rule add iif "$DEV" lookup "$TABLE" priority "$PRIO"

	# Forwarding: the router's address to the internet, never to the complex
	# network; replies back; nothing new from the complex side.
	nsipt -N "$CHAIN_FWD" 2>/dev/null || true
	nsipt -F "$CHAIN_FWD"
	nsipt -A "$CHAIN_FWD" -i "$DEV" -o "$COMPLEX_IF" -s "$ROUTER" ! -d "$COMPLEX_NET" -j ACCEPT
	nsipt -A "$CHAIN_FWD" -i "$COMPLEX_IF" -o "$DEV" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
	nsipt -A "$CHAIN_FWD" -j DROP
	hook filter FORWARD -i "$DEV" -j "$CHAIN_FWD"
	hook filter FORWARD -o "$DEV" -j "$CHAIN_FWD"
	# To the Pi itself on the VLAN: ping only (the router pings its gateway).
	nsipt -N "$CHAIN_IN" 2>/dev/null || true
	nsipt -F "$CHAIN_IN"
	nsipt -A "$CHAIN_IN" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
	nsipt -A "$CHAIN_IN" -p icmp --icmp-type echo-request -j ACCEPT
	nsipt -A "$CHAIN_IN" -j DROP
	hook filter INPUT -i "$DEV" -j "$CHAIN_IN"
	# guestns' existing "POSTROUTING -o eth0 -j MASQUERADE" (camera-net) NATs
	# this traffic to 192.168.1.2; the mark picks it out for the upload cap.
	hook mangle PREROUTING -i "$DEV" -j MARK --set-mark "$MARK"

	# Download: everything leaving on the VLAN is backup-WAN traffic.
	ns tc qdisc replace dev "$DEV" root handle 1: htb default 10
	ns tc class replace dev "$DEV" parent 1: classid 1:10 htb rate "$RATE" ceil "$RATE"
	ns tc qdisc replace dev "$DEV" parent 1:10 handle 10: fq_codel
	# Upload: the complex leg is shared. The camera and home paths (default
	# class 1:20) go first and may use the whole link; backup-WAN traffic
	# (marked, class 1:10) gets at most RATE.
	ns tc qdisc replace dev "$COMPLEX_IF" root handle 1: htb default 20
	ns tc class replace dev "$COMPLEX_IF" parent 1: classid 1:1 htb rate "$LINK" ceil "$LINK"
	ns tc class replace dev "$COMPLEX_IF" parent 1:1 classid 1:20 htb rate 40mbit ceil "$LINK" prio 0
	ns tc class replace dev "$COMPLEX_IF" parent 1:1 classid 1:10 htb rate 20mbit ceil "$RATE" prio 1
	ns tc qdisc replace dev "$COMPLEX_IF" parent 1:20 handle 20: fq_codel
	ns tc qdisc replace dev "$COMPLEX_IF" parent 1:10 handle 10: fq_codel
	ns tc filter del dev "$COMPLEX_IF" parent 1: 2>/dev/null || true
	ns tc filter add dev "$COMPLEX_IF" parent 1: protocol ip handle "$MARK" fw flowid 1:10
	echo "backup-wan: up, $DEV ${ADDR%/*} -> $COMPLEX_GW, cap $RATE"
}

stop() {
	ns true 2>/dev/null || return 0
	ns tc qdisc del dev "$COMPLEX_IF" root 2>/dev/null || true
	unhook mangle PREROUTING -i "$DEV" -j MARK --set-mark "$MARK"
	unhook filter INPUT -i "$DEV" -j "$CHAIN_IN"
	unhook filter FORWARD -o "$DEV" -j "$CHAIN_FWD"
	unhook filter FORWARD -i "$DEV" -j "$CHAIN_FWD"
	for c in "$CHAIN_FWD" "$CHAIN_IN"; do nsipt -F "$c" 2>/dev/null && nsipt -X "$c"; done
	ns ip rule del iif "$DEV" lookup "$TABLE" priority "$PRIO" 2>/dev/null || true
	ns ip route flush table "$TABLE" 2>/dev/null || true
	ns ip link del "$DEV" 2>/dev/null || true
	echo "backup-wan: down"
}

status() {
	ns ip -br addr show dev "$DEV"
	ns ip rule show priority "$PRIO"
	ns ip route show table "$TABLE"
	nsipt -S "$CHAIN_FWD"
	nsipt -S "$CHAIN_IN"
	nsipt -S FORWARD
	nsipt -t mangle -S PREROUTING
	ns tc -s qdisc show dev "$DEV"
	ns tc -s class show dev "$COMPLEX_IF"
	ns tc filter show dev "$COMPLEX_IF"
}

case "${1:-}" in
start) start ;;
stop) stop ;;
status) status ;;
*)
	echo "usage: $0 start|stop|status" >&2
	exit 64
	;;
esac
