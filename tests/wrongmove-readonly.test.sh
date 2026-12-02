#!/usr/bin/env bash
# Checks the read-only Wrongmove role (stacks/dbaas/modules/dbaas/
# wrongmove_readonly.sql) against a real PostgreSQL 18, the major version of
# the live pg-cluster-v18. It sets up the wrongmove role and database as
# app_databases.tf does, runs the SQL twice as the superuser, as
# null_resource.pg_wrongmove_readonly does, and then checks over TCP that:
#   wrongmove_readonly cannot log in before Vault sets its password;
#   it reads a table that existed before the SQL ran and one the owner
#     created afterwards;
#   an insert fails, both in its default read-only session and in a read
#     write transaction (permission denied);
#   it cannot create a table or a temporary table, or read schema pgboss;
#   its connection limit is 2 and its statement timeout 120 s;
#   the owner wrongmove still writes and still makes temporary tables.
# Needs docker and the postgres:18 image (WRONGMOVE_RO_TEST_IMAGE overrides).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SQL="$HERE/stacks/dbaas/modules/dbaas/wrongmove_readonly.sql"
IMAGE="${WRONGMOVE_RO_TEST_IMAGE:-postgres:18}"
NAME="wrongmove-ro-test-$$"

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
# A TCP login as role $1 with password pw-$1 to database wrongmove.
as() { local role="$1"; shift
  docker exec -i -e PGPASSWORD="pw-$role" "$NAME" psql -h 127.0.0.1 -U "$role" -d wrongmove -v ON_ERROR_STOP=1 -X -q -tA "$@"; }

FAILS=0
ok()   { echo "ok   - $1"; }
bad()  { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }
expect_out() { local what="$1" want="$2"; shift 2
  if out="$("$@" 2>&1)" && [ "$out" = "$want" ]; then ok "$what"; else bad "$what: got $out, want $want"; fi; }
expect_fail() { local what="$1" pattern="$2"; shift 2
  if out="$("$@" 2>&1)"; then bad "$what: succeeded, expected failure";
  elif grep -qiE "$pattern" <<<"$out"; then ok "$what"; else bad "$what: wrong error: $out"; fi; }

# What already lives on the cluster: app_databases.tf's role and database,
# a table the migrations made, and pg-boss's own schema.
sup <<'SQL' || { echo "FAIL: fixture setup"; exit 1; }
CREATE ROLE wrongmove WITH LOGIN PASSWORD 'pw-wrongmove';
CREATE DATABASE wrongmove OWNER wrongmove;
GRANT ALL PRIVILEGES ON DATABASE wrongmove TO wrongmove;
SQL
as wrongmove -c 'CREATE TABLE listings (id serial PRIMARY KEY, price int); INSERT INTO listings (price) VALUES (2500), (2600); CREATE SCHEMA pgboss; CREATE TABLE pgboss.job (id int);' >/dev/null \
  || { echo "FAIL: fixture tables"; exit 1; }

if sup -f - <"$SQL" >/dev/null; then ok "the SQL runs as the superuser"; else bad "the SQL runs as the superuser"; fi
if sup -f - <"$SQL" >/dev/null; then ok "the SQL runs again (idempotent)"; else bad "the SQL runs again (idempotent)"; fi

expect_fail "wrongmove_readonly has no password before Vault sets one" "password authentication failed" \
  docker exec -e PGPASSWORD=changeme-vault-will-rotate "$NAME" psql -h 127.0.0.1 -U wrongmove_readonly -d wrongmove -tAc 'select 1'
# The Vault static role sets the real password; stand in for it here.
sup -c "ALTER ROLE wrongmove_readonly PASSWORD 'pw-wrongmove_readonly'"

# A table a migration adds after the SQL ran.
as wrongmove -c 'CREATE TABLE scrape_runs (id int); INSERT INTO scrape_runs VALUES (1);' >/dev/null \
  || { echo "FAIL: fixture later table"; exit 1; }

expect_out "reads a table that existed before" "2" as wrongmove_readonly -c 'select count(*) from listings'
expect_out "reads a table the owner made afterwards" "1" as wrongmove_readonly -c 'select count(*) from scrape_runs'
expect_fail "insert fails in the default read-only session" "read-only transaction" \
  as wrongmove_readonly -c 'insert into listings default values'
expect_fail "insert fails with permission denied in a read write transaction" "permission denied for table listings" \
  as wrongmove_readonly -c 'begin read write; insert into listings default values; commit'
expect_fail "update fails with permission denied" "permission denied for table listings" \
  as wrongmove_readonly -c 'begin read write; update listings set price = 1; commit'
expect_fail "cannot create a table" "permission denied for schema public" \
  as wrongmove_readonly -c 'begin read write; create table t (a int); commit'
expect_fail "cannot create a temporary table" "permission denied to create temporary tables" \
  as wrongmove_readonly -c 'begin read write; create temp table t (a int); commit'
expect_fail "cannot read schema pgboss" "permission denied for schema pgboss" \
  as wrongmove_readonly -c 'select count(*) from pgboss.job'
expect_out "statement timeout is 120 s" "2min" as wrongmove_readonly -c 'show statement_timeout'
expect_out "connection limit 2, no superuser, no inherit" "2|f|f" \
  sup -tA -c "select rolconnlimit, rolsuper, rolinherit from pg_roles where rolname = 'wrongmove_readonly'"
expect_out "the owner still writes" "3" \
  as wrongmove -c 'insert into listings (price) values (2700); select count(*) from listings'
expect_out "the owner still makes temporary tables" "0" \
  as wrongmove -c 'create temp table t (a int); select count(*) from t'

if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
