#!/bin/sh
# Set the Sofia Flint up as the perimeter firewall: the HE IPv6 tunnel, the
# IPv6 link to OPNsense, the perimeter firewall rules and the block lists
# (CrowdSec bans and C2 blocks, Feodo Tracker C2) with their exporter metrics
# (docs/architecture/networking.md, "IPv6 on the perimeter firewall";
# docs/plans/2026-12-15-sofia-perimeter-firewall.md), the household DNS
# (AdGuard Home and its watchdog), the second syslog copy to the NAS, the
# transit link to OPNsense and the static routes over it, the kernel stall
# watchdog, the IPv4 port forwards (ADR-0049), the break-glass WireGuard
# (docs/runbooks/breakglass-ssh.md), the router on the tailscale.com tailnet
# (sofia-tailscale, docs/runbooks/breakglass-host.md), the backup WAN through
# rpi-sofia (secondwan on VLAN 40) and the SSH keys of the break-glass host
# and four restricted readers.
#
# Nothing runs it on a schedule (Router apply, GLOSSARY.md): an admin runs it
# from the devvm after landing a change to a file it installs, and after a GL
# firmware upgrade or a reset, with
#
#   homelab router apply sofia
#
# which runs this file from a fresh clone of infra master with the caller's
# Vault token and SSH key. It is idempotent: a run with nothing to repair
# changes nothing and prints its checks. Each line that reports a repair
# starts with "changed:". An upgrade drops opkg packages and /etc/rc.d boot
# links; sysupgrade.conf keeps the files listed here, and sofia-ipv6
# reinstalls kmod-sit by itself, so the tunnel comes back before anyone runs
# this again.
#
# A setting that a web UI can hold lives in that UI, and this script only
# checks it (docs/plans/2026-12-18-sofia-flint-settings-in-ui.md):
# - GL's UI: Wi-Fi, DHCP reservations, the DNS each subnet hands out, the port
#   forwards (page Port Forwarding, /etc/config/port_forward) and the DNS
#   upstreams (page DNS, manual). The forwards are checked against OPNsense's
#   list (playbooks/files/opnsense/nat_port_forwards.yml, entries with
#   public:), rendered by forwards.py; a difference is a WARNING.
# - LuCI (https://192.168.1.1:8443, installed from GL's page Advanced
#   Settings): the static routes (Network > Routing), UPnP and No-IP DDNS.
#   This script creates a route only when it is missing, as on a reset router,
#   and never changes one that exists.
# The rest stays here: the IPv6 tunnel, the perimeter rules, the block lists,
# the sysctls, the restricted SSH keys, AdGuard Home's settings (its own web
# UI edits config.yaml, and this script puts sofia-agh.yaml back), dnsmasq's
# per-domain servers, the
# 2.4 GHz broadcast-to-unicast key in the Wi-Fi driver's profile and the
# 2.4 GHz spatial reuse switch, and the transit interface and the break-glass
# WireGuard. LuCI could edit
# those only on its Interfaces page, which first converts GL's ifname options
# and restarts the network; never press Continue on that prompt.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROUTER=${ROUTER:-root@192.168.1.1}
# The transit link (ADR-0049): a second subnet on the untagged home LAN segment.
TRANSIT_OPNSENSE=172.31.255.2

# One run at a time: two runs would otherwise share the files in the router's
# /tmp. A lock older than 15 minutes is left over from a run that died. mkdir
# exits 1 on a held lock; ssh exits 255 when it cannot reach the router, which
# is a failure, not a skip.
rc=0
ssh -o BatchMode=yes "$ROUTER" 'find /tmp/provision.lock -maxdepth 0 -mmin +15 -exec rmdir {} \; 2>/dev/null; mkdir /tmp/provision.lock 2>/dev/null' || rc=$?
case $rc in
0) ;;
1) echo "skipped: another provision run holds /tmp/provision.lock on the router"; exit 0 ;;
*) echo "ERROR: cannot reach $ROUTER over SSH (exit $rc)" >&2; exit "$rc" ;;
esac
trap 'ssh -o BatchMode=yes "$ROUTER" rmdir /tmp/provision.lock' EXIT

# The weekly config backup (scripts/router-config-backup.sh on the PVE host)
# logs in with a key that can only run sysupgrade -b. Pin it here, and record
# this router's host key on the PVE host so the backup's BatchMode login works.
PVE=${PVE:-root@192.168.1.127}
backup_key=$(ssh -o BatchMode=yes "$PVE" cat /root/.ssh/id_router_backup.pub)
ssh -o BatchMode=yes "$PVE" "ssh-keygen -F 192.168.1.1 >/dev/null || ssh-keyscan -t ed25519 192.168.1.1 2>/dev/null >>/root/.ssh/known_hosts"

# The forwards GL's Port Forwarding page should hold: OPNsense's public
# entries, each to the same port on its transit address. None ends on the home
# LAN: break-glass SSH arrives over the break-glass WireGuard below. Rendered
# first, so a broken list stops the run.
FORWARDS_YML="$HERE/../../playbooks/files/opnsense/nat_port_forwards.yml"
python3 "$HERE/forwards.py" "$FORWARDS_YML" "$TRANSIT_OPNSENSE" >/dev/null

for f in sofia-ipv6.sh sofia-ipv6.init sofia-perimeter.firewall sofia-bans.sh sofia-bans.init sofia_blocklists.lua sofia-routes.sh sofia-routes.hotplug sofia-stall-watchdog.sh sofia-agh.yaml sofia-agh-watchdog.sh sofia-agh-watchdog.init sofia-agh-querylog.sh sofia-syslog-nas.init sofia-syslog-nas.lua sofia-tailscale.init sofia-tailscale.sh sofia-tailscale.kmwan sofia_kmwan.lua; do
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/$f" <"$HERE/$f"
done

