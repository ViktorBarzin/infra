#!/usr/bin/env bash
# Builds the NAS power watchdog and deploys it with the boot watchdog's
# credentials (specs/008-host-boot, access.secrets). Run from the devvm with a
# Vault token:
#
#   scripts/server_safe_poweroff/deploy_to_nas.sh
#
# Writes to Administrator@nas:~/server-power-cycle/:
#   powercheck-armv8, synology_main.sh   the binary (linux/arm64) and the DSM task's script
#   boot-watchdog.key                    ssh key, Vault secret/boot-watchdog ssh_private_key
#   boot-watchdog.env                    SLACK_BOT_TOKEN (secret/viktor slack_bot_token),
#                                        FORGEJO_TOKEN (secret/boot-watchdog forgejo_token)
#   known_hosts                          the R730's ed25519 host key, read over the infra ssh
# The secret files are written with umask 077 (mode 600) from stdin, so no
# value is printed or passed as an argument. It also removes the retired
# restart watcher (restart_watch.sh, restart-watch.env, restart-watch.t0).
# The DSM task that runs synology_main.sh every 5 min is set in DSM, not here
# (docs/runbooks/proxmox-host-restart.md, "The NAS watchdog").
set -euo pipefail
cd "$(dirname "$0")"

NAS=${NAS:-Administrator@nas}
DIR=server-power-cycle # under the NAS user's home
PVE=${PVE:-root@192.168.1.127}

go test ./...
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o "$tmp/powercheck-armv8" .

# Read every value before touching the NAS, so a Vault error changes nothing.
key=$(vault kv get -field=ssh_private_key secret/boot-watchdog)
slack=$(vault kv get -field=slack_bot_token secret/viktor)
forgejo=$(vault kv get -field=forgejo_token secret/boot-watchdog)
hostkey=$(ssh -o BatchMode=yes "$PVE" cat /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $1, $2}')
[ -n "$key" ] && [ -n "$slack" ] && [ -n "$forgejo" ] && [ -n "$hostkey" ]

put() { # file: stdin -> ~/server-power-cycle/<file>, mode 600, replaced atomically
  ssh -o BatchMode=yes "$NAS" "umask 077 && cat > $DIR/.$1.tmp && mv $DIR/.$1.tmp $DIR/$1"
}
printf '%s\n' "$key" | put boot-watchdog.key
printf "SLACK_BOT_TOKEN='%s'\nFORGEJO_TOKEN='%s'\n" "$slack" "$forgejo" | put boot-watchdog.env
printf '192.168.1.127 %s\n' "$hostkey" | put known_hosts

rsync "$tmp/powercheck-armv8" synology_main.sh "$NAS:$DIR/"
ssh -o BatchMode=yes "$NAS" "rm -f $DIR/restart_watch.sh $DIR/restart-watch.env $DIR/restart-watch.t0"

# The key works and the wrapper answers.
ssh -o BatchMode=yes "$NAS" "cd $DIR && ssh -i boot-watchdog.key -o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile=known_hosts -o GlobalKnownHostsFile=/dev/null -o HostKeyAlgorithms=ssh-ed25519 -o StrictHostKeyChecking=yes -T root@192.168.1.127 boot-id"
echo "deployed"
