#!/bin/sh
# Put back every enabled static route in uci that the kernel lacks
# (docs/architecture/networking.md, "Sofia home router"). The routes are
# edited in LuCI, Network > Routing. When a route's options change, netifd
# adds the new route before it deletes the old one; the kernel refuses the add
# as a duplicate, and the delete then removes the route (2026-12-15: 10/8 was
# gone for a minute). The hotplug script 95-sofia-routes runs this after each
# interface update, cron runs it every minute, and provision.sh runs it once.
#
# provision.sh installs this as /usr/bin/sofia-routes.

for s in $(uci -q -X show network | sed -n 's/^network\.\([A-Za-z0-9_]*\)=route$/\1/p'); do
	[ "$(uci -q get "network.$s.disabled")" = 1 ] && continue
	target=$(uci -q get "network.$s.target")
	gw=$(uci -q get "network.$s.gateway")
	if [ -z "$target" ] || [ -z "$gw" ]; then continue; fi
	case "$target" in
	*/*) net=$target ;;
	*)
		mask=$(uci -q get "network.$s.netmask")
		PREFIX=32
		[ -n "$mask" ] && eval "$(ipcalc.sh "$target" "$mask" | grep '^PREFIX=')"
		net=$target/$PREFIX
		;;
	esac
	ip route show "$net" | grep -q " via $gw " && continue
	src=$(uci -q get "network.$s.source")
	if [ -n "$src" ]; then
		ip route replace "$net" via "$gw" proto static src "$src" || continue
	else
		ip route replace "$net" via "$gw" proto static || continue
	fi
	logger -t sofia-routes "put back $net via $gw"
	echo "route $net: put back"
done