# phpIPAM's importer (stacks/phpipam, ADR-0032) logs in with a key that can
# only run files/sofia_flint_dump.sh. The public half is derived from the
# private key in Vault, so nothing here can drift from what the importer holds.
phpipam_cmd=$(tr -d '\n' <"$HERE/../../stacks/phpipam/files/sofia_flint_dump.sh")
phpipam_pub=$(vault kv get -field=phpipam_flint_ssh_key secret/viktor | ssh-keygen -y -f /dev/stdin | cut -d' ' -f1,2)
printf 'command="%s",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s phpipam-import@k8s\n' "$phpipam_cmd" "$phpipam_pub" |
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-key-phpipam"
# Infra's Network view (stacks/infra-map) logs in once a day with a key that
# can only run files/sofia_flint_topology.sh: interfaces, Bridges, routes, the
# allowlisted uci options (no key, password or private key), ARP, leases and
# Wi-Fi clients. No ping sweep. The public half comes from Vault, as above.
inframap_cmd=$(tr -d '\n' <"$HERE/../../stacks/infra-map/files/sofia_flint_topology.sh")
inframap_pub=$(vault kv get -field=flint_ssh_key secret/infra-map | ssh-keygen -y -f /dev/stdin | cut -d' ' -f1,2)
printf 'command="%s",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s infra-map@k8s\n' "$inframap_cmd" "$inframap_pub" |
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-key-inframap"
# netsec's AdGuard Home collector (stacks/netsec, Deployment netsec-agh) logs
# in every 5 minutes with a key that can only run files/sofia_agh_querylog.sh:
# it reads AGH's query log a page at a time (docs/runbooks/network-ids.md,
# "AdGuard Home query log"). Vault holds the public half.
netsec_cmd=$(tr -d '\n' <"$HERE/../../stacks/netsec/files/sofia_agh_querylog.sh")
netsec_pub=$(vault kv get -field=agh_flint_ssh_pub secret/netsec | cut -d' ' -f1,2)
printf 'command="%s",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s netsec-agh@k8s\n' "$netsec_cmd" "$netsec_pub" |
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-key-netsec"
# The break-glass host (stacks/breakglass, docs/runbooks/breakglass-host.md)
# logs in as root over the tailnet, as `ssh router` on the host. A plain key:
# dropbear 2024.86 has no from= option, and the tailnet policy already lets
# only tag:breakglass reach the router.
breakglass_pub=$(vault kv get -field=router_root_ssh_public_key secret/breakglass | cut -d' ' -f1,2)
printf '%s breakglass-host->sofia-router-root\n' "$breakglass_pub" |
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-key-breakglass"

# Break-glass WireGuard (docs/runbooks/breakglass-ssh.md, "Break-glass
# WireGuard on the Flint"): the Flint's private key and each peer's public key
# live in Vault secret/viktor, fields sofia_breakglass_wg_*. One line per peer:
# name and tunnel address; add a peer here and its public key in Vault.
BREAKGLASS_PEERS="phone 172.31.254.2"
vault kv get -field=sofia_breakglass_wg_flint_private_key secret/viktor |
	ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/sofia-bgwg.key"
echo "$BREAKGLASS_PEERS" | while read -r name addr; do
	echo "$name $(vault kv get -field="sofia_breakglass_wg_${name}_public_key" secret/viktor) $addr"
done | ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/sofia-bgwg.peers"

# The router's tailnet auth key (stacks/breakglass, tailscale.tf): single-use,
# tagged tag:sofia-router. The router uses it only while it has no login
# (below); afterwards the key is spent and the node runs on its saved state.
vault kv get -field=sofia_router_authkey secret/breakglass |
	ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/sofia-ts.authkey"

# site-agent (infra ADR-0059, phase 2; scripts/site-agent/): it reports this
# router's leases and reservations to the Device registry and runs presence.
# The conf says manage, and the registry's site setting decides the rest:
# while /admin/sites has Sofia at observe, the agent adds no rule and writes
# no reservation; at manage it checks only connections a Sofia LAN device
# starts toward the homelab (log mode counts them, step 2) and keeps the
# reservations in sync. /etc/site-agent.force-log on the router keeps it in
# log whatever the registry says; this script never creates or removes it.
# Presence goes to a Mosquitto on this router, bridged out only to ha-sofia's
# broker (192.168.1.8:1883, the HAOS Mosquitto add-on, which also carries the
# Paradox alarm), and only the tracker topics. Secrets from Vault
# secret/wifi; each lands with umask 077.
SA_DIR="$HERE/../site-agent"
for f in site-agent.sh site-agent.init site-agent.hotplug site-agent.firewall; do
	ssh -o BatchMode=yes "$ROUTER" "cat > /tmp/$f" <"$SA_DIR/$f"
done
vault kv get -field=router_token_sofia secret/wifi | ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/site-agent.token"
mqtt_agent=$(vault kv get -field=mqtt_sofia_agent secret/wifi)
mqtt_bridge=$(vault kv get -field=mqtt_sofia_bridge secret/wifi)
printf -- '-u site-agent\n-P %s\n' "$mqtt_agent" | ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/site-agent.mqtt"
# Plain text: mosquitto-nossl is built without OpenSSL and compares the
# password file as written, so a PBKDF2 line never matches. Mode 600.
printf 'site-agent:%s\n' "$mqtt_agent" | ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/mosquitto.passwd"
# The bridge's password sits in mosquitto.conf, so the file is mode 600.
cat <<CONF | ssh -o BatchMode=yes "$ROUTER" "umask 077; cat > /tmp/mosquitto.conf"
# Written by scripts/sofia-flint/provision.sh. Presence trackers from
# site-agent, bridged out to ha-sofia's broker; nothing comes back in.
per_listener_settings false
allow_anonymous false
password_file /etc/mosquitto/passwd
persistence false
listener 1883 127.0.0.1

connection ha-sofia
address 192.168.1.8:1883
remote_username site-agent-sofia
remote_password $mqtt_bridge
remote_clientid site-agent-sofia
cleansession true
notifications false
topic homeassistant/device_tracker/kd/+/config out 1
topic devices/# out 1
CONF
unset mqtt_agent mqtt_bridge

# ssh joins its arguments into one command line, so the key goes in quotes.
ssh -o BatchMode=yes "$ROUTER" sh -s -- "'$backup_key'" <<'EOF'
set -eu
keys=/etc/dropbear/authorized_keys
# pin_key MARKER LINE: make LINE the only key line that contains MARKER.
pin_key() {
	if ! grep -qxF "$2" "$keys"; then
		{ grep -vF "$1" "$keys" || true; echo "$2"; } >"$keys.new"
		chmod 600 "$keys.new" && mv "$keys.new" "$keys"
		echo "changed: key $1 pinned"
	fi
}
pin_key 'command="sysupgrade -k -b' "command=\"sysupgrade -k -b - 2>/dev/null\",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty $1"
pin_key 'phpipam-import@k8s' "$(cat /tmp/sofia-key-phpipam)"
rm -f /tmp/sofia-key-phpipam
pin_key 'infra-map@k8s' "$(cat /tmp/sofia-key-inframap)"
rm -f /tmp/sofia-key-inframap
pin_key 'netsec-agh@k8s' "$(cat /tmp/sofia-key-netsec)"
rm -f /tmp/sofia-key-netsec
pin_key 'breakglass-host->sofia-router-root' "$(cat /tmp/sofia-key-breakglass)"
rm -f /tmp/sofia-key-breakglass
# CI's key, router-provision@ci, went with the hourly CI run of this script
# on 2026-12-28; nothing logs in with it any more.
if grep -qF 'router-provision@ci' "$keys"; then
	grep -vF 'router-provision@ci' "$keys" >"$keys.new" || true
	chmod 600 "$keys.new" && mv "$keys.new" "$keys"
	echo "changed: key router-provision@ci removed"
