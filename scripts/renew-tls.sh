#!/usr/bin/env sh

set -e

# Issues one certificate through Let's Encrypt's DNS challenge on Cloudflare.
# Defaults: the viktorbarzin.me wildcard into ./secrets. The renew-tls pipeline
# runs it a second time with CERT_NAME=ha-london.viktorbarzin.me,
# CERT_DOMAINS=ha-london.viktorbarzin.me and CERT_OUT=ha-london-tls for the
# certificate the ha-london Pi serves on the London LAN
# (docs/architecture/london-site.md, "Home Assistant on the London LAN").
CERT_NAME="${CERT_NAME:-viktorbarzin.me}"
CERT_DOMAINS="${CERT_DOMAINS:-viktorbarzin.me *.viktorbarzin.me}"
CERT_OUT="${CERT_OUT:-./secrets}"

export le_dir="/tmp/le/"
export config_dir="$le_dir/out/config"
export technitium_token="$TECHNITIUM_API_KEY"
export certbot_auth="$le_dir/certbot_auth.sh"
export certbot_cleanup="$le_dir/certbot_cleanup.sh"

mkdir $le_dir
echo "Creating $certbot_auth"
cat << EOF > $certbot_auth
#!/usr/bin/env sh
# Generate API token from DNS web console

# Create challenge TXT record

# TECHNITIUM
#API_TOKEN="$technitium_token"
# curl "http://technitium-web.technitium.svc.cluster.local:5380/api/zones/records/add?token=\$API_TOKEN&domain=_acme-challenge.\$CERTBOT_DOMAIN&type=TXT&ttl=60&text=\$CERTBOT_VALIDATION"

# CLOUDFLARE
curl https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/dns_records \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer $CLOUDFLARE_TOKEN" \
    -d "{
      \"comment\": \"certbot temporary challenge\",
      \"content\": \"\$CERTBOT_VALIDATION\",
      \"name\": \"_acme-challenge.\$CERTBOT_DOMAIN\",
      \"proxied\": false,
      \"ttl\": 60,
      \"type\": \"TXT\"
    }"


# Sleep to make sure the change has time to propagate from primary to secondary name servers
sleep 25
EOF

chmod 700 $certbot_auth


echo "Creating $certbot_cleanup"
cat << EOF > $certbot_cleanup
#!/usr/bin/env sh
# Generate API token from DNS web console

# Delete challenge TXT record

# TECHNIUM
#API_TOKEN="$technitium_token"
#curl "http://technitium-web.technitium.svc.cluster.local:5380/api/zones/records/delete?token=\$API_TOKEN&domain=_acme-challenge.\$CERTBOT_DOMAIN&type=TXT&text=\$CERTBOT_VALIDATION"

# CLOUDFLARE
curl https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/dns_records -H "Authorization: Bearer $CLOUDFLARE_TOKEN" | jq -r '.result[] | select(.name | contains("acme")) | .id' | while read -r record_id; do
    curl https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/dns_records/\$record_id \
        -X DELETE \
        -H "Authorization: Bearer $CLOUDFLARE_TOKEN"
done

EOF

chmod 700 $certbot_cleanup


echo "Cleaning up stale _acme-challenge TXT records from Cloudflare"
curl -s "https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/dns_records?type=TXT&name=_acme-challenge.viktorbarzin.me" \
    -H "Authorization: Bearer $CLOUDFLARE_TOKEN" | jq -r '.result[].id' | while read -r old_id; do
    echo "Deleting stale record $old_id"
    curl -s -X DELETE "https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/dns_records/$old_id" \
        -H "Authorization: Bearer $CLOUDFLARE_TOKEN" > /dev/null
done

echo "Executing certbot renew command"
# No globbing, so *.viktorbarzin.me reaches certbot as written.
set -f
domain_args=""
for d in $CERT_DOMAINS; do
    domain_args="$domain_args -d $d"
done
# shellcheck disable=SC2086 # domain_args is a list of arguments
certbot certonly --manual --preferred-challenges=dns --email me@viktorbarzin.me --server https://acme-v02.api.letsencrypt.org/directory --agree-tos --manual-auth-hook $certbot_auth --config-dir $config_dir --work-dir $le_dir/workdir --logs-dir $le_dir/logsdir --no-eff-email --manual-cleanup-hook $certbot_cleanup --key-type ecdsa --elliptic-curve secp384r1 --cert-name "$CERT_NAME" $domain_args
set +f

mkdir -p "$CERT_OUT"
cp --remove-destination "$config_dir/live/$CERT_NAME/fullchain.pem" "$CERT_OUT"
cp --remove-destination "$config_dir/live/$CERT_NAME/privkey.pem" "$CERT_OUT"


echo "Done renewing cert. Output certificates stored in $CERT_OUT"
ls "$CERT_OUT"
