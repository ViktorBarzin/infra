#!/usr/bin/env bash
# Checks stacks/ha-fleet-backups, the HA fleet's backup store, offline:
#
#   1. tests/ha-fleet-backups/fleet_auth_test.py: files/fleet_auth.py as
#      rclone's --auth-proxy runs it. Site logins site-<slug>-v<N> root at
#      their own folder (backup.own-folder) or at golden/; a wrong password,
#      a revoked version and admin outside /all/ are refused, the next
#      version works (backup.own-login); no secret reaches stderr.
#   2. tests/ha-fleet-backups/store_test.py, against the pinned images in
#      docker: Garage with the app bucket and a key that does not own it,
#      and the three fronts as the pod runs them (files/serve.sh). A new
#      Site's root answers PROPFIND 207, a Site reads and writes only its
#      folder, golden/ is readable by Site logins and writable only through
#      /all/ (golden.private), 24 Sites upload at once within the sites
#      front's memory limit (backup.nightly-full), a write past the quota
#      answers 405 (backup.quota).
#   3. Static: the bucket in stacks/garage has quota_gib = 10, the record is
#      DNS-only, the Vault write is guarded, every pod-owning resource carries
#      KYVERNO_LIFECYCLE_V1.
#
# Needs python3 (stdlib) and docker. HA_FLEET_BACKUPS_TEST_UNIT_ONLY=1 skips
# step 2, which takes about a minute with the images cached.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="$HERE/stacks/ha-fleet-backups/main.tf"
GARAGE="$HERE/stacks/garage/main.tf"
FAILS=0

if ! python3 -I "$HERE/tests/ha-fleet-backups/fleet_auth_test.py"; then
  echo "FAIL: fleet_auth_test.py"; FAILS=$((FAILS + 1))
fi

if [ "${HA_FLEET_BACKUPS_TEST_UNIT_ONLY:-0}" != 1 ] && ! python3 -I "$HERE/tests/ha-fleet-backups/store_test.py"; then
  echo "FAIL: store_test.py"; FAILS=$((FAILS + 1))
fi

static() { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
grep -qE '^\s*"ha-fleet-backups"\s*=\s*\{\s*namespace\s*=\s*"ha-fleet-backups",\s*quota_gib\s*=\s*10,' "$GARAGE" \
  || static "stacks/garage has no app bucket ha-fleet-backups with quota_gib = 10 (backup.quota)"
grep -qE 'dns_type\s*=\s*"non-proxied"' "$MAIN" || static "the store's record is not DNS-only (Cloudflare's 100 MB body limit)"
grep -qE '^\s*max_body_size\s*=' "$MAIN" && static "max_body_size adds a Buffering middleware that holds a whole backup"
grep -q 'prevent_destroy = true' "$MAIN" || static "secret/ha-fleet-backups is not guarded by prevent_destroy"
grep -qE '^\s*secrets_version = 1$' "$MAIN" || static "secrets_version changed: that replaces master and every Site's store login"
pods=$(grep -cE '^resource "kubernetes_(deployment|stateful_set|daemon_set|cron_job_v1|job)"' "$MAIN")
markers=$(grep -c 'KYVERNO_LIFECYCLE_V1' "$MAIN")
[ "$markers" -ge $((pods + 1)) ] || static "KYVERNO_LIFECYCLE_V1: $pods pod-owning resources, $markers markers"
for p in sites golden all; do
  grep -qE "ingress_path\s*=\s*\[\"/$p/\"\]" "$MAIN" || static "no ingress for /$p/"
done
# The worker's store read is about 9 requests per Site from one pod IP, past
# the default limit's burst of 50 (backup.keeps-seven, backup.alert-stale).
awk '/^module "ingress_all"/,/^}/' "$MAIN" | grep -qE '^\s*skip_default_rate_limit\s*=\s*true' \
  || static "/all/ keeps the default rate limit: the worker's store read gets 429s past about 6 Sites"

if [ "$FAILS" -eq 0 ]; then echo "PASS: ha-fleet-backups (fleet-auth, store, stack)"; else echo "FAIL: $FAILS check group(s)"; exit 1; fi