fi

# install SRC DEST [MODE]: move SRC into place if it differs, keep DEST over
# upgrades. MODE defaults to 755. installed lists what changed, so only those
# services restart.
installed=
install() {
	if ! cmp -s "$1" "$2"; then
		mv "$1" "$2"
		installed="$installed $2"
		echo "changed: installed $2"
	else
		rm -f "$1"
	fi
	chmod "${3:-755}" "$2"
	grep -qxF "$2" /etc/sysupgrade.conf || echo "$2" >>/etc/sysupgrade.conf
}

opkg list-installed | grep -q '^kmod-sit ' || { opkg update >/dev/null; opkg install kmod-sit 6in4; }

install /tmp/sofia-ipv6.sh /usr/bin/sofia-ipv6
install /tmp/sofia-ipv6.init /etc/init.d/sofia-ipv6
install /tmp/sofia-perimeter.firewall /etc/firewall.sofia-perimeter
install /tmp/sofia-bans.sh /usr/bin/sofia-bans
install /tmp/sofia-bans.init /etc/init.d/sofia-bans
install /tmp/sofia_blocklists.lua /usr/lib/lua/prometheus-collectors/sofia_blocklists.lua
install /tmp/sofia_kmwan.lua /usr/lib/lua/prometheus-collectors/sofia_kmwan.lua
install /tmp/sofia-routes.sh /usr/bin/sofia-routes
install /tmp/sofia-routes.hotplug /etc/hotplug.d/iface/95-sofia-routes
# The hotplug script repairs at once after an interface event; a plain network
# reload sends none, so cron runs the repair every minute as well.
cron_line='* * * * * /usr/bin/sofia-routes >/dev/null 2>&1'
if ! grep -qxF "$cron_line" /etc/crontabs/root 2>/dev/null; then
	echo "$cron_line" >>/etc/crontabs/root
	/etc/init.d/cron restart
	echo "changed: cron runs sofia-routes every minute"
fi
# A CPU stuck in GL's kernel module gl_sdk4_tertf drops a share of all
# traffic until a reboot (2026-12-22); the watchdog reboots on a stall of about
# 4 minutes (sofia-stall-watchdog.sh).
install /tmp/sofia-stall-watchdog.sh /usr/bin/sofia-stall-watchdog
install /tmp/sofia-agh-watchdog.sh /usr/bin/sofia-agh-watchdog
install /tmp/sofia-agh-watchdog.init /etc/init.d/sofia-agh-watchdog
install /tmp/sofia-agh-querylog.sh /usr/bin/sofia-agh-querylog
# A second syslog copy, to Log Center on the NAS: logd sends to one host only
# (system.log_ip, alloy-syslog in the cluster), which is down with the R730.
install /tmp/sofia-syslog-nas.init /etc/init.d/sofia-syslog-nas
mkdir -p /usr/libexec
install /tmp/sofia-syslog-nas.lua /usr/libexec/sofia-syslog-nas.lua 644
# Our own tailscaled (sofia-tailscale.init), not GL's Tailscale app. The state
# directory holds the node's login, so a firmware upgrade keeps it.
install /tmp/sofia-tailscale.init /etc/init.d/sofia-tailscale
install /tmp/sofia-tailscale.sh /usr/bin/sofia-tailscale
mkdir -p /etc/hotplug.d/kmwan
install /tmp/sofia-tailscale.kmwan /etc/hotplug.d/kmwan/50-sofia-tailscale
grep -qxF /etc/sofia-tailscale/ /etc/sysupgrade.conf || echo /etc/sofia-tailscale/ >>/etc/sysupgrade.conf
# GL's app stays off. Its init script only runs `tailscaled --cleanup` at boot
# while the app is off, and its hotplug script (19-tailscale-iface) does
# nothing while tailscale.settings.enabled is unset; set to 0 it runs that
# cleanup, which removes only the ts-* netfilter chains, and sofia-tailscale
# makes none. Turning the app on in GL's page would start a second node.
if /etc/init.d/tailscale enabled 2>/dev/null; then
	/etc/init.d/tailscale disable
	echo "changed: GL's tailscale init disabled at boot"
fi
[ "$(uci -q get tailscale.settings.enabled)" = 1 ] && echo "WARNING tailscale: GL's Tailscale app is on (tailscale.settings.enabled=1); turn it off in GL's page Applications > Tailscale, the router's node is sofia-tailscale"
cron_line='* * * * * /usr/bin/sofia-stall-watchdog >/dev/null 2>&1'
if ! grep -qxF "$cron_line" /etc/crontabs/root 2>/dev/null; then
	echo "$cron_line" >>/etc/crontabs/root
	/etc/init.d/cron restart
	echo "changed: cron runs sofia-stall-watchdog every minute"
fi

# missing SECTION: true when uci has no SECTION. The routes are LuCI's to
# edit; this script creates one only when it is not there.
missing() { ! uci -q get "$1" >/dev/null; }

# uset FLAG KEY VALUE: set a uci option, or a section type when KEY has no
# dot after the config name, and note a change in the variable FLAG.
uset() {
	[ "$(uci -q get "$2")" = "$3" ] || { uci set "$2=$3"; eval "$1=1"; }
}
# ulist FLAG KEY VALUE...: make a uci list hold exactly the VALUEs.
ulist() {
	flag=$1 key=$2
	shift 2
	[ "$(uci -q get "$key")" = "$*" ] && return 0
	uci -q delete "$key" || true
	for v in "$@"; do uci add_list "$key=$v"; done
	eval "$flag=1"
}

# The transit link to OPNsense (ADR-0049): 172.31.255.1/30 on br-lan, beside
# 192.168.1.1/24, as an interface of its own so GL's LAN page cannot drop it.
# OPNsense is 172.31.255.2. br-lan stays in the lan zone, so the firewall
# treats the transit like the rest of the LAN.
net_changed=
uset net_changed network.sofia_transit interface
uset net_changed network.sofia_transit.device br-lan
uset net_changed network.sofia_transit.proto static
uset net_changed network.sofia_transit.ipaddr 172.31.255.1
uset net_changed network.sofia_transit.netmask 255.255.255.252

