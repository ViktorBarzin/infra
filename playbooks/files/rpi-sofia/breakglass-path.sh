#!/bin/sh
# breakglass-path.sh apply|stop|status
#
# Sends rpi-sofia's tailscaled out the Vermont complex line, so the break-glass
# host reaches the Pi when the home router (the Flint) is down
# (docs/runbooks/breakglass-host.md, "Second way in: rpi-sofia").
#
# tailscaled marks its own sockets (control, DERP, WireGuard UDP) with
# 0x80000/0xff0000 and adds rule 5210 sending them to the main table, whose
# default route is the Flint. Rule 5200 here sends them to table 41 instead:
# into guestns over the veth pair. In guestns, packets from the host's veth
# address use table 41 too: the complex LAN and its gateway on eth0, where the
# existing MASQUERADE NATs them. Nothing else on the Pi changes: unmarked
# traffic keeps the Flint, and the camera DNAT, NETMAP alias and backup WAN
# keep their own routes.
set -eu

PREF_HOST=5200
PREF_NS=1041
TABLE=41
HOST_VETH=veth-host
HOST_ADDR=10.200.1.1
NS_ADDR=10.200.1.2
NS=guestns
NS_VETH=veth-guest
NS_UPLINK=eth0
COMPLEX_NET=192.168.1.0/24
COMPLEX_GW=192.168.1.1

ns() { ip netns exec "$NS" "$@"; }

apply() {
	ip route replace default via "$NS_ADDR" dev "$HOST_VETH" table "$TABLE"
	ip rule show pref "$PREF_HOST" | grep -q . ||
		ip rule add pref "$PREF_HOST" fwmark 0x80000/0xff0000 lookup "$TABLE"
	ns ip route replace "$COMPLEX_NET" dev "$NS_UPLINK" table "$TABLE"
	ns ip route replace default via "$COMPLEX_GW" dev "$NS_UPLINK" table "$TABLE"
	ns ip rule show pref "$PREF_NS" | grep -q . ||
		ns ip rule add pref "$PREF_NS" from "$HOST_ADDR" iif "$NS_VETH" lookup "$TABLE"
}

stop() {
	while ip rule del pref "$PREF_HOST" 2>/dev/null; do :; done
	ip route flush table "$TABLE" 2>/dev/null || true
	while ns ip rule del pref "$PREF_NS" 2>/dev/null; do :; done
	ns ip route flush table "$TABLE" 2>/dev/null || true
}

status() {
	echo "host rule: $(ip rule show pref "$PREF_HOST")"
	echo "host table $TABLE: $(ip route show table "$TABLE")"
	echo "guestns rule: $(ns ip rule show pref "$PREF_NS")"
	echo "guestns table $TABLE: $(ns ip route show table "$TABLE" | tr '\n' ';')"
	echo "marked route to 1.1.1.1: $(ip route get 1.1.1.1 mark 0x80000 | head -1)"
}

case "${1:-}" in
apply) apply ;;
stop) stop ;;
status) status ;;
*)
	echo "usage: $0 apply|stop|status" >&2
	exit 2
	;;
esac
