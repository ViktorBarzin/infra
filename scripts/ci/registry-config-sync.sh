#!/bin/sh
# Ship the registry cache VM's declared files and restart what reads them.
#
# Run by .woodpecker/registry-config-sync.yml. The files are the ones
# playbooks/registry-cache.yml copies into /opt/registry, from the same
# directory, so the job and the playbook cannot disagree about what the box
# holds. The two configs that carry credentials (config-dockerhub.yml,
# config-ghcr-cloud.yml) are rendered from Vault by the playbook and are not
# touched here.
#
# Until 2026-12-29 this job shipped modules/docker-registry/*, the cloud-init
# seed for a rebuilt VM, which had fallen behind the playbook. On 2026-12-11 it
# wrote that docker-compose.yml over the playbook's, and the 2026-12-26 reboot
# brought the stack up without registry-ghcr-cloud: every Cloud App image pull
# answered 502 from then on (609 requests in three days) and fell back to
# ghcr.io.
#
# What restarts, and why only that:
#   docker-compose.yml   `docker compose up -d` recreates the services whose
#                        definition changed, after pulling their images
#   config-<x>.yml       recreate registry-<x>: each config is a single-file
#                        bind mount, so a running container keeps the old inode
#   nginx.conf           restart registry-nginx, same single-file mount; also
#                        after any recreate, because nginx resolves its
#                        upstreams once, at start
#   scripts              nothing; cron runs registry-maintenance.sh at 02:00
# A restart takes each node's mirror away for under a minute; every node lists
# the upstream registry as its fallback host (playbooks/k8s-node-tuning.yml).
#
# Requires: openssh-client, a key at ~/.ssh/id_ed25519 authorised for
# root@$REGISTRY_HOST, and $REGISTRY_HOST in ~/.ssh/known_hosts. Run from the
# repo root.

set -eu

REGISTRY_HOST="${REGISTRY_HOST:-10.0.20.10}"
SRC="${SRC:-playbooks/files/registry-cache}"
DIR=/opt/registry
CONFIGS="docker-compose.yml config-ghcr.yml config-quay.yml config-k8s.yml config-kyverno.yml config-private.yml nginx.conf"
SCRIPTS="cleanup-tags.sh expire-unscheduled.py fix-broken-blobs.sh registry-maintenance.sh"
PORTS="5000 5010 5020 5030 5040"

SSH_OPTS="-o BatchMode=yes -o ControlMaster=auto -o ControlPath=/tmp/registry-sync-%C -o ControlPersist=300"
SSH="ssh $SSH_OPTS root@$REGISTRY_HOST"
trap 'ssh $SSH_OPTS -O exit root@$REGISTRY_HOST 2>/dev/null || true' EXIT

# nginx_registry.conf is an unmounted copy of nginx.conf the playbook keeps
# beside it; it gets the same bytes.
src_of() { # host file name -> repo file name
    case "$1" in nginx_registry.conf) echo nginx.conf ;; *) echo "$1" ;; esac
}

echo "---diff---"
CHANGED=""
for f in $CONFIGS nginx_registry.conf $SCRIPTS; do
    $SSH "cat $DIR/$f" > /tmp/remote 2>/dev/null || : > /tmp/remote
    if cmp -s /tmp/remote "$SRC/$(src_of "$f")"; then
        echo "$f: unchanged"
    else
        diff -u /tmp/remote "$SRC/$(src_of "$f")" | head -120 || true
        CHANGED="$CHANGED $f"
    fi
done

# Copy beside the target and rename into place, so cron never runs a
# half-written script and a config is never read half-written.
put() { # host file name, mode
    scp $SSH_OPTS "$SRC/$(src_of "$1")" "root@$REGISTRY_HOST:$DIR/$1.new"
    # cleanup-tags.sh and fix-broken-blobs.sh are Python despite the name,
    # so the check goes by the first line.
    case "$(head -1 "$SRC/$(src_of "$1")")" in
        *python3*) check="&& python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' '$DIR/$1.new'" ;;
        *bash*) check="&& bash -n '$DIR/$1.new'" ;;
        *) check="" ;;
    esac
    $SSH "chmod $2 '$DIR/$1.new' $check && mv -f '$DIR/$1.new' '$DIR/$1'"
}

echo "---applying---"
COMPOSE=0
NGINX=0
RECREATE=""
for f in $CHANGED; do
    case " $SCRIPTS " in
        *" $f "*) put "$f" 0755 ;;
        *) put "$f" 0644 ;;
    esac
    case "$f" in
        docker-compose.yml) COMPOSE=1 ;;
        config-private.yml) ;; # registry-private is gone; nothing mounts it
        config-*.yml) svc="${f#config-}"; RECREATE="$RECREATE registry-${svc%.yml}" ;;
        nginx.conf) NGINX=1 ;;
    esac
    echo "$f: deployed"
done

echo "---restarting---"
if [ "$COMPOSE" = 1 ] || [ -n "$RECREATE" ]; then
    $SSH "cd $DIR && docker compose pull -q"
    if [ -n "$RECREATE" ]; then
        $SSH "cd $DIR && docker compose up -d --no-deps --force-recreate$RECREATE"
    fi
    # Recreates whatever else changed in the compose file; the services just
    # recreated above already match it and are left alone.
    $SSH "cd $DIR && docker compose up -d"
    NGINX=1
fi
if [ "$NGINX" = 1 ]; then
    $SSH "docker restart registry-nginx"
fi
[ -z "$CHANGED" ] && echo "nothing changed; nothing restarted"

# Each port's /healthz is a real manifest fetch through that cache (see
# nginx.conf), so a 200 means routing, the registry and its storage all work.
# nginx starts only once the registries report healthy, about 30 s after a
# recreate, hence the bounded wait.
echo "---verify---"
fail=0
for p in $PORTS; do
    n=0
    code=000
    while [ "$n" -lt 24 ]; do
        code=$($SSH "curl -s -o /dev/null -w '%{http_code}' --max-time 15 http://127.0.0.1:$p/healthz" || true)
        [ "$code" = 200 ] && break
        n=$((n + 1))
        sleep 5
    done
    echo ":$p /healthz $code"
    [ "$code" = 200 ] || fail=1
done
$SSH "docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}' | grep registry-"
exit "$fail"
