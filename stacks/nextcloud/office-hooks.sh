#!/bin/sh
# Nextcloud start hook for the office hosts (specs/012-office-hosts). main.tf
# appends it to files/upgrade-hook.sh as the chart's before-starting hook, so
# it runs after any unfinished upgrade is finished. The image entrypoint runs
# it as www-data on every container start, before Apache starts.
#
# It never stops the container: these settings matter only to the office hosts
# and Authentik sign-in, and the deployment is Recreate, so a failing start
# would take file sync, CalDAV and CardDAV down for everyone. The body runs in
# its own `sh -eu`; when it fails, the hook prints "office-hooks: FAILED" with
# the error on stderr and Nextcloud starts anyway, with password sign-in. The
# next start tries again.
#
# It converges three things and prints one line per change, or one line
# saying nothing changed:
#   1. the apps: user_oidc, installed from the app store only when missing,
#      and office_hosts (office_hosts_app/), the bare hosts' new-file page;
#   2. the user_oidc provider "Authentik" (authentik.tf holds the other side);
#   3. a Documents folder for each linked account, where the bare office hosts
#      create new files. A uid with no files folder yet (an account that never
#      signed in) is skipped with a warning; the next start after its first
#      sign-in makes the folder.
#
# Env (chart_values.yaml extraEnv): OFFICE_OIDC_CLIENT_ID and
# OFFICE_OIDC_DISCOVERY_URL from main.tf's locals, OFFICE_OIDC_CLIENT_SECRET
# from Secret nextcloud-oidc, OFFICE_LINKED_UIDS the space-separated linked Nextcloud uids
# from Vault secret/nextcloud#linked_accounts.
# The quoted heredoc runs in a separate shell, so set -e works inside it even
# though its exit status is tested here.
if ! sh -eu <<'OFFICE_HOOKS'

changes=0

occ() {
  php /var/www/html/occ --no-interaction "$@"
}

# An occ command that changes something: quiet when it works, its output on
# stderr when it fails.
occ_write() {
  if ! out=$(occ "$@" 2>&1); then
    printf '%s\n' "$out" >&2
    return 1
  fi
}

changed() {
  echo "office-hooks: $*"
  changes=$((changes + 1))
}

# 1. Apps: user_oidc from the app store, installed only when missing, and
# office_hosts, which the pod mounts from a ConfigMap (main.tf), so it only
# needs enabling.
apps=$(occ app:list --output=json)
app_state() {
  # shellcheck disable=SC2016 # PHP code, $ is PHP's
  printf '%s' "$apps" | php -r '
    $a = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
    $id = $argv[1];
    echo isset($a["enabled"][$id]) ? "enabled" : (isset($a["disabled"][$id]) ? "disabled" : "missing");' "$1"
}
case $(app_state user_oidc) in
  missing)
    occ_write app:install user_oidc
    changed "installed and enabled user_oidc"
    ;;
  disabled)
    occ_write app:enable user_oidc
    changed "enabled user_oidc"
    ;;
esac
if [ "$(app_state office_hosts)" != enabled ]; then
  occ_write app:enable office_hosts
  changed "enabled office_hosts"
fi

# 2. The provider. user_oidc:provider <identifier> with options creates the
# provider or updates the existing one with that identifier. The secret cannot
# be read back, so its sha256 is kept in app config office_hosts to tell
# whether it changed.
discovery=$OFFICE_OIDC_DISCOVERY_URL
scope="openid email profile nextcloud"
want=$(printf '%s\n' "$OFFICE_OIDC_CLIENT_ID" "$discovery" "$scope" nextcloud_uid 0 0)
secret_sha=$(printf '%s' "$OFFICE_OIDC_CLIENT_SECRET" | sha256sum | cut -d' ' -f1)

have=""
if provider=$(occ user_oidc:provider Authentik --output=json); then
  # shellcheck disable=SC2016 # PHP code, $ is PHP's
  have=$(printf '%s' "$provider" | php -r '
    $p = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
    $s = $p["settings"];
    echo implode("\n", [$p["clientId"], $p["discoveryEndpoint"], $p["scope"], $s["mappingUid"],
      $s["uniqueUid"] ? 1 : 0, $s["groupProvisioning"] ? 1 : 0]);')
fi
have_secret_sha=$(occ config:app:get office_hosts oidc_client_secret_sha256 --default-value=)

if [ "$have" != "$want" ] || [ "$have_secret_sha" != "$secret_sha" ]; then
  occ_write user_oidc:provider Authentik \
    --clientid="$OFFICE_OIDC_CLIENT_ID" \
    --clientsecret-env=OFFICE_OIDC_CLIENT_SECRET \
    --discoveryuri="$discovery" \
    --scope="$scope" \
    --mapping-uid=nextcloud_uid \
    --unique-uid=0 \
    --group-provisioning=0
  occ_write config:app:set office_hosts oidc_client_secret_sha256 --value="$secret_sha"
  changed "set user_oidc provider Authentik"
fi

# 3. Documents folders. Made on disk as www-data, then scanned into the file
# cache. Nextcloud makes <uid>/files at the account's first sign-in; until
# then the uid is skipped, since making it here would skip that setup.
datadir=$(occ config:system:get datadirectory)
for uid in $OFFICE_LINKED_UIDS; do
  dir="$datadir/$uid/files/Documents"
  if [ ! -d "$datadir/$uid/files" ]; then
    echo "office-hooks: warning: /$uid/files does not exist yet, Documents not made" >&2
  elif [ ! -d "$dir" ]; then
    mkdir "$dir"
    occ_write files:scan --path="/$uid/files/Documents"
    changed "created /$uid/files/Documents"
  fi
done

if [ "$changes" -eq 0 ]; then
  echo "office-hooks: nothing changed"
fi
OFFICE_HOOKS
then
  echo "office-hooks: FAILED, Nextcloud starts without the office settings; the error is above" >&2
fi
