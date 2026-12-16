#!/bin/sh
# Settings on the Valchedrym router (OpenWrt 21.02) that the repo keeps
# (ADR-0050).
#
# Sites route to each other without NAT, so devices see each other's real
# addresses. Two zones masqueraded until 2026-12-16: `vpn` (the WireGuard
# tunnel and tailscale0), so Sofia saw every Valchedrym device as 10.3.2.5,
# and `lan`, so the alarm and the video recorder saw every Sofia client as
# 192.168.0.1. Both are off. Traffic out tailscale0 keeps its own source NAT
# (uci firewall.@nat[0], "tailscale snat"), which this script leaves alone,
# and the port forwards keep fw3's reflection rules.
# The rest of the router's settings live in its own config
# (docs/architecture/vpn.md, Valchedrym).
#
# Idempotent: a setting already right is left alone, and the firewall reloads
# only when one changed. A firewall reload restarts no interface.
#
# Run from the devvm, which reaches the router over the WireGuard tunnel:
#   scripts/valchedrym-openwrt/provision.sh
# If the tunnel is down, dropbear also answers on the WAN address (dynamic,
# followed by valchedrym.ddns.net; key login only):
#   ROUTER=root@valchedrym.ddns.net scripts/valchedrym-openwrt/provision.sh
set -eu

ROUTER=${ROUTER:-root@192.168.0.1}
SSH_OPTS=${SSH_OPTS:-}

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" sh -s <<'REMOTE'
set -eu
changed=0
for name in vpn lan; do
	zone=$(uci show firewall | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='$name'$/\1/p")
	[ -n "$zone" ] || { echo "ERROR firewall: no zone named $name"; exit 1; }
	if [ "$(uci -q get "firewall.$zone.masq")" != 0 ]; then
		uci set "firewall.$zone.masq=0"
		changed=1
		echo "firewall: $name masquerade turned off"
	else
		echo "firewall: $name masquerade off"
	fi
done
if [ "$changed" = 1 ]; then
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
fi
# OpenWrt 21.02 runs fw3: the live rules are in iptables.
for name in vpn lan; do
	if iptables -t nat -S "zone_${name}_postrouting" | grep -q -- '-j MASQUERADE'; then
		echo "WARNING $name masquerade: on in the NAT table although uci says off"
	else
		echo "$name masquerade: off in the NAT table"
	fi
done
REMOTE
