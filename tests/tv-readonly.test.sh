#!/usr/bin/env bash
# Checks the read-only tv role (stacks/dbaas/modules/dbaas/tv_readonly.sql)
# against a real PostgreSQL 18, the major version of the live pg-cluster-v18.
# It sets up the tv role and database as main.tf (null_resource.pg_tv_db)
# does, runs the SQL twice as the superuser, as null_resource.pg_tv_readonly
# does, and then checks over TCP that:
#   tv_readonly cannot log in before Vault sets its password;
#   it reads a table that existed before the SQL ran and one the owner
#     created afterwards;
#   an insert fails, both in its default read-only session and in a read
#     write transaction (permission denied);
#   it cannot create a table or a temporary table;
#   its connection limit is 2 and its statement timeout 120 s;
#   the owner tv still writes and still makes temporary tables.
# Needs docker and the postgres:18 image (TV_RO_TEST_IMAGE overrides).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SQL="$HERE/stacks/dbaas/modules/dbaas/tv_readonly.sql"
IMAGE="${TV_RO_TEST_IMAGE:-postgres:18}"
NAME="tv-ro-test-$$"

cleanup() { docker rm -f -v "$NAME" >/dev/null 2>&1; }
trap cleanup EXIT

docker run -d --name "$NAME" -e POSTGRES_PASSWORD=unused -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
  "$IMAGE" >/dev/null || { echo "FAIL: cannot start $IMAGE"; exit 1; }
for _ in $(seq 1 60); do
  docker exec "$NAME" pg_isready -U postgres -h 127.0.0.1 >/dev/null 2>&1 && break
  sleep 1
done
# The image's first start runs initdb and restarts once; wait for the final server.
sleep 2
for _ in $(seq 1 30); do
  docker exec "$NAME" psql -U postgres -tAc 'select 1' >/dev/null 2>&1 && break
  sleep 1
done
# CNPG's rules for these roles: the superuser through the socket, everyone
# else over TCP with a password. The image's own file trusts 127.0.0.1.
printf '%s\n' 'local all postgres trust' 'host all all all scram-sha-256' |
  docker exec -i "$NAME" sh -c 'cat > "$PGDATA/pg_hba.conf"' || { echo "FAIL: cannot install pg_hba.conf"; exit 1; }
docker exec "$NAME" psql -U postgres -qc 'select pg_reload_conf()' >/dev/null

sup() { docker exec -i "$NAME" psql -U postgres -v ON_ERROR_STOP=1 -X -q "$@"; }
# A TCP login as role $1 with password pw-$1 to database tv.
as() { local role="$1"; shift
  docker exec -i -e PGPASSWORD="pw-$role" "$NAME" psql -h 127.0.0.1 -U "$role" -d tv -v ON_ERROR_STOP=1 -X -q -tA "$@"; }

FAILS=0
ok()   { echo "ok   - $1"; }
bad()  { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
expect_out() { local what="$1" want="$2"; shift 2
  if out="$("$@" 2>&1)" && [ "$out" = "$want" ]; then ok "$what"; else bad "$what: got $out, want $want"; fi; }
expect_fail() { local what="$1" pattern="$2"; shift 2
  if out="$("$@" 2>&1)"; then bad "$what: succeeded, expected failure";
  elif grep -qiE "$pattern" <<<"$out"; then ok "$what"; else bad "$what: wrong error: $out"; fi; }

# What already lives on the cluster: main.tf's role and database and a
# table the tv server's schema made.
sup <<'SQL' || { echo "FAIL: fixture setup"; exit 1; }
CREATE ROLE tv WITH LOGIN PASSWORD 'pw-tv';
CREATE DATABASE tv OWNER tv;
GRANT ALL PRIVILEGES ON DATABASE tv TO tv;
SQL
as tv -c 'CREATE TABLE viewings (id serial PRIMARY KEY, bytes int); INSERT INTO viewings (bytes) VALUES (10), (20);' >/dev/null \
  || { echo "FAIL: fixture tables"; exit 1; }

if sup -f - <"$SQL" >/dev/null; then ok "the SQL runs as the superuser"; else bad "the SQL runs as the superuser"; fi
if sup -f - <"$SQL" >/dev/null; then ok "the SQL runs again (idempotent)"; else bad "the SQL runs again (idempotent)"; fi

expect_fail "tv_readonly has no password before Vault sets one" "password authentication failed" \
  docker exec -e PGPASSWORD=changeme-vault-will-rotate "$NAME" psql -h 127.0.0.1 -U tv_readonly -d tv -tAc 'select 1'
# The Vault static role sets the real password; stand in for it here.
sup -c "ALTER ROLE tv_readonly PASSWORD 'pw-tv_readonly'"

# A table a migration adds after the SQL ran.
as tv -c 'CREATE TABLE recordings (id int); INSERT INTO recordings VALUES (1);' >/dev/null \
  || { echo "FAIL: fixture later table"; exit 1; }

expect_out "reads a table that existed before" "2" as tv_readonly -c 'select count(*) from viewings'
expect_out "reads a table the owner made afterwards" "1" as tv_readonly -c 'select count(*) from recordings'
expect_fail "insert fails in the default read-only session" "read-only transaction" \
  as tv_readonly -c 'insert into viewings default values'
expect_fail "insert fails with permission denied in a read write transaction" "permission denied for table viewings" \
  as tv_readonly -c 'begin read write; insert into viewings default values; commit'
expect_fail "update fails with permission denied" "permission denied for table viewings" \
  as tv_readonly -c 'begin read write; update viewings set bytes = 1; commit'
expect_fail "cannot create a table" "permission denied for schema public" \
  as tv_readonly -c 'begin read write; create table t (a int); commit'
expect_fail "cannot create a temporary table" "permission denied to create temporary tables" \
  as tv_readonly -c 'begin read write; create temp table t (a int); commit'
expect_out "statement timeout is 120 s" "2min" as tv_readonly -c 'show statement_timeout'
expect_out "connection limit 2, no superuser, no inherit" "2|f|f" \
  sup -tA -c "select rolconnlimit, rolsuper, rolinherit from pg_roles where rolname = 'tv_readonly'"
expect_out "the owner still writes" "3" \
  as tv -c 'insert into viewings (bytes) values (30); select count(*) from viewings'
expect_out "the owner still makes temporary tables" "0" \
  as tv -c 'create temp table t (a int); select count(*) from t'

if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
