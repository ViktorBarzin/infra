#!/bin/sh
# Hand household DNS to dnsmasq when AdGuard Home stops answering, and give it
# back when AdGuard Home answers again (docs/architecture/dns.md, "LAN Client").
#
# AdGuard Home (AGH) answers the household: GL's firewall redirects every
# lookup a LAN client sends to the Flint from port 53 to AGH on 3053. If AGH
# hangs or will not start, that redirect points at nothing and the house has no
# DNS. Stopping AGH alone does not help, because GL rebuilds the redirect from
# uci, so the watchdog turns AGH off the way GL's own page does
# (set_config, enabled false): GL then removes the redirect and puts dnsmasq's
# public upstreams back (9.9.9.9 and 1.1.1.2, from GL's DNS page).
#
# Every INTERVAL seconds it asks AGH for agh-watchdog.invalid, a name AGH
# answers itself (a rewrite in sofia-agh.yaml), so an outage of the internet
# line or of Technitium does not count. After MISSES misses in a row it turns
# AGH off and writes MARK; provision.sh leaves AGH off while MARK exists. Every
# RETRY seconds it then starts AGH by hand, without the redirect, and asks the
# same name; when AGH answers, it stops that copy, removes MARK and turns AGH
# on through GL again. Each switch is logged under the tag sofia-agh-watchdog
# ("failover: ..." and "failback: ..."), which the Loki alert
# FlintDnsFailover reads.
#
# MARK is in /tmp, so a reboot clears it; provision.sh then turns AGH on again
# within the hour, and if AGH is still broken the watchdog turns it off again.
#
# provision.sh installs this as /usr/bin/sofia-agh-watchdog, and the procd
# service sofia-agh-watchdog runs "sofia-agh-watchdog run". "step" does one
# check; the tests (sofia_agh_watchdog_test.py) call it with stand-ins for dig,
# uci, ubus, logger and AdGuardHome. Every setting can be set from the
# environment.

PORT=${PORT:-3053}
NAME=${NAME:-agh-watchdog.invalid}
INTERVAL=${INTERVAL:-10}
MISSES=${MISSES:-3}
RETRY=${RETRY:-120}
TRIAL_WAIT=${TRIAL_WAIT:-30}
STATE=${STATE:-/tmp/sofia-agh-watchdog}
MARK=${MARK:-/tmp/sofia-agh-failover}
AGH=${AGH:-/usr/bin/AdGuardHome}
TAG=sofia-agh-watchdog

answers() {
	[ "$(dig +short +time=2 +tries=1 @127.0.0.1 -p "$PORT" "$NAME" 2>/dev/null)" = 127.0.0.1 ]
}

agh_on() {
	[ "$(uci -q get adguardhome.config.enabled)" = 1 ] && [ "$(uci -q get adguardhome.config.dns_enabled)" = 1 ]
}

# set_agh true|false: what GL's AdGuard Home page does.
set_agh() {
	ubus call gl-session call "{\"module\":\"adguardhome\",\"func\":\"set_config\",\"params\":{\"enabled\":$1,\"dns_enabled\":$1}}" >/dev/null
}

# Start AGH by hand, with the redirect still off, and wait up to TRIAL_WAIT
# seconds for an answer. Its config, filters and port are the ones GL's
# service uses, which is stopped while MARK exists.
trial() {
	"$AGH" --glinet --no-check-update -c /etc/AdGuardHome/config.yaml -w /etc/AdGuardHome -l syslog >/dev/null 2>&1 &
	pid=$!
	ok=1
	waited=0
	while [ "$waited" -lt "$TRIAL_WAIT" ]; do
		sleep 2
		waited=$((waited + 2))
		if answers; then
			ok=0
			break
		fi
	done
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	return "$ok"
}

step() {
	now=$(date +%s)
	misses=$(cat "$STATE.misses" 2>/dev/null || echo 0)
	if [ -e "$MARK" ]; then
		if agh_on; then
			# Someone turned AGH on again (GL's page, or by hand).
			rm -f "$MARK" "$STATE.tried"
			echo 0 >"$STATE.misses"
			logger -t "$TAG" "failback: AdGuard Home was turned on outside the watchdog; watching it again"
			return 0
		fi
		tried=$(cat "$STATE.tried" 2>/dev/null || echo 0)
		[ $((now - tried)) -ge "$RETRY" ] || return 0
		echo "$now" >"$STATE.tried"
		if trial; then
			rm -f "$MARK" "$STATE.tried"
			echo 0 >"$STATE.misses"
			set_agh true
			logger -t "$TAG" "failback: AdGuard Home answers again; it handles household DNS again"
		fi
		return 0
	fi
	if ! agh_on || answers; then
		echo 0 >"$STATE.misses"
		return 0
	fi
	misses=$((misses + 1))
	echo "$misses" >"$STATE.misses"
	[ "$misses" -ge "$MISSES" ] || return 0
	date '+%Y-%m-%d %H:%M:%S %Z' >"$MARK"
	echo 0 >"$STATE.misses"
	# The first trial waits RETRY seconds, until GL has stopped its copy.
	echo "$now" >"$STATE.tried"
	set_agh false
	logger -t "$TAG" "failover: AdGuard Home missed $misses probes in a row; dnsmasq answers household DNS with public upstreams"
}

case "${1:-}" in
step) step ;;
run)
	rm -f "$STATE.misses" "$STATE.tried"
	while :; do
		step
		sleep "$INTERVAL"
	done
	;;
*)
	echo "usage: $0 run|step" >&2
	exit 2
	;;
esac
