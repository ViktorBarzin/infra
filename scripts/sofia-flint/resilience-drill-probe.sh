#!/bin/sh
# Client-side probes for the Sofia router resilience drill
# (docs/runbooks/home-resilience-drill.md). resilience-drill-ctl.sh copies
# this file to /tmp and starts it detached on hosts that survive every case:
#
#   household END_EPOCH LOG   on the Proxmox host 192.168.1.127, a home LAN
#                             client whose internet traffic fails over with the
#                             household (default route 192.168.1.1). Every 2 s:
#                             dig @192.168.1.1 for an internet, a .me and a
#                             .lan name, and an HTTPS request to Cloudflare's
#                             trace page, which also names the egress address.
#   breakglass END_EPOCH LOG  on the break-glass VM as user breakglass. Every
#                             5 s: ssh router true, ssh pve-selftest true.
#
# Each check runs in its own loop, so a slow check does not delay the others,
# and appends one line per try: "<epoch_ms> <check> ok|fail <ms> <detail>".
# The loops stop at END_EPOCH or when LOG.stop exists.
set -u

INET=${INET:-www.cloudflare.com}
ME=${ME:-viktorbarzin.me}
LAN=${LAN:-idrac.lan}
DNS=${DNS:-192.168.1.1}

ms() { date +%s%3N; }

emit() { echo "$1 $2 $3 $(($(ms) - $1)) $4" >>"$LOG"; }

running() { [ "$(date +%s)" -lt "$END" ] && [ ! -e "$LOG.stop" ]; }

# every SECS CHECK: run check_CHECK every SECS seconds until the end.
every() {
	while running; do
		t=$(ms)
		"check_$2" "$t"
		left=$(($1 * 1000 - ($(ms) - t)))
		[ "$left" -gt 0 ] && sleep "$((left / 1000)).$(printf '%03d' $((left % 1000)))"
	done
}

dns() {
	# +time=4: AdGuard Home answers a silent upstream after ~2 s, which a
	# client still counts as an answer.
	a=$(dig +short +time=4 +tries=1 @"$DNS" "$2" A 2>/dev/null | grep -E '^[0-9.]+$' | head -n 1)
	if [ -n "$a" ]; then emit "$1" "$3" ok "$a"; else emit "$1" "$3" fail -; fi
}
check_inet() { dns "$1" "$INET" dns-inet; }
check_me() { dns "$1" "$ME" dns-me; }
check_lan() { dns "$1" "$LAN" dns-lan; }

check_http() {
	# A fixed address, so a DNS failure does not count as an HTTP failure.
	ip=$(curl -sS --max-time 5 --resolve "$INET:443:$HTTP_IP" "https://$INET/cdn-cgi/trace" 2>/dev/null | sed -n 's/^ip=//p')
	if [ -n "$ip" ]; then emit "$1" http ok "egress=$ip"; else emit "$1" http fail -; fi
}

check_ssh_router() {
	if ssh -o BatchMode=yes -o ConnectTimeout=4 router true 2>/dev/null; then emit "$1" ssh-router ok -; else emit "$1" ssh-router fail -; fi
}
check_ssh_pve() {
	if ssh -o BatchMode=yes -o ConnectTimeout=4 pve-selftest true 2>/dev/null; then emit "$1" ssh-pve ok -; else emit "$1" ssh-pve fail -; fi
}

[ $# -eq 3 ] || {
	echo "usage: $0 household|breakglass END_EPOCH LOG" >&2
	exit 2
}
MODE=$1 END=$2 LOG=$3
rm -f "$LOG.stop"
echo "$(ms) start $MODE - 0 end=$END" >>"$LOG"
case "$MODE" in
household)
	HTTP_IP=$(dig +short +time=2 +tries=2 @"$DNS" "$INET" A | grep -E '^[0-9.]+$' | head -n 1)
	[ -n "$HTTP_IP" ] || {
		echo "cannot resolve $INET" >&2
		exit 1
	}
	every 2 inet &
	every 2 me &
	every 2 lan &
	every 2 http &
	;;
breakglass)
	every 5 ssh_router &
	every 5 ssh_pve &
	;;
*)
	echo "unknown mode $MODE" >&2
	exit 2
	;;
esac
wait
echo "$(ms) stop $MODE - 0 -" >>"$LOG"
