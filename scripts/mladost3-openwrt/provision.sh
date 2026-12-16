#!/bin/sh
# Settings on mladost3-openwrt that the repo keeps (ADR-0050).
#
# Sites route to each other without NAT, so Mladost 3 traffic reaches Sofia
# under each device's own address: the tunnel zone `vpn` does not masquerade.
# Until 2026-12-16 it did, and Sofia saw every Mladost 3 device as 10.3.2.7.
# The rest of the router's settings live in its own config, backed up weekly
# by scripts/router-config-backup.sh (docs/architecture/vpn.md, Mladost 3).
#
# Idempotent: a setting already right is left alone, and the firewall reloads
# only when one changed. A firewall reload restarts no interface.
#
# Run from the devvm, which reaches the router over the WireGuard tunnel:
#   scripts/mladost3-openwrt/provision.sh
# If the tunnel is down, the router answers SSH on its public address:
#   ROUTER=root@77.85.22.145 scripts/mladost3-openwrt/provision.sh
set -eu

ROUTER=${ROUTER:-root@192.168.3.1}
SSH_OPTS=${SSH_OPTS:-}

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$ROUTER" sh -s <<'REMOTE'
set -eu
zone=$(uci show firewall | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='vpn'$/\1/p")
[ -n "$zone" ] || { echo "ERROR firewall: no zone named vpn"; exit 1; }
if [ "$(uci -q get "firewall.$zone.masq")" != 0 ]; then
	uci set "firewall.$zone.masq=0"
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	echo "firewall: tunnel masquerade turned off"
else
	echo "firewall: tunnel masquerade off"
fi
# OpenWrt 23.05 runs firewall4: the live rule is in nftables, not iptables.
if nft list chain inet fw4 srcnat_vpn 2>/dev/null | grep -q masquerade; then
	echo "WARNING tunnel masquerade: on in nftables although uci says off"
else
	echo "tunnel masquerade: off in nftables"
fi
REMOTE
