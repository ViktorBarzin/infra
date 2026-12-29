# shellcheck shell=bash
# Verify checks for stacks/nextcloud (docs/runbooks/verify-jobs.md).
VERIFY_GROUP="chart"
VERIFY_NAMESPACES="nextcloud"
VERIFY_ALERTNAMES="^Nextcloud"

_status() {
  local ip out
  ip=$(traefik_ip)
  out=$(curl -sk --max-time 20 --resolve "nextcloud.viktorbarzin.me:443:$ip" https://nextcloud.viktorbarzin.me/status.php)
  echo "status.php: $out"
  # status.php answers 200 even in maintenance mode, so read the fields.
  [ "$(jq -r '.installed' <<<"$out")" = true ] &&
    [ "$(jq -r '.maintenance' <<<"$out")" = false ] &&
    [ "$(jq -r '.needsDbUpgrade' <<<"$out")" = false ]
}

# _office_redirect <host> <path> <want Location>: the office host answers 302
# to the given URL (Traefik redirectRegex, main.tf office_home / office_new).
_office_redirect() {
  local host=$1 path=$2 want=$3 ip got
  ip=$(traefik_ip)
  got=$(curl -sk -A "$VERIFY_UA" --max-time 20 -o /dev/null -w '%{http_code} %{redirect_url}' \
    --resolve "$host:443:$ip" "https://$host$path")
  echo "https://$host$path -> $got (want 302 $want)"
  [ "$got" = "302 $want" ]
}

verify_component() {
  check "nextcloud deployment converged" retry 300 10 workload_ready nextcloud deployment/nextcloud
  check "status.php: installed, not in maintenance, no pending DB upgrade" retry 300 20 _status
  check "login page renders" expect_ingress nextcloud.viktorbarzin.me /login '200'
  check "WebDAV asks for credentials (not 5xx)" expect_ingress nextcloud.viktorbarzin.me /remote.php/dav/ '401' -X PROPFIND
  check "docs. opens the Documents folder" _office_redirect docs.viktorbarzin.me / \
    'https://docs.viktorbarzin.me/apps/files/files?dir=/Documents'
  check "sheets. opens the Documents folder" _office_redirect sheets.viktorbarzin.me / \
    'https://sheets.viktorbarzin.me/apps/files/files?dir=/Documents'
  check "docs./new opens a new document" _office_redirect docs.viktorbarzin.me /new \
    'https://docs.viktorbarzin.me/apps/office_hosts/new?kind=docx'
  check "sheets./new opens a new spreadsheet" _office_redirect sheets.viktorbarzin.me /new \
    'https://sheets.viktorbarzin.me/apps/office_hosts/new?kind=xlsx'
  check "docs./home opens the Documents folder" _office_redirect docs.viktorbarzin.me /home \
    'https://docs.viktorbarzin.me/apps/files/files?dir=/Documents'
  check "sheets./home opens the Documents folder" _office_redirect sheets.viktorbarzin.me /home \
    'https://sheets.viktorbarzin.me/apps/files/files?dir=/Documents'
  check "no startup exceptions in the last 15m" expect_no_log_errors nextcloud app.kubernetes.io/name=nextcloud "Can't start|Fatal error|Uncaught"
}
