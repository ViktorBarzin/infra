#!/bin/sh
# Set the Sofia Flint up as the perimeter firewall: the HE IPv6 tunnel, the
# IPv6 link to OPNsense, the perimeter firewall rules and the block lists
# (CrowdSec bans, Feodo Tracker C2) with their exporter metrics
# (docs/architecture/networking.md, "IPv6 on the perimeter firewall";
# docs/plans/2026-12-15-sofia-perimeter-firewall.md).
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
# reservations) are left to the UI.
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

# ssh joins its arguments into one command line, so the key goes in quotes.
ssh -o BatchMode=yes "$ROUTER" sh -s -- "'$backup_key'" <<'EOF'
set -eu
keys=/etc/dropbear/authorized_keys
backup_line="command=\"sysupgrade -k -b - 2>/dev/null\",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty $1"
if ! grep -qxF "$backup_line" "$keys"; then
	{ grep -vF 'command="sysupgrade -k -b' "$keys" || true; echo "$backup_line"; } >"$keys.new"
	chmod 600 "$keys.new" && mv "$keys.new" "$keys"
	echo "backup key: pinned"
fi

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

# Firewall: the perimeter include, no IPv6 on the WAN, IPSec over IPv4 only.
changed=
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
for set in sofia_ban4 sofia_ban6 sofia_feodo; do
	echo "$set: $(ipset list -t $set | awk '/^Number of entries:/ { print $4 }') entries"
done
EOF
