#!/bin/sh
# Test for files/upgrade-hook.sh, the entrypoint hooks that finish an image
# upgrade which stopped halfway. Runs the Nextcloud image that main.tf pins,
# with SQLite on a throwaway volume. Every start is a new container on that
# volume, the way a new pod mounts the same PVC.
#
# An upgrade is made by rewinding the version in version.php and config.php, so
# the entrypoint upgrades to the image's own version. A stop during the upgrade
# is made by a second pre-upgrade hook that turns maintenance mode on, as
# Nextcloud's Updater does first, and fails: the entrypoint exits with the new
# version.php copied and the database not yet upgraded, the state a probe kill
# or a rollout leaves.
#
#   sh stacks/nextcloud/files/upgrade-hook_test.sh
#
# No CI pipeline runs it (the infra repo has no shell-test job). Run it by
# hand before changing upgrade-hook.sh, and pass it to
# `homelab work land --verify-cmd`.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tag=$(sed -n '/depName=docker.io\/library\/nextcloud/{n;s/^ *default *= *"\([^"]*\)".*/\1/p;}' "$here/../main.tf")
[ -n "$tag" ] || { echo "FAIL: image tag not found in main.tf" >&2; exit 1; }
image=docker.io/library/nextcloud:$tag
hook=$here/upgrade-hook.sh
# Checked first: docker would create a missing bind-mount source as a directory.
[ -x "$hook" ] || { echo "FAIL: $hook missing or not executable" >&2; exit 1; }

name=nc-upgrade-hook-test-$$
vol=$name
work=$(mktemp -d)
cleanup() {
  docker ps -aq --filter "name=$name" | xargs -r docker rm -f >/dev/null
  docker volume rm -f "$vol" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# The stop: Updater's first step, then a failure.
cat > "$work/stop.sh" <<'EOF'
#!/bin/sh
php /var/www/html/occ maintenance:mode --on
echo "test: stopping the upgrade here"
exit 1
EOF
chmod 755 "$work/stop.sh"

fail() {
  echo "FAIL: $1" >&2
  docker logs "$name-$n" 2>&1 | tail -40 >&2 || true
  exit 1
}

# occ and sh against the volume, with no container running.
occ() { docker run --rm --user 33 -v "$vol:/var/www/html" --entrypoint php "$image" /var/www/html/occ "$@"; }
vsh() { docker run --rm --user 0 -v "$vol:/var/www/html" --entrypoint sh "$image" -c "$1"; }
status() { occ status --output=json | grep '^{'; }
field() { status | python3 -I -c "import json,sys; print(str(json.load(sys.stdin)['$1']).lower())"; }
marker() { vsh 'cat /var/www/html/config/.upgrade-in-progress 2>/dev/null || echo none'; }

# start [stop]: a new container with the three hooks (and the stop hook), until
# Apache answers or the container exits. Sets state to "ready" or "exited".
n=0
start() {
  n=$((n + 1))
  set -- "${1:-}"
  extra=
  [ "$1" = stop ] && extra="-v $work/stop.sh:/docker-entrypoint-hooks.d/pre-upgrade/zz-stop.sh:ro"
  # shellcheck disable=SC2086
  docker run -d --name "$name-$n" -v "$vol:/var/www/html" \
    -e SQLITE_DATABASE=nextcloud -e NEXTCLOUD_ADMIN_USER=admin \
    -e NEXTCLOUD_ADMIN_PASSWORD="test-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')" \
    -v "$hook:/docker-entrypoint-hooks.d/pre-upgrade/helm.sh:ro" \
    -v "$hook:/docker-entrypoint-hooks.d/post-upgrade/helm.sh:ro" \
    -v "$hook:/docker-entrypoint-hooks.d/before-starting/helm.sh:ro" \
    $extra "$image" >/dev/null
  i=0
  while [ "$i" -lt 300 ]; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$name-$n")" != true ]; then
      state=exited
      return
    fi
    if docker exec "$name-$n" php -r 'exit(@file_get_contents("http://localhost/status.php") === false ? 1 : 0);' 2>/dev/null; then
      docker rm -f "$name-$n" >/dev/null
      state=ready
      return
    fi
    sleep 2
    i=$((i + 1))
  done
  fail "container $name-$n neither answered nor exited in 600s"
}