# Routes to the networks behind OPNsense, over the transit link, and to the
# Vermont complex alias behind rpi-sofia (ADR-0035), which OPNsense reached
# through its old home LAN leg until ADR-0049. The Flint's own traffic to them
# (ban mirror pulls, DNS to Technitium, phpIPAM's view) must leave from
# 192.168.1.1, not 172.31.255.1: the ban mirror admits only 192.168.1.1/32,
# and Technitium's split horizon answers 192.168.1.0/24 with internal
# addresses. source pins it. A route sits on the interface whose subnet holds
# its gateway, so netifd adds it only once that address is up.
ROUTES="cluster 10.0.0.0/8 255.0.0.0 172.31.255.2 sofia_transit
valchedrym 192.168.0.0/24 255.255.255.0 172.31.255.2 sofia_transit
mladost3 192.168.3.0/24 255.255.255.0 172.31.255.2 sofia_transit
london 192.168.8.0/24 255.255.255.0 172.31.255.2 sofia_transit
london_guest 192.168.9.0/24 255.255.255.0 172.31.255.2 sofia_transit
london_lan 192.168.10.0/24 255.255.255.0 172.31.255.2 sofia_transit
vermont 10.77.1.0/24 255.255.255.0 192.168.1.10 lan"
while read -r name net mask gw iface; do
	s=network.sofia_rt_$name
	missing "$s" || continue
	uset net_changed "$s" route
	uset net_changed "$s.interface" "$iface"
	uset net_changed "$s.target" "${net%/*}"
	uset net_changed "$s.netmask" "$mask"
	uset net_changed "$s.gateway" "$gw"
	uset net_changed "$s.source" 192.168.1.1
done <<END
$ROUTES
END

# Backup WAN (docs/architecture/networking.md, "Backup WAN through
# rpi-sofia"): VLAN 40, tagged on the cable to rpi-sofia (switch0 port 1) next
# to the untagged home LAN, ends in the Pi's netns guestns, which NATs it out
# the Vermont complex's Prolan line (playbooks/rpi-sofia-netmap.yml). GL's
# interface secondwan, already a member of kmwan's failover (metric 15, ping
# tracking) and of the wan zone, is that VLAN: 172.31.255.5/30, gateway the
# Pi's 172.31.255.6. kmwan moves the router to it only while A1 is down, and
# sofia-perimeter lets only the home LAN and guest Wi-Fi out through it. GL's
# Multi-WAN page cannot pick a VLAN device, so this script owns the interface.
uset net_changed network.sofia_backupwan_vlan switch_vlan
uset net_changed network.sofia_backupwan_vlan.device switch0
uset net_changed network.sofia_backupwan_vlan.vlan 40
uset net_changed network.sofia_backupwan_vlan.ports '1t 5t'
uset net_changed network.secondwan.device eth1.40
uset net_changed network.secondwan.proto static
uset net_changed network.secondwan.ipaddr 172.31.255.5
uset net_changed network.secondwan.netmask 255.255.255.252
uset net_changed network.secondwan.gateway 172.31.255.6
# kmwan probes the backup line past the kernel's neighbour layer, so the ARP
# entry for the Pi looks unused. Each time the IPv4 neighbour table grows past
# gc_thresh1 (128), the neighbour GC deleted it; kmwan's probes then stayed in
# the router, it sends no ARP of its own, and secondwan went offline for 3 s
# about 40 times a day, each time clearing LAN conntrack entries (infra#352).
# netifd installs a neighbor section as a permanent entry, which the GC never
# deletes. The MAC is the Pi's USB Ethernet adapter (r8152, its eth1, which
# carries VLAN 40): a new adapter needs its MAC here, or the backup line stops
# (FlintSofiaBackupWanDown).
uset net_changed network.sofia_backupwan_gw neighbor
uset net_changed network.sofia_backupwan_gw.interface secondwan
uset net_changed network.sofia_backupwan_gw.ipaddr 172.31.255.6
uset net_changed network.sofia_backupwan_gw.mac 00:e0:4c:06:44:60

# Break-glass WireGuard: a netifd interface of its own, not GL's
# wireguard_server (that one takes 51820 and GL's UI rewrites it). UDP 51830
# ends on the Flint itself, so it works with OPNsense and the cluster down.
# Peers reach the home LAN (the Proxmox host's SSH on 22 and 52222) and the
# Flint; nothing is masqueraded, the LAN hosts route 172.31.254.0/24 back by
# their default route, the Flint.
uset net_changed network.bgwg interface
uset net_changed network.bgwg.proto wireguard
uset net_changed network.bgwg.private_key "$(cat /tmp/sofia-bgwg.key)"
uset net_changed network.bgwg.listen_port 51830
ulist net_changed network.bgwg.addresses 172.31.254.1/24
rm -f /tmp/sofia-bgwg.key
while read -r name pub addr; do
	s=network.bgwg_$name
	uset net_changed "$s" wireguard_bgwg
	uset net_changed "$s.description" "$name"
	uset net_changed "$s.public_key" "$pub"
	ulist net_changed "$s.allowed_ips" "$addr/32"
done </tmp/sofia-bgwg.peers
for s in $(uci show network | sed -n 's/^network\.\(bgwg_[A-Za-z0-9_]*\)=wireguard_bgwg$/\1/p'); do
	grep -q "^${s#bgwg_} " /tmp/sofia-bgwg.peers || { uci delete "network.$s"; net_changed=1; }
done
rm -f /tmp/sofia-bgwg.peers
if [ -n "$net_changed" ]; then
	uci commit network
	# Not /etc/init.d/network reload: that also reloads Wi-Fi.
	ubus call network reload
	echo "changed: network reloaded"
	sleep 2
fi
# netifd does not program the switch; the boot-time switch setup reads the
# switch_vlan above. Adding the VLAN live leaves VLAN 1 as it is.
if [ "$(echo $(swconfig dev switch0 vlan 40 get ports))" != "1t 5t" ]; then
	swconfig dev switch0 vlan 40 set ports '1t 5t'
	swconfig dev switch0 set apply
	echo "changed: switch0 carries VLAN 40 to rpi-sofia"
fi
# netifd installs a changed route before it deletes the old one; the kernel
# refuses the add as a duplicate, then the delete removes the route
# (2026-12-15: 10/8 was gone for a minute). sofia-routes puts back any uci
# route the kernel lacks; the hotplug script runs it after a LuCI edit too.
/usr/bin/sofia-routes

# No ICMP redirects from br-lan. A home host's packet for 10/8 comes in and
# goes out on br-lan, so Linux would tell the host to send to 172.31.255.2
# itself, and the reply would come back past the Flint, one-sided again.
# conf.all is 0 already, but the kernel sends when either all or the device
# says so; default covers a br-lan created after sysctl ran at boot.
sysctl_file=/etc/sysctl.d/90-sofia-transit.conf
printf 'net.ipv4.conf.default.send_redirects=0\nnet.ipv4.conf.br-lan.send_redirects=0\n' >/tmp/sofia-sysctl
if ! cmp -s /tmp/sofia-sysctl "$sysctl_file"; then
	mv /tmp/sofia-sysctl "$sysctl_file"
	echo "changed: installed $sysctl_file"
else
	rm -f /tmp/sofia-sysctl
