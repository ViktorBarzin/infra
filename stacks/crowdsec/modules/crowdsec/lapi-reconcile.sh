# Runs inside a LAPI pod (sh -s, from the crowdsec-reconciler Deployment).
# The reconciler prepends OPNSENSE_AGENT_PASSWORD=..., JOURNALS_AGENT_PASSWORD=...,
# PODS_AGENT_PASSWORD=..., WEB_BOUNCER_KEY=..., WEB_MACHINE_ID=..., WEB_MACHINE_PASSWORD=...
# and HOME_IP=... on stdin, so the passwords never appear in a command line the
# Kubernetes API records, and the home address never appears in git.
# 0. Automatic decisions that hold the home address are deleted (see below).
# 1. Allowlist "trusted-infra" = exactly the values in /tmp/allowlist.txt
#    (value<TAB>comment per line, written by the CronJob before this runs),
#    plus the current IPv4 of each name in /tmp/allowlist-dns.txt
#    (name<TAB>comment). A name that does not resolve stops the run before
#    the list changes, so the address from the last good run stays.
# 2. The OPNsense edge firewall's agent is a registered machine.
# 3. The server journals agent (crowdsec-journals Deployment) is a registered machine.
# 4. The cluster log agent (crowdsec-agent-logs Deployment, agent.tf) is a registered machine "pods".
# 5. crowdsec-web's bouncer key and machine exist. The LAPI flush deletes a
#    bouncer 2 days after its last pull and a machine 2 days after its last
#    login, and crowdsec-web pulls only while someone has it open, so both
#    were gone by 2026-12-28 and the page answered 500 (LAPI 403).
set -eu
LIST=trusted-infra
WANT=/tmp/allowlist.txt

# The home address is never banned (Viktor, 2027-01-01; docs/runbooks/cloud.md,
# "CrowdSec and the home address"). The agents' postoverflow whitelists stop
# our scenarios from banning it (main.tf, crowdsec_home_never_ban_*). It is out
# of trusted-infra so detection still runs on it, so the LAPI would store what
# the Central API (CAPI), subscribed lists (lists) and our imports
# (cscli-import) say about it, and an agent without those whitelists (the
# OPNsense agent) could still ban it (crowdsec). Delete all four. --ip also
# matches a Range decision that holds the address. Manual cscli bans stay.
# First, so a DNS failure below cannot skip it.
[ -n "${HOME_IP:-}" ] || { echo "HOME_IP is empty" >&2; exit 1; }
for origin in CAPI lists cscli-import crowdsec; do
  out=$(cscli decisions delete --ip "$HOME_IP" --origin "$origin" 2>&1) || { echo "$out" >&2; exit 1; }
  n=$(printf '%s\n' "$out" | sed -n 's/.*msg="\([0-9]*\) decision(s) deleted".*/\1/p')
  echo "home address: ${n:-?} $origin decision(s) deleted"
done

if ! cscli allowlists inspect "$LIST" >/dev/null 2>&1; then
  cscli allowlists create "$LIST" -d "Our own addresses; LAPI never bans them (stacks/crowdsec lapi_allowlist)"
fi

dynamic=""
while IFS="$(printf '\t')" read -r name comment; do
  [ -n "$name" ] || continue
  ip=$(getent ahostsv4 "$name" | awk 'NR == 1 {print $1}')
  [ -n "$ip" ] || { echo "cannot resolve $name, allowlist left unchanged" >&2; exit 1; }
  printf '%s\t%s (%s)\n' "$ip" "$comment" "$name" >> "$WANT"
  dynamic="$dynamic $ip"
done < /tmp/allowlist-dns.txt

# -o raw columns: name,description,value,comment,...; the value is the third.
have=$(cscli allowlists inspect "$LIST" -o raw 2>/dev/null | awk -F, 'NR > 1 && $3 != "" {print $3}')
added=0
while IFS="$(printf '\t')" read -r value comment; do
  [ -n "$value" ] || continue
  if ! printf '%s\n' "$have" | grep -qxF "$value"; then
    cscli allowlists add "$LIST" "$value" -d "$comment" >/dev/null
    added=$((added + 1))
  fi
done < "$WANT"
removed=0
for value in $have; do
  if ! cut -f1 "$WANT" | grep -qxF "$value"; then
    cscli allowlists remove "$LIST" "$value" >/dev/null
    removed=$((removed + 1))
  fi
done
echo "allowlist $LIST: $(cut -f1 "$WANT" | grep -c .) wanted, $added added, $removed removed"
# A dynamic address can be banned before it reaches the list: clear it.
for ip in $dynamic; do
  cscli decisions delete --ip "$ip" >/dev/null 2>&1 || true
  echo "dynamic $ip allowlisted"
done

# --force keeps the password in step with Vault; -f /dev/null keeps cscli from
# writing credentials into this pod.
cscli machines add opnsense-edge --password "$OPNSENSE_AGENT_PASSWORD" --force -f /dev/null >/dev/null
echo "machine opnsense-edge registered"
cscli machines add journals --password "$JOURNALS_AGENT_PASSWORD" --force -f /dev/null >/dev/null
echo "machine journals registered"
cscli machines add pods --password "$PODS_AGENT_PASSWORD" --force -f /dev/null >/dev/null
echo "machine pods registered"
if ! cscli bouncers list -o raw | cut -d, -f1 | grep -qx crowdsec-web; then
  cscli bouncers add crowdsec-web --key "$WEB_BOUNCER_KEY" >/dev/null
  echo "bouncer crowdsec-web registered"
fi
cscli machines add "$WEB_MACHINE_ID" --password "$WEB_MACHINE_PASSWORD" --force -f /dev/null >/dev/null
echo "machine $WEB_MACHINE_ID registered"