# rewind: one patch step back in version.php, and in config.php unless told
# "file-only", so the next start runs the entrypoint's upgrade again. config.php
# goes first: a version.php older than config.php is a downgrade, and occ
# refuses to run at all then.
rewind() {
  cur=$(vsh "php -r 'require \"/var/www/html/version.php\"; echo implode(\".\", \$OC_Version);'")
  old=$(echo "$cur" | awk -F. '{ if ($4 > 0) $4 -= 1; else $3 -= 1; print $1 "." $2 "." $3 "." $4 }')
  if [ "${1:-}" != file-only ]; then
    occ config:system:set version --value="$old" >/dev/null || fail "could not set the config version to $old"
  fi
  vsh "sed -i 's/^\$OC_Version = array(.*);/\$OC_Version = array($(echo "$old" | tr . ,));/' /var/www/html/version.php"
}

expect() { # expect <maintenance> <needsDbUpgrade> <marker> <what>
  m=$(field maintenance) u=$(field needsDbUpgrade) k=$(marker)
  [ "$m $u $k" = "$1 $2 $3" ] ||
    fail "$4: want maintenance=$1 needsDbUpgrade=$2 marker=$3, got $m $u $k"
  echo "ok: $4"
}

docker volume create "$vol" >/dev/null
start; [ "$state" = ready ] || fail "fresh install did not start"
expect false false none "fresh install"

# 1. A normal upgrade leaves no marker and maintenance off.
rewind
start; [ "$state" = ready ] || fail "upgrade start did not come up"
expect false false none "normal upgrade"

# 2. The 2026-05-26 shape: the upgrade stops after maintenance went on. The
# next start skips the entrypoint's upgrade; the hook finishes it and turns
# maintenance off again.
rewind
start stop; [ "$state" = exited ] || fail "stop hook did not stop the entrypoint"
expect true true off "stopped upgrade leaves the stuck state"
start; [ "$state" = ready ] || fail "start after the stopped upgrade did not come up"
expect false false none "stopped upgrade finished on the next start"

# 3. A deliberate maintenance window (major-version hops) survives the resume.
occ maintenance:mode --on >/dev/null
rewind
start stop; [ "$state" = exited ] || fail "stop hook did not stop the entrypoint"
expect true true on "stopped upgrade during a maintenance window"
start; [ "$state" = ready ] || fail "start after the stopped upgrade did not come up"
expect true false none "maintenance window kept after the resume"
occ maintenance:mode --off >/dev/null

# 4. A stopped upgrade, then a newer image before a clean start: the second
# upgrade keeps the first one's marker, so maintenance still ends off.
rewind
start stop; [ "$state" = exited ] || fail "stop hook did not stop the entrypoint"
rewind file-only
start; [ "$state" = ready ] || fail "start with a newer image did not come up"
expect false false none "two upgrades in a row"

# 5. An app-only upgrade: the core is current, but an app's code is newer than
# its installed_version (a new eurooffice image mounted over custom_apps). The
# entrypoint runs no upgrade, and Nextcloud would answer "update needed" to
# every request; the before-starting hook runs it.
app=dashboard
want=$(occ config:app:get "$app" installed_version)
occ config:app:set "$app" installed_version --value=0.0.1 >/dev/null
[ "$(field needsDbUpgrade)" = true ] || fail "an older installed_version did not make an upgrade due"
start; [ "$state" = ready ] || fail "start with an app upgrade due did not come up"
expect false false none "app-only upgrade run on start"
got=$(occ config:app:get "$app" installed_version)
[ "$got" = "$want" ] || fail "app-only upgrade: want $app installed_version $want, got $got"
echo "ok: $app back at $want"

echo "PASS: upgrade-hook"