fi
grep -qxF "$sysctl_file" /etc/sysupgrade.conf || echo "$sysctl_file" >>/etc/sysupgrade.conf
sysctl -q -p "$sysctl_file"

# 2.4 GHz: no broadcast-to-unicast copies (docs/runbooks/wifi-coverage-lighting.md).
# The driver's default, Bmc2UcEnable=1, copied every LAN broadcast, about 33 a
# second, into a unicast frame to each 2.4 GHz station. The front door lock
# then lost its Matter subscription about twice an hour and the ZigBee
# gateway dropped off Wi-Fi; with 0 on every BSS both ran 17.7 h without a
# drop (2026-12-18). No GL or LuCI page holds this key. GL keeps keys it does
# not know when it rewrites the profile, and sysupgrade keeps /etc/wireless/.
# wifi reload ignores the key: only a radio restart applies it, and that drops
# the 2.4 GHz clients for a few seconds, so it runs only when the line changes.
#
# 2.4 GHz: no spatial reuse (infra#325). With it on, the Flint transmits over
# other networks' traffic at reduced power, and the weakest stations miss its
# frames; the thermostats' ZigBee gateway (-73 dBm) then stopped hearing the
# router for hours at a time. No GL page holds sre_enable; wifi down/up renders
# it into the profile as SREnable.
dat=/etc/wireless/mediatek/mt7990.b0.dat
restart=
bmc="Bmc2UcEnable=$(awk -F= '$1 == "BssidNum" { s = "0"; for (i = 1; i < $2; i++) s = s ";0"; print s }' "$dat")"
if ! grep -qxF "$bmc" "$dat"; then
	sed -i '/^Bmc2UcEnable=/d' "$dat"
	echo "$bmc" >>"$dat"
	restart="broadcast-to-unicast off"
fi
if [ "$(uci -q get wireless.MT7990_1_1.sre_enable)" != 0 ]; then
	uci set wireless.MT7990_1_1.sre_enable=0
	uci commit wireless
	restart="${restart:+$restart, }spatial reuse off"
fi
if [ -n "$restart" ]; then
	wifi down MT7990.1.1
	sleep 3
	wifi up MT7990.1.1
	echo "changed: 2.4 GHz $restart, radio restarted"
fi
# The 2.4 GHz channel is in GL's Wi-Fi page: checked, not set. Channel 1
# overlaps a -60 dBm signal on channels 3-4, and other networks used 16% of
# its airtime against 4% for ours (2026-12-25, infra#325).
[ "$(uci -q get wireless.MT7990_1_1.channel)" = 11 ] || echo "WARNING wifi: 2.4 GHz is on channel '$(uci -q get wireless.MT7990_1_1.channel)'; set channel 11 in GL's Wi-Fi page (docs/runbooks/wifi-coverage-lighting.md)"

# Firewall: the perimeter include, no IPv6 on the WAN, IPSec over IPv4 only,
# the break-glass WireGuard zone.
changed=
uset changed firewall.sofia_bgwg zone
uset changed firewall.sofia_bgwg.name bgwg
ulist changed firewall.sofia_bgwg.network bgwg
uset changed firewall.sofia_bgwg.input ACCEPT
uset changed firewall.sofia_bgwg.output ACCEPT
uset changed firewall.sofia_bgwg.forward REJECT
uset changed firewall.sofia_bgwg_lan forwarding
uset changed firewall.sofia_bgwg_lan.src bgwg
uset changed firewall.sofia_bgwg_lan.dest lan
uset changed firewall.sofia_bgwg_in rule
uset changed firewall.sofia_bgwg_in.name Allow-Breakglass-WG
uset changed firewall.sofia_bgwg_in.src wan
uset changed firewall.sofia_bgwg_in.family ipv4
uset changed firewall.sofia_bgwg_in.proto udp
uset changed firewall.sofia_bgwg_in.dest_port 51830
uset changed firewall.sofia_bgwg_in.target ACCEPT
# The tailnet (sofia-tailscale, tun tailscale1): the break-glass host reaches
# the router and, through the subnet route, the home LAN; sofia-perimeter
# source-NATs that to 192.168.1.1. Nothing goes the other way, and nothing on
# the LAN reaches tailscaled's own UDP port.
uset changed firewall.sofia_tailnet zone
uset changed firewall.sofia_tailnet.name tailnet
ulist changed firewall.sofia_tailnet.device tailscale1
uset changed firewall.sofia_tailnet.input ACCEPT
uset changed firewall.sofia_tailnet.output ACCEPT
uset changed firewall.sofia_tailnet.forward REJECT
uset changed firewall.sofia_tailnet.mtu_fix 1
uset changed firewall.sofia_tailnet_lan forwarding
uset changed firewall.sofia_tailnet_lan.src tailnet
uset changed firewall.sofia_tailnet_lan.dest lan
uset changed firewall.sofia_lan_tailnet rule
uset changed firewall.sofia_lan_tailnet.name Block-LAN-to-tailnet
uset changed firewall.sofia_lan_tailnet.src lan
uset changed firewall.sofia_lan_tailnet.dest tailnet
uset changed firewall.sofia_lan_tailnet.proto all
uset changed firewall.sofia_lan_tailnet.target REJECT
uset changed firewall.sofia_lan_tsport rule
uset changed firewall.sofia_lan_tsport.name Block-LAN-to-tailscaled
uset changed firewall.sofia_lan_tsport.src lan
uset changed firewall.sofia_lan_tsport.proto udp
uset changed firewall.sofia_lan_tsport.dest_port 41642
uset changed firewall.sofia_lan_tsport.target DROP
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
	echo "changed: firewall reloaded"
else
	sh /etc/firewall.sofia-perimeter
fi

# Household DNS (docs/architecture/dns.md, "LAN Client"). DHCP hands out only
# the Flint. GL's AdGuard Home (AGH) answers the household: with AGH on and
# "handle client requests" (dns_enabled), GL redirects every lookup a client
# sends to the Flint from port 53 to AGH on 3053, so AGH sees and logs each
# device. Its settings are sofia-agh.yaml: no rate limit, Quad9 and
# Cloudflare's malware-blocking resolvers over DoH in parallel with a 2 s
# timeout, empty AAAA answers for public names and real ones for ours (the
# user rule; docs/architecture/dns.md says why), the OISD Big and StevenBlack
# lists, a query log of 5000 lookups in RAM and statistics in /tmp. .lan names and private reverse lookups go to
# dnsmasq (its leases); viktorbarzin.lan and viktorbarzin.me go to Technitium
# (10.0.20.201, on the R730) and fail with SERVFAIL when Technitium does not
# answer: AGH has no public fallback, whose NXDOMAIN for our names would be
# cached for a day. The household's internet must not depend on the R730:
# on 2026-12-26 it hung at boot for 5 h, Technitium was dnsmasq's first
# upstream under strict-order, the unanswered lookups filled all 150 of
# dnsmasq's forward slots, and the home had no DNS while the WAN was up.
# AGH's filter lists are on the flash (/etc/AdGuardHome/data/filters, about
# 7.5 MB, rewritten when a list changes, at most once a day); nothing else of
# AGH writes there.
#
# GL's set_config moves dnsmasq's upstreams from GL's DNS page to server_old
# and points dnsmasq at AGH (127.0.0.1#3053); turning AGH off puts them back.
# sofia-agh-watchdog turns AGH off when it stops answering, and writes
# /tmp/sofia-agh-failover; this script then leaves AGH off, and the watchdog
# turns it on again once it answers.
agh_conf=/etc/AdGuardHome/config.yaml
agh_mark=/tmp/sofia-agh-failover
agh_on=
if [ ! -x /usr/bin/AdGuardHome ]; then
	rm -f /tmp/sofia-agh.yaml
	echo "WARNING agh: /usr/bin/AdGuardHome is missing; install AdGuard Home from GL's Applications page"
