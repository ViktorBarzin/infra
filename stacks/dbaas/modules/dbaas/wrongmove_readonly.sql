-- wrongmove_readonly: the read-only login on the wrongmove database, for
-- Wrongmove's SQL task checks and data gates (bead wm-quality-readonly-db,
-- web/quality/README.md in immovika/realestate-crawler). Run by
-- null_resource.pg_wrongmove_readonly (wrongmove_readonly.tf) as the
-- superuser through psql, once on create and again whenever this file
-- changes, so every statement is safe to run twice.
--
-- The role is created with no password, so it cannot log in until the Vault
-- static role pg-wrongmove-readonly (stacks/vault app_db_roles.tf) sets one.

SELECT 'CREATE ROLE wrongmove_readonly LOGIN CONNECTION LIMIT 2'
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wrongmove_readonly')\gexec

-- CONNECTION LIMIT 2: each gate script and the task checker holds one
-- connection (max: 1), so one run and one psql session fit. The limit is a
-- row in docs/agents/databases.md, "Connection ceiling".
ALTER ROLE wrongmove_readonly NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT LOGIN CONNECTION LIMIT 2;

-- Sessions start read-only. A session can turn that off, but it has no grant
-- to write with. The timeouts keep a runaway query or a forgotten open
-- transaction from holding the live database.
ALTER ROLE wrongmove_readonly SET default_transaction_read_only = on;
ALTER ROLE wrongmove_readonly SET statement_timeout = '120s';
ALTER ROLE wrongmove_readonly SET idle_in_transaction_session_timeout = '5min';

GRANT CONNECT ON DATABASE wrongmove TO wrongmove_readonly;
-- No temporary tables. The owner wrongmove keeps TEMPORARY through its own
-- grant (GRANT ALL PRIVILEGES in app_databases.tf).
REVOKE TEMPORARY ON DATABASE wrongmove FROM PUBLIC, wrongmove_readonly;

\c wrongmove
-- Schema public only: the app's tables. pgboss (the job queue) and drizzle
-- (the migration journal) stay unreadable.
GRANT USAGE ON SCHEMA public TO wrongmove_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO wrongmove_readonly;
-- The Drizzle migrations run as wrongmove, so the tables they add later are
-- readable too.
ALTER DEFAULT PRIVILEGES FOR ROLE wrongmove IN SCHEMA public GRANT SELECT ON TABLES TO wrongmove_readonly;
