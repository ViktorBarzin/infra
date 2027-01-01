#!/usr/bin/env sh
# Serve Home Assistant on the London LAN at https://ha-london.viktorbarzin.me
# (docs/architecture/london-site.md, "Home Assistant on the London LAN").
#
# The London Flint answers ha-london.viktorbarzin.me with the Pi's address
# (scripts/london-flint/provision.sh), so London clients reach the Pi directly
# instead of going through Sofia's Traefik. On the Pi, HAOS's NGINX proxy
# add-on (core_nginx_proxy) ends TLS on 443 with a certificate for that one
# name and proxies to Home Assistant on 8123. Sofia's Traefik keeps using 8123.
#
# Usage: deploy.sh FULLCHAIN PRIVKEY
# The renew-tls pipeline runs it weekly with a fresh certificate; an admin can
# run it by hand. It is idempotent: the add-on is installed and configured
# only when it differs, and restarted only when its certificate or options
# changed. It ends by checking that 192.168.8.103:443 serves FULLCHAIN.
# Env: PI (default hassio@192.168.8.103), SSH_OPTS.
#
# Every ssh call has a connect timeout and keepalives: the Pi reboots on its
# own (Wi-Fi watchdog, hardware watchdog after a freeze), and an ssh session
# open across a reboot otherwise waits forever. On 2027-01-01 the first
# deploy hung for over 20 minutes that way, with the add-on never installed,
# and HaLondonLocalHttpsDown fired. Now a reboot fails the step within about
# a minute and the pipeline reports it.
set -eu

fullchain=$1
privkey=$2
PI=${PI:-hassio@192.168.8.103}
SSH_OPTS="-o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 ${SSH_OPTS:-}"

openssl x509 -noout -checkend 604800 -in "$fullchain" >/dev/null || {
	echo "ERROR: $fullchain expires within 7 days; not deploying it"
	exit 1
}

# shellcheck disable=SC2086 # SSH_OPTS is a list of options
ssh -o BatchMode=yes $SSH_OPTS "$PI" 'sudo -n sh -c "umask 077; mkdir -p /ssl/ha-london; cat > /ssl/ha-london/fullchain.pem.new"' <"$fullchain"
# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$PI" 'sudo -n sh -c "umask 077; cat > /ssl/ha-london/privkey.pem.new"' <"$privkey"

# shellcheck disable=SC2086
ssh -o BatchMode=yes $SSH_OPTS "$PI" 'sudo -n sh -s' <<'EOF'
set -eu
T=$(cat /run/s6/container_environment/SUPERVISOR_TOKEN)
api() { # METHOD PATH [JSON]
	curl -sf --connect-timeout 10 -m 900 -X "$1" -H "Authorization: Bearer $T" -H 'Content-Type: application/json' \
		${3:+--data "$3"} "http://supervisor$2"
}
slug=core_nginx_proxy
changed=0

cd /ssl/ha-london
for f in fullchain.pem privkey.pem; do
	if cmp -s "$f.new" "$f"; then
		rm "$f.new"
	else
		mv "$f.new" "$f"
		changed=1
		echo "changed: installed /ssl/ha-london/$f"
	fi
done

if [ "$(api GET /store/addons/$slug | jq -r .data.installed)" != true ]; then
	echo "changed: installing $slug (a few minutes on the Pi)"
	api POST /store/addons/$slug/install >/dev/null
	changed=1
fi

# Keep the add-on's own defaults and set only what this site needs.
# cloudflare off: clients arrive from the LAN, not through Cloudflare.
have=$(api GET /addons/$slug/info | jq -c .data.options)
want=$(printf '%s' "$have" | jq -c '.domain = "ha-london.viktorbarzin.me"
	| .certfile = "ha-london/fullchain.pem" | .keyfile = "ha-london/privkey.pem"
	| .cloudflare = false')
if [ "$have" != "$want" ]; then
	api POST /addons/$slug/options "{\"options\": $want}" >/dev/null
	changed=1
	echo "changed: $slug options"
fi
info=$(api GET /addons/$slug/info)
if [ "$(printf '%s' "$info" | jq -r .data.boot)" != auto ] || [ "$(printf '%s' "$info" | jq -r .data.watchdog)" != true ]; then
	api POST /addons/$slug/options '{"boot": "auto", "watchdog": true}' >/dev/null
	echo "changed: $slug starts at boot and is watched"
fi

if [ "$(api GET /addons/$slug/info | jq -r .data.state)" != started ]; then
	api POST /addons/$slug/start >/dev/null
	echo "changed: $slug started"
elif [ "$changed" = 1 ]; then
	api POST /addons/$slug/restart >/dev/null
	echo "changed: $slug restarted"
else
	echo "$slug: certificate and options unchanged"
fi
EOF

# The Pi must now serve exactly this certificate for the name.
want=$(openssl x509 -noout -fingerprint -sha256 -in "$fullchain")
i=0
until have=$(timeout 15 openssl s_client -connect 192.168.8.103:443 -servername ha-london.viktorbarzin.me </dev/null 2>/dev/null |
	openssl x509 -noout -fingerprint -sha256 2>/dev/null) && [ "$have" = "$want" ]; do
	i=$((i + 1))
	if [ "$i" -ge 30 ]; then
		echo "ERROR: 192.168.8.103:443 does not serve the new certificate after 150 s (${have:-no TLS answer})"
		exit 1
	fi
	sleep 5
done
code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' --resolve ha-london.viktorbarzin.me:443:192.168.8.103 https://ha-london.viktorbarzin.me/manifest.json)
[ "$code" = 200 ] || {
	echo "ERROR: https://ha-london.viktorbarzin.me/manifest.json on 192.168.8.103 answered $code"
	exit 1
}
echo "ha-london: 192.168.8.103:443 serves the certificate valid until $(openssl x509 -noout -enddate -in "$fullchain" | cut -d= -f2), Home Assistant answers 200"