else
	# GL's sysupgrade keeps config.yaml (/lib/upgrade/keep.d/adguardhome-conntrack).
	if ! cmp -s /tmp/sofia-agh.yaml "$agh_conf"; then
		mv /tmp/sofia-agh.yaml "$agh_conf"
		chmod 600 "$agh_conf"
		echo "changed: installed $agh_conf"
		if /etc/init.d/adguardhome running; then
			/etc/init.d/adguardhome restart
			echo "changed: AdGuard Home restarted"
		fi
	else
		rm -f /tmp/sofia-agh.yaml
	fi
	if [ -e "$agh_mark" ]; then
		echo "WARNING agh: sofia-agh-watchdog turned AdGuard Home off at $(cat "$agh_mark") because it stopped answering; dnsmasq answers with public upstreams until AGH answers again (logread -e sofia-agh-watchdog)"
	elif [ "$(uci -q get adguardhome.config.enabled)" != 1 ] || [ "$(uci -q get adguardhome.config.dns_enabled)" != 1 ]; then
		ubus call gl-session call '{"module":"adguardhome","func":"set_config","params":{"enabled":true,"dns_enabled":true}}' >/dev/null
		echo "changed: AdGuard Home turned on, handling client requests"
		sleep 5
	fi
	if [ "$(uci -q get adguardhome.config.enabled)" = 1 ]; then agh_on=1; fi
fi
# dnsmasq answers AGH's .lan names and private reverse lookups, and the whole
# household while AGH is off. Its viktorbarzin.lan and private reverse zones
# go to Technitium (GL's local=/lan/ would answer viktorbarzin.lan from the
# leases alone, boguspriv the reverse zones). These fail while the R730 is
# down; nothing on the internet needs them. They live in a servers file,
# because GL rewrites dnsmasq's own server list.
dhcp_changed=
servers=/etc/dnsmasq.servers
printf 'server=%s\n' /viktorbarzin.lan/10.0.20.201 /1.168.192.in-addr.arpa/10.0.20.201 /10.in-addr.arpa/10.0.20.201 >/tmp/dnsmasq.servers.new
if ! cmp -s /tmp/dnsmasq.servers.new "$servers"; then
	mv /tmp/dnsmasq.servers.new "$servers"
	dhcp_changed=1
	echo "changed: dnsmasq wrote $servers"
else
	rm -f /tmp/dnsmasq.servers.new
fi
grep -qxF "$servers" /etc/sysupgrade.conf || echo "$servers" >>/etc/sysupgrade.conf
# From 2026-12-16 to 2026-12-26 dnsmasq added each client's address as an EDNS
# Client Subnet /32 (add-subnet=32 in /etc/dnsmasq.conf), so Technitium could
# log the device. AGH's query log names the device now, and with the option
# dnsmasq cached no reply and sent private addresses to the public resolvers.
if grep -qxF add-subnet=32 /etc/dnsmasq.conf; then
	sed -i '/^add-subnet=32$/d' /etc/dnsmasq.conf
	dhcp_changed=1
	echo "changed: dnsmasq add-subnet=32 removed"
