#!/bin/sh
# Fetch the raw address data phpipam_import.py reads, one file per Source in
# $1 (default /tmp/sources). The remote site routers are reached through the
# edge firewall (OPNsense since the 2026-11-10 cutover), the only host that can
# reach every one of them; its client key (pfSense's, carried over) is
# authorised on them. The Sofia Flint is reached directly.
# A fetch that fails leaves its file without the ---SECTION--- markers,
# and the importer then treats that Source as failed and leaves its rows alone.
#
# Usage: fetch_sources.sh [dir]   (PFSENSE=root@10.0.20.1 by default)
set -u
dir=${1:-/tmp/sources}
pf=${PFSENSE:-root@10.0.20.1}
mkdir -p "$dir"

# The OpenWrt site routers, by their LAN address.
for pair in london=192.168.8.1 valchedrym=192.168.0.1 mladost3=192.168.3.1; do
	site=${pair%%=*}
	router=${pair#*=}
	ssh -o ConnectTimeout=10 -o BatchMode=yes "$pf" \
		"timeout 20 ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o BatchMode=yes root@$router 'cat /tmp/dhcp.leases; echo; echo ---UCI---; uci -q show dhcp; echo; echo ---ARP---; cat /proc/net/arp'" \
		>"$dir/$site.txt" 2>"$dir/$site.err" || echo "fetch $site failed: $(tail -1 "$dir/$site.err")"
done

# The Sofia home router, a GL.iNet Flint 4 (OpenWrt), the home LAN's DHCP
# server. The cluster routes to it directly, so no hop. Its own key (Vault
# secret/viktor phpipam_flint_ssh_key) is pinned on the router to one
# read-only command, the single line in sofia_flint_dump.sh: leases,
# reservations, ARP, bridge table, Wi-Fi clients. The router runs the pinned
# copy whatever is sent; the line is sent anyway so the two stay comparable.
here=$(dirname "$0")
ssh -i /root/.ssh/id_flint -o IdentitiesOnly=yes -o ConnectTimeout=10 -o BatchMode=yes root@192.168.1.1 \
	"$(cat "$here/sofia_flint_dump.sh")" >"$dir/sofia-flint.txt" 2>"$dir/sofia-flint.err" ||
	echo "fetch sofia-flint failed: $(tail -1 "$dir/sofia-flint.err")"

# The firewall itself: Kea for VLANs 10/20/30, WireGuard, and the home LAN's
# ARP table. Ping every home address first: each probe makes the firewall ARP
# for it, so the table also lists devices with a fixed address that the Flint
# has not heard from lately. 64 at a time, one second each, about 4 s in all.
# OPNsense's root shell is csh, hence the script on stdin.
ssh -o ConnectTimeout=10 -o BatchMode=yes "$pf" sh -s >"$dir/sofia.txt" 2>"$dir/sofia.err" <<'EOF' || echo "fetch sofia failed: $(tail -1 "$dir/sofia.err")"
i=1
while [ $i -le 254 ]; do
	ping -c 1 -t 1 -q 192.168.1.$i >/dev/null 2>&1 &
	[ $((i % 64)) -eq 0 ] && wait
	i=$((i + 1))
done
wait
printf "\n---KEA_LEASES---\n"
cat /var/db/kea/kea-leases4.csv.2 /var/db/kea/kea-leases4.csv 2>/dev/null
printf "\n---KEA_CONF---\n"
cat /usr/local/etc/kea/kea-dhcp4.conf
printf "\n---ARP---\n"
arp -an
printf "\n---WG---\n"
wg show wg0 allowed-ips
EOF
exit 0
