#!/bin/sh
# Run one site router's provision script from CI (.woodpecker/router-provision.yml)
# and push the result to the Pushgateway, job router-provision, one instance per
# router. The alerts RouterProvisionFailing, RouterProvisionStale,
# RouterProvisionReverted and RouterProvisionWarnings read it
# (stacks/monitoring/modules/monitoring/alert_rules/infrastructure-health.yaml).
#
#   sh scripts/ci/router-provision.sh sofia|london
#
# The script's output goes to the pipeline log, which anyone can read: the
# provision scripts print no key, password or token, and this file must not
# either.
set -eu

case "${1:-}" in
sofia) router=flint-sofia script=scripts/sofia-flint/provision.sh ;;
london) router=flint-london script=scripts/london-flint/provision.sh ;;
*)
	echo "usage: router-provision.sh sofia|london" >&2
	exit 64
	;;
esac

SA_TOKEN=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
export VAULT_ADDR=http://vault-active.vault.svc.cluster.local:8200
VAULT_TOKEN=$(curl -s -X POST "$VAULT_ADDR/v1/auth/kubernetes/login" \
	-d "{\"role\":\"ci\",\"jwt\":\"$SA_TOKEN\"}" | jq -r .auth.client_token)
if [ -z "$VAULT_TOKEN" ] || [ "$VAULT_TOKEN" = null ]; then
	echo "ERROR: Vault kubernetes login failed" >&2
	exit 1
fi
export VAULT_TOKEN

# Two keys: the routers accept router-provision@ci, the Proxmox host (which
# the Sofia script asks for its backup key) accepts CI's pve_ssh_key. The host
# keys are pinned in the repo, so a changed host key stops the run.
mkdir -p ~/.ssh
chmod 700 ~/.ssh
umask 077
# A key without its final newline fails with "error in libcrypto"; the
# pve_ssh_key field is stored without one, so add it back.
for k in router_provision_ssh_key:id_router pve_ssh_key:id_pve; do
	{ vault kv get -field=private_key "secret/woodpecker/${k%%:*}"; echo; } | sed '/^$/d' >~/.ssh/"${k#*:}"
done
cp scripts/ci/router-known-hosts ~/.ssh/known_hosts
cat >~/.ssh/config <<'CFG'
Host 192.168.1.127
	IdentityFile ~/.ssh/id_pve
Host *
	IdentityFile ~/.ssh/id_router
	StrictHostKeyChecking yes
	ConnectTimeout 15
CFG
umask 022

log=$(mktemp)
set +e
sh "$script" >"$log" 2>&1
status=$?
set -e
cat "$log"

# A "changed:" line on an hourly run means the router had moved away from the
# script: a firmware upgrade, a reset, or a change made on the router. After a
# push, changes are the point of the run, so only hourly runs count them.
changes=0
[ "${CI_PIPELINE_EVENT:-}" = cron ] && changes=$(grep -c '^changed:' "$log" || true)
warnings=$(grep -c 'WARNING' "$log" || true)
now=$(date +%s)
{
	echo "# TYPE router_provision_last_status gauge"
	echo "router_provision_last_status $status"
	echo "# TYPE router_provision_changes gauge"
	echo "router_provision_changes $changes"
	echo "# TYPE router_provision_warnings gauge"
	echo "router_provision_warnings $warnings"
	echo "# TYPE router_provision_last_run_timestamp gauge"
	echo "router_provision_last_run_timestamp $now"
	if [ "$status" = 0 ]; then
		echo "# TYPE router_provision_last_success_timestamp gauge"
		echo "router_provision_last_success_timestamp $now"
	fi
} >"$log.prom"
# A failed run leaves the last success time as it was: PUT would drop it, POST
# replaces only the series sent.
curl -s -m 10 --data-binary @"$log.prom" \
	"http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/router-provision/instance/$router" ||
	echo "WARNING: could not push to the Pushgateway"
echo "$router: exit $status, $changes changed, $warnings warnings"
exit "$status"