fi
# dhcp_set KEY VALUE: set a uci option, noting a change.
dhcp_set() {
	[ "$(uci -q get "$1")" = "$2" ] || { uci set "$1=$2"; dhcp_changed=1; }
}
dhcp_set 'dhcp.@dnsmasq[0].serversfile' "$servers"
dhcp_set 'dhcp.@dnsmasq[0].noresolv' 1
# Without strict-order dnsmasq asks the public resolver that answers fastest,
# and the other when one is silent.
dhcp_set 'dhcp.@dnsmasq[0].strictorder' 0
if [ -n "$dhcp_changed" ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq restart
	echo "changed: dnsmasq restarted"
fi
# GL's UI settings that the household DNS depends on: checked, not set.
# GL's DNS page holds DNS Server 1 9.9.9.9 and DNS Server 2 1.1.1.2; while AGH
# is on, GL keeps them in server_old and dnsmasq's server is AGH. Any upstream
# in 10.0.0.0/8, 172.31.255.0/30 or 192.168.1.0/24 sits on the R730 or behind
# OPNsense, which runs on it, and brings back the 2026-12-26 outage.
if [ -n "$agh_on" ]; then
	dns_up=$(uci -q get 'dhcp.@dnsmasq[0].server_old' || true)
	[ "$(uci -q get 'dhcp.@dnsmasq[0].server')" = 127.0.0.1#3053 ] || echo "WARNING dns: AdGuard Home is on, but dnsmasq's server is '$(uci -q get 'dhcp.@dnsmasq[0].server')', not 127.0.0.1#3053"
else
	dns_up=$(uci -q get 'dhcp.@dnsmasq[0].server' || true)
fi
case " $dns_up " in
*" 10."* | *" 172.31."* | *" 192.168.1."*)
	echo "WARNING dns: dnsmasq's upstreams are '$dns_up'; one of them is on the R730, so the household loses internet whenever the R730 is down while AdGuard Home is off. In GL's DNS page, mode Manual, set only public resolvers: DNS Server 1 9.9.9.9, DNS Server 2 1.1.1.2"
	;;
esac
[ -n "$dns_up" ] || echo "WARNING dns: GL's DNS page lists no upstreams; mode Manual, set DNS Server 1 9.9.9.9 and DNS Server 2 1.1.1.2"
if [ "$(uci -q get 'dhcp.@dnsmasq[0].rebind_protection')" = 1 ]; then
	echo "WARNING dns: rebind protection is on in GL's DNS page; it drops Technitium's internal answers"
fi
[ "$(uci -q get dhcp.lan.dhcp_option)" = 6,192.168.1.1 ] || echo "WARNING dns: the main subnet hands out '$(uci -q get dhcp.lan.dhcp_option)'; set DNS 192.168.1.1 in GL's page Network > LAN"

# LuCI's packages: a GL firmware upgrade removes them, the config stays.
for p in luci-base luci-app-upnp luci-app-ddns luci-proto-wireguard; do
	opkg list-installed | grep -q "^$p " || echo "WARNING luci: $p is not installed; install LuCI from GL's page Advanced Settings, then opkg install luci-app-upnp luci-app-ddns luci-proto-wireguard"
done
for svc in miniupnpd ddns; do
	/etc/init.d/$svc enabled || echo "WARNING $svc: not enabled at boot (/etc/init.d/$svc enable)"
done

# site-agent: Mosquitto for presence, the agent, its conf and its firewall
# include. The transit link to OPNsense is on br-lan, so the egress is br-lan
# and the jump matches only the homelab nets (SA_EGRESS_DST); 10.77.1.0/24
# goes via rpi-sofia, not the homelab, so it is a hole in them.
missing=
for p in libmosquitto-nossl mosquitto-nossl mosquitto-client-nossl; do
	opkg list-installed | grep -q "^$p " || missing="$missing $p"
done
if [ -n "$missing" ]; then
	opkg update >/dev/null
	# shellcheck disable=SC2086
	opkg install $missing
	installed="$installed /etc/mosquitto/packages"
	echo "changed: installed$missing"
fi
if [ "$(uci -q get mosquitto.owrt.use_uci)" = 1 ]; then
	uci set mosquitto.owrt.use_uci=0
	uci commit mosquitto
	installed="$installed /etc/mosquitto/uci"
	echo "changed: mosquitto reads /etc/mosquitto/mosquitto.conf"
fi
# Mosquitto reads both files only at start, so a change restarts it below.
cmp -s /tmp/mosquitto.conf /etc/mosquitto/mosquitto.conf || installed="$installed /etc/mosquitto/mosquitto.conf"
cmp -s /tmp/mosquitto.passwd /etc/mosquitto/passwd || installed="$installed /etc/mosquitto/passwd"
install /tmp/mosquitto.conf /etc/mosquitto/mosquitto.conf 600
install /tmp/mosquitto.passwd /etc/mosquitto/passwd 600
chown mosquitto:mosquitto /etc/mosquitto/mosquitto.conf /etc/mosquitto/passwd
mkdir -p /etc/hotplug.d/dhcp /etc/site-agent.mqtt
chmod 700 /etc/site-agent.mqtt
install /tmp/site-agent.sh /usr/bin/site-agent
install /tmp/site-agent.init /etc/init.d/site-agent
install /tmp/site-agent.hotplug /etc/hotplug.d/dhcp/90-site-agent 644
install /tmp/site-agent.firewall /etc/firewall.site-agent 755
install /tmp/site-agent.token /etc/site-agent.token 600
install /tmp/site-agent.mqtt /etc/site-agent.mqtt/mosquitto_pub 600
cat >/tmp/site-agent.conf <<'CONF'
SA_SITE=sofia
SA_URL=https://wifi.viktorbarzin.me
SA_MANAGE=manage
SA_EGRESS=br-lan
SA_LAN_CIDR=192.168.1.0/24
SA_HOMELAB_NETS="10.0.0.0/8 172.31.255.2/32 192.168.0.0/24 192.168.3.0/24 192.168.8.0/24 192.168.9.0/24 192.168.10.0/24"
SA_EGRESS_DST="$SA_HOMELAB_NETS !10.77.1.0/24"
SA_PRESENCE=1
SA_MQTT_HOST=127.0.0.1
CONF
install /tmp/site-agent.conf /etc/site-agent.conf 644
for f in /etc/site-agent.state /etc/site-agent.presence /etc/site-agent.mqtt/ /etc/site-agent.hosts /etc/site-agent.force-log; do
	grep -qxF "$f" /etc/sysupgrade.conf || echo "$f" >>/etc/sysupgrade.conf
done
# The include rebuilds the agent's rules after every firewall reload; with
# the site at observe it removes them. No reload here: the agent builds its
# rules itself when it starts.
if [ "$(uci -q get firewall.site_agent.path)" != /etc/firewall.site-agent ]; then
	uci set firewall.site_agent=include
	uci set firewall.site_agent.type='script'
	uci set firewall.site_agent.path='/etc/firewall.site-agent'
	uci set firewall.site_agent.reload='1'
	uci commit firewall
	echo "changed: firewall include /etc/firewall.site-agent"
fi

# A service restarts only when one of its files changed, and starts when it
# is not running, as after a firmware upgrade.
for svc in sofia-ipv6 sofia-bans sofia-agh-watchdog sofia-syslog-nas sofia-tailscale mosquitto site-agent; do
	/etc/init.d/$svc enabled || { /etc/init.d/$svc enable; echo "changed: $svc enabled at boot"; }
	for l in /etc/rc.d/S[0-9][0-9]$svc; do
		if [ -e "$l" ]; then grep -qxF "$l" /etc/sysupgrade.conf || echo "$l" >>/etc/sysupgrade.conf; fi
	done
	if ! /etc/init.d/$svc running; then
		/etc/init.d/$svc start
		echo "changed: $svc started"
	else
		case "$installed" in *"/$svc"*)
			/etc/init.d/$svc restart
			echo "changed: $svc restarted"
			# A stale proto-41 entry from the old tunnel would swallow HE's replies.
			[ $svc = sofia-ipv6 ] && { conntrack -D -p 41 >/dev/null 2>&1 || true; }
			;;
		esac
	fi
done
# The tailnet login: only while tailscaled has none, as on a new or reset
# router. With a saved login this leaves tailscaled alone and only checks it.
ts_state=
for i in 1 2 3 4 5 6 7 8 9 10; do
	ts_state=$(sofia-tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)
	case "$ts_state" in '' | NoState) sleep 1 ;; *) break ;; esac
done
if [ "$ts_state" = NeedsLogin ]; then
	if timeout 60 sofia-tailscale up --auth-key=file:/tmp/sofia-ts.authkey --hostname=sofia-router \
		--advertise-tags=tag:sofia-router --advertise-routes=192.168.1.0/24 \
		--accept-routes=false --accept-dns=false --netfilter-mode=off >/dev/null 2>&1; then
		echo "changed: tailscale logged in as sofia-router"
	else
		echo "WARNING tailscale: login failed; the auth key in Vault secret/breakglass sofia_router_authkey may be spent or expired (docs/runbooks/breakglass-host.md)"
	fi
fi
rm -f /tmp/sofia-ts.authkey
case "$installed" in *sofia_blocklists.lua* | *sofia_kmwan.lua*)
	/etc/init.d/prometheus-node-exporter-lua restart
	echo "changed: node exporter restarted"
	;;
esac

sleep 3
ip -6 addr show dev he6 | grep -q 'inet6 2001:470:6e:43d::2/64' && echo "he6: up" || echo "WARNING: he6 has no address"
ping6 -c 2 -W 2 2001:470:6e:43d::1 >/dev/null 2>&1 && echo "HE: answers" || echo "WARNING: HE does not answer"
[ "$(wg show bgwg listen-port 2>/dev/null)" = 51830 ] && echo "bgwg: listening on 51830, $(wg show bgwg peers | wc -l) peers" || echo "WARNING: bgwg is not listening on 51830"
ip route get 10.0.20.1 | grep -q 'via 172.31.255.2 dev br-lan src 192.168.1.1 ' && echo "routes: own traffic to 10/8 goes over the transit link from 192.168.1.1" || echo "WARNING routes: $(ip route get 10.0.20.1 | head -1)"
ping -c 1 -W 2 172.31.255.2 >/dev/null 2>&1 && echo "transit: OPNsense answers on 172.31.255.2" || echo "WARNING transit: 172.31.255.2 does not answer"
# The backup WAN: the Pi answers on the VLAN, and kmwan tracks the line.
ping -c 1 -W 2 172.31.255.6 >/dev/null 2>&1 && echo "backup wan: rpi-sofia answers on 172.31.255.6" || echo "WARNING backup wan: rpi-sofia does not answer on 172.31.255.6 (backup-wan.service on the Pi)"
bwan=$(sed -n 's/^secondwan://p' /proc/gl-kmwan/config 2>/dev/null)
[ "$bwan" = online ] && echo "backup wan: kmwan sees secondwan online" || echo "WARNING backup wan: kmwan sees secondwan '$bwan', not online (/proc/gl-kmwan/config, /proc/gl-kmwan/status)"
ip neigh show 172.31.255.6 dev eth1.40 | grep -q PERMANENT && echo "backup wan: the ARP entry for rpi-sofia is permanent" || echo "WARNING backup wan: the ARP entry for 172.31.255.6 is not permanent: $(ip neigh show 172.31.255.6 dev eth1.40) (network.sofia_backupwan_gw, infra#352)"
for set in sofia_ban4 sofia_ban6 sofia_c2 sofia_c2_6 sofia_feodo; do
	echo "$set: $(ipset list -t $set | awk '/^Number of entries:/ { print $4 }') entries"
done
# The tailnet node: logged in, the route approved, the preferences this
# script logs in with.
ts_json=$(sofia-tailscale status --json 2>/dev/null || true)
ts_prefs=$(sofia-tailscale debug prefs 2>/dev/null || true)
ts_ip=$(echo "$ts_json" | jsonfilter -e '@.Self.TailscaleIPs[0]' 2>/dev/null || true)
ts_route=$(echo "$ts_json" | jsonfilter -e '@.Self.PrimaryRoutes[*]' 2>/dev/null || true)
if [ "$(echo "$ts_json" | jsonfilter -e '@.BackendState' 2>/dev/null)" = Running ] && [ "$ts_route" = 192.168.1.0/24 ]; then
	echo "tailscale: sofia-router $ts_ip, route 192.168.1.0/24 approved"
else
	echo "WARNING tailscale: state '$(echo "$ts_json" | jsonfilter -e '@.BackendState' 2>/dev/null)', primary routes '$ts_route' (sofia-tailscale status)"
fi
for want in '@.RouteAll=false' '@.CorpDNS=false' '@.NetfilterMode=0' '@.AdvertiseRoutes[0]=192.168.1.0/24'; do
	[ "$(echo "$ts_prefs" | jsonfilter -e "${want%=*}" 2>/dev/null)" = "${want#*=}" ] ||
		echo "WARNING tailscale: preference ${want%=*} is '$(echo "$ts_prefs" | jsonfilter -e "${want%=*}" 2>/dev/null)', want ${want#*=} (sofia-tailscale debug prefs)"
done
# site-agent: running and synced at least once, and its jumps fit its mode:
# observe none, log and enforce exactly one (site-agent status says
# rule-mismatch otherwise). A restart above may still be rebuilding, so wait.
if /usr/bin/site-agent alive && [ -s /etc/site-agent.state ]; then
	i=0
	sa_status=$(/usr/bin/site-agent status 2>/dev/null || true)
	while [ "$i" -lt 15 ] && case " $sa_status " in *" rule-mismatch "*) true ;; *) false ;; esac; do
		sleep 1
		i=$((i + 1))
		sa_status=$(/usr/bin/site-agent status 2>/dev/null || true)
	done
	case " $sa_status " in
	*" rule-mismatch "*) echo "WARNING site-agent: $sa_status; observe needs no jump, log and enforce exactly one (iptables -S forwarding_lan_rule; logread -e site-agent)" ;;
	*" mode="*) echo "site-agent: $sa_status" ;;
	*) echo "WARNING site-agent: no status (site-agent status; logread -e site-agent)" ;;
	esac
else
	echo "WARNING site-agent: not running or never synced (logread -e site-agent)"
fi
if pgrep -x mosquitto >/dev/null; then
	echo "mosquitto: running, bridged out to ha-sofia"
else
	echo "WARNING mosquitto: not running (logread -e mosquitto)"
fi
# Canary: a name only Technitium knows.
if [ "$(dig +short +time=2 +tries=2 @127.0.0.1 idrac.viktorbarzin.lan | tail -1)" = 192.168.1.4 ]; then
	echo "dnsmasq: viktorbarzin.lan resolves via Technitium"
else
	echo "WARNING dnsmasq: idrac.viktorbarzin.lan does not resolve via Technitium"
fi
# Canaries through AGH, as a household device asks: a Technitium name and an
# ad name from the block lists.
if [ -n "$agh_on" ]; then
	a=$(dig +short +time=2 +tries=2 @127.0.0.1 -p 3053 idrac.viktorbarzin.lan | tail -1)
	b=$(dig +short +time=2 +tries=2 @127.0.0.1 -p 3053 doubleclick.net | tail -1)
	if [ "$a" = 192.168.1.4 ] && [ "$b" = 0.0.0.0 ]; then
		echo "agh: answers viktorbarzin.lan via Technitium and blocks doubleclick.net"
	else
		echo "WARNING agh: idrac.viktorbarzin.lan gave '$a' (want 192.168.1.4), doubleclick.net gave '$b' (want 0.0.0.0)"
	fi
fi
EOF

# Port forwards: GL's Port Forwarding page against the list (ADR-0049).
ssh -o BatchMode=yes "$ROUTER" 'uci -q show firewall; uci -q -X show port_forward' |
	python3 "$HERE/forwards.py" check "$FORWARDS_YML" "$TRANSIT_OPNSENSE"
